# piraeus

[Piraeus Datastore](https://piraeus.io) (LINSTOR + DRBD): block volumes replicated across the nodes' local disks. It
holds the volumes that must keep working when the Synology NAS is down or rebooting for an update. Bulk and archival data
stays on the NAS (`synology-iscsi-btrfs-retain-v1`).

## Layout

- **Storage class `piraeus-r2-v1`:** two replicas, `Retain`, `WaitForFirstConsumer`, so one replica lands on the pod's
  node and reads stay local.
- **Storage nodes:** d1, d2 and d3 (`application.storageNodes`). Each one keeps the volumes as sparse files in a
  FILE_THIN pool at `/var/lib/linstor-pools/local` on its root filesystem. A satellite runs on every node. LINSTOR puts a
  diskless tiebreaker on a third node, so a 2-replica volume keeps quorum while one node is down.
- **DRBD kernel module:** the nodes load it themselves (znix `modules/nixos/k3s-node.nix`), so the satellite's
  module-loader init container is removed. The znix rollout group waits for every DRBD resource to be UpToDate before it
  drains a node for a reboot (`drbd-synced` in `modules/flake/scry-rollout.nix`).
- **Webhook certificate:** cert-manager issues the operator's webhook certificate. The chart's own certificate comes from
  Helm `lookup`, which a static render cannot do.
- **HA controller:** on (the default). It evicts pods from a node whose DRBD volume lost access, so they restart on a
  node that has it. That is much faster than the usual iSCSI `Multi-Attach` wait.
- **NFS server for ReadWriteMany:** off.

Alerts and scrape objects come from upstream (`config/extras/monitoring`). The VictoriaMetrics operator converts them.

## Operations

```bash
alias linstor='kubectl -n piraeus exec deploy/linstor-controller -- linstor'
linstor node list
linstor storage-pool list
linstor resource list          # every replica and its state
linstor volume list            # sizes and allocation
```

On a node, `drbdsetup status --verbose` runs inside the satellite pod (container `linstor-satellite`).

## Moving a volume from the NAS

Move a whole app or none of it: an app with one volume left on the NAS still fails with the NAS. Check each app before
moving it:

- How large is the volume, and how much is actually used?
- Is the app a single replica? Retain or Delete?
- Does the app need a backup once it leaves the NAS?

1. Scale the app to 0 (for a StatefulSet, also note its `volumeClaimTemplates`).
2. Create the new PVC on `piraeus-r2-v1` and copy the data, for example with
   [pv-migrate](https://github.com/utkuozdemir/pv-migrate) (`pv-migrate --source <old> --dest <new> -n <ns>`).
3. Point the app at the new claim:
   - **Plain claim:** change `claimName` and the PVC's `storageClassName`.
   - **StatefulSet:** `volumeClaimTemplates` are immutable. Delete the StatefulSet with `--cascade=orphan`, recreate the
     PVC under its original name on the new class, then let ArgoCD recreate the StatefulSet.
4. Start the app and check its data.
5. Free the old LUN: `kubectl patch pv <old> -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'` while the PV still
   exists. Synology `Retain` PVs otherwise stay on the NAS forever.

| Wave | Volumes | Notes |
| --- | --- | --- |
| 1 | `vmks/vmstorage-db-vmstorage-vmks-0`, `vmks/vmalertmanager-vmks-db-…-0`, `uptime-kuma/data` | Monitoring has to survive a NAS outage to report it. Long-term `vmstorage-vmks-long` stays on the NAS. |
| 2 | `authelia/authelia`, `vaultwarden/data`, `sklad/state`, `sklad/know`, harbor `database`, `redis`, `jobservice` | harbor's registry (75 Gi) stays on the NAS, so harbor still needs the NAS for blobs. |
| 3 | `comentario/data`, `umami/data-postgresql-0`, `slacktus/slacktus-db` | Low stakes. |

Caches go to `local-path` instead: `vmselect-cachedir-…`, `data-harbor-trivy-0`.
