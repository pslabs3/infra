#!/usr/bin/env bash
# Manage the local k3d clusters.
#   control     Argo CD (hub) + Crossplane
#   staging     workload cluster
#   production  workload cluster
#
# Workload clusters publish their API server on the control network's gateway IP so that
# Argo CD pods on the control cluster can reach them, without exposing the API on the LAN.
set -euo pipefail

CLUSTERS=(control staging production)
WORKLOAD_CLUSTERS=(staging production)
CONTROL_NETWORK="k3d-control"

declare -A API_PORT=([control]=6550 [staging]=6551 [production]=6552)
declare -A HTTP_PORT=([staging]=8081 [production]=8082)
declare -A HTTPS_PORT=([staging]=8444 [production]=8445)

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

require() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is required but not installed"
  done
}

cluster_exists() { k3d cluster get "$1" >/dev/null 2>&1; }

is_known_cluster() {
  local c
  for c in "${CLUSTERS[@]}"; do [[ "$c" == "$1" ]] && return 0; done
  return 1
}

# IPv4 gateway of the control cluster's Docker network (reachable from its pods and the host).
control_gateway() {
  docker network inspect "$CONTROL_NETWORK" \
    -f '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' 2>/dev/null \
    | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n1 || true
}

# API server URL that Argo CD (running on control) uses to reach a workload cluster.
workload_api_server() {
  local gw
  gw="$(control_gateway)"
  [[ -n "$gw" ]] || die "network $CONTROL_NETWORK not found; create the control cluster first"
  echo "https://${gw}:${API_PORT[$1]}"
}

create_cluster() {
  local name="$1"
  if cluster_exists "$name"; then
    log "cluster '$name' already exists, skipping"
    return
  fi

  local args=(
    --servers 1
    --k3s-arg "--disable=traefik@server:*"
    --kubeconfig-update-default
    --kubeconfig-switch-context=false
    --wait
  )

  if [[ "$name" == "control" ]]; then
    args+=(--api-port "127.0.0.1:${API_PORT[control]}")
  else
    cluster_exists control || create_cluster control
    local gw
    gw="$(control_gateway)"
    [[ -n "$gw" ]] || die "could not determine gateway of $CONTROL_NETWORK"
    args+=(
      --api-port "${gw}:${API_PORT[$name]}"
      --k3s-arg "--tls-san=${gw}@server:*"
      -p "${HTTP_PORT[$name]}:80@loadbalancer"
      -p "${HTTPS_PORT[$name]}:443@loadbalancer"
    )
  fi

  log "creating cluster '$name'"
  k3d cluster create "$name" "${args[@]}"
}

delete_cluster() {
  local name="$1"
  if ! cluster_exists "$name"; then
    log "cluster '$name' does not exist, skipping"
    return
  fi
  if [[ "$name" == "control" ]]; then
    local w
    for w in "${WORKLOAD_CLUSTERS[@]}"; do
      if cluster_exists "$w"; then
        log "warning: '$w' publishes its API on $CONTROL_NETWORK; recreate it after recreating control"
      fi
    done
  fi
  log "deleting cluster '$name'"
  k3d cluster delete "$name"
}

status() {
  k3d cluster list
  echo
  local name
  for name in "${WORKLOAD_CLUSTERS[@]}"; do
    cluster_exists "$name" || continue
    printf '%-11s http://localhost:%s  https://localhost:%s  api(from control): %s\n' \
      "$name" "${HTTP_PORT[$name]}" "${HTTPS_PORT[$name]}" "$(workload_api_server "$name")"
  done
}

usage() {
  cat <<EOF
Usage: $(basename "$0") <create|delete|status> [cluster...]

Clusters: ${CLUSTERS[*]} | all (default)

Examples:
  $(basename "$0") create             # create control, staging and production
  $(basename "$0") create staging     # create only staging (control is created if missing)
  $(basename "$0") delete production
EOF
}

main() {
  require docker k3d kubectl
  local cmd="${1:-}"
  shift || true

  local targets=("$@")
  if [[ ${#targets[@]} -eq 0 || "${targets[0]}" == "all" ]]; then
    targets=("${CLUSTERS[@]}")
  fi
  local t
  for t in "${targets[@]}"; do
    is_known_cluster "$t" || die "unknown cluster '$t' (expected: ${CLUSTERS[*]})"
  done

  case "$cmd" in
    create)
      for t in "${targets[@]}"; do create_cluster "$t"; done
      ;;
    delete)
      # Delete workload clusters before control (they depend on its network).
      local ordered=()
      for t in "${targets[@]}"; do [[ "$t" != "control" ]] && ordered+=("$t"); done
      for t in "${targets[@]}"; do [[ "$t" == "control" ]] && ordered+=("$t"); done
      for t in "${ordered[@]}"; do delete_cluster "$t"; done
      ;;
    status) status ;;
    -h | --help | help | "") usage ;;
    *) usage; exit 1 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
