#!/usr/bin/env bash
# Tear down local Quay (containers, data, config) and Auth0 quay-local app/API.
#
# Prerequisites:
#   - podman (default: sudo podman)
#   - auth0 CLI + jq for Auth0 cleanup (skip with --skip-auth0)
#
# Usage:
#   ./cleanup-quay.sh -y
#   ./cleanup-quay.sh --skip-auth0 -y
#   ./cleanup-quay.sh --dry-run

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUAY_DIR="${QUAY_DIR:-$SCRIPT_DIR}"
CONFIG_DIR="${CONFIG_DIR:-$QUAY_DIR/config}"
STORAGE_DIR="${STORAGE_DIR:-$QUAY_DIR/storage}"
POSTGRES_DIR="${POSTGRES_DIR:-$QUAY_DIR/postgres}"
CONFIG_FILE="${CONFIG_FILE:-$CONFIG_DIR/config.yaml}"
WORK_DIR="${WORK_DIR:-$QUAY_DIR/.tmp}"

CONTAINER_CMD="${CONTAINER_CMD:-sudo podman}"
NETWORK_NAME="${NETWORK_NAME:-quay-local}"
POD_NAME="${POD_NAME:-quay-local}"

AUTH0_APP_NAME="${AUTH0_APP_NAME:-quay-local}"
AUTH0_API_NAME="${AUTH0_API_NAME:-quay-local-api}"
AUTH0_API_IDENTIFIER="${AUTH0_API_IDENTIFIER:-http://quay-local-api}"

CONTAINERS=(quay quay_config postgresql redis)

SKIP_AUTH0=false
ASSUME_YES=false
DRY_RUN=false

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Options:
  -y, --yes         Do not prompt for confirmation
  --skip-auth0      Remove local Quay only; leave Auth0 app/API in place
  --dry-run         Print actions without making changes
  -h, --help        Show this help
EOF
}

parse_args() {
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) ASSUME_YES=true ;;
      --skip-auth0) SKIP_AUTH0=true ;;
      --dry-run) DRY_RUN=true ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown argument: ${arg} (try --help)" ;;
    esac
  done
}

confirm() {
  if [[ "$ASSUME_YES" == true || "$DRY_RUN" == true ]]; then
    return 0
  fi

  cat <<EOF
This will remove:
  - podman containers: ${CONTAINERS[*]}
  - podman pod '${POD_NAME}' (if present)
  - podman network '${NETWORK_NAME}' (if unused after teardown)
  - ${CONFIG_FILE}
  - ${POSTGRES_DIR}/
  - ${STORAGE_DIR}/
  - ${WORK_DIR}/
EOF
  if [[ "$SKIP_AUTH0" == false ]]; then
    printf '  - Auth0 app "%s" and API "%s"\n' "$AUTH0_APP_NAME" "$AUTH0_API_IDENTIFIER"
  fi
  printf '\n'

  read -r -p "Continue? [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]] || die "Aborted"
}

run_or_print() {
  if [[ "$DRY_RUN" == true ]]; then
    log "[dry-run] $*"
  else
    log "$*"
    "$@"
  fi
}

remove_path() {
  local path=$1
  [[ -e "$path" ]] || return 0

  if [[ "$DRY_RUN" == true ]]; then
    log "[dry-run] remove ${path}"
    return 0
  fi

  log "Removing ${path}"
  if rm -rf "$path" 2>/dev/null; then
    return 0
  fi
  log "sudo rm -rf ${path}"
  sudo rm -rf "$path"
}

stop_containers() {
  log "Stopping and removing containers: ${CONTAINERS[*]}"
  for name in "${CONTAINERS[@]}"; do
    if [[ "$DRY_RUN" == true ]]; then
      log "[dry-run] ${CONTAINER_CMD} rm -f ${name}"
    else
      $CONTAINER_CMD rm -f "$name" >/dev/null 2>&1 || true
    fi
  done
}

remove_pod() {
  if [[ "$DRY_RUN" == true ]]; then
    log "[dry-run] ${CONTAINER_CMD} pod rm -f ${POD_NAME} (if exists)"
    return 0
  fi

  if $CONTAINER_CMD pod exists "$POD_NAME" >/dev/null 2>&1; then
    log "Removing pod '${POD_NAME}'"
    $CONTAINER_CMD pod rm -f "$POD_NAME" >/dev/null 2>&1 || true
  fi
}

remove_network() {
  if [[ "$DRY_RUN" == true ]]; then
    log "[dry-run] ${CONTAINER_CMD} network rm ${NETWORK_NAME} (if exists)"
    return 0
  fi

  if $CONTAINER_CMD network exists "$NETWORK_NAME" >/dev/null 2>&1; then
    log "Removing network '${NETWORK_NAME}'"
    $CONTAINER_CMD network rm "$NETWORK_NAME" >/dev/null 2>&1 \
      || log "Network '${NETWORK_NAME}' still in use; remove manually if needed"
  fi
}

delete_auth0_apps() {
  local client_ids

  client_ids="$(auth0 apps list --json \
    | jq -r --arg name "$AUTH0_APP_NAME" '.[] | select(.name==$name) | .client_id')"

  if [[ -z "$client_ids" ]]; then
    log "No Auth0 app named '${AUTH0_APP_NAME}'"
    return 0
  fi

  while IFS= read -r client_id; do
    [[ -n "$client_id" ]] || continue
    run_or_print auth0 apps delete "${client_id}" --force
  done <<< "$client_ids"
}

delete_auth0_apis() {
  local identifiers

  identifiers="$(auth0 apis list --json \
    | jq -r --arg id "$AUTH0_API_IDENTIFIER" --arg name "$AUTH0_API_NAME" \
      '.[] | select(.identifier==$id or .name==$name) | .identifier')"

  if [[ -z "$identifiers" ]]; then
    log "No Auth0 API matching '${AUTH0_API_NAME}' or '${AUTH0_API_IDENTIFIER}'"
    return 0
  fi

  while IFS= read -r identifier; do
    [[ -n "$identifier" ]] || continue
    run_or_print auth0 apis delete "${identifier}" --force
  done <<< "$identifiers"
}

cleanup_auth0() {
  command -v auth0 >/dev/null 2>&1 || die "auth0 CLI not found (install it or use --skip-auth0)"
  command -v jq >/dev/null 2>&1 || die "jq not found (install it or use --skip-auth0)"

  if [[ "$DRY_RUN" == false ]]; then
    auth0 tenants list >/dev/null 2>&1 \
      || die "Auth0 CLI is not logged in. Run: auth0 login (or use --skip-auth0)"
  fi

  log "Removing Auth0 resources"
  delete_auth0_apps
  delete_auth0_apis
}

cleanup_local() {
  stop_containers
  remove_pod
  remove_network
  remove_path "$CONFIG_FILE"
  remove_path "$POSTGRES_DIR"
  remove_path "$STORAGE_DIR"
  remove_path "$WORK_DIR"

  if [[ "$DRY_RUN" == true ]]; then
    log "[dry-run] mkdir -p ${CONFIG_DIR}"
  else
    log "Recreating empty ${CONFIG_DIR}/"
    mkdir -p "$CONFIG_DIR"
  fi
}

main() {
  parse_args "$@"
  confirm

  if [[ "$SKIP_AUTH0" == false ]]; then
    cleanup_auth0
  else
    log "Skipping Auth0 cleanup (--skip-auth0)"
  fi

  cleanup_local

  cat <<EOF

Cleanup complete.

To start fresh:
  ./setup-auth0.sh
  ./restart-quay.sh

EOF
}

main "$@"
