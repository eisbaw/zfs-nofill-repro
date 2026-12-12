# PID 1 of the test VM, started by the /init wrapper from nix/vm.nix, which
# sets PATH and NOFILL_* (store paths). Everything goes to the serial
# console. Kernel command line:
#
#   nofill.mode=repro   repro.sh with nofill.args (comma-separated), on a
#                       file vdev in the guest's tmpfs
#   nofill.mode=stress  stress.sh SECONDS MIX (nofill.args=SECONDS,MIX) on
#                       a pool on the virtio disk, with a small ARC and dbuf
#                       cache and a 2 s txg timeout so txgs turn over often
#   nofill.mode=zts     the ZTS tests named in nofill.args (default: this
#                       repo's two block_cloning tests), via test-runner
#
# PID 1 must not exit (the kernel would panic): when done it powers off.
set -u

say() { printf 'nofill-vm: %s\n' "$*"; }
off() {
    say "power off: $*"
    sync
    # Let the tty drain to the serial port first: the kernel's own
    # power-off lines otherwise land inside the verdict line.
    sleep 1
    echo o > /proc/sysrq-trigger
    while :; do sleep 3600; done
}
fail() { say "FATAL: $*"; off "after a fatal error"; }
param() { tr ' ' '\n' < /proc/cmdline | sed -n "s/^nofill\.$1=//p"; }

mkdir -p /proc /sys /dev /run /tmp /var/tmp /etc/zfs /bin /usr/bin /mnt
mount -t proc proc /proc || fail "mount /proc"
mount -t sysfs sys /sys || fail "mount /sys"
mount -t devtmpfs dev /dev || fail "mount /dev"
mount -t tmpfs run /run || fail "mount /run"
mount -t tmpfs -o size=75% tmp /tmp || fail "mount /tmp"
mount -t tmpfs -o size=75% vartmp /var/tmp || fail "mount /var/tmp"
ln -sfn /proc/self/fd /dev/fd
ln -sf /proc/mounts /etc/mtab
# What scripts and the ZTS expect at fixed paths.
ln -sf "$(command -v bash)" /bin/sh
ln -sf "$(command -v bash)" /bin/bash
ln -sf "$(command -v ksh)" /bin/ksh
ln -sf "$(command -v env)" /usr/bin/env
echo 'root:x:0:0:root:/root:/bin/sh' > /etc/passwd
echo 'root:x:0:' > /etc/group
hostname nofill-vm

sysctl -q -w kernel.sysrq=1 || fail "sysctl"
echo -1000 > /proc/self/oom_score_adj

modprobe -a virtio_pci virtio_blk loop xfs || fail "modprobe virtio, loop, xfs"
modprobe zfs || fail "modprobe zfs"
say "kernel $(uname -r), zfs $(cat /sys/module/zfs/version)" \
    "srcversion $(cat /sys/module/zfs/srcversion), build $NOFILL_BUILD," \
    "cpus $(nproc), mem $(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo) MiB"

args=$(param args | tr ',' ' ')
mode=$(param mode)
case $mode in
repro)
    # shellcheck disable=SC2086 # args is a word list
    bash "$NOFILL_REPRO" $args
    say "repro.sh exited with $?"
    ;;
stress)
    [ -b /dev/vda ] || fail "stress needs the virtio disk"
    tunable() { echo "$2" > "/sys/module/zfs/parameters/$1" || fail "set $1"; }
    tunable zfs_arc_max $((512 << 20))
    tunable dbuf_cache_max_bytes $((16 << 20))
    tunable zfs_txg_timeout 2
    zpool create -f -o ashift=12 -o cachefile=none -O mountpoint=/mnt/stress \
        stress /dev/vda || fail "zpool create"
    zfs create -o recordsize=128K -o compression=lz4 stress/lz4 || fail "zfs create"
    zfs create -o recordsize=128K -o compression=off stress/off || fail "zfs create"
    zfs create -o recordsize=8K -o compression=lz4 stress/rs8k || fail "zfs create"
    # shellcheck disable=SC2086
    bash "$NOFILL_STRESS" $args /mnt/stress/lz4 /mnt/stress/off /mnt/stress/rs8k
    say "stress.sh exited with $?"
    zpool status -x stress
    ;;
zts)
    # /var/tmp on the virtio disk: a tmpfs of 75% of RAM is too small for
    # the vdev files of whole test groups.
    [ -b /dev/vda ] || fail "zts needs the virtio disk"
    umount /var/tmp || fail "umount /var/tmp"
    mkfs.xfs -q -f /dev/vda || fail "mkfs.xfs"
    mount /dev/vda /var/tmp || fail "mount /var/tmp"
    # shellcheck disable=SC2086
    bash "$NOFILL_ZTS" $args
    say "zts exited with $?"
    ;;
*)
    fail "unknown nofill.mode=$mode"
    ;;
esac
off "done"
