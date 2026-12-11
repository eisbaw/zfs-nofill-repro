#!/usr/bin/env bash
# repro.sh: deterministic reproducer for an OpenZFS bug where a block that
# is cloned and then freed in the same txg leaves its dbuf DB_NOFILL with
# no clone record, while the previous txg still syncs a buffered write of
# that block. The next partial write of the block then fails with EIO, or
# (after a truncate to 0) copies user data to a NULL kernel address.
# See README.md.
#
# Usage: repro.sh [-n ROUNDS] [-c] [-s] [-m reflink|copy_range] [-d WORKDIR] [-p POOL]
#
#   -n ROUNDS   rounds per case (default 3)
#   -c          also run the truncate-to-0 case. On an affected kernel it
#               ends in a kernel BUG (NULL usercopy) or oops, and the pool
#               may hang afterwards: use a throwaway VM.
#   -s          one file for all rounds instead of a fresh file per round
#   -m METHOD   how to clone: reflink (FICLONERANGE, default) or
#               copy_range (copy_file_range)
#   -d WORKDIR  where the file-backed vdev lives (default /var/tmp/nofill-repro;
#               reused between runs, holds one sparse 1 GiB file)
#   -p POOL     name of the scratch pool to create (default nofillrepro);
#               it must not exist
#
# Needs root, zpool/zfs/zinject, xfs_io (xfsprogs). Creates its own pool on
# a file vdev; in each round injects a 1 s I/O delay on it with zinject (so
# txg N-1 is still syncing while txg N runs the sequence); destroys the
# pool at exit.
#
# One round, on block 1 (offset 128K) of a fresh file with recordsize 128K:
#   txg N-1  write 8K into block 1 (dirty record with data)
#            `zpool sync` in the background; wait until N-1 is syncing
#   txg N    clone a block of a donor file into block 1
#   txg N    truncate the file to SIZE (frees block 1)
#   txg N    write 8K of 0xcc at offset 128K
# Afterwards the file must be SIZE bytes of its old content (0xaa), zeros
# up to 128K, then the 8K of 0xcc.
#   SIZE=128K  affected: the write fails with EIO
#   SIZE=0     affected: kernel BUG "usercopy: Kernel memory overwrite
#              attempt detected to null address" (only with -c)
#
# Prints one line per round and a final "nofill-repro: PASS|FAIL|INCONCLUSIVE".
# Exit status: 0 PASS (no round failed), 1 FAIL (bug reproduced),
# 2 INCONCLUSIVE (no round reached the racy state), 3 usage or setup error.
set -uo pipefail

rounds=3
crash_case=0
same_file=0
method=reflink
workdir=/var/tmp/nofill-repro
pool=nofillrepro

bs=131072
wsize=8192

say() { printf 'nofill-repro: %s\n' "$*"; }
die() { say "ERROR: $*" >&2; exit 3; }
usage() { sed -n '9,23s/^# \{0,1\}//p' "$0" >&2; exit 3; }

while getopts n:csm:d:p:h opt; do
    case $opt in
    n) rounds=$OPTARG ;;
    c) crash_case=1 ;;
    s) same_file=1 ;;
    m) method=$OPTARG ;;
    d) workdir=$OPTARG ;;
    p) pool=$OPTARG ;;
    *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 0 ] || usage
[[ $rounds =~ ^[1-9][0-9]*$ ]] || die "-n: a positive number"
case $method in reflink|copy_range) ;; *) die "-m: reflink or copy_range" ;; esac
[ "$(id -u)" = 0 ] || die "needs root"
for c in zpool zfs zinject xfs_io cmp truncate awk head tr; do
    command -v "$c" >/dev/null || die "missing command: $c"
done
if zpool list -H "$pool" >/dev/null 2>&1; then
    die "pool $pool exists; pick another name with -p"
fi

vdev=$workdir/vdev0
mnt=$workdir/mnt
txgs=/proc/spl/kstat/zfs/$pool/txgs

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    zinject -c all >/dev/null 2>&1
    if zpool list -H "$pool" >/dev/null 2>&1; then
        zpool destroy -f "$pool" || say "WARNING: could not destroy pool $pool"
    fi
}

# Latest txg in STATE (O open, S syncing, C committed, ...) per the kstat.
txg_in_state() {
    awk -v s="$1" '$3 == s { t = $1 } END { print t }' "$txgs"
}
txg_state() {
    awk -v t="$1" '$1 == t { print $3 }' "$txgs"
}

# Wait until txg $1 is syncing (S). Fails if it is already past that or
# does not get there within 30 s.
wait_syncing() {
    local i st
    for i in $(seq 300); do
        st=$(txg_state "$1")
        case $st in
        S) return 0 ;;
        C) return 1 ;;
        esac
        sleep 0.1
    done
    return 1
}

fill() { # OCTAL COUNT: COUNT bytes of the byte OCTAL on stdout
    head -c "$2" /dev/zero | tr '\0' "\\$1"
}

# shellcheck disable=SC2329 # called through run
clone_block() { # DST: clone donor block 0 into block 1 of DST
    case $method in
    reflink) xfs_io -c "reflink $mnt/donor 0 $bs $bs" "$1" ;;
    copy_range) xfs_io -c "copy_range -s 0 -d $bs -l $bs $mnt/donor" "$1" ;;
    esac
}

# run ERRFILE CMD...: run CMD; fail if it fails or writes to
# stderr (xfs_io reports some command errors only there).
run() {
    local errf=$1 rc
    shift
    "$@" >/dev/null 2>"$errf"
    rc=$?
    [ "$rc" = 0 ] && [ ! -s "$errf" ]
}

# round NAME SIZE EXPECTFILE: one round as in the header. Prints its line;
# returns 0 ok, 1 failed, 2 setup missed (txg N-1 was not syncing).
round() {
    local name=$1 size=$2 expect=$3 f a sync_pid rc=0 why=
    local err=$workdir/err
    f=$mnt/$name
    [ "$same_file" = 1 ] && f=$mnt/file
    run "$err" xfs_io -f -c "pwrite -q -S 0xaa 0 $((2 * bs))" "$f" \
        || { say "$name: setup write failed: $(head -1 "$err")"; return 2; }
    zpool sync "$pool"
    run "$err" xfs_io -c "pwrite -q -S 0xbb $bs $wsize" "$f" \
        || { say "$name: setup write failed: $(head -1 "$err")"; return 2; }
    a=$(txg_in_state O)
    # 1 s per I/O, 4 at a time: the sync of txg N-1 takes several
    # seconds, far longer than clone, truncate and write in txg N.
    zinject -d "$vdev" -D 1000:4 "$pool" >/dev/null \
        || { say "$name: zinject -D failed"; return 2; }
    zpool sync "$pool" &
    sync_pid=$!
    if ! wait_syncing "$a"; then
        zinject -c all >/dev/null
        wait "$sync_pid"
        say "$name: txg $a did not stay syncing; round skipped"
        return 2
    fi
    if ! run "$err" clone_block "$f"; then
        rc=1; why="clone: $(head -1 "$err")"
    elif ! truncate -s "$size" "$f" 2>"$err"; then
        rc=1; why="truncate: $(head -1 "$err")"
    else
        [ "$size" = 0 ] && say "$name: writing 8K at 128K after truncate to 0" \
            "(an affected kernel BUGs here)"
        if ! run "$err" xfs_io -c "pwrite -q -S 0xcc $bs $wsize" "$f"; then
            rc=1; why="write at 128K: $(head -1 "$err")"
        fi
    fi
    if [ "$(txg_state "$a")" = C ]; then
        # txg N-1 committed before the sequence was done: the dbuf may no
        # longer have had the older record the bug needs.
        zinject -c all >/dev/null
        wait "$sync_pid"
        [ "$rc" = 0 ] && { say "$name: txg $a committed too early; round skipped"; return 2; }
    fi
    zinject -c all >/dev/null
    wait "$sync_pid"
    if [ "$rc" = 0 ] && ! cmp -s "$f" "$expect"; then
        rc=1; why="content differs from expected ($(cmp "$f" "$expect" 2>&1 | head -1))"
    fi
    if [ "$rc" = 0 ]; then
        say "$name: ok (truncate to $size; txg $a syncing during the sequence)"
    else
        say "$name: FAIL (truncate to $size): $why"
    fi
    return "$rc"
}

say "kernel $(uname -r), zfs module $(cat /sys/module/zfs/version 2>/dev/null || echo '?')" \
    "srcversion $(cat /sys/module/zfs/srcversion 2>/dev/null || echo '?'), method $method"
mkdir -p "$workdir" || die "mkdir $workdir"
truncate -s 1G "$vdev" || die "create $vdev"
trap cleanup EXIT
zpool create -f -o cachefile=none -O mountpoint="$mnt" -O recordsize=128K \
    -O compression=off "$pool" "$vdev" || die "zpool create"
[ "$(zpool get -H -o value feature@block_cloning "$pool")" != disabled ] \
    || die "feature@block_cloning is disabled"
[ "$(cat /sys/module/zfs/parameters/zfs_bclone_enabled 2>/dev/null || echo 1)" = 1 ] \
    || die "zfs_bclone_enabled is 0: clones would fall back to copies"
[ -r "$txgs" ] || die "no $txgs (needs zfs_txg_history > 0)"

head -c $((4 * bs)) /dev/urandom > "$mnt/donor" || die "write donor"
{ fill 252 "$bs"; fill 314 "$wsize"; } > "$workdir/expect-128k"
{ fill 000 "$bs"; fill 314 "$wsize"; } > "$workdir/expect-0"
zpool sync "$pool"

ok=0 failed=0 skipped=0
for i in $(seq 1 "$rounds"); do
    sizes=$bs
    [ "$crash_case" = 1 ] && sizes="$bs 0"
    for size in $sizes; do
        if [ "$size" = 0 ]; then e=$workdir/expect-0; else e=$workdir/expect-128k; fi
        round "r$i-trunc$size" "$size" "$e"
        case $? in
        0) ok=$((ok + 1)) ;;
        1) failed=$((failed + 1)) ;;
        *) skipped=$((skipped + 1)) ;;
        esac
    done
done

summary="$ok ok, $failed failed, $skipped skipped"
if [ "$failed" -gt 0 ]; then
    say "FAIL ($summary): bug reproduced"
    exit 1
elif [ "$ok" -gt 0 ]; then
    say "PASS ($summary)"
    exit 0
else
    say "INCONCLUSIVE ($summary): txg N-1 never stayed syncing"
    exit 2
fi
