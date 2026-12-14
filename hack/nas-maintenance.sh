#!/usr/bin/env bash
# Take every workload off the Synology NAS before DSM maintenance (an update or a reboot), and
# bring it back afterwards. The runbook is "NAS maintenance" in prototypes/synology-csi/README.md.
#
#   hack/nas-maintenance.sh plan   # show what `down` would stop; changes nothing
#   hack/nas-maintenance.sh down   # pause ArgoCD, scale NAS-backed workloads to 0, wait for detach
#   hack/nas-maintenance.sh up     # restore everything `down` recorded, ArgoCD last
#
# Uses the current kubectl context, or KUBE_CONTEXT when set. `down` records what it changed in
# the state file, and `up` replays it and deletes the file.
set -euo pipefail

DRIVER=csi.san.synology.com
STATE=${NAS_MAINTENANCE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/nas-maintenance.state}
# Auto-sync scaled workloads straight back up during the 2026-12-14 DSM update, although
# selfHeal is off, so the application controller stops before anything else.
ARGOCD="argocd statefulset/argocd-application-controller"
# Operators whose custom resources own NAS-backed workloads, and would scale them back up.
OPERATORS=("vmks deployment/vmks-victoria-metrics-operator")

k() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

# Prints a JSON array of "<namespace>/<claim>" for every PV on the NAS.
nas_claims() {
  k get pv -o json | jq -c --arg d "$DRIVER" '[.items[]
    | select(.spec.csi.driver == $d and .spec.claimRef)
    | "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)"]'
}

# Prints "<namespace> <kind>/<name>" per Deployment or StatefulSet whose pods mount a NAS volume.
# Aborts on pods it cannot scale down (bare pods, running Jobs).
discover_workloads() {
  local claims owners
  claims=$(nas_claims)
  owners=$(jq -r --argjson c "$claims" --slurpfile rs <(k get rs -A -o json) '
    ($rs[0].items | map({key: "\(.metadata.namespace)/\(.metadata.name)",
                         value: (.metadata.ownerReferences[0] // null)}) | from_entries) as $rsOwner
    | .items[]
    | select(.status.phase == "Running" or .status.phase == "Pending")
    | .metadata.namespace as $ns
    | select(any(.spec.volumes[]?; .persistentVolumeClaim
        and ("\($ns)/\(.persistentVolumeClaim.claimName)" | IN($c[]))))
    | (.metadata.ownerReferences[0] // {kind: "Pod", name: .metadata.name}) as $o
    | (if $o.kind == "ReplicaSet" then ($rsOwner["\($ns)/\($o.name)"] // $o) else $o end)
    | "\($ns) \(.kind | ascii_downcase)/\(.name)"' <(k get pods -A -o json) | sort -u)
  if grep -v -E ' (deployment|statefulset)/' <<<"$owners" | grep .; then
    echo "error: these pods mount NAS volumes but cannot be scaled down; wait for or delete them" >&2
    exit 1
  fi
  printf '%s\n' "$owners"
}

# Prints "<namespace> <name>" per unsuspended CronJob whose jobs mount a NAS volume.
discover_cronjobs() {
  local claims
  claims=$(nas_claims)
  k get cronjobs -A -o json | jq -r --argjson c "$claims" '.items[]
    | .metadata.namespace as $ns
    | select(.spec.suspend != true)
    | select(any(.spec.jobTemplate.spec.template.spec.volumes[]?; .persistentVolumeClaim
        and ("\($ns)/\(.persistentVolumeClaim.claimName)" | IN($c[]))))
    | "\($ns) \(.metadata.name)"'
}

# Builds the state file content: "<role> <namespace> <object> [replicas]", in shutdown order.
plan() {
  local ns obj owner replicas workloads cronjobs
  # Captured first: an exit inside a process substitution would not stop this function.
  workloads=$(discover_workloads)
  cronjobs=$(discover_cronjobs)
  echo "argocd $ARGOCD $(k -n "${ARGOCD%% *}" get "${ARGOCD#* }" -o jsonpath='{.spec.replicas}')"
  for op in "${OPERATORS[@]}"; do
    echo "operator $op $(k -n "${op%% *}" get "${op#* }" -o jsonpath='{.spec.replicas}')"
  done
  while read -r ns obj; do
    [[ -n $ns ]] || continue
    # Replicas first: an empty owner kind would otherwise shift the replica count into it.
    read -r replicas owner < <(k -n "$ns" get "$obj" \
      -o jsonpath='{.spec.replicas} {.metadata.ownerReferences[0].kind}{"\n"}')
    if [[ -n $owner ]] && ! printf '%s\n' "${OPERATORS[@]}" | grep -q "^$ns "; then
      echo "error: $ns/$obj is owned by a $owner; add its operator to OPERATORS" >&2
      exit 1
    fi
    echo "workload $ns $obj $replicas"
  done <<<"$workloads"
  while read -r ns name; do
    [[ -n $ns ]] && echo "cronjob $ns cronjob/$name"
  done <<<"$cronjobs"
}

attachments() {
  k get volumeattachments -o json |
    jq -r --arg d "$DRIVER" '.items[] | select(.spec.attacher == $d) | "\(.spec.nodeName) \(.spec.source.persistentVolumeName)"'
}

down() {
  [[ ! -e $STATE ]] || { echo "error: $STATE exists; run \`up\` first, or remove it" >&2; exit 1; }
  local steps
  steps=$(plan)
  echo "context: ${KUBE_CONTEXT:-$(kubectl config current-context)}"
  printf '%s\n' "$steps"
  read -rp "Stop all of the above? [y/N] " answer
  [[ $answer == y ]] || exit 1

  mkdir -p "$(dirname "$STATE")"
  printf '%s\n' "$steps" > "$STATE"
  local role ns obj replicas
  while read -r role ns obj replicas; do
    case $role in
      cronjob) k -n "$ns" patch "$obj" -p '{"spec":{"suspend":true}}' ;;
      *) k -n "$ns" scale "$obj" --replicas=0 ;;
    esac
    # Nothing else may change until the ArgoCD controller is gone.
    [[ $role != argocd ]] ||
      k -n "$ns" wait --for=delete pod -l app.kubernetes.io/name=argocd-application-controller --timeout=2m
  done < "$STATE"

  echo "waiting up to 10m for $DRIVER volumes to detach..."
  local deadline=$((SECONDS + 600))
  while [[ -n $(attachments) ]]; do
    if ((SECONDS > deadline)); then
      echo "error: still attached (node pv):" >&2
      attachments >&2
      exit 1
    fi
    sleep 10
  done
  echo "all NAS volumes detached. Check \`iscsiadm -m session\` on every node, then update DSM."
}

up() {
  [[ -e $STATE ]] || { echo "error: no state file at $STATE" >&2; exit 1; }
  local role ns obj replicas phase
  for phase in operator workload cronjob argocd; do
    while read -r role ns obj replicas; do
      [[ $role == "$phase" ]] || continue
      case $role in
        cronjob) k -n "$ns" patch "$obj" -p '{"spec":{"suspend":false}}' ;;
        *) k -n "$ns" scale "$obj" --replicas="$replicas" ;;
      esac
    done < "$STATE"
    # Operators reconcile what they own, and ArgoCD syncs on start, so both come up before or after
    # the workloads without waiting. The workloads themselves must become Ready.
    [[ $phase == workload ]] || continue
    while read -r role ns obj replicas; do
      [[ $role == workload && $replicas -gt 0 ]] || continue
      k -n "$ns" wait --for=jsonpath='{.status.readyReplicas}'="$replicas" "$obj" --timeout=10m
    done < "$STATE"
  done
  rm "$STATE"
  echo "restored. $(attachments | wc -l) NAS volumes attached."
}

case ${1:-} in
  plan) plan ;;
  down) down ;;
  up) up ;;
  *) echo "usage: $0 plan|down|up" >&2; exit 1 ;;
esac
