#!/usr/bin/env bash
# stress.sh: the racy workload behind both bugs, for "runs clean well past
# the time the unfixed code needs to fail". Per target file, at once and in
# loops: two `sed ... > T` writers (8K stdout writes, O_TRUNC truncating T,
# occasionally `>> T` instead) and one cloner that clones a donor block
# into T at its EOF block or the block after.
#
# Usage: stress.sh SECONDS MIX DIR...   (each DIR on a ZFS dataset)
#   MIX  clone      cloner uses FICLONERANGE (xfs_io reflink)
#        copyrange  cloner uses copy_file_range (xfs_io copy_range)
#
# Unfixed, the clone mix tends to hit "list_add double add" (two writers
# of one cloned block) and the copyrange mix sed EIOs and then the NULL
# usercopy BUG. A kernel BUG ends the run in the VM (panic_on_oops); here,
# a failing sed is a failure: sed writing a regular file has no reason to
# fail. Failing clones are expected (racing truncates, block size changes)
# and only counted.
#
# Prints a summary every 60 s and "nofill-stress: PASS|FAIL" at the end;
# stops early at the first failed sed.
# Exit status: 0 PASS, 1 FAIL (some sed failed), 3 usage error.
set -uo pipefail

[ $# -ge 3 ] || { sed -n '8,11s/^# \{0,1\}//p' "$0" >&2; exit 3; }
duration=$1
mix=$2
shift 2
[[ $duration =~ ^[1-9][0-9]*$ ]] || { echo "SECONDS: a positive number" >&2; exit 3; }
case $mix in clone|copyrange) ;; *) echo "MIX: clone or copyrange" >&2; exit 3 ;; esac

targets=2
report=60
state=$(mktemp -d /tmp/nofill-stress.XXXXXX) || exit 3

say() { printf 'nofill-stress %s %s\n' "$(date +%T)" "$*"; }

# worker NAME FUNC ARGS...: run FUNC ARGS until $state/stop exists; keep
# ok/fail counts and the last error in $state/NAME.*.
worker() {
    local name=$1 ok=0 fail=0 err
    shift
    while [ ! -e "$state/stop" ]; do
        if err=$("$@" 2>&1 >/dev/null); then
            ok=$((ok + 1))
        else
            fail=$((fail + 1))
            printf '%s\n' "$err" | head -2 > "$state/$name.lasterr"
        fi
        echo "${name%%.*} $ok $fail" > "$state/$name.cnt"
    done
}

op_sed() { # D T
    if [ $((RANDOM % 4)) = 0 ]; then
        sed -e 's/o/0/g' "$1/src.txt" >> "$2"
    else
        sed -e 's/o/0/g' "$1/src.txt" > "$2"
    fi
}

op_clone() { # D T BS
    local sz off src
    sz=$(stat -c %s "$2") || return 1
    off=$(( (sz / $3 + RANDOM % 2) * $3 ))
    src=$(( (RANDOM % 32) * $3 ))
    case $mix in
    clone) xfs_io -c "reflink $1/donor $src $off $3" "$2" ;;
    copyrange) xfs_io -c "copy_range -s $src -d $off -l $3 $1/donor" "$2" ;;
    esac
}

summary() {
    say "t=$(( $(date +%s) - start ))s load=$(cut -d' ' -f1-3 /proc/loadavg)"
    cat "$state"/*.cnt 2>/dev/null | awk '{ok[$1] += $2; f[$1] += $3}
        END {for (k in ok) printf "%s ok=%d fail=%d  ", k, ok[k], f[k]; print ""}' \
        | sed 's/^/nofill-stress   /'
}

sed_failures() {
    cat "$state"/sed*.cnt 2>/dev/null | awk '{f += $3} END {print f + 0}'
}

start=$(date +%s)
n=0
for d in "$@"; do
    mkdir -p "$d" || exit 3
    seq 1 80000 | sed 's/$/ lorem ipsum dolor sit amet, consectetur/' > "$d/src.txt" || exit 3
    # Donor: 32 blocks of the dataset's recordsize (st_blksize of a new file).
    : > "$d/donor"
    bs=$(stat -c %o "$d/donor")
    head -c $((32 * bs)) /dev/urandom > "$d/donor" || exit 3
    for i in $(seq 1 "$targets"); do
        t=$d/target.$i
        cp "$d/src.txt" "$t" || exit 3
        n=$((n + 1))
        worker "sed.$n.a" op_sed "$d" "$t" &
        worker "sed.$n.b" op_sed "$d" "$t" &
        worker "$mix.$n" op_clone "$d" "$t" "$bs" &
    done
    say "started $targets targets in $d (recordsize $bs)"
done
say "running mix $mix for ${duration}s"

# Stop at the first failed sed: the run has failed, and its time is the
# reproduction time.
next=$report
while [ $(( $(date +%s) - start )) -lt "$duration" ]; do
    sleep 5
    [ "$(sed_failures)" -gt 0 ] && break
    if [ $(( $(date +%s) - start )) -ge "$next" ]; then
        summary
        next=$((next + report))
    fi
done
touch "$state/stop"
wait
summary
for f in "$state"/*.lasterr; do
    [ -e "$f" ] && say "last error ${f##*/}: $(head -1 "$f")"
done
nsed=$(sed_failures)
if [ "$nsed" -gt 0 ]; then
    echo "nofill-stress: FAIL ($nsed sed writes failed after $(( $(date +%s) - start ))s, mix $mix)"
    exit 1
fi
echo "nofill-stress: PASS (no sed write failed in ${duration}s, mix $mix)"
