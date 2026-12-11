{
  description = "Reproducer and fix for an OpenZFS clone/truncate bug (dbuf left DB_NOFILL)";

  # Everything is pinned: nixpkgs (kernel, toolchain, QEMU) here and in
  # flake.lock; OpenZFS by commit, as plain source trees.
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/4d32be5ef474bfdd57d7074c70e61e1f029b62af";
    # master as of 2026-12-11
    zfs-master = {
      url = "github:openzfs/zfs/bab43fb11144d3fd0085bcf758ee7444e7a9ad79";
      flake = false;
    };
    # zfs-2.4-release, tag zfs-2.4.5
    zfs-2_4 = {
      url = "github:openzfs/zfs/443d76f01410fe4e9365039b6950292a6a1d6119";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, zfs-master, zfs-2_4 }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;
      # Stock nixpkgs kernel (CONFIG_HARDENED_USERCOPY=y, as most distros),
      # inside both branches' supported range (META, checked in nix/zfs.nix).
      linuxPackages = pkgs.linuxPackages_7_3;
      zfs = import ./nix/zfs.nix { inherit pkgs linuxPackages; };

      patchDir = dir: map (f: dir + "/${f}")
        (lib.sort lib.lessThan
          (lib.filter (lib.hasSuffix ".patch") (lib.attrNames (builtins.readDir dir))));

      branches = {
        master = { src = zfs-master; patches = patchDir ./patches/master; };
        zfs24 = { src = zfs-2_4; patches = patchDir ./patches/zfs-2.4; };
        # Cross-checks on master: the open upstream PRs #19813 and #20013
        # with this repo's tests, and this repo's fixes with their tests.
        upstreamprs = { src = zfs-master; patches = patchDir ./patches/upstream-prs; };
        ourstheirs = { src = zfs-master; patches = patchDir ./patches/ours-theirs; };
      };

      # Per branch: userland and ZTS from the patched tree (the tests are
      # in the patches; userland code is otherwise the same), and two
      # kernel modules: stock ("before") and patched ("after").
      vms = lib.concatMapAttrs (branch: b:
        let
          user = zfs.user { name = branch; inherit (b) src patches; };
          vm = variant: kmod: import ./nix/vm.nix {
            inherit pkgs linuxPackages user;
            zfsKmod = kmod;
            name = "${branch}-${variant}";
          };
        in
        {
          "${branch}-before" = vm "before" (zfs.kmod { name = "${branch}-before"; inherit (b) src; });
          "${branch}-after" = vm "after" (zfs.kmod { name = "${branch}-after"; inherit (b) src patches; });
          "${branch}-after-debug" = vm "after-debug" (zfs.kmod {
            name = "${branch}-after-debug"; inherit (b) src patches; debug = true;
          });
        }) branches;

      app = drv: { type = "app"; program = lib.getExe drv; };
    in
    {
      packages.${system} = lib.mapAttrs' (n: v: lib.nameValuePair "vm-${n}" v) vms;

      apps.${system} = lib.mapAttrs (_: app) vms // {
        before = app vms.master-before;
        after = app vms.master-after;
      };

      checks.${system}.shellcheck = pkgs.runCommand "shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
        cd ${self}
        shellcheck -s bash repro.sh stress.sh vm/init.sh vm/zts.sh vm/run.sh
        touch $out
      '';

      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [ just shellcheck git ];
      };
    };
}
