#!/usr/bin/env bash
#
# Istio ambient mode, multi-cluster demo on GKE (multi-primary, multi-network)
#
#   cluster1 -> asia-south1-a (Mumbai, India)   network1
#   cluster2 -> us-east4-a    (N. Virginia, US) network2
#
# The two clusters share a common root CA, each runs its own istiod (primary),
# and cross-cluster traffic flows ztunnel -> east-west gateway (double HBONE on 15008).
#
# Usage:
#   ./ambient-multicluster.sh up         # clusters + istio + multicluster + demo app + verify
#   ./ambient-multicluster.sh clusters   # only create the 2 GKE clusters and fetch credentials
#   ./ambient-multicluster.sh istio      # certs, Gateway API CRDs, istio ambient, E/W gateways, remote secrets
#   ./ambient-multicluster.sh demo       # deploy Simple Buy: product in cluster2, everything else in cluster1
#   ./ambient-multicluster.sh verify     # remote cluster sync, ztunnel view, call the app through the ingress
#   ./ambient-multicluster.sh outage     # scale product (cluster2) to 0, show the effect, restore
#   ./ambient-multicluster.sh status     # quick status of both clusters
#   ./ambient-multicluster.sh down       # delete everything (clusters included)
#
# Everything can be overridden with env vars, e.g.:
#   ISTIO_VERSION=1.32.1 MACHINE_TYPE=e2-standard-4 ./ambient-multicluster.sh up

set -euo pipefail

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
PROJECT_ID="${PROJECT_ID:-sinuous-cat-464912-q0}"

CLUSTER1_NAME="${CLUSTER1_NAME:-istio-ambient-mumbai}"
CLUSTER1_ZONE="${CLUSTER1_ZONE:-asia-south1-a}"
CLUSTER2_NAME="${CLUSTER2_NAME:-istio-ambient-virginia}"
CLUSTER2_ZONE="${CLUSTER2_ZONE:-us-east4-a}"

MACHINE_TYPE="${MACHINE_TYPE:-e2-standard-4}"
RELEASE_CHANNEL="${RELEASE_CHANNEL:-regular}"
CLUSTER_VERSION="${CLUSTER_VERSION:-}"        # optional, e.g. 1.34; Istio 1.32 supports k8s 1.33-1.37

ISTIO_VERSION="${ISTIO_VERSION:-1.32.1}"      # ambient multicluster needs >= 1.27
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.6.1}"
MESH_ID="${MESH_ID:-mesh1}"

# Kubernetes context names used throughout the script
CTX_CLUSTER1="cluster1"
CTX_CLUSTER2="cluster2"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${WORK_DIR:-${SCRIPT_DIR}/work}"
ISTIO_DIR="${WORK_DIR}/istio-${ISTIO_VERSION}"
CERTS_DIR="${WORK_DIR}/certs"

# A dedicated kubeconfig so we don't touch ~/.kube/config
export KUBECONFIG="${WORK_DIR}/kubeconfig"
export PATH="${ISTIO_DIR}/bin:${PATH}"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
c_blue=$'\033[1;34m'; c_green=$'\033[1;32m'; c_yellow=$'\033[1;33m'; c_red=$'\033[1;31m'; c_off=$'\033[0m'
step() { echo; echo "${c_blue}==> $*${c_off}"; }
info() { echo "${c_green}    $*${c_off}"; }
warn() { echo "${c_yellow}    WARN: $*${c_off}"; }
die()  { echo "${c_red}ERROR: $*${c_off}" >&2; exit 1; }

k1() { kubectl --context="${CTX_CLUSTER1}" "$@"; }
k2() { kubectl --context="${CTX_CLUSTER2}" "$@"; }

# cluster index -> values
ctx_of()     { [[ "$1" == 1 ]] && echo "${CTX_CLUSTER1}" || echo "${CTX_CLUSTER2}"; }
name_of()    { [[ "$1" == 1 ]] && echo "${CLUSTER1_NAME}" || echo "${CLUSTER2_NAME}"; }
zone_of()    { [[ "$1" == 1 ]] && echo "${CLUSTER1_ZONE}" || echo "${CLUSTER2_ZONE}"; }
network_of() { echo "network$1"; }

require() {
  local missing=()
  for bin in "$@"; do command -v "$bin" >/dev/null 2>&1 || missing+=("$bin"); done
  ((${#missing[@]} == 0)) || die "missing required tools: ${missing[*]}"
}

preflight() {
  require gcloud kubectl curl make openssl
  command -v gke-gcloud-auth-plugin >/dev/null 2>&1 \
    || die "gke-gcloud-auth-plugin not found. Install it: gcloud components install gke-gcloud-auth-plugin"
  gcloud auth list --filter=status:ACTIVE --format="value(account)" | grep -q . \
    || die "no active gcloud account. Run: gcloud auth login"
  mkdir -p "${WORK_DIR}"
}

# ----------------------------------------------------------------------------
# 1. GKE clusters
# ----------------------------------------------------------------------------
create_cluster() {
  local name="$1" zone="$2"
  if gcloud container clusters describe "${name}" --zone "${zone}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
    info "cluster ${name} (${zone}) already exists, skipping create"
    return 0
  fi
  info "creating single-node cluster ${name} in ${zone} ..."
  local version_flag=()
  [[ -n "${CLUSTER_VERSION}" ]] && version_flag=(--cluster-version "${CLUSTER_VERSION}")
  gcloud container clusters create "${name}" \
    --project "${PROJECT_ID}" \
    --zone "${zone}" \
    --num-nodes 1 \
    --machine-type "${MACHINE_TYPE}" \
    --disk-type pd-balanced \
    --disk-size 50 \
    --release-channel "${RELEASE_CHANNEL}" \
    "${version_flag[@]+"${version_flag[@]}"}" \
    --enable-ip-alias \
    --labels "purpose=istio-ambient-multicluster-demo" \
    --quiet
}

get_credentials() {
  local i="$1" name zone ctx gke_ctx
  name="$(name_of "$i")"; zone="$(zone_of "$i")"; ctx="$(ctx_of "$i")"
  gke_ctx="gke_${PROJECT_ID}_${zone}_${name}"
  gcloud container clusters get-credentials "${name}" --zone "${zone}" --project "${PROJECT_ID}" >/dev/null
  kubectl config delete-context "${ctx}" >/dev/null 2>&1 || true
  kubectl config rename-context "${gke_ctx}" "${ctx}" >/dev/null
  info "context ${ctx} -> ${name} (${zone})"
}

cmd_clusters() {
  step "Enabling the Kubernetes Engine API in project ${PROJECT_ID}"
  gcloud services enable container.googleapis.com --project "${PROJECT_ID}"

  step "Creating GKE clusters in parallel (this takes ~5-8 minutes)"
  create_cluster "${CLUSTER1_NAME}" "${CLUSTER1_ZONE}" > "${WORK_DIR}/create-cluster1.log" 2>&1 &
  local pid1=$!
  create_cluster "${CLUSTER2_NAME}" "${CLUSTER2_ZONE}" > "${WORK_DIR}/create-cluster2.log" 2>&1 &
  local pid2=$!
  local rc=0
  wait "${pid1}" || { warn "cluster1 creation failed, see ${WORK_DIR}/create-cluster1.log"; rc=1; }
  wait "${pid2}" || { warn "cluster2 creation failed, see ${WORK_DIR}/create-cluster2.log"; rc=1; }
  cat "${WORK_DIR}/create-cluster1.log" "${WORK_DIR}/create-cluster2.log" | grep -v '^$' || true
  ((rc == 0)) || die "cluster creation failed"

  step "Fetching credentials into ${KUBECONFIG}"
  get_credentials 1
  get_credentials 2
  k1 get nodes -o wide
  k2 get nodes -o wide
}

# ----------------------------------------------------------------------------
# 2. Istio
# ----------------------------------------------------------------------------
download_istio() {
  if [[ -x "${ISTIO_DIR}/bin/istioctl" ]]; then
    info "istio ${ISTIO_VERSION} already downloaded at ${ISTIO_DIR}"
  else
    step "Downloading Istio ${ISTIO_VERSION}"
    (cd "${WORK_DIR}" && curl -sSL https://istio.io/downloadIstio | ISTIO_VERSION="${ISTIO_VERSION}" sh -)
  fi
  istioctl version --remote=false
}

generate_certs() {
  step "Generating a shared root CA and per-cluster intermediate CAs"
  mkdir -p "${CERTS_DIR}"
  (
    cd "${CERTS_DIR}"
    [[ -f root-cert.pem ]] || make -f "${ISTIO_DIR}/tools/certs/Makefile.selfsigned.mk" root-ca
    [[ -f cluster1/ca-cert.pem ]] || make -f "${ISTIO_DIR}/tools/certs/Makefile.selfsigned.mk" cluster1-cacerts
    [[ -f cluster2/ca-cert.pem ]] || make -f "${ISTIO_DIR}/tools/certs/Makefile.selfsigned.mk" cluster2-cacerts
  ) >/dev/null 2>&1 || die "certificate generation failed"
  info "certs in ${CERTS_DIR}"
}

prepare_istio_namespace() {
  local i="$1" ctx network
  ctx="$(ctx_of "$i")"; network="$(network_of "$i")"
  kubectl --context="${ctx}" create namespace istio-system --dry-run=client -o yaml | kubectl --context="${ctx}" apply -f - >/dev/null
  kubectl --context="${ctx}" label namespace istio-system "topology.istio.io/network=${network}" --overwrite >/dev/null
  kubectl --context="${ctx}" -n istio-system create secret generic cacerts \
    --from-file="${CERTS_DIR}/cluster${i}/ca-cert.pem" \
    --from-file="${CERTS_DIR}/cluster${i}/ca-key.pem" \
    --from-file="${CERTS_DIR}/cluster${i}/root-cert.pem" \
    --from-file="${CERTS_DIR}/cluster${i}/cert-chain.pem" \
    --dry-run=client -o yaml | kubectl --context="${ctx}" apply -f - >/dev/null
  info "${ctx}: istio-system labelled ${network}, cacerts secret plugged in"
}

install_gateway_api_crds() {
  local ctx="$1"
  if kubectl --context="${ctx}" get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    info "${ctx}: Gateway API CRDs already present"
  else
    info "${ctx}: installing Gateway API CRDs ${GATEWAY_API_VERSION}"
    kubectl --context="${ctx}" apply --server-side \
      -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/experimental-install.yaml" >/dev/null
  fi
}

install_istio() {
  local i="$1" ctx network file
  ctx="$(ctx_of "$i")"; network="$(network_of "$i")"
  file="${WORK_DIR}/cluster${i}-istio.yaml"
  cat > "${file}" <<EOF
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
spec:
  profile: ambient
  components:
    pilot:
      k8s:
        env:
          - name: AMBIENT_ENABLE_MULTI_NETWORK
            value: "true"
          - name: AMBIENT_ENABLE_BAGGAGE
            value: "true"
          # let ingress gateways (Gateway API) route to services whose pods are only
          # in the other network, via double HBONE through the remote east-west gateway
          - name: AMBIENT_ENABLE_MULTI_NETWORK_INGRESS
            value: "true"
  values:
    global:
      platform: gke            # GKE has non-standard CNI bin dir + needs a ResourceQuota for system-node-critical
      meshID: ${MESH_ID}
      multiCluster:
        clusterName: cluster${i}
      network: ${network}
EOF
  info "${ctx}: istioctl install (ambient, cluster${i}, ${network})"
  istioctl install --context="${ctx}" -f "${file}" -y
  kubectl --context="${ctx}" -n istio-system rollout status deploy/istiod --timeout=5m
  # with platform=gke the CNI node agent lands in kube-system, otherwise istio-system
  local cni_ns
  cni_ns="$(kubectl --context="${ctx}" get ds -A -l k8s-app=istio-cni-node -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)"
  kubectl --context="${ctx}" -n "${cni_ns:-kube-system}" rollout status ds/istio-cni-node --timeout=5m
  kubectl --context="${ctx}" -n istio-system rollout status ds/ztunnel --timeout=5m
}

install_eastwest_gateway() {
  local i="$1" ctx network file
  ctx="$(ctx_of "$i")"; network="$(network_of "$i")"
  file="${WORK_DIR}/cluster${i}-ewgateway.yaml"
  cat > "${file}" <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: istio-eastwestgateway
  namespace: istio-system
  labels:
    topology.istio.io/network: "${network}"
spec:
  gatewayClassName: istio-east-west
  listeners:
    - name: mesh
      port: 15008
      protocol: HBONE
      tls:
        mode: Terminate          # double-HBONE
        options:
          gateway.istio.io/tls-terminate-mode: ISTIO_MUTUAL
EOF
  info "${ctx}: applying ambient east-west gateway"
  kubectl --context="${ctx}" apply -f "${file}" >/dev/null
}

wait_eastwest_gateway() {
  local ctx="$1" ip=""
  info "${ctx}: waiting for east-west gateway to be programmed with an external IP ..."
  kubectl --context="${ctx}" -n istio-system wait --for=condition=Programmed \
    gateway/istio-eastwestgateway --timeout=10m >/dev/null
  for _ in $(seq 1 60); do
    ip="$(kubectl --context="${ctx}" -n istio-system get svc istio-eastwestgateway \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    [[ -n "${ip}" ]] && break
    sleep 5
  done
  [[ -n "${ip}" ]] || die "${ctx}: east-west gateway never got an external IP"
  info "${ctx}: east-west gateway external IP ${ip}"
}

create_remote_secrets() {
  step "Enabling endpoint discovery (remote secrets)"
  istioctl create-remote-secret --context="${CTX_CLUSTER1}" --name=cluster1 | k2 apply -f -
  istioctl create-remote-secret --context="${CTX_CLUSTER2}" --name=cluster2 | k1 apply -f -
}

cmd_istio() {
  download_istio
  generate_certs

  step "Preparing istio-system namespaces (network label + plug-in CA)"
  prepare_istio_namespace 1
  prepare_istio_namespace 2

  step "Installing Gateway API CRDs"
  install_gateway_api_crds "${CTX_CLUSTER1}"
  install_gateway_api_crds "${CTX_CLUSTER2}"

  step "Installing Istio ${ISTIO_VERSION} (ambient profile) on cluster1"
  install_istio 1
  step "Installing Istio ${ISTIO_VERSION} (ambient profile) on cluster2"
  install_istio 2

  step "Deploying ambient east-west gateways"
  install_eastwest_gateway 1
  install_eastwest_gateway 2
  wait_eastwest_gateway "${CTX_CLUSTER1}"
  wait_eastwest_gateway "${CTX_CLUSTER2}"

  create_remote_secrets

  step "Waiting for istiod to sync the remote clusters"
  wait_remote_sync "${CTX_CLUSTER1}"
  wait_remote_sync "${CTX_CLUSTER2}"
}

wait_remote_sync() {
  local ctx="$1"
  for _ in $(seq 1 30); do
    if istioctl remote-clusters --context="${ctx}" 2>/dev/null | grep -Eq 'cluster[12].*synced' \
       && ! istioctl remote-clusters --context="${ctx}" 2>/dev/null | grep -Eiq 'timeout|syncing'; then
      istioctl remote-clusters --context="${ctx}"
      return 0
    fi
    sleep 5
  done
  warn "${ctx}: remote clusters not reported as synced yet:"
  istioctl remote-clusters --context="${ctx}" || true
}

# ----------------------------------------------------------------------------
# 3. Demo application: Simple Buy (full-stack e-commerce)
#
#   cluster1 (Mumbai):   frontend, auth, cart, order, notification, postgres, redis, rabbitmq, ingress
#   cluster2 (Virginia): product
#
#   Cross-cluster calls (all via ztunnel + east-west gateways, mTLS / double HBONE):
#     ingress, cart, order (cluster1)  --HTTP/gRPC-->  product (cluster2)
#     product (cluster2)               --TCP-->        postgres, rabbitmq (cluster1)
# ----------------------------------------------------------------------------
APP_DIR="${SCRIPT_DIR}/simple-buy"
APP_NS="simple-buy"

ingress_ip() {
  k1 -n "${APP_NS}" get gateway simple-buy-gateway -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true
}

cmd_demo() {
  if k1 get namespace sample >/dev/null 2>&1 || k2 get namespace sample >/dev/null 2>&1; then
    step "Removing the old helloworld 'sample' namespace"
    k1 delete namespace sample --ignore-not-found --wait=false
    k2 delete namespace sample --ignore-not-found --wait=false
  fi

  step "Deploying Simple Buy to cluster1 (Mumbai): everything except product"
  k1 apply -k "${APP_DIR}/cluster1"

  step "Deploying Simple Buy to cluster2 (Virginia): product service"
  k2 apply -k "${APP_DIR}/cluster2"

  step "Waiting for data stores in cluster1"
  k1 -n "${APP_NS}" rollout status statefulset/postgres --timeout=10m
  k1 -n "${APP_NS}" rollout status statefulset/redis    --timeout=10m
  k1 -n "${APP_NS}" rollout status statefulset/rabbitmq --timeout=10m

  step "Waiting for product in cluster2 (it reaches postgres/rabbitmq in cluster1 over the mesh)"
  k2 -n "${APP_NS}" rollout status deploy/product --timeout=10m

  step "Waiting for the remaining services in cluster1"
  for d in auth cart order notification frontend; do
    k1 -n "${APP_NS}" rollout status "deploy/${d}" --timeout=10m
  done

  step "Waiting for the ingress gateway's external IP"
  k1 -n "${APP_NS}" wait --for=condition=Programmed gateway/simple-buy-gateway --timeout=10m >/dev/null
  info "Simple Buy is up: http://$(ingress_ip)/"
}

# ----------------------------------------------------------------------------
# 4. Verify
# ----------------------------------------------------------------------------
probe() {
  # probe <label> <url>: prints HTTP status, latency and the first bytes of the body
  local label="$1" url="$2" out code time body
  out="$(curl -s -o "${WORK_DIR}/.probe" -w '%{http_code} %{time_total}' --max-time 15 "${url}" || echo "000 -")"
  code="${out%% *}"; time="${out##* }"
  body="$(head -c 110 "${WORK_DIR}/.probe" 2>/dev/null | tr -d '\n' || true)"
  printf "      %-34s HTTP %s  %5ss  %s\n" "${label}" "${code}" "${time}" "${body}"
}

cmd_verify() {
  step "istiod remote cluster status"
  echo "--- from cluster1"; istioctl remote-clusters --context="${CTX_CLUSTER1}" || true
  echo "--- from cluster2"; istioctl remote-clusters --context="${CTX_CLUSTER2}" || true

  step "Pods"
  echo "--- cluster1 (Mumbai)";   k1 -n "${APP_NS}" get pods -o wide
  echo "--- cluster2 (Virginia)"; k2 -n "${APP_NS}" get pods -o wide

  step "ztunnel in cluster1 knows 'product' lives behind cluster2's east-west gateway"
  istioctl ztunnel-config workloads --context="${CTX_CLUSTER1}" 2>/dev/null \
    | grep -E '^NAMESPACE|simple-buy.*(product|SplitHorizon)' || true
  step "ztunnel in cluster2 knows 'postgres'/'rabbitmq' live behind cluster1's east-west gateway"
  istioctl ztunnel-config workloads --context="${CTX_CLUSTER2}" 2>/dev/null \
    | grep -E '^NAMESPACE|simple-buy.*(postgres|rabbitmq|SplitHorizon)' || true

  local ip; ip="$(ingress_ip)"
  [[ -n "${ip}" ]] || die "ingress gateway has no external IP yet"
  step "Calling the app through the ingress gateway in cluster1: http://${ip}"
  probe "frontend          (Mumbai)"        "http://${ip}/"
  probe "/api/categories   (Virginia->DB)"  "http://${ip}/api/categories"
  probe "/api/products     (Virginia->DB)"  "http://${ip}/api/products"
  info "Open http://${ip}/ in a browser."
}

cmd_outage() {
  local ip; ip="$(ingress_ip)"
  step "Simulating an outage of product in cluster2 (Virginia): scaling it to 0"
  k2 -n "${APP_NS}" scale deploy/product --replicas=0
  k2 -n "${APP_NS}" wait --for=delete pod -l app=product --timeout=2m || true
  sleep 5
  probe "/api/products (product down)" "http://${ip}/api/products"
  info "The rest of the app in Mumbai keeps serving:"
  probe "frontend" "http://${ip}/"

  step "Restoring product in cluster2"
  k2 -n "${APP_NS}" scale deploy/product --replicas=1
  k2 -n "${APP_NS}" rollout status deploy/product --timeout=5m
  sleep 5
  probe "/api/products (restored)" "http://${ip}/api/products"
}

cmd_status() {
  for ctx in "${CTX_CLUSTER1}" "${CTX_CLUSTER2}"; do
    step "${ctx}"
    kubectl --context="${ctx}" get nodes
    kubectl --context="${ctx}" -n istio-system get pods,gateway,svc
    kubectl --context="${ctx}" -n "${APP_NS}" get pods,svc,gateway -o wide 2>/dev/null || true
  done
}

# ----------------------------------------------------------------------------
# 5. Teardown
# ----------------------------------------------------------------------------
cmd_down() {
  echo "This will DELETE clusters ${CLUSTER1_NAME} (${CLUSTER1_ZONE}) and ${CLUSTER2_NAME} (${CLUSTER2_ZONE}) in project ${PROJECT_ID}."
  if [[ "${FORCE:-}" != "1" ]]; then
    read -r -p "Type 'yes' to continue: " ans
    [[ "${ans}" == "yes" ]] || die "aborted"
  fi

  step "Deleting LoadBalancer-backed resources first (so GCP load balancers are cleaned up)"
  for ctx in "${CTX_CLUSTER1}" "${CTX_CLUSTER2}"; do
    kubectl --context="${ctx}" -n istio-system delete gateway istio-eastwestgateway --ignore-not-found --timeout=3m 2>/dev/null || true
    kubectl --context="${ctx}" delete namespace "${APP_NS}" sample --ignore-not-found --timeout=5m 2>/dev/null || true
  done

  step "Deleting GKE clusters"
  gcloud container clusters delete "${CLUSTER1_NAME}" --zone "${CLUSTER1_ZONE}" --project "${PROJECT_ID}" --quiet &
  local pid1=$!
  gcloud container clusters delete "${CLUSTER2_NAME}" --zone "${CLUSTER2_ZONE}" --project "${PROJECT_ID}" --quiet &
  local pid2=$!
  wait "${pid1}" || warn "cluster1 delete failed (maybe already gone)"
  wait "${pid2}" || warn "cluster2 delete failed (maybe already gone)"
  rm -f "${KUBECONFIG}"
  info "done. Downloaded Istio and certs remain in ${WORK_DIR} (delete it manually if you want)."
}

# ----------------------------------------------------------------------------
main() {
  local cmd="${1:-}"
  case "${cmd}" in
    up)       preflight; cmd_clusters; cmd_istio; cmd_demo; cmd_verify
              echo; info "All set. To use kubectl/istioctl yourself:"
              info "  export KUBECONFIG=${KUBECONFIG}"
              info "  export PATH=${ISTIO_DIR}/bin:\$PATH" ;;
    clusters) preflight; cmd_clusters ;;
    istio)    preflight; cmd_istio ;;
    demo)     preflight; cmd_demo ;;
    verify)   cmd_verify ;;
    outage)   cmd_outage ;;
    status)   cmd_status ;;
    down)     preflight; cmd_down ;;
    *) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
  esac
}

main "$@"
