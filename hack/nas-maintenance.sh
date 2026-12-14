#!/usr/bin/env bash
# Take every workload off the Synology NAS before DSM maintenance (an update or a reboot), and
# bring it back afterwards. The runbook is "NAS maintenance" in prototypes/synology-csi/README.md.
#
#   hack/nas-maintenance.sh plan   # show what `down` would stop; changes nothing
#   hack/nas-maintenance.sh down   # pause ArgoCD, scale NAS-backed workloads to 0, wait for detach
#   hack/nas-maintenance.sh up     # restore everything `down` recorded, ArgoCD last
#
# `plan` and `down` use KUBE_CONTEXT, or the current kubectl context. `down` records the context,
# the cluster's identity and everything it changed in the state file; `up` restores exactly that,
# on that cluster only, and deletes the file.
set -euo pipefail
# Without this, bash ignores failures inside $(...), and a failed kubectl reads as empty output.
shopt -s inherit_errexit

DRIVER=csi.san.synology.com
STATE=${NAS_MAINTENANCE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/nas-maintenance.state}
# ArgoCD's automated sync restores scaled-down workloads even with selfHeal off, so the
# application controller stops before anything else.
ARGOCD="argocd statefulset/argocd-application-controller"
# "<namespace> <object> <API group>": operators whose custom resources (of that API group) own
# NAS-backed workloads, and would scale them back up.
OPERATORS=("vmks deployment/vmks-victoria-metrics-operator operator.victoriametrics.com")

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

k() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }
die() { echo "error: $*" >&2; exit 1; }

# Snapshots pods and their ReplicaSets into $tmp.
fetch_pods() {
  k get rs -A -o json > "$tmp/rs.json"
  k get pods -A -o json > "$tmp/pods.json"
}

# Snapshots everything discovery needs into $tmp; claims.json lists "<namespace>/<claim>" per NAS PV.
fetch() {
  k get pv -o json | jq -c --arg d "$DRIVER" '[.items[]
    | select(.spec.csi.driver == $d and .spec.claimRef)
    | "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)"]' > "$tmp/claims.json"
  k get cronjobs -A -o json > "$tmp/cronjobs.json"
  fetch_pods
}

# Prints "<namespace> <kind>/<name>" per controller (Deployment, StatefulSet, Job, or the pod
# itself when it has none) of a Running or Pending pod that mounts a NAS volume.
nas_pods() {
  jq -r --slurpfile c "$tmp/claims.json" --slurpfile rs "$tmp/rs.json" '
    ($rs[0].items | map({key: "\(.metadata.namespace)/\(.metadata.name)",
                         value: (.metadata.ownerReferences[0] // null)}) | from_entries) as $rsOwner
    | .items[]
    | select(.status.phase == "Running" or .status.phase == "Pending")
    | .metadata.namespace as $ns
    | select(any(.spec.volumes[]?; .persistentVolumeClaim
        and ("\($ns)/\(.persistentVolumeClaim.claimName)" | IN($c[0][]))))
    | (.metadata.ownerReferences[0] // {kind: "Pod", name: .metadata.name}) as $o
    | (if $o.kind == "ReplicaSet" then ($rsOwner["\($ns)/\($o.name)"] // $o) else $o end)
    | "\($ns) \(.kind | ascii_downcase)/\(.name)"' "$tmp/pods.json" | sort -u
}

# Prints "<namespace> <name>" per unsuspended CronJob whose jobs mount a NAS volume.
nas_cronjobs() {
  jq -r --slurpfile c "$tmp/claims.json" '.items[]
    | .metadata.namespace as $ns
    | select(.spec.suspend != true)
    | select(any(.spec.jobTemplate.spec.template.spec.volumes[]?; .persistentVolumeClaim
        and ("\($ns)/\(.persistentVolumeClaim.claimName)" | IN($c[0][]))))
    | "\($ns) \(.metadata.name)"' "$tmp/cronjobs.json"
}

# Prints "<node> <pv>" per VolumeAttachment of a NAS volume.
nas_attachments() {
  k get volumeattachments -o json > "$tmp/va.json"
  jq -r --arg d "$DRIVER" '.items[] | select(.spec.attacher == $d)
    | "\(.spec.nodeName) \(.spec.source.persistentVolumeName)"' "$tmp/va.json"
}

# Prints the object's replica count; fails unless it is a number.
replicas() {
  local count
  count=$(k -n "$1" get "$2" -o json | jq -r '.spec.replicas')
  [[ $count =~ ^[0-9]+$ ]] || die "$1/$2 has no replica count (got '$count')"
  echo "$count"
}

cluster_id() {
  local id
  id=$(k get namespace kube-system -o json | jq -r '.metadata.uid')
  [[ -n $id && $id != null ]] || die "cannot read the kube-system namespace UID"
  echo "$id"
}

# Builds the state file body: "<role> <namespace> <object> [replicas]", in shutdown order.
plan() {
  local workloads cronjobs unscalable count ns obj name op op_ns op_obj op_group json owner_group known
  fetch
  workloads=$(nas_pods)
  cronjobs=$(nas_cronjobs)
  unscalable=$(grep -v -E '^[^ ]+ (deployment|statefulset)/' <<<"$workloads" || true)
  [[ -z $unscalable ]] ||
    die "these mount NAS volumes but cannot be scaled down; wait for them or delete them:"$'\n'"$unscalable"

  count=$(replicas "${ARGOCD%% *}" "${ARGOCD#* }")
  echo "argocd $ARGOCD $count"
  for op in "${OPERATORS[@]}"; do
    read -r op_ns op_obj op_group <<<"$op"
    count=$(replicas "$op_ns" "$op_obj")
    echo "operator $op_ns $op_obj $count"
  done

  while read -r ns obj; do
    [[ -n $ns ]] || continue
    json=$(k -n "$ns" get "$obj" -o json)
    count=$(jq -r '.spec.replicas' <<<"$json")
    [[ $count =~ ^[0-9]+$ ]] || die "$ns/$obj has no replica count (got '$count')"
    owner_group=$(jq -r 'first(.metadata.ownerReferences[]? | select(.controller)
      | .apiVersion | split("/") | if length == 2 then .[0] else "core" end) // ""' <<<"$json")
    if [[ -n $owner_group ]]; then
      known=false
      for op in "${OPERATORS[@]}"; do
        read -r op_ns op_obj op_group <<<"$op"
        [[ $owner_group != "$op_group" ]] || known=true
      done
      $known || die "$ns/$obj is controlled by a $owner_group resource; add its operator to OPERATORS"
    fi
    echo "workload $ns $obj $count"
  done <<<"$workloads"

  while read -r ns name; do
    [[ -n $ns ]] || continue
    echo "cronjob $ns cronjob/$name"
  done <<<"$cronjobs"
}

down() {
  [[ ! -e $STATE ]] || die "$STATE exists; run \`up\` first, or remove it"
  local steps id answer role ns obj count
  KUBE_CONTEXT=${KUBE_CONTEXT:-$(kubectl config current-context)}
  id=$(cluster_id)
  steps=$(plan)
  echo "context: $KUBE_CONTEXT (kube-system $id)"
  printf '%s\n' "$steps"
  read -rp "Stop all of the above? [y/N] " answer
  [[ $answer == y ]] || exit 1

  mkdir -p "$(dirname "$STATE")"
  printf 'cluster %s %s\n%s\n' "$KUBE_CONTEXT" "$id" "$steps" > "$STATE"
  while read -r role ns obj count; do
    case $role in
      cluster) continue ;;
      cronjob) k -n "$ns" patch "$obj" -p '{"spec":{"suspend":true}}' ;;
      *) k -n "$ns" scale "$obj" --replicas=0 ;;
    esac
    # Nothing else may change until the ArgoCD controller is gone.
    [[ $role != argocd ]] ||
      k -n "$ns" wait --for=delete pod -l app.kubernetes.io/name=argocd-application-controller --timeout=2m
  done < "$STATE"

  # A CronJob may have started a job between discovery and its suspension, so wait for NAS-backed
  # pods to be gone as well as for the attachments.
  echo "waiting up to 10m for NAS-backed pods to stop and $DRIVER volumes to detach..."
  local deadline=$((SECONDS + 600)) attached pods
  while :; do
    fetch_pods
    pods=$(nas_pods)
    attached=$(nas_attachments)
    [[ -n $pods || -n $attached ]] || break
    ((SECONDS < deadline)) ||
      die "timed out. Pods still using NAS volumes:"$'\n'"${pods:-none}"$'\n'"Attached (node pv):"$'\n'"${attached:-none}"
    sleep 10
  done
  echo "all NAS volumes detached. Check \`iscsiadm -m session\` on every node, then update DSM."
}

up() {
  [[ -e $STATE ]] || die "no state file at $STATE"
  local role ctx id current ns obj count phase attached
  read -r role ctx id < "$STATE"
  [[ $role == cluster && -n $ctx && -n $id ]] || die "$STATE does not start with a cluster line"
  [[ -z ${KUBE_CONTEXT:-} || $KUBE_CONTEXT == "$ctx" ]] ||
    die "$STATE belongs to context $ctx, not $KUBE_CONTEXT"
  KUBE_CONTEXT=$ctx
  current=$(cluster_id)
  [[ $current == "$id" ]] || die "context $ctx no longer points at the cluster $STATE was written for"
  while read -r role ns obj count; do
    case $role in
      cluster | cronjob) ;;
      argocd | operator | workload) [[ $count =~ ^[0-9]+$ ]] || die "bad replica count in $STATE: $role $ns $obj '$count'" ;;
      *) die "unknown line in $STATE: $role $ns $obj $count" ;;
    esac
  done < "$STATE"

  for phase in operator workload cronjob argocd; do
    while read -r role ns obj count; do
      [[ $role == "$phase" ]] || continue
      case $role in
        cronjob) k -n "$ns" patch "$obj" -p '{"spec":{"suspend":false}}' ;;
        *) k -n "$ns" scale "$obj" --replicas="$count" ;;
      esac
    done < "$STATE"
    # Operators reconcile what they own, and ArgoCD syncs on start, so both come up before or after
    # the workloads without waiting. The workloads themselves must become Ready.
    [[ $phase == workload ]] || continue
    while read -r role ns obj count; do
      [[ $role == workload && $count -gt 0 ]] || continue
      k -n "$ns" wait --for=jsonpath='{.status.readyReplicas}'="$count" "$obj" --timeout=10m
    done < "$STATE"
  done
  rm "$STATE"
  attached=$(nas_attachments)
  echo "restored. $(grep -c . <<<"$attached" || true) NAS volumes attached."
}

case ${1:-} in
  plan) plan ;;
  down) down ;;
  up) up ;;
  *) echo "usage: $0 plan|down|up" >&2; exit 1 ;;
esac
