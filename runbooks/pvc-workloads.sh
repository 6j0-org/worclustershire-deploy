#!/usr/bin/env bash
# Stop every workload that uses a PVC before rebooting nodes, so Longhorn volumes
# detach and their replicas don't need rebuilding, then start them again.
#
#   runbooks/pvc-workloads.sh down   # suspend Flux, stop workloads, wait for volumes to detach
#   (reboot the nodes)
#   runbooks/pvc-workloads.sh up     # restore workloads, resume Flux
#
# "down" saves what it changes in pre-reboot/* annotations, and "up" restores only
# objects carrying one. Saving the replica counts matters: the HelmReleases have
# drift detection off, so resuming Flux doesn't scale Helm-managed workloads back
# up. "up" resumes every Flux Kustomization, including any suspended before "down".
# Set KUBE_CONTEXT to target another cluster.
set -euo pipefail

CTX=${KUBE_CONTEXT:-admin@worclustershire}
A=pre-reboot
KS=kustomizations.kustomize.toolkit.fluxcd.io
k() { kubectl --context "$CTX" "$@"; }

# Set spec.suspend on every Flux Kustomization, like `flux suspend/resume kustomization -A --all`.
flux_suspend() {
  k get "$KS" -A -o json | jq -r '.items[] | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns name; do
    k -n "$ns" patch "$KS" "$name" --type merge -p "{\"spec\":{\"suspend\":$1}}"
  done
}

down() {
  flux_suspend true

  # Deployments and StatefulSets with a PVC (operator-owned ones are handled below)
  k get deploy,sts -A -o json | jq -r '.items[]
    | select(.spec.replicas > 0 and (.metadata.ownerReferences | not)
        and (any(.spec.template.spec.volumes[]?; .persistentVolumeClaim) or (.spec.volumeClaimTemplates | length > 0)))
    | "\(.kind) \(.metadata.namespace) \(.metadata.name) \(.spec.replicas)"' |
  while read -r kind ns name r; do
    k -n "$ns" annotate "$kind" "$name" "$A/replicas=$r" --overwrite >/dev/null
    k -n "$ns" scale "$kind" "$name" --replicas=0
  done

  # VictoriaMetrics: the operator owns these workloads and would undo a plain scale
  for kind in vmsingle vmalertmanager; do
    k get "$kind" -A -o json | jq -r '.items[] | select((.spec.replicaCount // 1) > 0)
      | "\(.metadata.namespace) \(.metadata.name) \(.spec.replicaCount // 1)"' |
    while read -r ns name r; do
      k -n "$ns" annotate "$kind" "$name" "$A/replicas=$r" --overwrite >/dev/null
      k -n "$ns" patch "$kind" "$name" --type merge -p '{"spec":{"replicaCount":0}}'
    done
  done

  # CNPG: hibernation deletes the pods and keeps the PVCs
  k get clusters.postgresql.cnpg.io -A -o json | jq -r '.items[]
    | select(.metadata.annotations["cnpg.io/hibernation"] != "on") | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns name; do
    k -n "$ns" annotate clusters.postgresql.cnpg.io "$name" cnpg.io/hibernation=on "$A/hibernated=true" --overwrite
  done

  # CronJobs with a PVC, so no run starts during the reboots
  k get cronjobs -A -o json | jq -r '.items[] | select(.spec.suspend != true)
    | select(any(.spec.jobTemplate.spec.template.spec.volumes[]?; .persistentVolumeClaim))
    | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns name; do
    k -n "$ns" annotate cronjob "$name" "$A/suspended=true" --overwrite >/dev/null
    k -n "$ns" patch cronjob "$name" --type merge -p '{"spec":{"suspend":true}}'
  done

  echo "Waiting for Longhorn volumes to detach..."
  for _ in $(seq 60); do
    attached=$(k -n longhorn-system get volumes.longhorn.io -o json |
      jq -r '.items[] | select(.status.state != "detached") | "  \(.status.kubernetesStatus.namespace)/\(.status.kubernetesStatus.pvcName) \(.status.state)"')
    [[ -z $attached ]] && { echo "All volumes detached. Safe to reboot."; return; }
    sleep 10
  done
  echo "Still attached after 10 minutes:"; echo "$attached"; exit 1
}

up() {
  k get deploy,sts -A -o json | jq -r --arg a "$A/replicas" '.items[] | select(.metadata.annotations[$a])
    | "\(.kind) \(.metadata.namespace) \(.metadata.name) \(.metadata.annotations[$a])"' |
  while read -r kind ns name r; do
    k -n "$ns" scale "$kind" "$name" --replicas="$r"
    k -n "$ns" annotate "$kind" "$name" "$A/replicas-" >/dev/null
  done

  for kind in vmsingle vmalertmanager; do
    k get "$kind" -A -o json | jq -r --arg a "$A/replicas" '.items[] | select(.metadata.annotations[$a])
      | "\(.metadata.namespace) \(.metadata.name) \(.metadata.annotations[$a])"' |
    while read -r ns name r; do
      k -n "$ns" patch "$kind" "$name" --type merge -p "{\"spec\":{\"replicaCount\":$r}}"
      k -n "$ns" annotate "$kind" "$name" "$A/replicas-" >/dev/null
    done
  done

  k get clusters.postgresql.cnpg.io -A -o json | jq -r --arg a "$A/hibernated" '.items[]
    | select(.metadata.annotations[$a]) | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns name; do
    k -n "$ns" annotate clusters.postgresql.cnpg.io "$name" cnpg.io/hibernation=off "$A/hibernated-" --overwrite
  done

  k get cronjobs -A -o json | jq -r --arg a "$A/suspended" '.items[]
    | select(.metadata.annotations[$a]) | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns name; do
    k -n "$ns" patch cronjob "$name" --type merge -p '{"spec":{"suspend":false}}'
    k -n "$ns" annotate cronjob "$name" "$A/suspended-" >/dev/null
  done

  flux_suspend false
}

case ${1:-} in
  down) down ;;
  up) up ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
