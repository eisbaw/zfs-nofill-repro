# Host side: boot the test VM once, show its serial console, keep the log,
# print a verdict. nix/vm.nix prepends NOFILL_NAME, NOFILL_KERNEL and
# NOFILL_INITRD and runs this under writeShellApplication (errexit,
# nounset, pipefail).
#
#   <app> [repro [REPRO_ARGS...]]   repro.sh in the VM (default: -c -n 3,
#                                   i.e. the EIO and the NULL-write case)
#   <app> stress SECONDS MIX        stress.sh (MIX: clone or copyrange)
#   <app> zts [TEST...]             the ZTS tests via test-runner
#   <app> zts tags TAG...           the official runfiles' tests with TAGs
#
# Environment: NOFILL_RUN_DIR (logs and the stress disk image, default
# ./runs), VM_CPUS (default 4), VM_MEM (default 4G), VM_TIMEOUT (zts,
# seconds, default 7200).
#
# Exit status: 0 PASS, 1 FAIL (bug reproduced: a failed check or a kernel
# BUG/oops/panic), 2 no verdict (timeout, crash of the harness), 3 usage.

usage() { sed -n '7,11s/^# \{0,1\}//p' "$0" >&2; exit 3; }

mode=${1:-repro}
[ $# -gt 0 ] && shift
timeout=1800
case $mode in
repro)
    [ $# -gt 0 ] || set -- -c -n 3
    ;;
stress)
    [ $# = 2 ] || usage
    [[ $1 =~ ^[1-9][0-9]*$ ]] || usage
    timeout=$(( $1 + 1800 ))
    ;;
zts)
    timeout=${VM_TIMEOUT:-7200}
    ;;
*) usage ;;
esac
for a in "$@"; do
    case $a in *[!A-Za-z0-9_.-]*) echo "argument '$a': only [A-Za-z0-9_.-]" >&2; exit 3 ;; esac
done
args=$(IFS=,; echo "$*")

run_dir=${NOFILL_RUN_DIR:-$PWD/runs}
cpus=${VM_CPUS:-4}
mem=${VM_MEM:-4G}
[ -e /dev/kvm ] || { echo "no /dev/kvm" >&2; exit 3; }
mkdir -p "$run_dir"
stamp=$(date +%Y%m%d-%H%M%S)
log=$run_dir/$NOFILL_NAME-$mode-$stamp.log

drives=()
if [ "$mode" = stress ]; then
    # Reused between runs (the guest recreates its pool): no cleanup needed.
    disk=$run_dir/$NOFILL_NAME-disk.raw
    [ -e "$disk" ] || truncate -s 16G "$disk"
    drives=(-drive "file=$disk,if=virtio,format=raw,cache=unsafe,aio=threads")
elif [ "$mode" = zts ]; then
    # The guest's /var/tmp (the ZTS vdev files and test files): a sparse
    # image, new for each run and removed after it.
    disk=$run_dir/$NOFILL_NAME-zts-$stamp.raw
    truncate -s 32G "$disk"
    trap 'rm -f "$disk"' EXIT
    drives=(-drive "file=$disk,if=virtio,format=raw,cache=unsafe,aio=threads")
fi

echo "nofill-run: $NOFILL_NAME $mode ${args:-} (${cpus} cpus, $mem), log $log" >&2
# panic=-1 reboots at once on a panic, -no-reboot turns that into a QEMU
# exit; oops=panic and panic_on_warn make every oops, BUG and WARN fatal.
rc=0
timeout --foreground "$timeout" qemu-system-x86_64 \
    -name "nofill-$NOFILL_NAME" -machine q35,accel=kvm -cpu host \
    -smp "$cpus" -m "$mem" \
    -kernel "$NOFILL_KERNEL" -initrd "$NOFILL_INITRD" \
    -append "console=ttyS0,115200 loglevel=5 panic=-1 oops=panic panic_on_warn=1 nofill.mode=$mode nofill.args=$args" \
    -display none -no-reboot -nic none "${drives[@]}" \
    -chardev "stdio,id=ser0,signal=off,logfile=$log" -serial chardev:ser0 \
    < /dev/null || rc=$?
[ "$rc" = 124 ] && echo "nofill-run: timeout after ${timeout}s" >&2

# The verdict, from the serial log.
# Kernel lines only (printk timestamp), not test output that mentions them.
kernel_bug='^\[ *[0-9]+\.[0-9]+\] .*(usercopy:|BUG:|Oops|Kernel panic|list_add|list_del|WARNING: CPU)'
if grep -aqE "$kernel_bug" "$log"; then
    echo "nofill-run: kernel failure, excerpt:"
    grep -a -m1 -A40 -E "$kernel_bug" "$log" | tr -d '\r'
    echo "nofill-run: $NOFILL_NAME $mode: FAIL (kernel)"
    exit 1
fi
# No match must give "no verdict", not an errexit that reads as FAIL.
verdict=$(grep -aoE 'nofill-(repro|stress|zts): (PASS|FAIL|INCONCLUSIVE)' "$log" | tail -1 | tr -d '\r' || true)
case $verdict in
*PASS) echo "nofill-run: $NOFILL_NAME $mode: PASS"; exit 0 ;;
*FAIL) echo "nofill-run: $NOFILL_NAME $mode: FAIL"; exit 1 ;;
*) echo "nofill-run: $NOFILL_NAME $mode: no verdict (${verdict:-none}; qemu exit $rc)"; exit 2 ;;
esac
