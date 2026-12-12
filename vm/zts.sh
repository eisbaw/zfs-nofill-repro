# Run ZTS tests in the VM with OpenZFS's test-runner, the way
# scripts/zfs-tests.sh -t does, minus what a root-only initramfs has no use
# for: zfs-tests.sh refuses to run as root and wants passwordless sudo, so
# this sets the same environment and writes a runfile whose tests run as the
# current user (root) without sudo.
#
# Usage: bash zts.sh [TEST...]   (names under tests/functional/block_cloning;
#                                 default: block_cloning_clone_trunc_write and
#                                 PR 19813's block_cloning_concurrent_write)
#        bash zts.sh tags TAG... (the tests of the official runfiles,
#                                 common.run and linux.run, with these tags)
# Prints "nofill-zts: PASS|FAIL" and exits 0 or 1; with tags, FAIL if any
# test is not PASS or SKIP, and lists those tests.
set -u

zfs_share=$NOFILL_ZFS_SHARE
tests=("$@")
[ ${#tests[@]} -gt 0 ] || tests=(block_cloning_clone_trunc_write block_cloning_concurrent_write)

export STF_SUITE=$zfs_share/zfs-tests
export STF_TOOLS=$zfs_share/test-runner
export STF_PATH=$PATH
export FILEDIR=/var/tmp
export TMPDIR=$FILEDIR
export KEEP=
export __ZFS_POOL_EXCLUDE=
export TESTFAIL_CALLBACKS=
# Three file vdevs as loop devices, as zfs-tests.sh creates by default
# (LOOPBACK=yes), so that zpool import finds them in /dev.
DISKS=
for i in 1 2 3; do
    truncate -s 4G "$FILEDIR/file-vdev$i" || exit 1
    dev=$(losetup --show -f "$FILEDIR/file-vdev$i") || exit 1
    DISKS="$DISKS ${dev##*/}"
done
export DISKS=${DISKS# }
# shellcheck disable=SC1091
. "$STF_SUITE/include/default.cfg"

if [ "${tests[0]}" = tags ]; then
    tags=$(IFS=,; echo "${tests[*]:1}")
    # The commands zfs-tests.sh would report as missing.
    # shellcheck disable=SC1091
    . "$STF_SUITE/include/commands.cfg"
    missing=
    # shellcheck disable=SC2153 # set by commands.cfg
    for c in $SYSTEM_FILES_COMMON $SYSTEM_FILES_LINUX; do
        command -v "$c" > /dev/null || missing="$missing $c"
    done
    echo "nofill-zts: DISKS=$DISKS; missing util(s):${missing:- none}"
    python3 "$STF_TOOLS/bin/test-runner.py" \
        -c "$STF_SUITE/../runfiles/common.run,$STF_SUITE/../runfiles/linux.run" \
        -T "$tags" -i "$STF_SUITE" -I 1 2>&1 | tee "$FILEDIR/zts.out"
    # A test-runner that died (e.g. ENOSPC) is no verdict at all.
    if grep -aq '^Traceback' "$FILEDIR/zts.out" ||
        ! grep -aq '^Results Summary' "$FILEDIR/zts.out"; then
        echo "nofill-zts: FAIL (test-runner did not finish)"
        exit 1
    fi
    # Every test's own result line:
    # "[TIME] Test: PATH (run as USER) [RUNTIME] [RESULT]", maybe " (RERAN)"
    results=$(grep -aE '^\[[^]]*\] Test( \([^)]*\))?: ' "$FILEDIR/zts.out" || true)
    bad=$(grep -avE '\[(PASS|SKIP)\]( \(RERAN\))?$' <<< "$results" || true)
    echo "nofill-zts: results: $(grep -cE '\[PASS\]( \(RERAN\))?$' <<< "$results") PASS," \
        "$(grep -cE '\[SKIP\]( \(RERAN\))?$' <<< "$results") SKIP"
    if [ -z "$bad" ]; then
        echo "nofill-zts: PASS (tags $tags)"
        exit 0
    fi
    printf 'nofill-zts: not passed: %s\n' "$bad"
    # Their logs: .../tests/functional/DIR/TEST -> <log dir>/output/DIR/TEST
    sed -E 's/.* Test( \([^)]*\))?: ([^ ]*) .*/\2/' <<< "$bad" | while read -r t; do
        find "$FILEDIR/test_results" -path "*/output/${t#*/tests/functional/}/merged" |
            while read -r f; do
                echo "--- $f"
                grep -v 'SUCCESS:' "$f" | tail -n 30
            done
    done
    echo "nofill-zts: FAIL (tags $tags)"
    exit 1
fi

runfile=$FILEDIR/nofill.run
dir=tests/functional/block_cloning
{
    printf '[DEFAULT]\npre =\nquiet = False\npre_user =\nuser =\npost_user =\n'
    printf 'timeout = 1800\npost =\noutputdir = %s/test_results\n\n' "$FILEDIR"
    printf '[%s]\ntests = [' "$dir"
    printf "'%s', " "${tests[@]}"
    printf ']\npre = setup\npost = cleanup\ntags = [%s]\n' "'functional'"
} > "$runfile"
cat "$runfile"

python3 "$STF_TOOLS/bin/test-runner.py" -c "$runfile" -T functional \
    -i "$STF_SUITE" -I 1 2>&1 | tee "$FILEDIR/zts.out"
# Verdict per named test: its "Test: .../NAME (...) ... [RESULT]" line.
failed=0
for t in "${tests[@]}"; do
    grep -q "Test: .*/$t (.*\[PASS\]" "$FILEDIR/zts.out" || failed=1
done
# The output of every test, minus its passing commands, for the serial
# log (test-runner keeps each test's stdout in <outputdir>/.../stdout).
find "$FILEDIR/test_results" -type f -name stdout | sort | while read -r f; do
    echo "--- $f"
    grep -v SUCCESS "$f" | tail -n 400
done
if [ "$failed" = 0 ]; then
    echo "nofill-zts: PASS (${tests[*]})"
    exit 0
fi
echo "nofill-zts: FAIL (${tests[*]})"
exit 1
