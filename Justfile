# Recipes for the reproducer. VM names: master-before, master-after,
# master-after-debug, zfs24-before, zfs24-after, zfs24-after-debug.
# Heavy: building a VM compiles OpenZFS twice (userland and modules).

# list recipes
default:
    @just --list

# shellcheck the scripts
lint:
    shellcheck -s bash repro.sh stress.sh vm/init.sh vm/zts.sh vm/run.sh

# nix flake check (evaluates every VM, runs the shellcheck check)
check:
    nix flake check

# build one VM, e.g. just build master-before
build vm:
    nix build .#vm-{{vm}} --out-link result-{{vm}}

# run the reproducer in one VM; args go to repro.sh (default -c -n 3)
repro vm *args:
    nix run .#{{vm}} -- repro {{args}}

# run the stress workload in one VM: just stress master-after 3600 clone
stress vm seconds mix:
    nix run .#{{vm}} -- stress {{seconds}} {{mix}}

# run the ZTS tests of the patch series in one VM via test-runner
zts vm *tests:
    nix run .#{{vm}} -- zts {{tests}}
