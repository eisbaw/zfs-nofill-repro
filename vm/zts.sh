# Run ZTS tests in the VM with OpenZFS's test-runner, the way
# scripts/zfs-tests.sh -t does, minus what a root-only initramfs has no use
# for: zfs-tests.sh refuses to run as root and wants passwordless sudo, so
# this sets the same environment and writes a runfile whose tests run as the
# current user (root) without sudo.
#
# Usage: bash zts.sh [TEST...]   (names under tests/functional/block_cloning;
#                                 default: the two tests of this repo)
# Prints "nofill-zts: PASS|FAIL" and exits 0 or 1.
set -u

zfs_share=$NOFILL_ZFS_SHARE
tests=("$@")
[ ${#tests[@]} -gt 0 ] || tests=(block_cloning_clone_trunc_write block_cloning_clone_concurrent_write)

export STF_SUITE=$zfs_share/zfs-tests
export STF_TOOLS=$zfs_share/test-runner
export STF_PATH=$PATH
export FILEDIR=/var/tmp
export TMPDIR=$FILEDIR
export KEEP=
export __ZFS_POOL_EXCLUDE=
export TESTFAIL_CALLBACKS=
# Three file vdevs, as zfs-tests.sh creates by default (these tests make
# their own; setup/cleanup and default.cfg expect DISKS).
DISKS=
for i in 1 2 3; do
    truncate -s 4G "$FILEDIR/file-vdev$i" || exit 1
    DISKS="$DISKS $FILEDIR/file-vdev$i"
done
export DISKS=${DISKS# }
# shellcheck disable=SC1091
. "$STF_SUITE/include/default.cfg"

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
# The log of every test, minus its passing commands, for the serial log.
echo "nofill-zts: logs: $(find "$FILEDIR/test_results" -type f | wc -l) files"
find "$FILEDIR/test_results" -type f -name merged | sort | while read -r f; do
    echo "--- $f"
    grep -v SUCCESS "$f" | tail -n 60
done
if [ "$failed" = 0 ]; then
    echo "nofill-zts: PASS (${tests[*]})"
    exit 0
fi
echo "nofill-zts: FAIL (${tests[*]})"
exit 1
