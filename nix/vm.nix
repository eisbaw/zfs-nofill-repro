# The test VM for one build: QEMU boots the stock nixpkgs kernel with an
# initramfs holding the kernel modules it needs (virtio, spl, zfs), the zfs
# userland with the ZFS test suite, the reproducer scripts, and vm/init.sh
# as PID 1. No root filesystem, no network; logs go to the serial console.
{ pkgs, linuxPackages, name, zfsKmod, user }:
let
  inherit (pkgs) lib;
  inherit (linuxPackages) kernel;

  # The kernel's modules (nixpkgs keeps them in its "modules" output) plus
  # spl.ko and zfs.ko. Not aggregateModules: that one wants a signing
  # certificate per external module. The kernel does not enforce module
  # signatures (no CONFIG_MODULE_SIG_FORCE); unsigned zfs.ko taints it.
  modulesTree = pkgs.runCommand "nofill-modules-${name}" { nativeBuildInputs = [ pkgs.kmod ]; } ''
    v=${kernel.modDirVersion}
    mkdir -p $out/lib/modules/$v/extra
    cp -rs --no-preserve=mode ${kernel.modules}/lib/modules/$v/. $out/lib/modules/$v/
    cp ${zfsKmod}/lib/modules/$v/extra/*.ko $out/lib/modules/$v/extra/
    depmod -b $out -a $v
  '';
  modules = pkgs.makeModulesClosure {
    kernel = modulesTree;
    firmware = modulesTree;
    rootModules = [ "virtio_pci" "virtio_blk" "zfs" ];
  };

  # test-runner runs every command of the official runfiles through
  # "sudo [--preserve-env=...] [-n] [-E] -u USER [env VAR=...] CMD". The
  # guest is root-only: drop the options and run CMD as root.
  sudoShim = pkgs.writeShellScriptBin "sudo" ''
    while [ $# -gt 0 ]; do
      case $1 in
      -u) shift 2 ;;
      -*) shift ;;
      *) break ;;
      esac
    done
    exec "$@"
  '';

  guestTools = with pkgs; [
    bash coreutils util-linux gnugrep gnused gawk findutils diffutils procps
    kmod xfsprogs ksh python3 file which hostname sudoShim
    user "${user}/share/zfs/zfs-tests"
  ];

  init = pkgs.writeScript "nofill-init" ''
    #!${pkgs.bash}/bin/bash
    export PATH=${lib.makeBinPath guestTools}:${user}/sbin
    export NOFILL_BUILD=${name}
    export NOFILL_REPRO=${../repro.sh}
    export NOFILL_STRESS=${../stress.sh}
    export NOFILL_ZTS=${../vm/zts.sh}
    export NOFILL_ZFS_SHARE=${user}/share/zfs
    exec bash ${../vm/init.sh}
  '';

  initrd = pkgs.makeInitrd {
    compressor = "zstd";
    contents = [
      { object = init; symlink = "/init"; }
      { object = "${modules}/lib/modules"; symlink = "/lib/modules"; }
    ];
  };
in
pkgs.writeShellApplication {
  name = "nofill-vm-${name}";
  runtimeInputs = with pkgs; [ qemu_test coreutils gnugrep gnused ];
  text = ''
    NOFILL_NAME=${name}
    NOFILL_KERNEL=${kernel}/bzImage
    NOFILL_INITRD=${initrd}/initrd
  '' + builtins.readFile ../vm/run.sh;
  passthru = { inherit initrd modules zfsKmod user; };
}
