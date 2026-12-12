---
id: H-3a3bf4ac-8e96-4c2c-a062-f8b3615cbbed
title: block_cloning_clone_trunc_write's cleanup does not wait for the background zpool sync before destroy_pool
tags:
- test-1
- test-quality
- cleanup
- panel
- fixed-in-v2
data:
- D-3581dd54-a89a-4ff0-88a6-b8c1eed5c16c
- D-1f82d3d4-17fd-4dd8-8c94-653332d69a90
archived: false
created_at: 2026-12-12T00:15:22.766011588+00:00
updated_at: 2026-12-12T09:42:33.301332385+00:00
kind: hypothesis
scope: OpenZFS master bab43fb11 + clone-nofill-fix (0001 6391a7a1b, 0002 29cea96f4), Linux 7.3.8
assumptions: ''
lifecycle: closed
untestable_reason: ''
---
Opus F5, argon F5. If a log_must fails while 'zpool sync' runs in the background (), cleanup clears zinject and destroys the pool while the sync is still running: a possible spurious failure or leftover state for the next test. PR 20013's test waits. Fix: [[ -n $SYNC_PID ]] && wait $SYNC_PID in cleanup.