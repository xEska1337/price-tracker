#!/usr/bin/env bash
# PriceTrack — one-command Azure deployment.
#
# Creates/updates the infrastructure in infra/main.bicep, builds the Docker image in Azure
# Container Registry (ACR Tasks; if ACR Tasks is blocked on the subscription — e.g.
# TasksOperationsNotAllowed — it falls back to a local Docker build + push when Docker is
# available), points the Container App at it, and waits for /api/health.
#
#   ./scripts/azure-deploy.sh --location swedencentral
#
# Re-running is safe: generated secrets are persisted in .azure-deploy.env (gitignored,
# chmod 600) so the PostgreSQL password is never rotated by accident.
#
# See docs/azure-deployment.md for the manual Azure Portal walkthrough and prerequisites.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

STATE_FILE="${PRICETRACK_STATE_FILE:-$ROOT_DIR/.azure-deploy.env}"
DEFAULT_RESOURCE_GROUP="rg-pricetrack"
DEFAULT_LOCATION="swedencentral"
DEFAULT_PREFIX="pricetrack"
DEFAULT_DEPLOYMENT="pricetrack-infra"

# CLI options (empty = not supplied on the command line)
CLI_RESOURCE_GROUP=""
CLI_LOCATION=""
CLI_PREFIX=""
CLI_DEPLOYMENT=""
CLI_ADMIN_PASSWORD=""
CLI_PG_PASSWORD=""
CLI_SECRET_KEY=""
CLI_TAG=""
MODE="full"            # full | infra-only | image-only
SKIP_HEALTH=0
HEALTH_TIMEOUT_SECONDS="${HEALTH_TIMEOUT_SECONDS:-480}"

usage() {
  cat <<'EOF'
Deploy PriceTrack to Azure.

Usage:
  ./scripts/azure-deploy.sh [options]

Options:
  -g, --resource-group NAME   Resource group (default: rg-pricetrack, or from state/env)
  -l, --location NAME         Azure region for new resources (default: swedencentral,
                              or the existing resource group's location)
      --prefix NAME           Resource name prefix, lowercase letters/digits, 3-20 chars
                              (default: pricetrack). ACR/Postgres names get a unique suffix.
      --deployment NAME       ARM deployment name (default: pricetrack-infra)
      --admin-password VALUE  PriceTrack UI password. Generated and saved if omitted.
      --pg-password VALUE     PostgreSQL admin password. Generated and saved if omitted.
                              Must match the existing password when redeploying existing infra.
      --secret-key VALUE      Session-cookie signing secret. Generated and saved if omitted.
      --tag TAG               Image tag (default: UTC timestamp).
      --image-only            Build/push a new image and update the Container App; do not
                              redeploy the Bicep infrastructure.
      --infra-only            Deploy/update Bicep only; skip image build and app update.
      --skip-health           Do not wait for /api/health after updating the app.
  -h, --help                  Show this help.

Environment overrides (CLI flags win):
  AZURE_RESOURCE_GROUP, AZURE_LOCATION, AZURE_PREFIX, AZURE_DEPLOYMENT,
  ADMIN_PASSWORD, PG_PASSWORD, SECRET_KEY, IMAGE_TAG, HEALTH_TIMEOUT_SECONDS,
  PRICETRACK_STATE_FILE

Prerequisites:
  az (Azure CLI, logged in: `az login`), python3, curl. Normally no local Docker is
  needed — the image is built by ACR Tasks (`az acr build`). If ACR Tasks is blocked on
  your subscription (e.g. TasksOperationsNotAllowed), the script retries with a local
  Docker build + push, so Docker must then be installed and running. The deploying
  identity needs Contributor on the resource group plus Owner or User Access
  Administrator to create the ACR pull role assignment.

Secrets are stored in .azure-deploy.env (chmod 600, gitignored). Do not commit it.
EOF
}

die() {
  printf '\nError: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

warn() {
  printf 'Warning: %s\n' "$*" >&2
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command '$1' was not found in PATH."
}

cleanup() {
  if [[ -n "${PARAMS_FILE:-}" && -f "$PARAMS_FILE" ]]; then
    rm -f "$PARAMS_FILE"
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------- argument parsing
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -g|--resource-group)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_RESOURCE_GROUP="$2"
      shift 2
      ;;
    -l|--location)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_LOCATION="$2"
      shift 2
      ;;
    --prefix)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_PREFIX="$2"
      shift 2
      ;;
    --deployment)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_DEPLOYMENT="$2"
      shift 2
      ;;
    --admin-password)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_ADMIN_PASSWORD="$2"
      shift 2
      ;;
    --pg-password)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_PG_PASSWORD="$2"
      shift 2
      ;;
    --secret-key)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_SECRET_KEY="$2"
      shift 2
      ;;
    --tag)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      CLI_TAG="$2"
      shift 2
      ;;
    --image-only)
      [[ "$MODE" == "full" ]] || die "Only one of --image-only / --infra-only may be used"
      MODE="image-only"
      shift
      ;;
    --infra-only)
      [[ "$MODE" == "full" ]] || die "Only one of --image-only / --infra-only may be used"
      MODE="infra-only"
      shift
      ;;
    --skip-health)
      SKIP_HEALTH=1
      shift
      ;;
    *)
      die "Unknown option: $1 (try --help)"
      ;;
  esac
done

# ---------------------------------------------------------------- load saved state
STATE_LOADED=0
if [[ -f "$STATE_FILE" ]]; then
  # The state file is written with `printf %q` and only contains assignments to PT_* vars.
  set +u
  # shellcheck disable=SC1090,SC1091
  source "$STATE_FILE"
  set -u
  STATE_LOADED=1
  info "Loaded saved deployment state from $STATE_FILE"
fi

# CLI > environment > saved state > defaults
RESOURCE_GROUP="${CLI_RESOURCE_GROUP:-${AZURE_RESOURCE_GROUP:-${PT_RESOURCE_GROUP:-$DEFAULT_RESOURCE_GROUP}}}"
LOCATION="${CLI_LOCATION:-${AZURE_LOCATION:-${PT_LOCATION:-}}}"
PREFIX="${CLI_PREFIX:-${AZURE_PREFIX:-${PT_PREFIX:-$DEFAULT_PREFIX}}}"
DEPLOYMENT="${CLI_DEPLOYMENT:-${AZURE_DEPLOYMENT:-${PT_DEPLOYMENT:-$DEFAULT_DEPLOYMENT}}}"

if [[ -n "$CLI_ADMIN_PASSWORD" ]]; then
  ADMIN_PASSWORD="$CLI_ADMIN_PASSWORD"
elif [[ -n "${ADMIN_PASSWORD:-}" ]]; then
  ADMIN_PASSWORD="$ADMIN_PASSWORD"
else
  ADMIN_PASSWORD="${PT_ADMIN_PASSWORD:-}"
fi
if [[ -n "$CLI_PG_PASSWORD" ]]; then
  PG_PASSWORD="$CLI_PG_PASSWORD"
elif [[ -n "${PG_PASSWORD:-}" ]]; then
  PG_PASSWORD="$PG_PASSWORD"
else
  PG_PASSWORD="${PT_PG_PASSWORD:-}"
fi
if [[ -n "$CLI_SECRET_KEY" ]]; then
  SECRET_KEY="$CLI_SECRET_KEY"
elif [[ -n "${SECRET_KEY:-}" ]]; then
  SECRET_KEY="$SECRET_KEY"
else
  SECRET_KEY="${PT_SECRET_KEY:-}"
fi
TAG="${CLI_TAG:-${IMAGE_TAG:-}}"

ADMIN_PASSWORD_IS_NEW=0

# ---------------------------------------------------------------- helpers
gen_secret() {
  python3 -c 'import secrets, sys; print(secrets.token_hex(int(sys.argv[1])))' "$1"
}

gen_pg_password() {
  # 28 chars, includes upper/lower/digit/special to satisfy Azure PostgreSQL complexity rules.
  python3 -c 'import secrets; print("Aa1!" + secrets.token_hex(12))'
}

validate_pg_password() {
  local p="$1" categories=0
  (( ${#p} >= 8 && ${#p} <= 128 )) || die "PG_PASSWORD/PG_PASSWORD env must be 8-128 characters."
  [[ "$p" =~ [A-Z] ]] && categories=$((categories + 1))
  [[ "$p" =~ [a-z] ]] && categories=$((categories + 1))
  [[ "$p" =~ [0-9] ]] && categories=$((categories + 1))
  [[ "$p" =~ [^A-Za-z0-9] ]] && categories=$((categories + 1))
  (( categories >= 3 )) || die "PG_PASSWORD must contain at least three of: uppercase, lowercase, digit, special character."
}

# Parse one value out of `az deployment group show ... --query properties.outputs -o json`.
output_value() {
  python3 -c '
import json, sys
data = json.load(sys.stdin)
value = data.get(sys.argv[1], {}).get("value", "")
print(value if value is not None else "")
' "$1"
}

ensure_bicep() {
  if ! az bicep version >/dev/null 2>&1; then
    info "Bicep CLI is not installed; installing it with 'az bicep install'..."
    az bicep install >/dev/null || die "Could not install the Bicep CLI. Run 'az bicep install' manually, then retry."
  fi
}

ensure_provider() {
  local namespace="$1" state
  state="$(az provider show --namespace "$namespace" --query registrationState -o tsv 2>/dev/null || true)"
  if [[ "$state" != "Registered" ]]; then
    info "Registering Azure resource provider $namespace (this can take a minute)..."
    az provider register --namespace "$namespace" --wait -o none || die "Could not register resource provider $namespace. Ask your Azure administrator or run 'az provider register -n $namespace'."
  fi
}

fetch_outputs() {
  local json
  if ! json="$(az deployment group show -g "$RESOURCE_GROUP" -n "$DEPLOYMENT" --query properties.outputs -o json 2>/dev/null)"; then
    return 1
  fi
  [[ -n "$json" && "$json" != "null" ]] || return 1
  OUTPUTS_JSON="$json"
  return 0
}

apply_outputs() {
  ACR_NAME="$(printf '%s' "$OUTPUTS_JSON" | output_value acrName)"
  ACR_LOGIN_SERVER="$(printf '%s' "$OUTPUTS_JSON" | output_value acrLoginServer)"
  APP_NAME="$(printf '%s' "$OUTPUTS_JSON" | output_value appName)"
  APP_URL="$(printf '%s' "$OUTPUTS_JSON" | output_value appUrl)"
  if [[ -z "${LOCATION:-}" ]]; then
    LOCATION="$(printf '%s' "$OUTPUTS_JSON" | output_value location)"
  fi
}

write_state() {
  local tmp="${STATE_FILE}.tmp.$$"
  umask 077
  {
    printf '# PriceTrack Azure deployment state — contains secrets. Do not commit.\n'
    printf '# Created/updated: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'PT_RESOURCE_GROUP=%q\n' "$RESOURCE_GROUP"
    printf 'PT_LOCATION=%q\n' "$LOCATION"
    printf 'PT_PREFIX=%q\n' "$PREFIX"
    printf 'PT_DEPLOYMENT=%q\n' "$DEPLOYMENT"
    printf 'PT_ACR_NAME=%q\n' "${ACR_NAME:-}"
    printf 'PT_ACR_LOGIN_SERVER=%q\n' "${ACR_LOGIN_SERVER:-}"
    printf 'PT_APP_NAME=%q\n' "${APP_NAME:-}"
    printf 'PT_APP_URL=%q\n' "${APP_URL:-}"
    printf 'PT_ADMIN_PASSWORD=%q\n' "$ADMIN_PASSWORD"
    printf 'PT_PG_PASSWORD=%q\n' "$PG_PASSWORD"
    printf 'PT_SECRET_KEY=%q\n' "$SECRET_KEY"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE_FILE"
  info "Saved deployment state (including secrets) to $STATE_FILE (mode 600, gitignored)"
}

# Build the image and set IMAGE. Prefers ACR Tasks; falls back to local Docker build + push when
# ACR Tasks is not permitted on the subscription (e.g. TasksOperationsNotAllowed). Requires
# ACR_NAME + ACR_LOGIN_SERVER.
build_image() {
  local tag="$1"
  [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "Invalid image tag '$tag'."
  IMAGE="${ACR_LOGIN_SERVER}/pricetrack:${tag}"
  info "Building image pricetrack:$tag in ACR '$ACR_NAME' via ACR Tasks (first build includes Chromium and can take 5-10 min)..."
  if (cd "$ROOT_DIR" && az acr build --registry "$ACR_NAME" --image "pricetrack:$tag" --file Dockerfile --target runtime-browser .); then
    info "Image pushed: $IMAGE"
    return 0
  fi

  warn "ACR Tasks build failed. This is often a subscription/registry restriction (for example TasksOperationsNotAllowed), not a Dockerfile problem."
  warn "Falling back to a local Docker build + push..."
  if ! command -v docker >/dev/null 2>&1; then
    die "ACR Tasks build failed and Docker is not installed, so the local fallback is unavailable. Install Docker (or use the manual build/push steps in docs/azure-deployment.md, B1.4) and retry."
  fi
  if ! docker info >/dev/null 2>&1; then
    die "ACR Tasks build failed and the Docker daemon is not reachable. Start Docker (e.g. 'sudo systemctl start docker'), or use the manual build/push steps in docs/azure-deployment.md (B1.4), then retry."
  fi
  if ! az acr login --name "$ACR_NAME"; then
    die "Could not log in to ACR '$ACR_NAME' for the local push. Check that your account can push (AcrPush; Owner/Contributor), or build/push manually with the admin credentials as described in docs/azure-deployment.md (B1.4)."
  fi
  info "Building locally with Docker (Dockerfile, target runtime-browser)..."
  if ! (cd "$ROOT_DIR" && docker build --target runtime-browser -t "$IMAGE" . && docker push "$IMAGE"); then
    die "Local Docker build/push failed. Fix the error above (Dockerfile, disk space, Docker Hub rate limit, or ACR push permissions) and retry. See docs/azure-deployment.md (Troubleshooting)."
  fi
  info "Image pushed: $IMAGE"
}

wait_for_health() {
  if [[ -z "${APP_URL:-}" ]]; then
    local fqdn
    fqdn="$(az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" --query properties.configuration.ingress.fqdn -o tsv 2>/dev/null || true)"
    [[ -n "$fqdn" ]] || die "Could not determine the Container App URL."
    APP_URL="https://$fqdn"
  fi
  if [[ "$SKIP_HEALTH" == "1" ]]; then
    info "Skipping health check (--skip-health). App URL: $APP_URL"
    return 0
  fi

  local deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
  local body=""
  info "Waiting for $APP_URL/api/health (up to ${HEALTH_TIMEOUT_SECONDS}s; first image pull/start can take a few minutes)..."
  printf '    '
  while (( SECONDS < deadline )); do
    if body="$(curl -fsS --max-time 10 "$APP_URL/api/health" 2>/dev/null)"; then
      if printf '%s' "$body" | python3 -c 'import json, sys; d = json.load(sys.stdin); raise SystemExit(0 if d.get("status") == "ok" else 1)' 2>/dev/null; then
        printf '\n'
        info "Health check passed: $body"
        return 0
      fi
    fi
    printf '.'
    sleep 10
  done
  printf '\n'
  warn "Health check did not pass within ${HEALTH_TIMEOUT_SECONDS}s. Last response: ${body:-<none>}"
  warn "Inspect revisions:  az containerapp revision list -g '$RESOURCE_GROUP' -n '$APP_NAME' -o table"
  warn "Inspect app logs:   az containerapp logs show -g '$RESOURCE_GROUP' -n '$APP_NAME' --tail 100"
  warn "System logs:        az containerapp logs show -g '$RESOURCE_GROUP' -n '$APP_NAME' --type system --tail 100"
  return 1
}

print_summary() {
  printf '\n'
  printf 'PriceTrack deployment summary\n'
  printf '  App URL:        %s\n' "${APP_URL:-<unknown>}"
  printf '  Resource group: %s (%s)\n' "$RESOURCE_GROUP" "${LOCATION:-?}"
  printf '  Container App:  %s\n' "${APP_NAME:-?}"
  printf '  Registry:       %s\n' "${ACR_LOGIN_SERVER:-?}"
  if [[ -f "$STATE_FILE" ]]; then
    printf '  State file:     %s (contains secrets; chmod 600)\n' "$STATE_FILE"
  else
    printf '  State file:     not present (infrastructure was deployed outside this script)\n'
  fi
  if [[ "$ADMIN_PASSWORD_IS_NEW" == "1" ]]; then
    printf '  UI password:    %s  (generated; saved in the state file)\n' "$ADMIN_PASSWORD"
  elif [[ -f "$STATE_FILE" ]]; then
    printf '  UI password:    see PT_ADMIN_PASSWORD in %s\n' "$STATE_FILE"
  elif [[ -n "${ADMIN_PASSWORD:-}" ]]; then
    printf '  UI password:    the ADMIN_PASSWORD you supplied\n'
  else
    printf '  UI password:    the password set when the infrastructure was deployed (not stored here)\n'
  fi
  printf '\nNext steps:\n'
  printf '  - Open the App URL and sign in. Add a product URL to verify scraping.\n'
  printf '  - health: curl -fsS %s/api/health\n' "${APP_URL:-<app-url>}"
  printf '  - redeploy only the image after code changes: ./scripts/azure-deploy.sh --image-only\n'
  printf '  - continuous deploy from GitHub: see docs/azure-deployment.md (GitHub Actions section).\n'
}

# ---------------------------------------------------------------- preflight
require_cmd az
require_cmd python3
require_cmd curl

[[ -n "$RESOURCE_GROUP" ]] || die "Resource group name must not be empty."
[[ -n "$DEPLOYMENT" ]] || die "Deployment name must not be empty."
[[ "$PREFIX" =~ ^[a-z0-9]{3,20}$ ]] || die "Prefix '$PREFIX' must be 3-20 lowercase letters/digits."
[[ "$HEALTH_TIMEOUT_SECONDS" =~ ^[0-9]+$ ]] || die "HEALTH_TIMEOUT_SECONDS must be an integer."
(( HEALTH_TIMEOUT_SECONDS > 0 )) || HEALTH_TIMEOUT_SECONDS=480

if ! az account show >/dev/null 2>&1; then
  die "Not signed in to Azure. Run 'az login' (and 'az account set --subscription <id>' if you have several subscriptions), then re-run this script."
fi
SUBSCRIPTION_NAME="$(az account show --query name -o tsv)"
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
info "Azure subscription: $SUBSCRIPTION_NAME ($SUBSCRIPTION_ID)"
info "Mode: $MODE | resource group: $RESOURCE_GROUP | prefix: $PREFIX"

# ================================================================ image-only mode
if [[ "$MODE" == "image-only" ]]; then
  if ! fetch_outputs; then
    [[ -n "${PT_ACR_NAME:-}" && -n "${PT_APP_NAME:-}" ]] || die "No deployment '$DEPLOYMENT' found in resource group '$RESOURCE_GROUP' and no state file at $STATE_FILE. Deploy the infrastructure first."
    ACR_NAME="$PT_ACR_NAME"
    ACR_LOGIN_SERVER="${PT_ACR_LOGIN_SERVER:-${ACR_NAME}.azurecr.io}"
    APP_NAME="$PT_APP_NAME"
    APP_URL="${PT_APP_URL:-}"
  else
    apply_outputs
    [[ -n "$ACR_NAME" && -n "$ACR_LOGIN_SERVER" && -n "$APP_NAME" ]] || die "Deployment '$DEPLOYMENT' exists but its outputs are incomplete. Re-run without --image-only."
  fi
  if ! az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" >/dev/null 2>&1; then
    die "Container App '$APP_NAME' was not found in resource group '$RESOURCE_GROUP'. Deploy the infrastructure first."
  fi
  if [[ -z "${TAG:-}" ]]; then
    TAG="$(date -u +%Y%m%d%H%M%S)"
  fi
  build_image "$TAG"
  info "Updating Container App '$APP_NAME' to '$IMAGE'..."
  az containerapp update -g "$RESOURCE_GROUP" -n "$APP_NAME" --image "$IMAGE" -o none || die "Container App update failed."
  wait_for_health || die "The new revision did not become healthy."
  # Refresh the saved URL/name if state exists and outputs were unavailable.
  if [[ -z "${APP_URL:-}" ]]; then
    APP_URL="https://$(az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" --query properties.configuration.ingress.fqdn -o tsv 2>/dev/null || true)"
  fi
  print_summary
  exit 0
fi

# ================================================================ infrastructure + app
if [[ -z "$LOCATION" ]]; then
  if az group show -n "$RESOURCE_GROUP" >/dev/null 2>&1; then
    LOCATION="$(az group show -n "$RESOURCE_GROUP" --query location -o tsv)"
    info "Using the existing resource group's location: $LOCATION"
  else
    LOCATION="$DEFAULT_LOCATION"
    info "No --location supplied; using default region: $LOCATION"
  fi
fi

# A failing Bicep deploy because a provider is not registered is a common first-run problem.
ensure_provider Microsoft.App
ensure_provider Microsoft.DBforPostgreSQL
ensure_provider Microsoft.ContainerRegistry
ensure_provider Microsoft.OperationalInsights

if az group show -n "$RESOURCE_GROUP" >/dev/null 2>&1; then
  RG_LOCATION="$(az group show -n "$RESOURCE_GROUP" --query location -o tsv)"
  info "Using existing resource group '$RESOURCE_GROUP' (located in $RG_LOCATION; resources go to $LOCATION)"
else
  info "Creating resource group '$RESOURCE_GROUP' in $LOCATION..."
  az group create -n "$RESOURCE_GROUP" -l "$LOCATION" --tags project=pricetrack -o none || die "Could not create resource group '$RESOURCE_GROUP'."
fi

EXISTING_DEPLOYMENT=0
if az deployment group show -n "$DEPLOYMENT" -g "$RESOURCE_GROUP" >/dev/null 2>&1; then
  EXISTING_DEPLOYMENT=1
fi

# Refuse to silently rotate the DB/UI secrets of an existing deployment when the state file
# (the only place the generated secrets live) is missing.
if [[ "$EXISTING_DEPLOYMENT" == "1" && "$STATE_LOADED" == "0" ]]; then
  if [[ -z "$ADMIN_PASSWORD" || -z "$PG_PASSWORD" ]]; then
    die "A deployment named '$DEPLOYMENT' already exists in '$RESOURCE_GROUP', but no state file was found at '$STATE_FILE'. Refusing to generate new secrets (that would rotate the PostgreSQL password and break the app's DATABASE_URL). Re-run from the checkout that has the state file, or pass ADMIN_PASSWORD and PG_PASSWORD (matching the existing database password) via environment/flags. To only build and deploy a new image without touching infrastructure, use: ./scripts/azure-deploy.sh --image-only"
  fi
  warn "Existing deployment and no state file: using the ADMIN_PASSWORD/PG_PASSWORD you provided. If PG_PASSWORD is not the current database password, the app will lose database access."
fi

ADMIN_PASSWORD_IS_NEW=0
if [[ -z "$ADMIN_PASSWORD" ]]; then
  ADMIN_PASSWORD="$(gen_secret 24)"
  ADMIN_PASSWORD_IS_NEW=1
  info "Generated a PriceTrack UI password (it will be saved in $STATE_FILE)."
fi
if [[ -z "$PG_PASSWORD" ]]; then
  PG_PASSWORD="$(gen_pg_password)"
  info "Generated a PostgreSQL admin password (it will be saved in $STATE_FILE)."
fi
validate_pg_password "$PG_PASSWORD"
if [[ -z "$SECRET_KEY" ]]; then
  SECRET_KEY="$(gen_secret 32)"
fi

# Persist generated secrets BEFORE touching Azure. If the deployment fails partway through
# (e.g. missing roleAssignments/write at the ACR pull role assignment), the retry reuses the same
# PostgreSQL password instead of rotating it and leaving a half-configured server behind.
if [[ "$STATE_LOADED" == "0" ]]; then
  write_state
fi

# Keep the currently deployed application image when re-running Bicep, otherwise the template's
# placeholder would replace a working revision. The fresh image is applied after the build.
CURRENT_IMAGE="$(az containerapp show -g "$RESOURCE_GROUP" -n "${PREFIX}-app" --query 'properties.template.containers[0].image' -o tsv 2>/dev/null || true)"
IMAGE_FOR_BICEP=""
if [[ -n "$CURRENT_IMAGE" && "$CURRENT_IMAGE" != mcr.microsoft.com/azuredocs/containerapps-helloworld* ]]; then
  IMAGE_FOR_BICEP="$CURRENT_IMAGE"
fi

# Put secrets in a temporary parameters file instead of the process argument list.
PARAMS_FILE="$(mktemp "${TMPDIR:-/tmp}/pricetrack-params.XXXXXX")"
chmod 600 "$PARAMS_FILE"
python3 - "$PARAMS_FILE" "$LOCATION" "$PREFIX" "$ADMIN_PASSWORD" "$PG_PASSWORD" "$SECRET_KEY" "$IMAGE_FOR_BICEP" <<'PY'
import json
import sys

path, location, prefix, admin, pg, secret, image = sys.argv[1:8]
params = {
    "location": {"value": location},
    "namePrefix": {"value": prefix},
    "adminPassword": {"value": admin},
    "pgPassword": {"value": pg},
    "secretKey": {"value": secret},
    "containerImage": {"value": image},
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(params, fh)
PY

ensure_bicep

info "Deploying infra/main.bicep as '$DEPLOYMENT' (first run takes about 5-10 minutes)..."
if ! az deployment group create \
  -g "$RESOURCE_GROUP" \
  -n "$DEPLOYMENT" \
  -f "$ROOT_DIR/infra/main.bicep" \
  --parameters "@$PARAMS_FILE" \
  -o none; then
  printf '\n' >&2
  warn "Inspect the deployment error:"
  warn "  az deployment group show -g '$RESOURCE_GROUP' -n '$DEPLOYMENT' --query properties.error -o json"
  warn "If it mentions 'roleAssignments/write' or authorization, the deploying account needs Owner or User Access Administrator on '$RESOURCE_GROUP' (required to grant the Container App's managed identity AcrPull on the registry)."
  die "Infrastructure deployment failed."
fi
rm -f "$PARAMS_FILE"
PARAMS_FILE=""

if ! fetch_outputs; then
  die "Infrastructure deployment finished, but its outputs could not be read. Inspect: az deployment group show -g '$RESOURCE_GROUP' -n '$DEPLOYMENT' -o json"
fi
apply_outputs
[[ -n "$APP_URL" && -n "$ACR_NAME" && -n "$ACR_LOGIN_SERVER" && -n "$APP_NAME" ]] || die "Deployment outputs are incomplete; cannot continue."

# Persist state as soon as the infrastructure exists, so a failed image build never causes a
# later run to rotate the DB password.
write_state

# Changing secrets/admin password in Bicep does not create a new revision by itself. Refresh the
# revision with the existing image so --infra-only (and the window before the new image is ready)
# picks up the new secret values.
if [[ -n "$IMAGE_FOR_BICEP" ]]; then
  info "Refreshing the Container App revision so updated secrets/env values take effect..."
  if ! az containerapp update \
    -g "$RESOURCE_GROUP" \
    -n "$APP_NAME" \
    --image "$IMAGE_FOR_BICEP" \
    --revision-suffix "cfg$(date -u +%Y%m%d%H%M%S)-${RANDOM}" \
    -o none; then
    warn "Could not refresh the Container App revision. If you changed secrets, the running revision may still use the old values; retry with: az containerapp update -g '$RESOURCE_GROUP' -n '$APP_NAME' --image '$IMAGE_FOR_BICEP' --revision-suffix cfg$(date -u +%Y%m%d%H%M%S)-${RANDOM}"
  fi
fi

if [[ "$MODE" == "infra-only" ]]; then
  if [[ -z "$IMAGE_FOR_BICEP" ]]; then
    warn "No real image has been deployed yet: the Container App is still running the temporary hello-world placeholder."
    warn "Run './scripts/azure-deploy.sh --image-only' to build and deploy the PriceTrack image."
  else
    info "Infrastructure updated; existing image '$IMAGE_FOR_BICEP' kept. Use --image-only to deploy a new image."
    if ! wait_for_health; then
      die "Infrastructure was updated, but the refreshed revision did not become healthy. Inspect the logs above."
    fi
  fi
  print_summary
  exit 0
fi

if [[ -z "${TAG:-}" ]]; then
  TAG="$(date -u +%Y%m%d%H%M%S)"
fi
build_image "$TAG"

info "Updating Container App '$APP_NAME' to '$IMAGE'..."
if ! az containerapp update -g "$RESOURCE_GROUP" -n "$APP_NAME" --image "$IMAGE" -o none; then
  warn "Infrastructure is up and the image is in ACR, but updating the Container App failed. Retry with:"
  warn "  az containerapp update -g '$RESOURCE_GROUP' -n '$APP_NAME' --image '$IMAGE'"
  die "Container App update failed."
fi

if ! wait_for_health; then
  die "App was updated but did not become healthy. The infrastructure and image are ready; inspect the logs above, then retry with './scripts/azure-deploy.sh --image-only' (or 'az containerapp update --image ...')."
fi

print_summary
