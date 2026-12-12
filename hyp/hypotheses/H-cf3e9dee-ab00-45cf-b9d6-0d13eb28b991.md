---
id: H-cf3e9dee-ab00-45cf-b9d6-0d13eb28b991
title: Patch 1's message describes the EIO condition as 'the file still extends past block B'; the real condition is dn_maxblkid >= B, which holds after truncate to 128K
tags:
- patch-1
- misunderstanding
- commit-message
- panel
- fixed-in-v2
data:
- D-1f82d3d4-17fd-4dd8-8c94-653332d69a90
- D-f319fdcc-1089-49f9-a60e-7d7f2a816c50
- D-dbc95acb-1be8-4beb-9d95-a715b648d1ca
- D-3581dd54-a89a-4ff0-88a6-b8c1eed5c16c
- D-3714a5f1-0730-4229-9d38-1ea25d8efed7
archived: false
created_at: 2026-12-12T00:14:48.823719081+00:00
updated_at: 2026-12-12T09:42:32.975688616+00:00
kind: hypothesis
scope: OpenZFS master bab43fb11 + clone-nofill-fix (0001 6391a7a1b, 0002 29cea96f4), Linux 7.3.8
assumptions: ''
lifecycle: closed
untestable_reason: ''
---
Misunderstanding/wording (argon misc 1, grok F6, kimi misc 3, opus misc). dmu_free_long_range() resets dn_maxblkid to 0 only for a free of [0, END) (dmu.c:1311-1315); truncate to 128K leaves dn_maxblkid=1, so dmu_tx_count_write() pre-reads block 1 and fails with EIO, although the file no longer extends past block 1. Reviewers disagree: grok F6 claims dn_maxblkid becomes 0 after truncate to 128K (then trunc128k would take the NULL-copy path); argon says the commit's reasoning is wrong in several details. The VM results (trunc128k -> EIO from pwrite, trunc0 -> usercopy BUG) support the dn_maxblkid reading. The README wording ('If the file still extends past B') has the same issue.