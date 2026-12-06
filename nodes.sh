#!/usr/bin/env bash
# Park the demo between sessions by scaling both node pools to 0, then bring it
# back just before the demo.
#
#   ./nodes.sh down     scale both clusters to 0 nodes
#   ./nodes.sh up       scale back to 1 node each, wait for Istio and Simple Buy, verify
#   ./nodes.sh status   show node counts
#
# What survives at 0 nodes: the clusters, Istio config, remote secrets, the
# LoadBalancer IPs (ingress and east-west gateways) and the postgres/redis/
# rabbitmq disks. Still billed while parked: the GKE control planes, the three
# load balancers and the persistent disks.
set -euo pipefail

cd "$(dirname "$0")"

PROJECT_ID="${PROJECT_ID:-sinuous-cat-464912-q0}"
NODE_POOL="${NODE_POOL:-default-pool}"
NODES_UP="${NODES_UP:-1}"
CLUSTERS=(
  "istio-ambient-mumbai asia-south1-a cluster1"
  "istio-ambient-virginia us-east4-a cluster2"
)
APP_NS="simple-buy"
export KUBECONFIG="${PWD}/work/kubeconfig"

say() { echo; echo "==> $*"; }

resize() {
  local count="$1" pids=() entry name zone ctx
  for entry in "${CLUSTERS[@]}"; do
    read -r name zone ctx <<<"${entry}"
    echo "    ${name} (${zone}) -> ${count} node(s)"
    gcloud container clusters resize "${name}" --node-pool "${NODE_POOL}" \
      --num-nodes "${count}" --zone "${zone}" --project "${PROJECT_ID}" --quiet \
      >"work/resize-${ctx}.log" 2>&1 &
    pids+=($!)
  done
  local rc=0
  for pid in "${pids[@]}"; do wait "${pid}" || rc=1; done
  [[ ${rc} == 0 ]] || { echo "resize failed, see work/resize-*.log" >&2; exit 1; }
}

# Wait for every Deployment, DaemonSet and StatefulSet in a namespace.
rollout_ns() {
  local ctx="$1" ns="$2" obj
  for obj in $(kubectl --context="${ctx}" -n "${ns}" get deploy,ds,sts -o name 2>/dev/null); do
    kubectl --context="${ctx}" -n "${ns}" rollout status "${obj}" --timeout=10m
  done
}

wait_nodes() {
  local ctx="$1"
  until [[ $(kubectl --context="${ctx}" get nodes --no-headers 2>/dev/null | wc -l) -ge 1 ]]; do sleep 5; done
  kubectl --context="${ctx}" wait --for=condition=Ready nodes --all --timeout=10m
}

# Pods that started before the Istio CNI agent was ready are not in the mesh.
# Delete them so their controllers recreate them with ambient redirection.
reenroll() {
  local ctx="$1" pods
  # Gateway pods run their own proxy and are never redirected, so skip them.
  pods=$(kubectl --context="${ctx}" -n "${APP_NS}" get pods \
    -l '!gateway.networking.k8s.io/gateway-name' -o \
    jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\t"}{.metadata.annotations.ambient\.istio\.io/redirection}{"\n"}{end}' \
    | awk -F'\t' '$2 != "enabled" {print $1}')
  if [[ -n "${pods}" ]]; then
    echo "    re-enrolling: ${pods//$'\n'/ }"
    # shellcheck disable=SC2086
    kubectl --context="${ctx}" -n "${APP_NS}" delete pod ${pods} --wait=false
    rollout_ns "${ctx}" "${APP_NS}"
  fi
}

cmd_down() {
  say "Scaling node pools to 0"
  resize 0
  cmd_status
}

cmd_up() {
  local entry name zone ctx
  say "Scaling node pools to ${NODES_UP}"
  resize "${NODES_UP}"
  for entry in "${CLUSTERS[@]}"; do
    read -r name zone ctx <<<"${entry}"
    say "${ctx}: waiting for node, Istio and ${APP_NS}"
    wait_nodes "${ctx}"
    kubectl --context="${ctx}" -n kube-system rollout status ds/istio-cni-node --timeout=10m
    rollout_ns "${ctx}" istio-system
    rollout_ns "${ctx}" "${APP_NS}"
    reenroll "${ctx}"
  done
  say "Verifying the mesh and the app"
  ./ambient-multicluster.sh verify
}

cmd_status() {
  local entry name zone ctx
  for entry in "${CLUSTERS[@]}"; do
    read -r name zone ctx <<<"${entry}"
    printf '    %-24s %s nodes\n' "${name}" \
      "$(kubectl --context="${ctx}" get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  done
}

case "${1:-}" in
  down)   cmd_down ;;
  up)     cmd_up ;;
  status) cmd_status ;;
  *) echo "usage: $0 down|up|status" >&2; exit 2 ;;
esac
