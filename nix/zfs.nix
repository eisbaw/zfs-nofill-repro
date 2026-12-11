# OpenZFS from an unpacked source tree: the kernel modules for one nixpkgs
# kernel, and the userland (zpool, zfs, zinject, zdb) with the ZFS test
# suite installed (share/zfs/zfs-tests, share/zfs/test-runner).
#
# Deliberately not nixpkgs' zfs package: that one carries patches and
# substitutions for its own release, which need not fit master.
{ pkgs, linuxPackages }:
let
  inherit (pkgs) lib;
  inherit (linuxPackages) kernel kernelModuleMakeFlags;
  kver = kernel.modDirVersion;

  # Fail at evaluation, not after a long build, if the tree declares the
  # kernel unsupported (META: Linux-Minimum / Linux-Maximum).
  checkKernel = src:
    let
      meta = builtins.readFile "${src}/META";
      field = name: lib.head (builtins.match ".*\n${name}:[[:space:]]*([^\n]*)\n.*" meta);
      max = field "Linux-Maximum";
      min = field "Linux-Minimum";
      kmm = lib.versions.majorMinor kernel.version;
    in
    lib.assertMsg
      (lib.versionAtLeast kmm min && lib.versionAtLeast max kmm)
      "kernel ${kernel.version} is outside ${src}/META's Linux ${min}..${max}";

  common = { src, patches }: {
    inherit src patches;
    strictDeps = true;
    enableParallelBuilding = true;
    nativeBuildInputs = with pkgs; [ autoconf automake libtool gnum4 perl python3 pkg-config ];
    postPatch = "patchShebangs autogen.sh scripts config";
    preConfigure = "./autogen.sh";
  };
in
{
  # spl.ko and zfs.ko in $out/lib/modules/<kver>/extra, the layout
  # aggregateModules expects. debug: --enable-debug (ZFS_DEBUG asserts).
  kmod = { name, src, patches ? [ ], debug ? false }:
    assert checkKernel src;
    pkgs.stdenv.mkDerivation (common { inherit src patches; } // {
      pname = "zfs-kmod-${name}";
      version = kver;
      nativeBuildInputs = (common { inherit src patches; }).nativeBuildInputs
        ++ kernel.moduleBuildDependencies;
      hardeningDisable = [ "fortify" "stackprotector" "pic" ];
      configureFlags = [
        "--with-config=kernel"
        "--with-linux=${kernel.dev}/lib/modules/${kver}/source"
        "--with-linux-obj=${kernel.dev}/lib/modules/${kver}/build"
      ] ++ lib.optional debug "--enable-debug"
      ++ map (f: "KERNEL_${f}") kernelModuleMakeFlags;
      makeFlags = kernelModuleMakeFlags;
      installPhase = ''
        runHook preInstall
        for m in spl zfs; do
          install -Dm644 module/$m.ko $out/lib/modules/${kver}/extra/$m.ko
        done
        runHook postInstall
      '';
    });

  user = { name, src, patches ? [ ] }:
    pkgs.stdenv.mkDerivation (common { inherit src patches; } // {
      pname = "zfs-user-${name}";
      version = kver;
      # No libudev: the guest runs no udevd, and without it zpool waits
      # for device nodes itself.
      buildInputs = with pkgs; [ zlib libuuid util-linux.dev openssl libtirpc ];
      configureFlags = [
        "--with-config=user"
        "--disable-pyzfs"
        "--disable-pam"
        "--disable-systemd"
        "--disable-sysvinit"
        "--with-mounthelperdir=${placeholder "out"}/bin"
        "--with-udevdir=${placeholder "out"}/lib/udev"
        "--with-udevruledir=${placeholder "out"}/lib/udev/rules.d"
        "--with-dracutdir=${placeholder "out"}/lib/dracut"
      ];
      # Some install dirs are absolute (/etc/default, /usr/share/...):
      # stage, then keep what lands under $out.
      installPhase = ''
        runHook preInstall
        make install DESTDIR=$PWD/stage
        mkdir -p $out
        cp -a stage$out/. $out/
        runHook postInstall
      '';
    });
}
