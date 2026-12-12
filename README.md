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
   `CONFIG_LIST_HARDENED` + `CONFIG_BUG_ON_DATA_CORRUPTION` (the test
   kernel here has both) or `CONFIG_DEBUG_LIST`, otherwise a silently
   corrupted list.

Seen in the field as `sed ... > file` crashing while a build tool
(cp --reflink, Bun, copy_file_range) cloned blocks into the same file.

Everything here is pinned and builds with Nix: a QEMU/KVM VM with a stock
nixpkgs kernel and upstream OpenZFS (master, zfs-2.4-release), each
unpatched ("before") and with the patches in `patches/` ("after"): this
repo's fix for bug 1, and for bug 2 the fix of open upstream PR
[#19813](https://github.com/openzfs/zfs/pull/19813) by Will Rouesnel
(issue [#19739](https://github.com/openzfs/zfs/issues/19739)), which
replaced this repo's own bug-2 patch (see [Bug 2](#bug-2-two-writers-of-a-cloned-block)).

![The two bugs: a clone then a truncate leaves a buffer without data; two writers of a cloned block link one record twice](doc/bugs.svg)

### Hit by this?

Symptoms: a kernel BUG `usercopy: Kernel memory overwrite attempt
detected to null address` with `zfs_uiomove_iter` / `dmu_write_uio_dnode`
/ `zfs_write` in the trace, `list_add double add` from `dbuf_dirty`, or
writes failing with `EIO` on a healthy pool, all where files are cloned
(reflink copies, `copy_file_range`) while being rewritten.

Until a fixed release is out, `echo 0 >
/sys/module/zfs/parameters/zfs_bclone_enabled` stops new clones:
`copy_file_range` and `cp --reflink=auto` fall back to ordinary copies,
`FICLONE` / `cp --reflink=always` fail. That avoids the trigger; it does
not fix the code. Or build with the patches in `patches/`.

### Terms

- **txg** (transaction group): ZFS batches changes into txgs; txg N can be
  open for new changes while txg N-1 is still being written to disk.
- **dbuf**: ZFS's in-memory buffer for one block of a file (128 KiB with
  the default recordsize).
- **dirty record**: a dbuf's pending change for one txg. A dbuf can carry
  records for two txgs at once (N-1 syncing, N open).
- **`DB_NOFILL`**: dbuf state meaning "no data in memory; the newest
  content is a block pointer in the dirty record" (a clone, a Direct I/O
  write while in flight, an embedded or redacted block from a receive).
  **`DB_UNCACHED`**: "not in memory; read it when needed".

## Results

Linux 7.3.8 from nixpkgs (`CONFIG_HARDENED_USERCOPY=y`,
`CONFIG_LIST_HARDENED=y`, `CONFIG_BUG_ON_DATA_CORRUPTION=y`), 4 vCPUs,
4 GiB, OpenZFS built from the pinned commits (master `bab43fb1`,
zfs-2.4.5); "after" = the three patches in `patches/`, "after-debug" the
same with `--enable-debug` (ZFS assertions on, including the new one in
`dbuf_free_range()`).

| run | zfs-2.4.5 before | after, after-debug | master before | after, after-debug |
|---|---|---|---|---|
| `repro -c -n 3` | FAIL: EIO, then usercopy BUG on the first truncate-to-0 round | PASS | FAIL: EIO in all 6 rounds, truncate to 128K and to 0 | PASS |
| `zts block_cloning_clone_trunc_write` | FAIL (EIO) | PASS 2/2 each | FAIL (EIO) | PASS 3/3 each |
| `zts block_cloning_concurrent_write` (PR #19813) | `list_add double add` BUG | PASS 2/2 each | `list_add double add` BUG | PASS 3/3 each |
| `zts tags` (10 groups, below) | | | | after-debug: PASS, 160 tests, 2 skipped (io_uring, libaio) |

The `zts tags` run covers the official runfiles' groups block_cloning,
bclone, cp_files, direct, truncate, mmap, fallocate, io, dedup and arc.
`scripts/zloop.sh` (ztest with the patched libzpool, debug) ran 1 h with
OpenZFS CI's options: 0 crashes. `make checkstyle` and the commit checks
pass on each patch, and each builds on its own.

Results of the first version of the patches (this repo's own bug-2
patch, and a bug-1 patch that converted every NOFILL dbuf in a freed
range), on master `d77312f9`; not re-run with the current patches:

| run | zfs-2.4.5 before | after | master before | after |
|---|---|---|---|---|
| `stress clone` | usercopy BUG (sed) about 1 s into the run | PASS, 3600 s (700k clones, 68k sed runs) | sed EIO after 6 s | PASS, 3600 s (684k clones, 67k sed runs) |
| `stress copyrange` | sed EIO after 21 s | PASS, 3600 s (572k copies, 52k sed runs) | sed EIO after 16 s | PASS, 3600 s (527k copies, 50k sed runs) |

On master the truncate-to-0 case ends in EIO instead of the NULL copy:
master's write path differs from 2.4 here and this was not traced
further. The EIO itself is the same bug (a NOFILL dbuf without its clone
record), and the patch fixes both.

`block_cloning_clone_trunc_write` fails deterministically without the
fix. Each of its runs counts only if the txgs lined up (txg N-1 still
syncing after the write in txg N, the clone, free and write all in txg
N); others are repeated, and the test logs how many runs it needed:

```
NOTE: runs for 2 that exercised the sequence: trunc128k:2 trunc0:2 punch:3 fullblock:2 clone_prev:2
```

Its `fullblock` and `clone_prev` variants pass without the fix too
(checked on stock master): they cover the neighbouring paths. Without
the fix:

```
dd: error writing '/testpool/file.trunc128k.1': Input/output error
ERROR: write_at /var/tmp/bclone_trunc_write/cc /testpool/file.trunc128k.1 131072 8192 exited 1
```

The stock failure, verbatim from the serial log (`nix run .#zfs24-before`;
xfs_io writes in 4K pieces, sed in 8K):

```
nofill-repro: r1-trunc131072: FAIL (truncate to 131072): write at 128K: pwrite: Input/output error
nofill-repro: r1-trunc0: writing 8K at 128K after truncate to 0 (an affected kernel BUGs here)
[    5.976371] usercopy: Kernel memory overwrite attempt detected to null address (offset 0, size 4096)!
[    5.976478] ------------[ cut here ]------------
[    5.976482] kernel BUG at mm/usercopy.c:102!
[    5.976493] Oops: invalid opcode: 0000 [#1] SMP PTI
[    5.989813] CPU: 1 UID: 0 PID: 219 Comm: xfs_io Tainted: P           OE       7.3.8 #1-NixOS PREEMPT(lazy)
[    6.005705] RIP: 0010:usercopy_abort+0x7b/0x7d
[    6.054384] Call Trace:
[    6.055803]  <TASK>
[    6.057102]  __check_object_size.cold+0x2d/0xd1
[    6.059690]  zfs_uiomove_iter+0xac/0x100 [zfs]
[    6.062773]  dmu_write_uio_dnode+0xfc/0x380 [zfs]
[    6.066565]  zfs_write+0x5ac/0xe10 [zfs]
[    6.069388]  zpl_iter_write+0x14f/0x1c0 [zfs]
[    6.072456]  vfs_write+0x284/0x570
[    6.074420]  __x64_sys_pwrite64+0xaa/0x100
```

The same from the stress run (`stress 1800 clone`, zfs-2.4 before):

```
[    6.214037] usercopy: Kernel memory overwrite attempt detected to null address (offset 0, size 8192)!
[    6.214104] kernel BUG at mm/usercopy.c:102!
[    6.219097] CPU: 2 UID: 0 PID: 1747 Comm: sed Tainted: P           OE       7.3.8 #1-NixOS PREEMPT(lazy)
[    6.224917] RIP: 0010:usercopy_abort+0x7b/0x7d
[    6.244277]  zfs_uiomove_iter+0xac/0x100 [zfs]
[    6.245404]  dmu_write_uio_dnode+0xfc/0x380 [zfs]
[    6.246564]  zfs_write+0x5ac/0xe10 [zfs]
[    6.247549]  zpl_iter_write+0x14f/0x1c0 [zfs]
[    6.248612]  vfs_write+0x284/0x570
[    6.249309]  ksys_write+0x7b/0x110
```

Bug 2 (ZTS `block_cloning_clone_concurrent_write` of this repo's first
patch series, zfs-2.4 before; PR #19813's `block_cloning_concurrent_write`
fails the same way):

```
[    6.968743] list_add double add: new=ffff88b139f805e0, prev=ffff88b139f805e0, next=ffff88b13afd3708.
[    6.968812] kernel BUG at lib/list_debug.c:35!
[    6.978941] CPU: 0 UID: 0 PID: 440 Comm: dd Tainted: P           OE       7.3.8 #1-NixOS PREEMPT(lazy)
[    6.990621] RIP: 0010:__list_add_valid_or_report+0xa0/0xb0
[    7.028568] Call Trace:
[    7.030539]  dbuf_dirty.cold+0xf/0x37 [zfs]
[    7.032704]  dmu_write_uio_dnode+0xe1/0x380 [zfs]
[    7.035143]  zfs_write+0x5ac/0xe10 [zfs]
```

The stress mixes stop at the first failed sed, so "before" times are the
time to the first EIO (or the kernel BUG, whichever comes first).


## Affected versions

Verified with this repo (see Results):

- OpenZFS master at `bab43fb11144d3fd0085bcf758ee7444e7a9ad79` (2026-12-11),
  earlier also at `d77312f928e722b38e16ad882f312bfee40ddbe2` (2026-12-10)
- zfs-2.4-release at `443d76f01410fe4e9365039b6950292a6a1d6119` (tag zfs-2.4.5)

both on Linux 7.3.8 (nixpkgs). By reading the code, not tested here:
zfs-2.3-release has the same `dbuf_free_range()`, `dbuf_undirty()` and
`dmu_buf_will_dirty_flags()`; any release with block cloning enabled
(`zfs_bclone_enabled=1`, the default since 2.3) is likely affected. A
Direct I/O write leaves a dbuf `DB_NOFILL` only while it is in flight,
under a range lock that excludes a free of the block, so it does not
reach bug 1. An embedded or redacted block written by `zfs receive` and
freed in the same txg can (by reading the code; not tested here).

## Bug 1: the sequence

Block B of a file (recordsize 128K), with the previous txg still syncing:

| txg | operation | dbuf of block B |
|---|---|---|
| N-1 | buffered write into B | CACHED; dirty record N-1 with data, syncing |
| N | clone into B (`dmu_brt_clone`) | NOFILL; record N with `dr_brtwrite` (override BP) |
| N | truncate over B (`dnode_free_range` -> `dbuf_free_range`) | `dbuf_undirty()` drops record N; `if (DB_NOFILL) continue` keeps NOFILL; record N-1 keeps the dbuf alive |
| N | partial write into B | `dbuf_read()` -> `dmu_buf_get_bp_from_dbuf()`: NOFILL, head record has no override -> `EIO` |

What the write does with that `EIO` depends on `dn_maxblkid`:

- While the dnode still covers B (`dn_maxblkid >= B`: a truncate to 128K
  keeps it, as does a hole punch), `dmu_tx_count_write()` pre-reads the
  partial block (`DB_RF_CANFAIL`) and the write fails with `EIO`.
- A free of the whole file (truncate to 0) sets `dn_maxblkid` to 0 and the
  pre-read is skipped.
  `dmu_buf_will_dirty()` ignores the `EIO`, `dbuf_dirty()` adds a record
  without data, and the copy goes to `db_data == NULL`.

`sed ... > file` produces exactly this: `O_TRUNC`, then 8K writes; its
first write into block 1 (offset 131072) is the one that crashes.

Fix (patch 0001): when `dbuf_undirty()` has dropped a record of this txg,
`dbuf_free_range()` makes a NOFILL dbuf `DB_UNCACHED`. Its next read finds
the pending free in `dbuf_read_hole()` and returns zeros. A NOFILL dbuf
without a record of this txg is left alone: it may be in
`dmu_buf_will_clone_or_dio()` between setting NOFILL and dirtying it,
which must not become UNCACHED (#16052). The code change, without its
comment:

```c
 		mutex_enter(&db->db_mtx);
+		dropped = (dbuf_find_dirty_eq(db, txg) != NULL);
 		if (dbuf_undirty(db, tx)) {
 ...
 		    db->db_state == DB_NOFILL ||
 		    db->db_state == DB_EVICTING) {
 			ASSERT0P(db->db.db_data);
+			if (dropped && db->db_state == DB_NOFILL) {
+				ASSERT(list_is_empty(&db->db_dirty_records) ||
+				    ((dbuf_dirty_record_t *)list_head(
+				    &db->db_dirty_records))->dr_txg < txg);
+				db->db_state = DB_UNCACHED;
+				DTRACE_SET_STATE(db, "freed a cloned block");
+			}
 			mutex_exit(&db->db_mtx);
 			continue;
```

That state is not new: `dbuf_free_range()` -> `dbuf_fix_old_data()` leaves
a CACHED dbuf held only by older dirty records in it, and
`dmu_buf_will_fill_flags()` / `dbuf_assign_arcbuf()` already turn a NOFILL
dbuf into UNCACHED after undirtying the clone. If the head record is an
older clone (clone in N-1, truncate in N), `dbuf_is_hole()` uses
`dnode_block_freed_after()` and also sees the txg-N free.

Open upstream PR [#20013](https://github.com/openzfs/zfs/pull/20013)
(FreeBSD-tested) makes the same change with a narrower condition (only
when the dropped record was a clone and the new head is not one); this
patch also covers a receive's embedded or redacted block, adds the
truncate-to-0 NULL-copy case and a Linux test.

## Bug 2: two writers of a cloned block

`dmu_buf_will_dirty_flags()` sees the clone record of this txg, drops
`db_mtx` for `dbuf_read()`, then undirties whatever record the txg has.
The range lock does not exclude a second writer of a different range of
the same block, so both can see the clone record; the second undirties
(frees) the first writer's new record while that writer is still linking
it to the parent, gets the same address back from the kmem cache, and the
record ends up in the parent's `dr_children` twice. Between the undirty
and the new `dbuf_dirty()` the dbuf is also cached over a hole and not
dirty, which `dbuf_verify()` rejects on debug builds.

Reported upstream as [#19739](https://github.com/openzfs/zfs/issues/19739)
and fixed in open PR [#19813](https://github.com/openzfs/zfs/pull/19813)
by Will Rouesnel: `dbuf_redirty()` turns the clone record into a regular
one in place under `db_mtx`, so the block stays dirty throughout. Patches
0002 and 0003 are that PR, unchanged but for the test-list context.

This repo first had its own patch (undirty only if the record is still
the clone's). It stops the double add but leaves the undirty-to-dirty
window: with it, #19813's test (clones into a new file, so the block is a
hole underneath) panics a debug build with `VERIFY0(buf[i])` in
`dbuf_verify()`; with #19813 it passes. That patch was dropped.

## Reproducing

### On any machine with ZFS (no VM)

```sh
sudo ./repro.sh            # truncate-to-128K case only: EIO, no crash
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
nix run .#after -- zts                     # the two ZTS tests of the patches
nix run .#after -- zts tags block_cloning bclone   # whole groups of the official runfiles
```

`.#master-after-debug` and `.#zfs24-after-debug` are the patched modules
built with `--enable-debug` (ZFS assertions on). The `Justfile` has one
recipe per command (`just --list`).

Building one VM compiles OpenZFS twice (userland with the test suite, and
the modules); the kernel comes from the nixpkgs binary cache. Run from the
git checkout (`.#...`), not as `path:.`: a path flake copies the whole
directory, including `runs/` with the 16 GiB stress disk images, into the
Nix store. `nix develop` gives `just` and `shellcheck`.

## The patches

`patches/master/` (on `bab43fb1`) and `patches/zfs-2.4/` (on `443d76f0`),
`git am`-clean on their base; the code changes are identical, the 2.4
series differs only in the runfile and Makefile.am context.

1. `Free of a cloned block must not leave the dbuf NOFILL` (bug 1, with
   ZTS `block_cloning_clone_trunc_write`, in `tests/runfiles/linux.run`:
   it reads `/proc/spl/kstat/zfs/<pool>/txgs` and uses `fallocate -p`)
2. `ZTS: concurrent writes into blocks cloned in the same txg` (PR #19813)
3. `Redirty a block cloned in this txg under db_mtx` (PR #19813, bug 2)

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
| `doc/bugs.svg` | the figure above |
| `hyp/` | review findings as [hyp](https://github.com/eisbaw/hyp) records (`hyp status`, `hyp web`): a six-model review of the first patch series, what each finding led to, the VM logs |

## Limits

- The ZTS tests run through OpenZFS's `test-runner.py` but not through
  `scripts/zfs-tests.sh`, which refuses to run as root and needs
  passwordless sudo; `vm/zts.sh` sets the same environment.
- `block_cloning_concurrent_write` (PR #19813) makes the bug-2 race
  likely, not certain.
- Stress ran 1 h per mix and branch with 4 vCPUs, with the first patch
  series, not the current one; the unfixed code failed within seconds in
  the same setup. The stress mixes stop at the first failed sed, so they
  do not tell whether master would also reach the NULL copy under load.
- The ZTS groups ran once, on master with debug on; zfs-2.4 ran only the
  two tests of the patches and `repro`.
- Not addressed: `dmu_buf_will_dirty_flags()` still ignores `dbuf_read()`
  errors; a NOFILL dbuf reached by some other path would still copy to
  NULL. A possible follow-up is to turn the level-0 state ASSERT at the
  top of `dbuf_dirty()` into a VERIFY.
- The patches carry `Signed-off-by:`; check the DCO before submitting.
