#!/usr/bin/env bash
# Bootstrap GitOps on the control cluster:
#   1. Install Argo CD
#   2. Register staging and production clusters
#   3. Apply the root App-of-Apps
#
# Safe to re-run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=cluster.sh
source "$SCRIPT_DIR/cluster.sh"

CONTROL_CONTEXT="k3d-control"
ARGOCD_NAMESPACE="argocd"
ARGOCD_TIMEOUT="10m"

install_argocd() {
  log "adding Argo CD Helm repository"

  helm repo add argo \
    https://argoproj.github.io/argo-helm \
    --force-update

  log "building Argo CD Helm dependencies"

  helm dependency build "$REPO_ROOT/apps/argocd"

  log "installing Argo CD on control"

  local debug_args=()

  if [[ "${HELM_DEBUG:-false}" == "true" ]]; then
    debug_args+=(--debug)
  fi

  # Use the legacy wait strategy to avoid Helm 4
  # watcher-related installation hangs.
  if ! helm upgrade --install argocd \
    "$REPO_ROOT/apps/argocd" \
    --kube-context "$CONTROL_CONTEXT" \
    --namespace "$ARGOCD_NAMESPACE" \
    --create-namespace \
    --values "$REPO_ROOT/bootstrap/argocd-values.yaml" \
    --wait=legacy \
    --timeout "$ARGOCD_TIMEOUT" \
    "${debug_args[@]}"; then

    log "Argo CD installation failed"

    helm status argocd \
      --kube-context "$CONTROL_CONTEXT" \
      --namespace "$ARGOCD_NAMESPACE" || true

    kubectl --context "$CONTROL_CONTEXT" \
      --namespace "$ARGOCD_NAMESPACE" \
      get pods,jobs,deployments,statefulsets -o wide || true

    kubectl --context "$CONTROL_CONTEXT" \
      --namespace "$ARGOCD_NAMESPACE" \
      get events --sort-by='.lastTimestamp' || true

    die "Argo CD installation failed"
  fi

  log "Argo CD installation completed"
}

kubeconfig_field() {
  kubectl config view --raw --flatten -o jsonpath="$1"
}

# Store workload cluster credentials as an Argo CD
# cluster secret (never committed to Git).
register_cluster() {
  local name="$1" ctx="k3d-$1"
  local server ca cert key

  server="$(workload_api_server "$name")"

  ca="$(kubeconfig_field "{.clusters[?(@.name==\"$ctx\")].cluster.certificate-authority-data}")"

  cert="$(kubeconfig_field "{.users[?(@.name==\"admin@$ctx\")].user.client-certificate-data}")"

  key="$(kubeconfig_field "{.users[?(@.name==\"admin@$ctx\")].user.client-key-data}")"

  [[ -n "$ca" && -n "$cert" && -n "$key" ]] \
    || die "credentials for $ctx not found in kubeconfig"

  log "registering cluster '$name' ($server)"

  kubectl --context "$CONTROL_CONTEXT" \
    -n "$ARGOCD_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: cluster-$name
  labels:
    argocd.argoproj.io/secret-type: cluster
    pslabs3.io/environment: $name
type: Opaque
stringData:
  name: $name
  server: $server
  config: |
    {"tlsClientConfig": {"caData": "$ca", "certData": "$cert", "keyData": "$key"}}
EOF

  log "cluster '$name' registered"
}

main() {
  require docker k3d kubectl helm

  log "validating Kubernetes clusters"

  local c
  for c in "${CLUSTERS[@]}"; do
    cluster_exists "$c" \
      || die "cluster '$c' not found; run scripts/cluster.sh create first"
  done

  install_argocd

  for c in "${WORKLOAD_CLUSTERS[@]}"; do
    register_cluster "$c"
  done

  log "applying root application"

  kubectl --context "$CONTROL_CONTEXT" \
    apply -f "$REPO_ROOT/bootstrap/root.yaml"

  log "GitOps bootstrap completed"

  cat <<EOF

Argo CD is bootstrapped.

Open the UI:
  kubectl --context $CONTROL_CONTEXT -n $ARGOCD_NAMESPACE port-forward svc/argocd-server 8090:80

URL:
  http://localhost:8090

Username:
  admin

Password:
  kubectl --context $CONTROL_CONTEXT -n $ARGOCD_NAMESPACE get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d

EOF
}

main "$@"