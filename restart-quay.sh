#!/usr/bin/env bash
# Re-instantiate the local Quay stack (postgresql, redis, quay) per README.md.
# By default, wipes persisted postgres and registry storage for a clean Quay instance.
# config/config.yaml is preserved (Auth0 settings, feature flags, etc.).
#
# Prerequisites:
#   - podman (README uses sudo podman; override with CONTAINER_CMD=podman if rootless)
#   - 127.0.0.1 quay in /etc/hosts
#
# Usage:
#   ./restart-quay.sh              # clean restart (wipes postgres + storage)
#   ./restart-quay.sh --keep-data  # restart containers only, keep DB and images
#   QUAY_DIR=/path/to/quay-data ./restart-quay.sh
#   QUAY_IMAGE=quay.io/projectquay/quay:v3.13.0 ./restart-quay.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUAY_DIR="${QUAY_DIR:-$SCRIPT_DIR}"
CONFIG_DIR="${CONFIG_DIR:-$QUAY_DIR/config}"
STORAGE_DIR="${STORAGE_DIR:-$QUAY_DIR/storage}"
POSTGRES_DIR="${POSTGRES_DIR:-$QUAY_DIR/postgres}"
CONFIG_FILE="${CONFIG_FILE:-$CONFIG_DIR/config.yaml}"

CONTAINER_CMD="${CONTAINER_CMD:-sudo podman}"
NETWORK_NAME="${NETWORK_NAME:-quay-local}"
KEEP_DATA=false

POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres:10.12}"
REDIS_IMAGE="${REDIS_IMAGE:-redis:5.0.7}"
QUAY_IMAGE="${QUAY_IMAGE:-quay.io/projectquay/quay:latest}"

POSTGRES_USER="${POSTGRES_USER:-user}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-pass}"
POSTGRES_DB="${POSTGRES_DB:-quay}"
REDIS_PASSWORD="${REDIS_PASSWORD:-strongpassword}"

QUAY_HTTP_PORT="${QUAY_HTTP_PORT:-80}"
QUAY_CONTAINER_PORT="${QUAY_CONTAINER_PORT:-8080}"

POSTGRES_UID="${POSTGRES_UID:-999}"
QUAY_STORAGE_UID="${QUAY_STORAGE_UID:-1001}"

CONTAINERS=(quay quay_config postgresql redis)
FRESH_VOLUMES=false

log() {
  printf '==> %s\n' "$*"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

run() {
  log "$*"
  "$@"
}

get_container_ip() {
  local name=$1
  local ip

  ip=$($CONTAINER_CMD inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name" 2>/dev/null || true)
  if [[ -z "$ip" ]]; then
    ip=$($CONTAINER_CMD inspect -f '{{.NetworkSettings.IPAddress}}' "$name" 2>/dev/null || true)
  fi

  [[ -n "$ip" ]] || die "Could not determine IP address for container '${name}'"
  printf '%s' "$ip"
}

ensure_dirs() {
  run mkdir -p "$CONFIG_DIR" "$STORAGE_DIR" "$POSTGRES_DIR"
  prepare_volume_permissions
}

prepare_volume_permissions() {
  # After a wipe, dirs are recreated owned by the host user. Container UIDs must own them.
  local postgres_empty storage_empty
  postgres_empty=false
  storage_empty=false

  if [[ ! -e "$POSTGRES_DIR" ]] || [[ -z "$(ls -A "$POSTGRES_DIR" 2>/dev/null || true)" ]]; then
    postgres_empty=true
  fi
  if [[ ! -e "$STORAGE_DIR" ]] || [[ -z "$(ls -A "$STORAGE_DIR" 2>/dev/null || true)" ]]; then
    storage_empty=true
  fi

  if [[ "$FRESH_VOLUMES" == true ]] || [[ "$postgres_empty" == true || "$storage_empty" == true ]]; then
    log "Setting volume ownership for container users (postgres=${POSTGRES_UID}, quay=${QUAY_STORAGE_UID})"
    if [[ "$postgres_empty" == true || "$FRESH_VOLUMES" == true ]]; then
      run sudo chown -R "${POSTGRES_UID}:${POSTGRES_UID}" "$POSTGRES_DIR"
      run sudo chmod 700 "$POSTGRES_DIR"
    fi
    if [[ "$storage_empty" == true || "$FRESH_VOLUMES" == true ]]; then
      run sudo chown -R "${QUAY_STORAGE_UID}:${QUAY_STORAGE_UID}" "$STORAGE_DIR"
    fi
  elif command -v setfacl >/dev/null 2>&1; then
    # Rootless podman fallback (README); postgres:10.12 uses UID 999, not 26.
    run setfacl -m "u:${POSTGRES_UID}:rwx" "$POSTGRES_DIR" 2>/dev/null || true
    run setfacl -m "u:${QUAY_STORAGE_UID}:rwx" "$STORAGE_DIR" 2>/dev/null || true
  fi
}

stop_existing() {
  log "Stopping and removing existing containers: ${CONTAINERS[*]}"
  for name in "${CONTAINERS[@]}"; do
    $CONTAINER_CMD rm -f "$name" >/dev/null 2>&1 || true
  done
}

remove_path() {
  local path=$1
  if [[ ! -e "$path" ]]; then
    return 0
  fi

  log "Removing ${path}"
  if rm -rf "$path" 2>/dev/null; then
    return 0
  fi

  # Volumes created by sudo podman are root-owned on the host.
  run sudo rm -rf "$path"
}

wipe_persisted_data() {
  log "Wiping persisted Quay data (database + registry blobs)"
  remove_path "$POSTGRES_DIR"
  remove_path "$STORAGE_DIR"
  FRESH_VOLUMES=true

  if [[ -d "$CONFIG_DIR" ]]; then
    log "Removing ConfigTool artifacts in ${CONFIG_DIR}"
    rm -f "$CONFIG_DIR"/quay-config.tar.gz "$CONFIG_DIR"/*.tar.gz 2>/dev/null || true
  fi
}

parse_args() {
  for arg in "$@"; do
    case "$arg" in
      --keep-data)
        KEEP_DATA=true
        ;;
      -h|--help)
        sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
      *)
        die "Unknown argument: ${arg} (try --help)"
        ;;
    esac
  done
}

ensure_network() {
  if ! $CONTAINER_CMD network exists "$NETWORK_NAME" >/dev/null 2>&1; then
    run $CONTAINER_CMD network create "$NETWORK_NAME"
  fi
}

wait_for_postgres() {
  log "Waiting for PostgreSQL to accept connections"
  for _ in $(seq 1 90); do
    if $CONTAINER_CMD exec postgresql pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
      return 0
    fi

    if ! $CONTAINER_CMD ps --filter name=^postgresql$ --format '{{.Names}}' | grep -qx postgresql; then
      log "PostgreSQL container exited. Recent logs:"
      $CONTAINER_CMD logs postgresql 2>&1 | tail -40 || true
      die "PostgreSQL container is not running"
    fi

    sleep 1
  done

  log "PostgreSQL logs:"
  $CONTAINER_CMD logs postgresql 2>&1 | tail -40 || true
  die "PostgreSQL did not become ready in time"
}

start_postgres() {
  run $CONTAINER_CMD run -d --rm \
    --name postgresql \
    --network "$NETWORK_NAME" \
    -e "POSTGRES_USER=${POSTGRES_USER}" \
    -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
    -e "POSTGRES_DB=${POSTGRES_DB}" \
    -p 5432:5432 \
    -v "${POSTGRES_DIR}:/var/lib/postgresql/data:Z" \
    "$POSTGRES_IMAGE"

  wait_for_postgres

  run $CONTAINER_CMD exec postgresql /bin/bash -c \
    'echo "CREATE EXTENSION IF NOT EXISTS pg_trgm" | psql -d '"${POSTGRES_DB}"' -U '"${POSTGRES_USER}"''
}

start_redis() {
  run $CONTAINER_CMD run -d --rm \
    --name redis \
    --network "$NETWORK_NAME" \
    -p 6379:6379 \
    "$REDIS_IMAGE" \
    --requirepass "$REDIS_PASSWORD"
}

update_config_ips() {
  [[ -f "$CONFIG_FILE" ]] || die "Config file not found: ${CONFIG_FILE}"

  local postgres_ip redis_ip
  postgres_ip="$(get_container_ip postgresql)"
  redis_ip="$(get_container_ip redis)"

  log "Updating ${CONFIG_FILE} with postgres=${postgres_ip}, redis=${redis_ip}"

  POSTGRES_IP="$postgres_ip" \
  REDIS_IP="$redis_ip" \
  POSTGRES_USER="$POSTGRES_USER" \
  POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
  POSTGRES_DB="$POSTGRES_DB" \
  yq -i '
    .DB_URI = ("postgresql://" + strenv(POSTGRES_USER) + ":" + strenv(POSTGRES_PASSWORD) + "@" + strenv(POSTGRES_IP) + "/quay") |
    .BUILDLOGS_REDIS.host = strenv(REDIS_IP) |
    .USER_EVENTS_REDIS.host = strenv(REDIS_IP)
  ' "$CONFIG_FILE"
}

wait_for_quay() {
  log "Waiting for Quay to stay running"
  for _ in $(seq 1 30); do
    if $CONTAINER_CMD ps --filter name=^quay$ --format '{{.Names}}' | grep -qx quay; then
      if curl -fsS "http://127.0.0.1:${QUAY_HTTP_PORT}/" >/dev/null 2>&1 \
        || curl -fsS "http://127.0.0.1:${QUAY_HTTP_PORT}/signin" >/dev/null 2>&1; then
        return 0
      fi
    else
      log "Quay container exited. Recent logs:"
      $CONTAINER_CMD logs quay 2>&1 | tail -60 || true
      die "Quay container is not running (check logs above; common causes: port ${QUAY_HTTP_PORT} in use, bad config, or DB not ready)"
    fi
    sleep 2
  done

  log "Quay logs:"
  $CONTAINER_CMD logs quay 2>&1 | tail -60 || true
  die "Quay did not become reachable on port ${QUAY_HTTP_PORT} in time"
}

prepare_config_permissions() {
  run mkdir -p "$CONFIG_DIR"
  [[ -f "$CONFIG_FILE" ]] || return 0

  log "Setting ${CONFIG_FILE} ownership for Quay container user (${QUAY_STORAGE_UID})"
  run sudo chown "${QUAY_STORAGE_UID}:${QUAY_STORAGE_UID}" "$CONFIG_FILE"
  run sudo chmod 644 "$CONFIG_FILE"
}

start_quay() {
  prepare_config_permissions

  run $CONTAINER_CMD run -d \
    --name quay \
    --network "$NETWORK_NAME" \
    --privileged=true \
    -p "${QUAY_HTTP_PORT}:${QUAY_CONTAINER_PORT}" \
    -v "${CONFIG_DIR}:/conf/stack:Z" \
    -v "${STORAGE_DIR}:/datastorage:Z" \
    "$QUAY_IMAGE"

  wait_for_quay
}

print_status() {
  local quay_url="http://quay"
  if [[ "$QUAY_HTTP_PORT" != "80" ]]; then
    quay_url="http://quay:${QUAY_HTTP_PORT}"
  fi

  $CONTAINER_CMD ps --filter name=^quay$ --format '{{.Names}}' | grep -qx quay \
    || die "Quay is not running"

  cat <<EOF

Quay stack is running.

  URL:      ${quay_url}
  Quay:     $($CONTAINER_CMD ps --filter name=^quay$ --format '{{.Status}}')
  Postgres: $(get_container_ip postgresql)
  Redis:    $(get_container_ip redis)

Test locally (not quay.io):
  curl -I ${quay_url}/

Logs:
  ${CONTAINER_CMD} logs -f quay

EOF
}

main() {
  parse_args "$@"

  require_cmd yq
  [[ -f "$CONFIG_FILE" ]] || die "Missing ${CONFIG_FILE}. Run ./setup-auth0.sh or ConfigTool setup first."

  stop_existing
  if [[ "$KEEP_DATA" == false ]]; then
    wipe_persisted_data
  else
    log "Keeping persisted data (--keep-data)"
  fi
  ensure_dirs
  ensure_network
  start_postgres
  start_redis
  update_config_ips
  start_quay
  print_status
}

main "$@"
