# zfs-nofill-repro

A reproducer and a fix for two OpenZFS bugs around block cloning
(FICLONERANGE / copy_file_range) into a file that is being written and
truncated at the same time:

1. **A cloned block freed in the same txg leaves its dbuf `DB_NOFILL`.**
   The next partial write into the block fails with `EIO`, or, after a
   truncate to 0, copies user data to a NULL kernel address. On Linux with
   `CONFIG_HARDENED_USERCOPY` (most distribution kernels) that is a kernel
   BUG: `usercopy: Kernel memory overwrite attempt detected to null address`.
2. **Two writers of one freshly cloned block** can link one dirty record
   twice into the parent's list: `list_add double add`, a kernel BUG with
   `CONFIG_LIST_HARDENED` + `CONFIG_BUG_ON_DATA_CORRUPTION` (as here) or
   `CONFIG_DEBUG_LIST`, otherwise a silently corrupted list.

Seen in the field as `sed ... > file` crashing while a build tool
(cp --reflink, Bun, copy_file_range) cloned blocks into the same file.

Everything here is pinned and builds with Nix: a QEMU/KVM VM with a stock
nixpkgs kernel and upstream OpenZFS (master, zfs-2.4-release), each
unpatched ("before") and with the patches in `patches/` ("after").

<!-- RESULTS -->

## Affected versions

Verified with this repo (see Results):

- OpenZFS master at `d77312f928e722b38e16ad882f312bfee40ddbe2` (2026-12-10)
- zfs-2.4-release at `443d76f01410fe4e9365039b6950292a6a1d6119` (tag zfs-2.4.5)

both on Linux 7.3.8 (nixpkgs). By reading the code, not tested here:
zfs-2.3-release has the same `dbuf_free_range()`, `dbuf_undirty()` and
`dmu_buf_will_dirty_flags()`; any release with block cloning enabled
(`zfs_bclone_enabled=1`, the default since 2.3) is likely affected. Direct
I/O writes leave a dbuf `DB_NOFILL` the same way; that path is not tested
here.

## Bug 1: the sequence

Block B of a file (recordsize 128K), with the previous txg still syncing:

| txg | operation | dbuf of block B |
|---|---|---|
| N-1 | buffered write into B | CACHED; dirty record N-1 with data, syncing |
| N | clone into B (`dmu_brt_clone`) | NOFILL; record N with `dr_brtwrite` (override BP) |
| N | truncate over B (`dnode_free_range` -> `dbuf_free_range`) | `dbuf_undirty()` drops record N; `if (DB_NOFILL) continue` keeps NOFILL; record N-1 keeps the dbuf alive |
| N | partial write into B | `dbuf_read()` -> `dmu_buf_get_bp_from_dbuf()`: NOFILL, head record has no override -> `EIO` |

What the write does with that `EIO` depends on `dn_maxblkid`:

- If the file still extends past B (truncate to 128K), `dmu_tx_count_write()`
  pre-reads the partial block (`DB_RF_CANFAIL`) and the write fails with `EIO`.
- After a truncate to 0, `dn_maxblkid` is 0 and the pre-read is skipped.
  `dmu_buf_will_dirty()` ignores the `EIO`, `dbuf_dirty()` adds a record
  without data, and the copy goes to `db_data == NULL`.

`sed ... > file` produces exactly this: `O_TRUNC`, then 8K writes; its
first write into block 1 (offset 131072) is the one that crashes.

Fix (patch 0001): `dbuf_free_range()` makes such a dbuf `DB_UNCACHED`. Its
next read finds the pending free in `dbuf_read_hole()` and returns zeros.
That state is not new: `dbuf_free_range()` -> `dbuf_fix_old_data()` leaves
a CACHED dbuf held only by older dirty records in it, and
`dmu_buf_will_fill_flags()` / `dbuf_assign_arcbuf()` already turn a NOFILL
dbuf into UNCACHED after undirtying the clone. If the head record is an
older clone (clone in N-1, truncate in N), `dbuf_is_hole()` uses
`dnode_block_freed_after()` and also sees the txg-N free.

## Bug 2: two writers of a cloned block

`dmu_buf_will_dirty_flags()` sees the clone record of this txg, drops
`db_mtx` for `dbuf_read()`, then undirties whatever record the txg has.
The range lock does not exclude a second writer of a different range of
the same block, so both can see the clone record; the second undirties
(frees) the first writer's new record while that writer is still linking
it to the parent, gets the same address back from the kmem cache, and the
record ends up in the parent's `dr_children` twice. Fix (patch 0002):
undirty only if the record is still the clone's.

## Reproducing

### On any machine with ZFS (no VM)

```sh
sudo ./repro.sh            # EIO case only; safe
sudo ./repro.sh -c         # also the truncate-to-0 case: kernel BUG on an
                           # affected kernel, the pool may hang. VM only.
```

`repro.sh` creates its own pool on a sparse file vdev under
`/var/tmp/nofill-repro`, delays that vdev's I/O by 1 s with `zinject`
(so txg N-1 is still syncing while txg N runs the sequence), checks each
round's file content, and destroys the pool at exit. Needs root,
`zpool`/`zfs`/`zinject` and `xfs_io` (xfsprogs). Exit status: 0 PASS,
1 FAIL (bug reproduced), 2 inconclusive, 3 setup error.

### In the pinned VM (Nix, x86_64-linux with KVM)

```sh
nix run .#before          # master, unpatched: expect FAIL
nix run .#after           # master, patched:   expect PASS
nix run .#zfs24-before    # zfs-2.4-release, unpatched
nix run .#zfs24-after     # zfs-2.4-release, patched
```

Each app boots the VM (4 vCPUs, 4 GiB; `VM_CPUS`, `VM_MEM`), runs
`repro.sh -c -n 3` in it, echoes the serial console, keeps it in
`runs/<vm>-<mode>-<time>.log` (`NOFILL_RUN_DIR`), and ends with
`nofill-run: <vm> <mode>: PASS|FAIL`. Exit status as above. The guest
panics on any oops, BUG or WARN, so a kernel failure ends the run with
the stock message in the log.

Other modes of the same apps:

```sh
nix run .#after -- stress 3600 clone       # sed + FICLONERANGE for 1 h
nix run .#after -- stress 3600 copyrange   # sed + copy_file_range for 1 h
nix run .#after -- zts                     # the two new ZTS tests
```

`.#master-after-debug` and `.#zfs24-after-debug` are the patched modules
built with `--enable-debug` (ZFS assertions on). The `Justfile` has one
recipe per command (`just --list`).

Building one VM compiles OpenZFS twice (userland with the test suite, and
the modules); the kernel comes from the nixpkgs binary cache.

## Layout

| path | what |
|---|---|
| `repro.sh` | the deterministic reproducer |
| `stress.sh` | the racy workload (two `sed > file` writers and a cloner per file) |
| `patches/master/`, `patches/zfs-2.4/` | the fix as `git format-patch` series, each fix with its ZTS test |
| `flake.nix`, `nix/` | pinned inputs; OpenZFS builds; the VM |
| `vm/init.sh` | PID 1 of the guest |
| `vm/run.sh` | host side: boot, log, verdict |
| `vm/zts.sh` | runs ZTS tests with test-runner inside the guest |

## Limits

- The ZTS tests run through OpenZFS's `test-runner.py` but not through
  `scripts/zfs-tests.sh`, which refuses to run as root and needs
  passwordless sudo; `vm/zts.sh` sets the same environment.
- `block_cloning_clone_concurrent_write` makes the bug-2 race likely, not
  certain (see Results for how it behaves without the fix).
- Not addressed: `dmu_buf_will_dirty_flags()` still ignores `dbuf_read()`
  errors; a NOFILL dbuf reached by some other path would still copy to
  NULL. A possible follow-up is to turn the level-0 state ASSERT at the
  top of `dbuf_dirty()` into a VERIFY.
- The patches carry `Signed-off-by:`; check the DCO before submitting.
