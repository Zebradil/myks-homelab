# piraeus

[Piraeus Datastore](https://piraeus.io) (LINSTOR + DRBD): block volumes replicated across the nodes' local disks. It
holds the volumes that must keep working when the Synology NAS is down or rebooting for an update. Bulk and archival data
stays on the NAS (`synology-iscsi-btrfs-retain-v1`).

## Layout

- **Storage class `piraeus-r2-v1`:** two replicas, `Retain`, `WaitForFirstConsumer`. Placement prefers the node of the
  pod that first uses the volume, so its reads are usually local. Locality is best effort: a pod on junior (no storage
  pool), or one rescheduled to the third node, reads over the network.
- **Storage nodes:** d1, d2 and d3 (`application.storageNodes`). Each one keeps the volumes as sparse files in a
  FILE_THIN pool at `/var/lib/linstor-pools/local` on its root filesystem. A satellite runs on every node. LINSTOR puts a
  diskless tiebreaker on a third node, so a 2-replica volume keeps quorum while one node is down.
- **DRBD kernel module:** the nodes load it themselves (znix `modules/nixos/k3s-node.nix`), so the satellite's
  module-loader init container is removed. The znix rollout group waits for every DRBD resource to be UpToDate before it
  drains a node for a reboot (`drbd-synced` in `modules/flake/scry-rollout.nix`).
- **Host network:** satellites, and so DRBD replication, use the host network. A satellite pod restart then does not
  cut replication. The znix firewall opens 3366, 9942 and 7000-7999.
- **No Harbor dependency:** the operator image is pinned to its quay.io digest instead of going through the NAS-backed
  Harbor cache. The operator pulls the other components from quay.io and registry.k8s.io directly.
- **Webhook:** cert-manager issues the operator's webhook certificate, because the chart's own certificate comes from
  Helm `lookup`, which a static render cannot do. The webhook fails closed, so it only receives StorageClasses with the
  `linstor.csi.linbit.com` provisioner. Synology and local-path classes stay editable while the operator is down.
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

The steps keep the claim's original name, so the app's manifests change only in `storageClassName`. This works the same
for a plain claim and for a StatefulSet's `volumeClaimTemplates`. Do the cutover in the cluster first, with the app's git
manifests unchanged. ArgoCD runs with `selfHeal: false`, so it does not recreate the deleted claim in the meantime. Do
not sync the app by hand during the cutover.

1. Scale the app to 0.
2. Create a staging claim (`<claim>-piraeus`) on `piraeus-r2-v1` with the same size and access mode. Copy the data into
   it, for example with [pv-migrate](https://github.com/utkuozdemir/pv-migrate):
   `pv-migrate --source <claim> --dest <claim>-piraeus -n <ns>`. Its job pod is the first consumer, so the staging claim
   binds then.
3. Note the populated volume: `pv=$(kubectl -n <ns> get pvc <claim>-piraeus -o jsonpath='{.spec.volumeName}')`.
4. Delete the original claim and the staging claim. Both classes are `Retain`, so both PVs stay, with their data, as
   `Released`.
5. Release the populated PV for rebinding:
   `kubectl patch pv "$pv" --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'`. It turns `Available`.
6. Recreate the claim under its original name, with `storageClassName: piraeus-r2-v1`, `volumeName: <pv>`, and the same
   size and access mode. Check that `kubectl -n <ns> get pvc <claim>` shows `Bound` to that PV before anything starts.
   A claim without `volumeName` would bind a fresh, empty volume.
7. Change `storageClassName` in git. For a StatefulSet, first run `kubectl delete sts <name> --cascade=orphan`, because
   `volumeClaimTemplates` are immutable and ArgoCD has to recreate the StatefulSet. Merge, and let ArgoCD sync. It finds
   the claim already there and matching.
8. Start the app (if the sync did not) and check its data.
9. Free the old LUN while its PV still exists:
   `kubectl patch pv <old> -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'`. Synology `Retain` PVs otherwise
   stay on the NAS forever.

| Wave | Volumes | Notes |
| --- | --- | --- |
| 1 | `vmks/vmstorage-db-vmstorage-vmks-0`, `vmks/vmalertmanager-vmks-db-…-0`, `uptime-kuma/data` | Monitoring has to survive a NAS outage to report it. Long-term `vmstorage-vmks-long` stays on the NAS. |
| 2 | `authelia/authelia`, `vaultwarden/data`, `sklad/state`, `sklad/know`, harbor `database`, `redis`, `jobservice` | harbor's registry (75 Gi) stays on the NAS, so harbor still needs the NAS for blobs. |
| 3 | `comentario/data`, `umami/data-postgresql-0`, `slacktus/slacktus-db` | Low stakes. |

Caches go to `local-path` instead: `vmselect-cachedir-…`, `data-harbor-trivy-0`.
