#!/usr/bin/env bash
# Create Auth0 app/API and render config/config.yaml from config-auth0-template.yaml.
#
# Prerequisites: auth0 CLI, jq, yq (mikefarah/yq), auth0 login
#
# Usage:
#   ./setup-auth0.sh
#   SUPER_USER=trevorjbox AUTH0_USER_EMAIL=trevorjbox@gmail.com ./setup-auth0.sh
#   ./setup-auth0.sh --skip-user --skip-api
#   ./setup-auth0.sh --config-only   # render config from env (CLIENT_ID, CLIENT_SECRET, AUTH0_DOMAIN)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${CONFIG_DIR:-$SCRIPT_DIR/config}"
TEMPLATE_FILE="${TEMPLATE_FILE:-$SCRIPT_DIR/config-auth0-template.yaml}"
CONFIG_FILE="${CONFIG_FILE:-$CONFIG_DIR/config.yaml}"
WORK_DIR="${WORK_DIR:-$SCRIPT_DIR/.tmp/auth0-setup}"

QUAY_URL="${QUAY_URL:-http://quay}"
AUTH0_APP_NAME="${AUTH0_APP_NAME:-quay-local}"
AUTH0_API_NAME="${AUTH0_API_NAME:-quay-local-api}"
AUTH0_API_IDENTIFIER="${AUTH0_API_IDENTIFIER:-http://quay-local-api}"
AUTH0_CONNECTION_NAME="${AUTH0_CONNECTION_NAME:-Username-Password-Authentication}"

POSTGRES_USER="${POSTGRES_USER:-user}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-pass}"
POSTGRES_HOST="${POSTGRES_HOST:-127.0.0.1}"
REDIS_HOST="${REDIS_HOST:-127.0.0.1}"
REDIS_PASSWORD="${REDIS_PASSWORD:-strongpassword}"

SUPER_USER="${SUPER_USER:-quayadmin}"
AUTH0_USER_NAME="${AUTH0_USER_NAME:-Quay Admin}"
AUTH0_USER_EMAIL="${AUTH0_USER_EMAIL:-}"
AUTH0_USER_PASSWORD="${AUTH0_USER_PASSWORD:-}"

SKIP_USER=false
SKIP_API=false
CONFIG_ONLY=false

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Options:
  --skip-user     Do not create an Auth0 database user
  --skip-api      Do not create Auth0 API or client grant
  --config-only   Skip Auth0 provisioning; render config from CLIENT_ID,
                  CLIENT_SECRET, and AUTH0_DOMAIN environment variables
  -h, --help      Show this help
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

parse_args() {
  for arg in "$@"; do
    case "$arg" in
      --skip-user) SKIP_USER=true ;;
      --skip-api) SKIP_API=true ;;
      --config-only) CONFIG_ONLY=true ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown argument: ${arg} (try --help)" ;;
    esac
  done
}

auth0_tenant_domain() {
  auth0 tenants list --json \
    | jq -r 'if type=="array" then (map(select(.active==true))[0].name // .[0].name) else .name end'
}

ensure_auth0_session() {
  auth0 tenants list >/dev/null 2>&1 \
    || die "Auth0 CLI is not logged in. Run: auth0 login"
}

ensure_auth0_scopes() {
  auth0 login --scopes "read:connections,update:connections,create:client_grants,read:users,create:users" \
    >/dev/null 2>&1 \
    || auth0 login --scopes "read:connections,update:connections,create:client_grants,read:users,create:users"
}

auth0_connection_id() {
  auth0 api get connections \
    | jq -r --arg name "$AUTH0_CONNECTION_NAME" '.[] | select(.name==$name) | .id'
}

delete_existing_auth0_app() {
  local client_ids

  client_ids="$(auth0 apps list --json \
    | jq -r --arg name "$AUTH0_APP_NAME" '.[] | select(.name==$name) | .client_id')"

  if [[ -z "$client_ids" ]]; then
    log "No existing Auth0 app named '${AUTH0_APP_NAME}'"
    return 0
  fi

  while IFS= read -r client_id; do
    [[ -n "$client_id" ]] || continue
    log "Deleting existing Auth0 app '${AUTH0_APP_NAME}' (${client_id})"
    auth0 apps delete "${client_id}" --force
  done <<< "$client_ids"
}

create_auth0_app() {
  local app_json="${WORK_DIR}/app.json"
  mkdir -p "$WORK_DIR"

  delete_existing_auth0_app

  log "Creating Auth0 app '${AUTH0_APP_NAME}'"
  auth0 apps create \
    --name "${AUTH0_APP_NAME}" \
    --description "Local Quay OIDC login" \
    --type regular \
    --callbacks "${QUAY_URL}/oauth2/auth0/callback,${QUAY_URL}/oauth2/auth0/callback/attach,${QUAY_URL}/oauth2/auth0/callback/cli" \
    --logout-urls "${QUAY_URL}" \
    --origins "${QUAY_URL}" \
    --web-origins "${QUAY_URL}" \
    --reveal-secrets \
    --json > "$app_json"

  CLIENT_ID="$(jq -r '.client_id' "$app_json")"
  CLIENT_SECRET="$(jq -r '.client_secret' "$app_json")"
  [[ -n "$CLIENT_ID" && "$CLIENT_ID" != null ]] || die "Failed to read CLIENT_ID"
  [[ -n "$CLIENT_SECRET" && "$CLIENT_SECRET" != null ]] || die "Failed to read CLIENT_SECRET"
}

delete_existing_auth0_api() {
  local identifiers

  identifiers="$(auth0 apis list --json \
    | jq -r --arg id "$AUTH0_API_IDENTIFIER" --arg name "$AUTH0_API_NAME" \
      '.[] | select(.identifier==$id or .name==$name) | .identifier')"

  if [[ -z "$identifiers" ]]; then
    log "No existing Auth0 API matching '${AUTH0_API_NAME}' or '${AUTH0_API_IDENTIFIER}'"
    return 0
  fi

  while IFS= read -r identifier; do
    [[ -n "$identifier" ]] || continue
    log "Deleting existing Auth0 API '${identifier}'"
    auth0 apis delete "${identifier}" --force
  done <<< "$identifiers"

  if auth0 apis list --json \
    | jq -e --arg id "$AUTH0_API_IDENTIFIER" --arg name "$AUTH0_API_NAME" \
      '.[] | select(.identifier==$id or .name==$name)' >/dev/null; then
    die "Auth0 API '${AUTH0_API_IDENTIFIER}' still exists after delete; re-run or remove it in the dashboard"
  fi
}

create_auth0_api() {
  local api_json="${WORK_DIR}/api.json"
  mkdir -p "$WORK_DIR"

  delete_existing_auth0_api

  log "Creating Auth0 API '${AUTH0_API_NAME}'"
  auth0 apis create \
    --name "${AUTH0_API_NAME}" \
    --identifier "${AUTH0_API_IDENTIFIER}" \
    --json > "$api_json"

  log "Authorizing app against API"
  auth0 api post client-grants \
    --data "{\"audience\":\"${AUTH0_API_IDENTIFIER}\",\"client_id\":\"${CLIENT_ID}\",\"scope\":[]}" >/dev/null \
    || log "Client grant may already exist; continuing"
}

enable_database_connection() {
  local connection_id payload

  connection_id="$(auth0_connection_id)"
  [[ -n "$connection_id" && "$connection_id" != null ]] \
    || die "Connection not found: ${AUTH0_CONNECTION_NAME}"

  log "Enabling app on connection '${AUTH0_CONNECTION_NAME}' (${connection_id})"
  payload="$(jq -nc --arg cid "$CLIENT_ID" '[{client_id: $cid, status: true}]')"
  auth0 api patch "connections/${connection_id}/clients" --data "${payload}" >/dev/null
}

create_auth0_user() {
  if [[ -z "$AUTH0_USER_EMAIL" ]]; then
    log "AUTH0_USER_EMAIL not set; skipping Auth0 user creation"
    log "Create a user in the Auth0 dashboard, or re-run with: AUTH0_USER_EMAIL=you@example.com ./setup-auth0.sh"
    return 0
  fi

  if [[ -z "$AUTH0_USER_PASSWORD" ]]; then
    AUTH0_USER_PASSWORD="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)"
    log "Generated AUTH0_USER_PASSWORD for ${AUTH0_USER_EMAIL}"
  fi

  if auth0 users search-by-email "${AUTH0_USER_EMAIL}" --json 2>/dev/null \
    | jq -e '.[0].user_id' >/dev/null; then
    log "Auth0 user '${AUTH0_USER_EMAIL}' already exists; skipping create"
    return 0
  fi

  log "Creating Auth0 user '${AUTH0_USER_EMAIL}'"
  auth0 users create \
    --name "${AUTH0_USER_NAME}" \
    --email "${AUTH0_USER_EMAIL}" \
    --password "${AUTH0_USER_PASSWORD}" \
    --connection-name "${AUTH0_CONNECTION_NAME}" \
    --json >/dev/null

  printf '\nAuth0 login for first Quay superuser:\n  email:    %s\n  password: %s\n\n' \
    "$AUTH0_USER_EMAIL" "$AUTH0_USER_PASSWORD"

  SUPER_USER="${AUTH0_USER_EMAIL%%@*}"
  log "SUPER_USER set to '${SUPER_USER}' (email prefix)"
}

generate_secret() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen
  else
    openssl rand -hex 16
  fi
}

ensure_config_dir() {
  mkdir -p "$CONFIG_DIR"
}

render_config() {
  [[ -f "$TEMPLATE_FILE" ]] || die "Template not found: ${TEMPLATE_FILE}"

  ensure_config_dir
  cp "$TEMPLATE_FILE" "$CONFIG_FILE"

  export CLIENT_ID CLIENT_SECRET OIDC_SERVER
  export DATABASE_SECRET_KEY SECRET_KEY
  export POSTGRES_USER POSTGRES_PASSWORD POSTGRES_HOST
  export REDIS_HOST REDIS_PASSWORD SUPER_USER

  OIDC_SERVER="https://${AUTH0_DOMAIN}/"
  DATABASE_SECRET_KEY="${DATABASE_SECRET_KEY:-$(generate_secret)}"
  SECRET_KEY="${SECRET_KEY:-$(generate_secret)}"

  log "Rendering ${CONFIG_FILE} from template"
  yq -i '
    .AUTH0_LOGIN_CONFIG.CLIENT_ID = strenv(CLIENT_ID) |
    .AUTH0_LOGIN_CONFIG.CLIENT_SECRET = strenv(CLIENT_SECRET) |
    .AUTH0_LOGIN_CONFIG.OIDC_SERVER = strenv(OIDC_SERVER) |
    .DATABASE_SECRET_KEY = strenv(DATABASE_SECRET_KEY) |
    .SECRET_KEY = strenv(SECRET_KEY) |
    .DB_URI = ("postgresql://" + strenv(POSTGRES_USER) + ":" + strenv(POSTGRES_PASSWORD) + "@" + strenv(POSTGRES_HOST) + "/quay") |
    .BUILDLOGS_REDIS.host = strenv(REDIS_HOST) |
    .BUILDLOGS_REDIS.password = strenv(REDIS_PASSWORD) |
    .USER_EVENTS_REDIS.host = strenv(REDIS_HOST) |
    .USER_EVENTS_REDIS.password = strenv(REDIS_PASSWORD) |
    .SUPER_USERS = [strenv(SUPER_USER)]
  ' "$CONFIG_FILE"

  log "Wrote ${CONFIG_FILE} (gitignored; do not commit)"
  log "restart-quay.sh will chown ${CONFIG_FILE} for the Quay container user before startup"
  yq '(.AUTH0_LOGIN_CONFIG | pick(["CLIENT_ID", "OIDC_SERVER", "SERVICE_NAME"])), .SUPER_USERS' "$CONFIG_FILE"
}

main() {
  parse_args "$@"

  require_cmd auth0
  require_cmd jq
  require_cmd yq
  [[ -f "$TEMPLATE_FILE" ]] || die "Missing template: ${TEMPLATE_FILE}"

  if [[ "$CONFIG_ONLY" == true ]]; then
    : "${CLIENT_ID:?Set CLIENT_ID when using --config-only}"
    : "${CLIENT_SECRET:?Set CLIENT_SECRET when using --config-only}"
    : "${AUTH0_DOMAIN:?Set AUTH0_DOMAIN when using --config-only}"
  else
    ensure_auth0_session
    ensure_auth0_scopes
    AUTH0_DOMAIN="$(auth0_tenant_domain)"
    [[ -n "$AUTH0_DOMAIN" && "$AUTH0_DOMAIN" != null ]] || die "Could not determine Auth0 tenant domain"

    create_auth0_app
    [[ "$SKIP_API" == false ]] && create_auth0_api
    enable_database_connection
    [[ "$SKIP_USER" == false ]] && create_auth0_user
  fi

  render_config

  cat <<EOF

Next steps:
  1. Ensure /etc/hosts has: 127.0.0.1 quay
  2. Start Quay: ./restart-quay.sh
  3. Open ${QUAY_URL} and sign in via Auth0

EOF
}

main "$@"
