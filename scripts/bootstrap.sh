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
KARGO_NAMESPACE="kargo"
KARGO_ADMIN_SECRET="kargo-admin"
KARGO_VERSION="1.12.8"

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

validate_kargo_admin_secret() {
  local secret_name secret_namespace secret_type password_hash token_signing_key

  secret_name="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
    get secret "$KARGO_ADMIN_SECRET" -o jsonpath='{.metadata.name}')" \
    || die "could not read Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"
  secret_namespace="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
    get secret "$KARGO_ADMIN_SECRET" -o jsonpath='{.metadata.namespace}')" \
    || die "could not read Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"
  secret_type="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
    get secret "$KARGO_ADMIN_SECRET" -o jsonpath='{.type}')" \
    || die "could not read Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"
  password_hash="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
    get secret "$KARGO_ADMIN_SECRET" -o jsonpath='{.data.ADMIN_ACCOUNT_PASSWORD_HASH}')" \
    || die "could not read Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"
  token_signing_key="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
    get secret "$KARGO_ADMIN_SECRET" -o jsonpath='{.data.ADMIN_ACCOUNT_TOKEN_SIGNING_KEY}')" \
    || die "could not read Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"

  [[ "$secret_name" == "$KARGO_ADMIN_SECRET" && "$secret_namespace" == "$KARGO_NAMESPACE" \
    && "$secret_type" == "Opaque" ]] \
    || die "Kargo admin Secret has an unexpected name or namespace"
  [[ -n "$password_hash" && -n "$token_signing_key" ]] \
    || die "Kargo admin Secret must contain ADMIN_ACCOUNT_PASSWORD_HASH and ADMIN_ACCOUNT_TOKEN_SIGNING_KEY"
  unset password_hash token_signing_key
}

ensure_kargo_admin_secret() {
  local existing_name password password_hash token_signing_key cli_version

  kubectl --context "$CONTROL_CONTEXT" create namespace "$KARGO_NAMESPACE" \
    --dry-run=client -o yaml | kubectl --context "$CONTROL_CONTEXT" apply -f - >/dev/null

  existing_name="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
    get secret "$KARGO_ADMIN_SECRET" --ignore-not-found -o jsonpath='{.metadata.name}')" \
    || die "could not check for Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"

  if [[ -n "$existing_name" ]]; then
    validate_kargo_admin_secret
    log "Kargo admin Secret exists; preserving its credentials"
    return
  fi

  require kargo openssl
  cli_version="$(kargo version)" || die "could not determine Kargo CLI version"
  [[ "$cli_version" == *"Client Version: v$KARGO_VERSION"* ]] \
    || die "Kargo CLI v$KARGO_VERSION is required to create the Kargo admin Secret"

  password="$(openssl rand -hex 32)" || die "could not generate a Kargo admin password"
  password_hash="$(kargo hash-password --password "$password")" \
    || die "could not hash the Kargo admin password"
  [[ "$password_hash" == '$pbkdf2-sha256$'* ]] \
    || die "Kargo CLI v$KARGO_VERSION returned an unexpected password hash format"

  token_signing_key="$(openssl rand -hex 32)" \
    || die "could not generate the Kargo admin token signing key"
  [[ "$token_signing_key" =~ ^[[:xdigit:]]{64}$ ]] \
    || die "generated Kargo admin token signing key has an invalid format"

  if ! kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" create -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $KARGO_ADMIN_SECRET
  namespace: $KARGO_NAMESPACE
type: Opaque
stringData:
  ADMIN_ACCOUNT_PASSWORD_HASH: "$password_hash"
  ADMIN_ACCOUNT_TOKEN_SIGNING_KEY: "$token_signing_key"
EOF
  then
    existing_name="$(kubectl --context "$CONTROL_CONTEXT" -n "$KARGO_NAMESPACE" \
      get secret "$KARGO_ADMIN_SECRET" --ignore-not-found -o jsonpath='{.metadata.name}')" \
      || die "could not verify Secret '$KARGO_ADMIN_SECRET' after creation failed"
    [[ -n "$existing_name" ]] \
      || die "could not create Kargo admin Secret '$KARGO_ADMIN_SECRET'"
    validate_kargo_admin_secret
    log "Kargo admin Secret was created concurrently; preserving its credentials"
    return
  fi

  validate_kargo_admin_secret
  printf '\nKargo admin password (save it securely; shown only once): %s\n\n' "$password"
  unset password password_hash token_signing_key
  log "created Kargo admin Secret '$KARGO_ADMIN_SECRET' in namespace '$KARGO_NAMESPACE'"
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

  ensure_kargo_admin_secret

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