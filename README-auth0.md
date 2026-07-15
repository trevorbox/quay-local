# Auth0 for local Quay

Configure Auth0 for Quay OIDC federated login with the [Auth0 CLI](https://auth0.com/docs/deploy-monitor/auth0-cli).

**Do not commit `config/config.yaml`** — it is generated locally and gitignored. The committed archetype is `config-auth0-template.yaml` at the repo root (no secrets). Scripts recreate `config/` when needed.

## Quick start (scripted)

```sh
auth0 login

export AUTH0_USER_EMAIL="trevorjbox@gmail.com"   # optional; email prefix becomes Quay username
export SUPER_USER="trevorjbox"                   # optional; defaults from email or quayadmin

./setup-auth0.sh
./restart-quay.sh
```

`setup-auth0.sh` will:

1. Delete any existing Auth0 app named `quay-local`, then create a fresh Regular Web Application with Quay callback URLs
2. Delete any existing Auth0 API (`quay-local-api` / `http://quay-local-api`), then create a fresh API and client grant (optional; skip with `--skip-api`)
3. Enable `Username-Password-Authentication` on the app
4. Create an Auth0 user when `AUTH0_USER_EMAIL` is set (skip with `--skip-user` or leave unset)
5. Create `config/` if missing and render `config/config.yaml` from `config-auth0-template.yaml` with Auth0 credentials and generated Quay secrets

### Script options

```sh
./setup-auth0.sh --skip-user          # no Auth0 user created
./setup-auth0.sh --skip-api           # no Auth0 API / client grant
./setup-auth0.sh --config-only        # render config only (requires CLIENT_ID, CLIENT_SECRET, AUTH0_DOMAIN)
```

### Environment variables

| Variable | Default | Purpose |
|----------|---------|---------|
| `QUAY_URL` | `http://quay` | Base URL; must match `SERVER_HOSTNAME` and Auth0 callbacks |
| `AUTH0_APP_NAME` | `quay-local` | Auth0 application name |
| `AUTH0_API_NAME` | `quay-local-api` | Auth0 API name |
| `AUTH0_API_IDENTIFIER` | `http://quay-local-api` | Auth0 API audience |
| `SUPER_USER` | `quayadmin` | Quay superuser username (overridden by email prefix if user is created) |
| `AUTH0_USER_EMAIL` | _(empty)_ | Auth0 database user email; if unset, user creation is skipped |
| `AUTH0_USER_PASSWORD` | _(generated)_ | Auth0 user password if not set |
| `REDIS_PASSWORD` | `strongpassword` | Local Redis password written into config |

Postgres/Redis host IPs in `config.yaml` are placeholders until `./restart-quay.sh` patches them.

## Cleanup

Remove local Quay containers/data/config and Auth0 app/API. `config/config.yaml` is removed; an empty `config/` directory is recreated for the next run.

```sh
./cleanup-quay.sh -y
./cleanup-quay.sh --skip-auth0 -y   # local only, keep Auth0 resources
./cleanup-quay.sh --dry-run         # preview actions
```

## Prerequisites

```sh
# Auth0 CLI: https://github.com/auth0/auth0-cli#installation
# jq and yq (mikefarah/yq):
#   sudo dnf install -y jq yq          # Fedora
#   brew install jq yq                 # macOS

auth0 login
auth0 tenants use   # pick your tenant if you have more than one
```

Confirm `/etc/hosts` contains:

```text
127.0.0.1   quay
```

If `config/config.yaml` was previously committed:

```sh
git rm --cached config/config.yaml
```

## Files

| File | Committed | Purpose |
|------|-----------|---------|
| `config-auth0-template.yaml` | yes | Secret-free Quay config archetype (repo root) |
| `setup-auth0.sh` | yes | Auth0 provisioning + config render |
| `restart-quay.sh` | yes | Start/stop local Quay stack |
| `cleanup-quay.sh` | yes | Teardown Auth0 app/API + local data |
| `config/config.yaml` | **no** (gitignored) | Generated runtime config with secrets |
| `.tmp/` | **no** (gitignored) | Auth0 setup JSON artifacts |

## Manual setup (alternative)

Step-by-step Auth0 CLI commands

Quay expects:

- App type: **Regular Web Application**
- Callbacks under `http://<SERVER_HOSTNAME>/oauth2/<SERVICE_NAME>/...`
- Scopes: `openid`, `email`, `profile`

This repo uses `SERVER_HOSTNAME: quay` on port **80** and `SERVICE_NAME: auth0`.

```sh
export QUAY_URL="http://quay"
export AUTH0_APP_NAME="quay-local"
export AUTH0_API_NAME="quay-local-api"
export AUTH0_API_IDENTIFIER="http://quay-local-api"

auth0 apps create \
  --name "${AUTH0_APP_NAME}" \
  --description "Local Quay OIDC login" \
  --type regular \
  --callbacks "${QUAY_URL}/oauth2/auth0/callback,${QUAY_URL}/oauth2/auth0/callback/attach,${QUAY_URL}/oauth2/auth0/callback/cli" \
  --logout-urls "${QUAY_URL}" \
  --origins "${QUAY_URL}" \
  --web-origins "${QUAY_URL}" \
  --reveal-secrets \
  --json > .tmp/auth0-quay-app.json

export CLIENT_ID="$(jq -r '.client_id' .tmp/auth0-quay-app.json)"
export CLIENT_SECRET="$(jq -r '.client_secret' .tmp/auth0-quay-app.json)"
export AUTH0_DOMAIN="$(auth0 tenants list --json | jq -r 'if type=="array" then (map(select(.active==true))[0].name // .[0].name) else .name end')"

auth0 apis create \
  --name "${AUTH0_API_NAME}" \
  --identifier "${AUTH0_API_IDENTIFIER}" \
  --json

auth0 login --scopes create:client_grants
auth0 api post client-grants --data "{\"audience\":\"${AUTH0_API_IDENTIFIER}\",\"client_id\":\"${CLIENT_ID}\",\"scope\":[]}"

export CONNECTION_ID="$(auth0 api get connections \
  | jq -r '.[] | select(.name=="Username-Password-Authentication") | .id')"
auth0 login --scopes update:connections,read:connections,create:client_grants
auth0 api patch "connections/${CONNECTION_ID}/clients" \
  --data "$(jq -nc --arg cid "${CLIENT_ID}" '[{client_id: $cid, status: true}]')"

./setup-auth0.sh --config-only
./restart-quay.sh
```

## Verify

```sh
auth0 apps show "${CLIENT_ID}" --reveal-secrets
curl -sS "https://${AUTH0_DOMAIN}/.well-known/openid-configuration" \
  | jq '{issuer, authorization_endpoint, token_endpoint}'
curl -sSI "http://quay/" | head -n 20
```

Then open `http://quay` and sign in with Auth0. First login creates the Quay user; if the username matches `SUPER_USERS`, that user is a superuser.

## Notes

- `FEATURE_DIRECT_LOGIN: false` — Auth0 is required for web UI login; registry CLI uses Quay application tokens or robots.
- Use port **80** (`-p 80:8080`) with `SERVER_HOSTNAME: quay` so callbacks stay on `http://quay/...`.
- Rotate `CLIENT_SECRET` in Auth0 if it is exposed.

Use `./cleanup-quay.sh -y` for full teardown (see [Cleanup](#cleanup) above).
