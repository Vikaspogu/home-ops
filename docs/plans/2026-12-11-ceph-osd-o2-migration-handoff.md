# Handoff: Rook-Ceph OSD Migration (Option O2)
Date: 2026-12-11 | Branch: `docs/ceph-osd-o2-migration-handoff` | Status: Ready to execute (awaiting user sign-off on wipe + maintenance window)

## Goal
Resolve severe Ceph write-latency spikes (causing agent VM disk I/O overload) by replacing the worn QLC OSD on `k8s-2-ser` (`osd.1`, Crucial P3 Plus 1 TB at 84% wear) with two healthy, unused NVMe drives on `k8s-4-dell` and `k8s-5-1u` (Option O2).

Completion criteria:
- 4 healthy OSDs across 4 hosts (`k8s-1-nab9`, `k8s-3-4u`, `k8s-4-dell`, `k8s-5-1u`) with 3-mon quorum preserved (`k8s-1-nab9`, `k8s-2-ser`, `k8s-3-4u`).
- `osd.1` cleanly drained and purged, `ceph status` at `HEALTH_OK`, all PGs `active+clean`, and baseline Ceph runtime settings restored.
- Post-migration disk write latency and `/proc/pressure/io` re-measured inside the KubeVirt agent VM on `k8s-5-1u`.

## Current State
- **Working:**
  - Root cause proved: `k8s-2-ser` (`osd.1`) hit ~95–100% disk utilization with multi-second write `await` spikes (~200 ms avg, ~20 s max), dragging down `size=3` replicated writes across the cluster.
  - Both spare target NVMe drives were verified live as unmounted with zero kernel holders, zero open file descriptors, and ~0 writes over 7 days.
  - Target storage topology (`Option O2`) passed 2 rounds of multi-model LLM Council review (mean score 8.0/10 -> 8.9/10, conditional go) with all 5 final runbook corrections incorporated below.
  - No cluster mutations have been made yet; Ceph is currently `HEALTH_OK`.
- **Remaining:**
  - User confirmation that leftover files on both target drives are disposable and that VolSync/Kopia backups cover critical PVCs/VM disks.
  - Execute Pre-flight, Phase 1 (wipe + add OSDs + drain `osd.1`), Phase 2 (decommission `osd.1`), and Post-flight verification.
- **Git:** Clean working tree except for this handoff doc; no edits yet to `components/rook-ceph/rook-ceph-cluster/values.yaml`.

## Todo Carryover
- None (no open `todo` items).

## Verified Baseline Facts
- **Stack:** Talos Linux `v1.14.4`, Kubernetes `v1.37.1`, Rook `v1.21.4`, Ceph `v20.2.4` (Tentacle), ArgoCD GitOps (`components/rook-ceph/rook-ceph-cluster/values.yaml`).
- **Network:** 1 Gbps NICs on all 5 nodes (`network.provider: host`, `requireMsgr2: true`).
- **Live CephCluster flags:** `removeOSDsIfOutAndSafeToRemove=false`, `useAllNodes=false`, `useAllDevices=false`, `csi.readAffinity.enabled=true`, `cleanupPolicy.wipeDevicesFromOtherClusters=true`.
- **Current OSDs & Mons:**
  - Mons (3): `k8s-1-nab9`, `k8s-2-ser`, `k8s-3-4u`.
  - OSDs (3): `osd.0` on `k8s-1-nab9` (1 TB WD SN730), `osd.1` on `k8s-2-ser` (1 TB Crucial P3 Plus, 84% wear — target for removal), `osd.2` on `k8s-3-4u` (1 TB Kingston SNV3S1000G).
- **Pools:** `ceph-blockpool` (`size=3`, `min_size=2`, `failureDomain=host`, `pg_num=32`, `pg_autoscale_mode=on`, ~579 GiB logical / 1.7 TiB raw, 62.4% full) and `.mgr` (`size=3`, `min_size=2`, `pg_num=1`). Both CRUSH rules use `root default` + `chooseleaf_firstn host`.
- **Live runtime settings:** `balancer` active (`upmap`), `osd_mclock_profile=balanced`, `osd_mclock_override_recovery_settings=false`, `osd_max_backfills=1`, `osd_recovery_max_active=0`, `osd_recovery_sleep_ssd=0.000000`.
- **Target drives (verified unused):**
  - `k8s-4-dell`: unused 1 TB `KINGSTON SNV3S1000G` NVMe (3% wear, live idle 50–52 C). Contains leftover `xfs` with two Jan 2026 `.qcow2` files. Resolve its exact `/dev/disk/by-id/nvme-eui.*` path live via `talosctl -n k8s-4-dell get disks` before execution.
    - **Do NOT touch on `k8s-4-dell`:** `/var/mnt/media` (4 TB WD HDD, holds Kopia backups) or `/var/mnt/downloads` (512 GB Kingston NVMe, holds download/cache volumes — verify both excluded `by-id` paths in `clusters/talos/bootstrap/os/patches/k8s-4-dell/user-volumes.yaml`).
  - `k8s-5-1u`: unused 2 TB `Samsung SSD 970 EVO Plus 2TB` NVMe (7% wear, 31 C). Contains leftover `ext4` with Sep 2025 Longhorn replica files (`longhorn-system` namespace is empty). Resolve its exact `/dev/disk/by-id/nvme-eui.*` path live via `talosctl -n k8s-5-1u get disks` before execution.
- **Thermal note (`k8s-4-dell`):** Earlier Prometheus `temp1 = 76 C` came from a stale/uncollected gauge on a different NVMe; live sysfs `temp1` on the 1 TB `SNV3S1000G` is 50–52 C idle. Still monitor its resolved live thermal sensor closely during backfill.

## Decisions & Constraints
- **Chosen option (O2):** Add both `k8s-4-dell` (1 TB) and `k8s-5-1u` (2 TB) as OSDs, then drain and remove `osd.1` (`k8s-2-ser`). Chosen over 3-OSD swap (O1) for better headroom and single-host failure tolerance, and over 5-OSD keep-all (O3) because `osd.1` is the active latency bottleneck.
- **Preserve 3-mon quorum:** Remove `k8s-2-ser` only from `cephClusterSpec.storage.nodes`; keep `k8s-2-ser` in `placement.mon`.
- **Explicit `by-id` paths only:** Never use bare `/dev/nvme0n1` device names in `values.yaml` (NVMe probe ordering can change across reboots). If `rook-ceph-osd-prepare` fails to resolve a `by-id` path, stop rather than falling back to bare device names.
- **No Rook auto-purge race:** `removeOSDsIfOutAndSafeToRemove` is `false`, so Phase 2 uses one deterministic manual scale-down + `ceph osd purge` workflow after ArgoCD removes `k8s-2-ser` from `storage.nodes`.
- **Network ceiling:** All nodes share 1 Gbps NICs, so backfill will take ~1.5–4+ hours and VM writes will still cross the shared 1 Gbps NIC after migration (though local reads on `k8s-5-1u` benefit from `csi.readAffinity.enabled=true`).
- **Execution boundary:** This handoff conveys context only; obtain explicit user confirmation before wiping disks, editing `values.yaml`, or mutating the cluster.

## Verification
- PASS: Live SSH + `iostat`/`sar`/`/proc/pressure/io` diagnostics on the agent VM and `k8s-2-ser` confirmed `osd.1` disk saturation as root cause.
- PASS: Live `talosctl` + `ceph` + read-only inspect pods verified drive health, zero mounts/holders/open FDs, and exact `CephCluster` flags.
- PASS: 2 rounds of `llm_council` review on the Option O2 plan (mean score 8.9/10, conditional go; all 5 final runbook corrections incorporated below).
- NOT RUN: Cluster migration steps (awaiting user sign-off and maintenance window).

## Immediate Next Steps

### Pre-flight (run during a low-activity window)
1. **Confirm disposable data & restore point:**
   - Get explicit user confirmation to wipe the Jan 2026 `.qcow2` files on `k8s-4-dell` and the Sep 2025 Longhorn files on `k8s-5-1u`.
   - Verify VolSync/Kopia snapshots cover critical PVCs and VM disks (ideally with a small representative restore test).
2. **Capture baseline config & hardware serials:**
   - Confirm `ceph status` is `HEALTH_OK`, all PGs are `active+clean`, and no node reboots/maintenance are in progress.
   - Save verbatim outputs of `ceph config dump`, `ceph balancer status`, and `ceph osd pool autoscale-status`.
   - Look up each target drive's live `/dev/disk/by-id/nvme-eui.*` path, model, capacity, and serial via `talosctl -n <node> get disks`, and cross-check `k8s-4-dell` against `clusters/talos/bootstrap/os/patches/k8s-4-dell/user-volumes.yaml` so excluded drives are never targeted.
3. **Set staging flags:**
   - `ceph balancer off`
   - `ceph osd pool set ceph-blockpool pg_autoscale_mode warn`
   - `ceph config set osd osd_mclock_profile high_client_ops`
   - `ceph osd primary-affinity osd.1 0` (biases primary reads away from `osd.1`; reset to `1` on any pre-purge abort).

### Phase 1 — Wipe Target Drives & Bring Up Both New OSDs
4. **Stage rebalance:**
   - Run `ceph osd set norebalance` (`HEALTH_WARN` is expected while set; unset on every abort path).
5. **Fail-closed, host-scoped wipe on `k8s-4-dell` and `k8s-5-1u`:**
   - Run one short-lived privileged pod per node with `hostPID: true`, host `/dev` and `/sys` mounted (`hostPath`), image `quay.io/ceph/ceph:v20.2.4`, and `set -euo pipefail`.
   - Check that all required tools exist first (`wipefs`, `sgdisk`, `blkdiscard`, `blockdev`, `blkid`).
   - Resolve `/dev/disk/by-id/<eui>` and re-verify model and serial from `/sys/block/<dev>/device/` immediately before each destructive command.
   - Abort if any host mount namespace (`/proc/[0-9]*/mountinfo`), swap (`/proc/swaps`), kernel holder (`/sys/block/<dev>/holders`), child partition mount/holder, or raw open file descriptor (`/proc/[0-9]*/fd/*`) references the disk or its partitions.
   - Wipe in order: `wipefs -a` on any child partitions -> `wipefs -a` on disk -> `sgdisk --zap-all` -> `blkdiscard` -> `blockdev --rereadpt`.
   - Explicitly probe with `blkid -p` / `wipefs` to confirm zero remaining signatures (do not treat a failing tool exit code as proof of a clean disk), then delete both temporary pods.
6. **Add both nodes via GitOps:**
   - Edit `components/rook-ceph/rook-ceph-cluster/values.yaml` under `cephClusterSpec.storage.nodes` to add the live-verified `/dev/disk/by-id/nvme-eui.*` paths for:
     - `k8s-4-dell` -> 1 TB `KINGSTON SNV3S1000G`
     - `k8s-5-1u` -> 2 TB `Samsung SSD 970 EVO Plus 2TB`
   - Keep `k8s-2-ser` in both `storage.nodes` and `placement.mon`. Confirm `useAllNodes: false`, `useAllDevices: false`, and no broad `deviceFilter`.
   - Open a PR, merge it into `main` (tracked by ArgoCD), and wait for ArgoCD sync.
7. **Drain gate (every check must pass before draining `osd.1`):**
   - Check `rook-ceph-osd-prepare-k8s-4-dell` and `rook-ceph-osd-prepare-k8s-5-1u` logs: each resolved its exact `by-id` path and created exactly one OSD.
   - Both new OSD pods are `Running`, and both OSDs are `up` and `in` under distinct CRUSH host buckets with expected weights (~0.91 TiB on `k8s-4-dell`, ~1.82 TiB on `k8s-5-1u`) and healthy `osd_mclock_max_capacity_iops_ssd`.
   - All PGs are active with none `degraded`, `undersized`, or `unfound`.
8. **Drain `osd.1` (goal: single-pass remap):**
   - Run `ceph osd out osd.1` (leave `osd.1` `up` so existing copies stay readable during drain).
   - Immediately run `ceph osd unset norebalance`.
9. **Monitor backfill (~1.5–4+ hours over 1 Gbps NICs):**
   - **NIC & VM:** Watch `k8s-5-1u` NIC utilization/drops and agent VM `/proc/pressure/io`. Note that `osd_max_backfills` is already `1`, mClock ignores `osd_recovery_sleep_ssd`, and `osd_recovery_max_active` does not cap backfill bandwidth; `osd_mclock_profile=high_client_ops` is the active mClock lever. If NIC saturation still degrades VMs, pause new backfill with `ceph osd set nobackfill` until activity drops.
   - **Thermals (`k8s-4-dell`):** Watch the live sensor belonging to the resolved target `SNV3S1000G` device (do not hardcode `nvme_nvme0`). Alert at 65 C; pause backfill (`ceph osd set nobackfill`) at 70 C or immediately on any SMART critical warning, media error, or thermal throttling.
   - **Emergency pause:** Run `ceph osd set nobackfill` (stops new backfill; keep monitoring until in-flight transfers subside, and unset once safe).
   - Wait until all PGs are `active+clean` and `osd.1` shows `0 PGs` in `ceph osd df`.

### Phase 2 — Decommission `osd.1` (`k8s-2-ser`)
10. **Gate check:** Confirm all 3 monitors (`k8s-1-nab9`, `k8s-2-ser`, `k8s-3-4u`) are in quorum, `osd.1` has `0 PGs`, all PGs are `active+clean`, and `ceph osd safe-to-destroy osd.1` succeeds.
11. **GitOps remove `k8s-2-ser` from OSDs:**
    - Remove `k8s-2-ser` from `cephClusterSpec.storage.nodes` in `components/rook-ceph/rook-ceph-cluster/values.yaml` while keeping `k8s-2-ser` in `placement.mon`.
    - Open a PR, merge it into `main` (tracked by ArgoCD), wait for ArgoCD sync, and verify the live `CephCluster` CR no longer lists `k8s-2-ser` in `.spec.storage.nodes`.
12. **Single non-racing purge (`removeOSDsIfOutAndSafeToRemove=false`):**
    - Scale `deployment/rook-ceph-osd-1` to `0`, confirm the pod terminates, stays at `0`, and `osd.1` is `out` and `down`.
    - Re-run `ceph osd safe-to-destroy osd.1` immediately before purging.
    - Run `ceph osd purge 1 --yes-i-really-mean-it` (skip if already absent).
    - Delete `deployment/rook-ceph-osd-1`, plus any stale `rook-ceph-osd-1` keyring secret and `rook-ceph-osd-k8s-2-ser-status` ConfigMap (never touch mon resources or shared cluster secrets).
    - If CRUSH host bucket `k8s-2-ser` still exists with `0` OSDs, run `ceph osd crush rm k8s-2-ser`.
    - Leave `k8s-2-ser`'s old NVMe unwiped until final `HEALTH_OK` (remember to wipe before ever re-adding `k8s-2-ser` to `storage.nodes`).

### Rollback Boundary
- **Before Step 12 purge:** If Step 11 already removed `k8s-2-ser` from `storage.nodes`, restore it in Git and merge to `main` (wait for ArgoCD sync); if `deployment/rook-ceph-osd-1` was scaled down, scale it back up and confirm `osd.1` is `up`. Then run `ceph osd in osd.1`, restore `ceph osd primary-affinity osd.1 1`, unset `norebalance`/`nobackfill`, restore `ceph-blockpool` `pg_autoscale_mode` to its recorded baseline (not stored in `ceph config dump`), re-enable `ceph balancer on` if originally active, and reconcile `ceph config dump` back to the exact saved baseline — removing any temporary overrides added during migration (including removing an explicit `osd_mclock_profile` entry if `balanced` was inherited from defaults). Note: reverting the new nodes in Git does not retire their OSDs (`removeOSDsIfOutAndSafeToRemove=false`) — leave them running unless explicitly drained and purged, and never wipe their disks on a Git revert.
- **After Step 12 purge:** No in-place rollback via the old disk; rely on the 4 active OSDs (or verified VolSync/Kopia backups).

### Post-flight & Verification
13. **Restore exact baseline config:**
    - Restore `ceph config dump` to match the saved baseline (remove temporary overrides; remove explicit `osd_mclock_profile` if `balanced` was inherited from defaults).
    - Re-enable balancer (`ceph balancer on`).
    - Run `ceph osd pool autoscale-status` before re-enabling `pg_autoscale_mode on` to inspect whether 3->4 OSDs triggers a `32->64` PG split; re-enable `on` and wait for all PGs `active+clean` if it splits.
14. **Final cluster & VM check:**
    - Confirm `ceph status` is `HEALTH_OK` with no stray flags, 3 mons in quorum, and `osd.1` absent from `ceph osd tree`, `ceph osd df`, and `ceph auth ls`.
    - Verify per-OSD headroom against live `nearfull`/`backfillfull` thresholds (estimates: ~31% on 2 TB `k8s-5-1u`, ~41% on each 1 TB host; worst-case single-host loss is `k8s-5-1u`, leaving 3x 1 TB hosts each holding one full replica).
    - Re-measure `iostat`/`sar -d` write latency and `/proc/pressure/io` inside the KubeVirt agent VM on `k8s-5-1u` to check whether disk-overload warnings clear.

## Blocked On
- Explicit user sign-off to wipe leftover files on `k8s-4-dell` and `k8s-5-1u`.
- Confirmation of VolSync/Kopia restore coverage and a low-activity window for the ~1.5–4+ hour backfill.

## Useful Commands & Resources
- Rook-Ceph cluster values: `components/rook-ceph/rook-ceph-cluster/values.yaml`
- `k8s-4-dell` existing mounted volume patches (do not collide): `clusters/talos/bootstrap/os/patches/k8s-4-dell/user-volumes.yaml`
- Run Ceph commands via toolbox: `kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph <cmd>`
- Discover live disk models/serials before wiping: `talosctl -n <node> get disks`
