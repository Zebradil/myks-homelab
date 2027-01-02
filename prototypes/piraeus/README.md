# piraeus

[Piraeus Datastore](https://piraeus.io) (LINSTOR + DRBD): block volumes replicated across the nodes' local disks. It
holds the volumes that must keep working when the Synology NAS is down or rebooting for an update. Bulk and archival data
stays on the NAS (`synology-iscsi-btrfs-retain-v1`).

## Layout

- **Storage class `piraeus-r2-v1`:** the cluster's default class. Two replicas, `Retain`, `WaitForFirstConsumer`. It is
  `ReadWriteOnce` only: a Deployment using it needs the `Recreate` strategy. Placement prefers the node of the
  pod that first uses the volume, so its reads are usually local. Locality is best effort: a pod on junior (no storage
  pool), or one rescheduled to the third node, reads over the network.
- **Storage nodes:** d1, d2 and d3 (`application.storageNodes`). Each one keeps the volumes as sparse files in a
  FILE_THIN pool at `/var/lib/linstor-pools/local` on its root filesystem. A satellite runs on every node
  except those in `application.excludedNodes` (WiFi-only nodes, which get no Piraeus component). LINSTOR puts a
  diskless tiebreaker on a third node, so a 2-replica volume keeps quorum while one node is down. No snapshots: FILE_THIN
  snapshots need reflinks, which ext4 lacks.
- **DRBD kernel module:** the nodes load it themselves (znix `modules/nixos/k3s-node.nix`), so the satellite's
  module-loader init container is removed. The znix rollout group waits for every DRBD resource to be UpToDate before it
  drains a node for a reboot (`drbd-synced` in `modules/flake/scry-rollout.nix`).
- **Host network:** satellites, and so DRBD replication, use the host network. A satellite pod restart then does not
  cut replication. Controller-to-satellite traffic uses TLS (3367) with a CA of its own. The znix firewall admits 3367,
  9942 (metrics) and 7000-7999 (DRBD, unencrypted) only from the cluster nodes' addresses.
- **No Harbor dependency:** the operator image is pinned to its quay.io digest instead of going through the NAS-backed
  Harbor cache. The operator pulls the other components from quay.io and registry.k8s.io directly.
- **Webhook:** cert-manager issues the operator's webhook certificate, because the chart's own certificate comes from
  Helm `lookup`, which a static render cannot do. The webhook fails closed, so it only receives StorageClasses with the
  `linstor.csi.linbit.com` provisioner. Synology and local-path classes stay editable while the operator is down.
- **HA controller:** on (the default). It evicts pods from a node whose DRBD volume lost access, so they restart on a
  node that has it. That is much faster than the usual iSCSI `Multi-Attach` wait.
- **NFS server for ReadWriteMany:** off.

Alerts and scrape objects come from upstream (`config/extras/monitoring`) and are rendered as `VMRule`, `VMPodScrape`
and `VMServiceScrape` (`ytt/monitoring.ytt.yaml`), so ArgoCD prunes them. The overlay also fixes upstream's
`drbdResourceResyncWithoutProgress`, whose label matching never fired.

## Operations

```bash
alias linstor='kubectl -n piraeus exec deploy/linstor-controller -- linstor'
linstor node list
linstor storage-pool list
linstor resource list          # every replica and its state
linstor volume list            # sizes and allocation
```

On a node, `drbdsetup status --verbose` runs inside the satellite pod (container `linstor-satellite`).

## Alerts

### drbdConnectionNotConnected

A DRBD connection between two nodes of a resource is down. Each side reports its own end, so one broken link usually
fires two alerts, one per node. The state in the alert says what the side is doing:

- `Connecting`: the side is retrying. After a network drop or a node reboot this clears by itself once the peer listens
  again.
- `StandAlone`: the side gave up and never retries. It needs a manual reconnect. Its peer usually shows `Connecting`.

See the resource from both ends, in the satellite pod of each node (`kubectl -n piraeus get pods -o wide`):

```bash
kubectl -n piraeus exec <satellite-pod> -- drbdadm status <resource>
kubectl -n piraeus exec <satellite-pod> -- sh -c 'dmesg | grep <resource> | tail -n 30'
```

**StandAlone diskless client.** The `StandAlone` side shows `disk:Diskless client:yes`, and its log ends with
`State change failed: Need access to UpToDate data`, then `error receiving P_STATE`, then `StandAlone`. The client lost
both its connections in a row; on reconnecting, a peer reported the other replica `Outdated` for a moment, and the
client refused that state, since it would have left it without UpToDate data. Check that the diskful replicas are
`UpToDate` and connected to each other. A diskless client holds no data, so reconnecting it loses nothing. On the
`StandAlone` node, reconnect only that peer:

```bash
kubectl -n piraeus exec <satellite-pod> -- drbdadm connect <resource>:<peer-node>
```

Without `:<peer-node>`, `drbdadm` also tries the peers that are still connected and fails with
`Device has a net-config (use disconnect first)`.

**Split-brain.** A log line `Split-Brain detected` means both diskful replicas took writes the other lacks. Reconnecting
then discards one side's writes: decide which replica to keep before running anything.

## Moving a volume from the NAS

Move a whole app or none of it: an app with one volume left on the NAS still fails with the NAS. Check each app before
moving it:

- How large is the volume, and how much is actually used?
- Is the app a single replica? Retain or Delete?
- Does the app need a backup once it leaves the NAS?

The steps keep the claim's original name, so the app's manifests change only in `storageClassName`. This works the same
for a plain claim and for a StatefulSet's `volumeClaimTemplates`. Do the cutover in the cluster first, with the app's git
manifests unchanged.

Before step 1, stop everything that could restart a writer or recreate the claim:

- Turn off automated sync for the app in git. `argocd app set <app> --sync-policy none` does not hold: `apps-alpha` runs
  with `selfHeal: true` and restores the child's policy. Add `envs/alpha/_apps/<app>/argocd/pause-sync.ytt.yaml`:

  ```yaml
  #@ load("@ytt:overlay", "overlay")

  #@overlay/match by=overlay.subset({"kind": "Application"})
  ---
  spec:
    syncPolicy:
      #@overlay/remove
      automated: {}
  ```

  Render, merge, and check that `argocd app get <app>` no longer shows an automated sync policy.
- If an operator owns the StatefulSet, pause it, or it scales the StatefulSet back up during the copy. VictoriaMetrics
  (`vmstorage`, `vmalertmanager`): `kubectl -n vmks patch <vmcluster|vmalertmanager> <name> --type merge -p
  '{"spec":{"paused":true}}'`. In step 7 the storage class changes in the owning resource instead, and the operator
  recreates the StatefulSet once unpaused. VictoriaMetrics documents the vmstorage case in its
  [FAQ](https://docs.victoriametrics.com/operator/faq/#how-to-change-vmstorage-pvc-storage-class). VMAlertmanager
  does the same: operator v0.75.0 deleted its StatefulSet with `Orphan` and recreated it, keeping the pod and the
  claim. The operator finds claims by the StatefulSet's selector labels, so in step 6 copy the original claim's labels
  onto the new one. Once the claim is bound, the paused StatefulSet can be scaled back up before the git change, which
  shortens the outage; its pod spec does not change.

1. Scale the app to 0.
2. Create a staging claim (`<claim>-piraeus`) on `piraeus-r2-v1` with the same size, `ReadWriteOnce`. Copy the data into
   it, for example with [pv-migrate](https://github.com/utkuozdemir/pv-migrate):
   `pv-migrate --source <claim> --dest <claim>-piraeus -n <ns> -N <ns>` (`-n` sets only the source namespace). Its job
   pod is the first consumer, so the staging claim binds then. Compare both trees (checksum, mode, owner, size) in a pod
   that mounts both claims and prints only the verdict: `kubectl run -i` loses lines of long output. Go on only when the
   copy succeeded and the trees match.

   rsync failing with `read errors mapping ...: I/O error` means the NAS volume has unreadable blocks. Find them with
   `dd bs=4096 skip=<n> count=1` per block. For a SQLite file, copy it with `dd conv=noerror,sync`, see which table owns
   the bad page (`select name from dbstat where pageno=<n>`), and rebuild it with `sqlite3 <copy> .recover`. That needs
   a `sqlite3` built with `SQLITE_ENABLE_DBPAGE_VTAB` (Debian's is; Alpine's is not).
3. Note the populated volume: `pv=$(kubectl -n <ns> get pvc <claim>-piraeus -o jsonpath='{.spec.volumeName}')`.
4. Delete the original claim and the staging claim. Both classes are `Retain`, so both PVs stay, with their data, as
   `Released`.
5. Release the populated PV for rebinding:
   `kubectl patch pv "$pv" --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'`. It turns `Available`.
6. Recreate the claim under its original name, with `storageClassName: piraeus-r2-v1`, `volumeName: <pv>`, and the same
   size and access mode. Check that `kubectl -n <ns> get pvc <claim>` shows `Bound` to that PV before anything starts.
   A claim without `volumeName` would bind a fresh, empty volume. Create it with `kubectl create`, not `kubectl apply`:
   ArgoCD's sync patches against the `last-applied-configuration` annotation that `apply` leaves, tries to clear
   `volumeName`, and fails on the bound claim's immutable spec. If it is there already, remove it with
   `kubectl -n <ns> annotate pvc <claim> kubectl.kubernetes.io/last-applied-configuration-`.
7. Change `storageClassName` in git, keeping `pause-sync.ytt.yaml`. For a StatefulSet, first run
   `kubectl delete sts <name> --cascade=orphan`, because `volumeClaimTemplates` are immutable and ArgoCD has to recreate
   the StatefulSet. Merge, then sync that revision by hand: `argocd app sync <app>`. It finds the claim already there and
   matching. The recreated StatefulSet adopts the running pod only if the pod template is unchanged: an annotation the
   live template has and git lacks, such as `kubectl.kubernetes.io/restartedAt` from a `rollout restart`, makes it
   replace the pod.

   Moving a Deployment from `ReadWriteMany` to Piraeus also changes its strategy to `Recreate`. ArgoCD's server-side
   diff then fails with `spec.strategy.rollingUpdate: Forbidden` until the live object drops the defaulted block:
   `kubectl -n <ns> patch deploy <name> --type merge -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}'`.
8. Unpause the owning operator, start the app (if the sync did not) and check its data. The new volume is ext4, with a
   root-owned `lost+found` at its root. Apps that walk the volume root (a git working tree, for example) trip over it;
   it is empty and safe to `rmdir`. Postgres refuses to start if `PGDATA` is the volume root, so check it points at a
   subdirectory.
9. Delete `pause-sync.ytt.yaml`, render and merge, so automated sync is back on.
10. Free the old LUN while its PV still exists:
    `kubectl patch pv <old> -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'`. Synology `Retain` PVs otherwise
    stay on the NAS forever.

## Caches

A cache that the app rebuilds when it is lost needs no replication: use `local-path`. Moving one needs no copy. Change
the class in git, recreate the StatefulSet as in step 7, then delete the old claim and its pod; the StatefulSet creates
an empty claim on the new class.
