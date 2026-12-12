---
id: H-6196dbcc-cbec-4eaf-87a8-3e7a1594f4c5
title: 'Patch 1 creates a new dbuf state: DB_UNCACHED while an older clone record of the same dbuf is mid-sync (db_data_pending set)'
tags:
- patch-1
- implicit-behaviour
- new-state
- low-confidence
- panel
data:
- D-d2073f40-5ab6-4a04-971b-fd901ed0d02d
- D-3581dd54-a89a-4ff0-88a6-b8c1eed5c16c
- D-dbc95acb-1be8-4beb-9d95-a715b648d1ca
archived: false
created_at: 2026-12-12T00:14:47.120376745+00:00
updated_at: 2026-12-12T00:14:47.120379727+00:00
kind: hypothesis
scope: OpenZFS master bab43fb11 + clone-nofill-fix (0001 6391a7a1b, 0002 29cea96f4), Linux 7.3.8
assumptions: ''
lifecycle: draft
untestable_reason: ''
---
Glm F5 (speculative, judged safe). Clone in txg N-1 still syncing, free in N converts NOFILL -> UNCACHED. Checked by glm: dbuf_sync_leaf's UNCACHED branch, dbuf_write override path, dbuf_write_ready/done, dbuf_rele_and_unlock's db_buf==NULL destroy path accept it; dbuf.c:4180 requires CACHED for db_data_pending consumers but behaviour there is unchanged. Opus F4: dmu_read_l0_bps keys on the head record, still EAGAIN. Kimi F4: the N-1 clone record has no vdev I/O, so in the test it may already be gone.