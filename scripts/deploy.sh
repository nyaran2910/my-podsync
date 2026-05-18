#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -f "${ROOT_DIR}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/.env"
  set +a
fi

if [[ -f "${ROOT_DIR}/.env.local" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/.env.local"
  set +a
fi

log() {
  printf '[podsync-deploy] %s\n' "$*"
}

die() {
  printf '[podsync-deploy] ERROR: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

require_var() {
  local name="$1"
  [[ -n "${!name:-}" ]] || die "missing required variable: ${name}"
}

json_string() {
  jq -Rn --arg v "$1" '$v'
}

cf_api() {
  local method="$1"
  local path="$2"
  local data="${3:-}"
  local args=(-sS -X "$method" "https://api.cloudflare.com/client/v4${path}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    -H "Content-Type: application/json")

  if [[ -n "$data" ]]; then
    args+=(-d "$data")
  fi

  curl "${args[@]}"
}

cf_success() {
  jq -e '.success == true' >/dev/null
}

wrangler_cmd() {
  if has_cmd wrangler; then
    wrangler "$@"
  else
    npx --yes wrangler "$@"
  fi
}

discover_cloudflare_account_id() {
  if [[ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ]]; then
    return
  fi

  need_cmd npx
  CLOUDFLARE_ACCOUNT_ID="$(wrangler_cmd whoami --json | jq -r '.accounts[0].id // empty')"
  [[ -n "$CLOUDFLARE_ACCOUNT_ID" ]] || die "could not discover Cloudflare account ID from wrangler"
}

ensure_r2_bucket() {
  require_var CLOUDFLARE_ACCOUNT_ID
  require_var R2_BUCKET_NAME

  if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    log "Checking R2 bucket with wrangler: ${R2_BUCKET_NAME}"
    if wrangler_cmd r2 bucket info "$R2_BUCKET_NAME" >/dev/null 2>&1; then
      log "R2 bucket already exists: ${R2_BUCKET_NAME}"
      return
    fi

    log "Creating R2 bucket with wrangler: ${R2_BUCKET_NAME}"
    wrangler_cmd r2 bucket create "$R2_BUCKET_NAME"
    return
  fi

  local get_path="/accounts/${CLOUDFLARE_ACCOUNT_ID}/r2/buckets/${R2_BUCKET_NAME}"
  if cf_api GET "$get_path" | cf_success; then
    log "R2 bucket already exists: ${R2_BUCKET_NAME}"
    return
  fi

  log "Creating R2 bucket: ${R2_BUCKET_NAME}"
  local body
  body="$(jq -nc --arg name "$R2_BUCKET_NAME" '{name: $name}')"
  local response
  response="$(cf_api POST "/accounts/${CLOUDFLARE_ACCOUNT_ID}/r2/buckets" "$body")"
  if ! printf '%s' "$response" | cf_success; then
    printf '%s\n' "$response" | jq >&2
    die "failed to create R2 bucket"
  fi
}

attach_r2_custom_domain() {
  [[ -n "${R2_CUSTOM_DOMAIN:-}" ]] || return 0
  require_var CLOUDFLARE_ZONE_ID

  if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    log "Attaching R2 custom domain with wrangler: ${R2_CUSTOM_DOMAIN}"
    wrangler_cmd r2 bucket domain add "$R2_BUCKET_NAME" \
      --domain "$R2_CUSTOM_DOMAIN" \
      --zone-id "$CLOUDFLARE_ZONE_ID" \
      --force || true
    return
  fi

  log "Attaching R2 custom domain: ${R2_CUSTOM_DOMAIN}"
  local body response
  body="$(jq -nc \
    --arg domain "$R2_CUSTOM_DOMAIN" \
    --arg zoneId "$CLOUDFLARE_ZONE_ID" \
    '{domain: $domain, enabled: true, zoneId: $zoneId}')"
  response="$(cf_api POST "/accounts/${CLOUDFLARE_ACCOUNT_ID}/r2/buckets/${R2_BUCKET_NAME}/domains/custom" "$body")"
  if printf '%s' "$response" | cf_success; then
    return
  fi

  local get_response
  get_response="$(cf_api GET "/accounts/${CLOUDFLARE_ACCOUNT_ID}/r2/buckets/${R2_BUCKET_NAME}/domains/custom/${R2_CUSTOM_DOMAIN}")"
  if printf '%s' "$get_response" | cf_success; then
    log "R2 custom domain already attached: ${R2_CUSTOM_DOMAIN}"
    return
  fi

  printf '%s\n' "$response" | jq >&2
  die "failed to attach R2 custom domain"
}

enable_r2_managed_domain() {
  [[ "${R2_ENABLE_MANAGED_DOMAIN:-false}" == "true" ]] || return 0
  [[ -z "${R2_CUSTOM_DOMAIN:-}" ]] || return 0

  if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    log "Enabling public r2.dev URL with wrangler"
    wrangler_cmd r2 bucket dev-url enable "$R2_BUCKET_NAME" --force >/dev/null
    PODSYNC_PUBLIC_BASE_URL="$(wrangler_cmd r2 bucket dev-url get "$R2_BUCKET_NAME" | grep -Eo "https://[^'[:space:]]+\\.r2\\.dev" | head -1)"
    [[ -n "$PODSYNC_PUBLIC_BASE_URL" ]] || die "enabled r2.dev URL but could not parse the URL from wrangler output"
    return
  fi

  log "Enabling public r2.dev URL for bucket"
  local body response domain
  body='{"enabled":true}'
  response="$(cf_api PUT "/accounts/${CLOUDFLARE_ACCOUNT_ID}/r2/buckets/${R2_BUCKET_NAME}/domains/managed" "$body")"
  if ! printf '%s' "$response" | cf_success; then
    printf '%s\n' "$response" | jq >&2
    die "failed to enable R2 managed public domain"
  fi
  domain="$(printf '%s' "$response" | jq -r '.result.domain')"
  PODSYNC_PUBLIC_BASE_URL="https://${domain}"
}

append_prefix_if_needed() {
  local base="$1"
  local prefix="${R2_PREFIX:-}"
  prefix="${prefix#/}"
  prefix="${prefix%/}"
  if [[ -n "$prefix" ]]; then
    printf '%s/%s' "${base%/}" "$prefix"
  else
    printf '%s' "${base%/}"
  fi
}

resolve_public_base_url() {
  if [[ -n "${PODSYNC_PUBLIC_BASE_URL:-}" ]]; then
    PODSYNC_PUBLIC_BASE_URL="${PODSYNC_PUBLIC_BASE_URL%/}"
    return
  fi

  if [[ -n "${R2_CUSTOM_DOMAIN:-}" ]]; then
    PODSYNC_PUBLIC_BASE_URL="$(append_prefix_if_needed "https://${R2_CUSTOM_DOMAIN}")"
    return
  fi

  enable_r2_managed_domain
  if [[ -n "${PODSYNC_PUBLIC_BASE_URL:-}" ]]; then
    PODSYNC_PUBLIC_BASE_URL="$(append_prefix_if_needed "$PODSYNC_PUBLIC_BASE_URL")"
    return
  fi

  die "set PODSYNC_PUBLIC_BASE_URL, or set R2_CUSTOM_DOMAIN, or set R2_ENABLE_MANAGED_DOMAIN=true"
}

ensure_project_billing() {
  local billing_enabled
  billing_enabled="$(gcloud billing projects describe "$PROJECT_ID" \
    --format='value(billingEnabled)' 2>/dev/null || true)"

  if [[ "$billing_enabled" == "True" ]]; then
    return
  fi

  if [[ -n "${BILLING_ACCOUNT_ID:-}" ]]; then
    log "Linking project ${PROJECT_ID} to billing account ${BILLING_ACCOUNT_ID}"
    gcloud billing projects link "$PROJECT_ID" \
      --billing-account "$BILLING_ACCOUNT_ID" >/dev/null
    return
  fi

  die "billing is not enabled for ${PROJECT_ID}; set BILLING_ACCOUNT_ID to an open billing account"
}

ensure_youtube_api_key() {
  if [[ -n "${YOUTUBE_API_KEY:-}" ]]; then
    return
  fi

  local key_name existing
  log "Creating or reusing a YouTube Data API key"
  gcloud services enable \
    apikeys.googleapis.com \
    youtube.googleapis.com \
    --project "$PROJECT_ID" >/dev/null

  existing="$(gcloud services api-keys list \
    --project "$PROJECT_ID" \
    --format='json' | jq -r '.[] | select(.displayName=="PodSync YouTube Data API") | .name' | head -1)"

  if [[ -n "$existing" ]]; then
    key_name="$existing"
    log "Reusing existing API key: PodSync YouTube Data API"
  else
    gcloud services api-keys create \
      --project "$PROJECT_ID" \
      --display-name="PodSync YouTube Data API" \
      --api-target=service=youtube.googleapis.com >/dev/null
    key_name="$(gcloud services api-keys list \
      --project "$PROJECT_ID" \
      --format='json' | jq -r '.[] | select(.displayName=="PodSync YouTube Data API") | .name' | head -1)"
    log "Created API key: PodSync YouTube Data API"
  fi

  YOUTUBE_API_KEY="$(gcloud services api-keys get-key-string "$key_name" \
    --project "$PROJECT_ID" \
    --format='value(keyString)')"
  [[ -n "$YOUTUBE_API_KEY" ]] || die "failed to retrieve YouTube API key string"
}

ensure_secret() {
  local secret_name="$1"
  local secret_value="$2"
  local source_name="$3"

  if gcloud secrets describe "$secret_name" --project "$PROJECT_ID" >/dev/null 2>&1; then
    if [[ -n "$secret_value" ]]; then
      log "Adding new version for Secret Manager secret: ${secret_name}"
      printf '%s' "$secret_value" | gcloud secrets versions add "$secret_name" \
        --project "$PROJECT_ID" \
        --data-file=- >/dev/null
    else
      log "Using existing Secret Manager secret: ${secret_name}"
    fi
    return
  fi

  [[ -n "$secret_value" ]] || die "secret ${secret_name} does not exist and ${source_name} is empty"
  log "Creating Secret Manager secret: ${secret_name}"
  printf '%s' "$secret_value" | gcloud secrets create "$secret_name" \
    --project "$PROJECT_ID" \
    --replication-policy=automatic \
    --data-file=- >/dev/null
}

grant_secret_access() {
  local secret_name="$1"
  gcloud secrets add-iam-policy-binding "$secret_name" \
    --project "$PROJECT_ID" \
    --member "serviceAccount:${SA_EMAIL}" \
    --role "roles/secretmanager.secretAccessor" \
    --quiet >/dev/null
}

write_env_file() {
  local file="$1"
  : >"$file"
  {
    printf 'PODSYNC_FEED_ID: %s\n' "$(json_string "$PODSYNC_FEED_ID")"
    printf 'PODSYNC_FEED_URL: %s\n' "$(json_string "$PODSYNC_FEED_URL")"
    printf 'PODSYNC_PUBLIC_BASE_URL: %s\n' "$(json_string "$PODSYNC_PUBLIC_BASE_URL")"
    printf 'R2_ACCOUNT_ID: %s\n' "$(json_string "$CLOUDFLARE_ACCOUNT_ID")"
    printf 'R2_BUCKET_NAME: %s\n' "$(json_string "$R2_BUCKET_NAME")"
    printf 'R2_REGION: %s\n' "$(json_string "${R2_REGION:-auto}")"
    printf 'R2_PREFIX: %s\n' "$(json_string "${R2_PREFIX:-}")"
    printf 'PODSYNC_PAGE_SIZE: %s\n' "$(json_string "${PODSYNC_PAGE_SIZE:-20}")"
    printf 'PODSYNC_KEEP_LAST: %s\n' "$(json_string "${PODSYNC_KEEP_LAST:-${PODSYNC_PAGE_SIZE:-20}}")"
    printf 'PODSYNC_FORMAT: %s\n' "$(json_string "${PODSYNC_FORMAT:-audio}")"
    printf 'PODSYNC_QUALITY: %s\n' "$(json_string "${PODSYNC_QUALITY:-high}")"
    printf 'PODSYNC_PRIVATE_FEED: %s\n' "$(json_string "${PODSYNC_PRIVATE_FEED:-true}")"
    printf 'PODSYNC_YTDLP_SELF_UPDATE: %s\n' "$(json_string "${PODSYNC_YTDLP_SELF_UPDATE:-true}")"
    printf 'PODSYNC_DOWNLOAD_TIMEOUT_MINUTES: %s\n' "$(json_string "${PODSYNC_DOWNLOAD_TIMEOUT_MINUTES:-30}")"
    printf 'PODSYNC_CUSTOM_TITLE: %s\n' "$(json_string "${PODSYNC_CUSTOM_TITLE:-}")"
    printf 'PODSYNC_CUSTOM_DESCRIPTION: %s\n' "$(json_string "${PODSYNC_CUSTOM_DESCRIPTION:-}")"
    printf 'PODSYNC_CUSTOM_AUTHOR: %s\n' "$(json_string "${PODSYNC_CUSTOM_AUTHOR:-}")"
    printf 'PODSYNC_CUSTOM_COVER_ART: %s\n' "$(json_string "${PODSYNC_CUSTOM_COVER_ART:-}")"
    printf 'PODSYNC_CUSTOM_CATEGORY: %s\n' "$(json_string "${PODSYNC_CUSTOM_CATEGORY:-}")"
    printf 'PODSYNC_CUSTOM_LANG: %s\n' "$(json_string "${PODSYNC_CUSTOM_LANG:-ja}")"
    printf 'PODSYNC_OWNER_NAME: %s\n' "$(json_string "${PODSYNC_OWNER_NAME:-}")"
    printf 'PODSYNC_OWNER_EMAIL: %s\n' "$(json_string "${PODSYNC_OWNER_EMAIL:-}")"
    printf 'PODSYNC_CUSTOM_LINK: %s\n' "$(json_string "${PODSYNC_CUSTOM_LINK:-}")"
    printf 'PODSYNC_EXPLICIT: %s\n' "$(json_string "${PODSYNC_EXPLICIT:-false}")"
    printf 'PODSYNC_DEBUG: %s\n' "$(json_string "${PODSYNC_DEBUG:-false}")"
  } >>"$file"
}

main() {
  need_cmd gcloud
  need_cmd curl
  need_cmd jq

  : "${REGION:=asia-northeast1}"
  : "${ARTIFACT_REGISTRY_REPO:=podsync}"
  : "${IMAGE_NAME:=podsync-youtube}"
  : "${JOB_NAME:=podsync-youtube}"
  : "${SCHEDULER_JOB_NAME:=podsync-youtube-schedule}"
  : "${SERVICE_ACCOUNT_NAME:=podsync-runner}"
  : "${SCHEDULE:=0 */6 * * *}"
  : "${TIME_ZONE:=Asia/Tokyo}"
  : "${TASK_TIMEOUT:=3600s}"
  : "${EXECUTE_NOW:=true}"
  : "${YOUTUBE_API_KEY_SECRET:=podsync-youtube-api-key}"
  : "${R2_ACCESS_KEY_ID_SECRET:=podsync-r2-access-key-id}"
  : "${R2_SECRET_ACCESS_KEY_SECRET:=podsync-r2-secret-access-key}"
  : "${YOUTUBE_COOKIES_SECRET:=podsync-youtube-cookies-b64}"

  require_var PROJECT_ID
  require_var PODSYNC_FEED_ID
  require_var PODSYNC_FEED_URL

  discover_cloudflare_account_id
  require_var CLOUDFLARE_ACCOUNT_ID
  require_var R2_BUCKET_NAME

  gcloud config set project "$PROJECT_ID" >/dev/null
  ensure_project_billing

  ensure_r2_bucket
  attach_r2_custom_domain
  resolve_public_base_url

  log "Enabling required Google Cloud APIs"
  gcloud services enable \
    artifactregistry.googleapis.com \
    cloudbuild.googleapis.com \
    cloudscheduler.googleapis.com \
    iam.googleapis.com \
    run.googleapis.com \
    secretmanager.googleapis.com \
    --project "$PROJECT_ID" >/dev/null

  PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
  SA_EMAIL="${SERVICE_ACCOUNT_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

  if ! gcloud iam service-accounts describe "$SA_EMAIL" --project "$PROJECT_ID" >/dev/null 2>&1; then
    log "Creating service account: ${SA_EMAIL}"
    gcloud iam service-accounts create "$SERVICE_ACCOUNT_NAME" \
      --project "$PROJECT_ID" \
      --display-name "PodSync Cloud Run Job" >/dev/null
  fi

  ensure_youtube_api_key

  ensure_secret "$YOUTUBE_API_KEY_SECRET" "${YOUTUBE_API_KEY:-}" "YOUTUBE_API_KEY"
  ensure_secret "$R2_ACCESS_KEY_ID_SECRET" "${R2_ACCESS_KEY_ID:-}" "R2_ACCESS_KEY_ID"
  ensure_secret "$R2_SECRET_ACCESS_KEY_SECRET" "${R2_SECRET_ACCESS_KEY:-}" "R2_SECRET_ACCESS_KEY"

  if [[ -n "${YOUTUBE_COOKIES_FILE:-}" ]]; then
    [[ -f "$YOUTUBE_COOKIES_FILE" ]] || die "YOUTUBE_COOKIES_FILE does not exist: ${YOUTUBE_COOKIES_FILE}"
    YOUTUBE_COOKIES_B64="$(base64 < "$YOUTUBE_COOKIES_FILE" | tr -d '\n')"
  fi

  local secrets_arg="PODSYNC_YOUTUBE_API_KEY=${YOUTUBE_API_KEY_SECRET}:latest,AWS_ACCESS_KEY_ID=${R2_ACCESS_KEY_ID_SECRET}:latest,AWS_SECRET_ACCESS_KEY=${R2_SECRET_ACCESS_KEY_SECRET}:latest"
  if [[ -n "${YOUTUBE_COOKIES_B64:-}" ]]; then
    ensure_secret "$YOUTUBE_COOKIES_SECRET" "$YOUTUBE_COOKIES_B64" "YOUTUBE_COOKIES_B64"
    secrets_arg="${secrets_arg},PODSYNC_YOUTUBE_COOKIES_B64=${YOUTUBE_COOKIES_SECRET}:latest"
  elif gcloud secrets describe "$YOUTUBE_COOKIES_SECRET" --project "$PROJECT_ID" >/dev/null 2>&1; then
    log "Using existing Secret Manager secret: ${YOUTUBE_COOKIES_SECRET}"
    secrets_arg="${secrets_arg},PODSYNC_YOUTUBE_COOKIES_B64=${YOUTUBE_COOKIES_SECRET}:latest"
  fi

  grant_secret_access "$YOUTUBE_API_KEY_SECRET"
  grant_secret_access "$R2_ACCESS_KEY_ID_SECRET"
  grant_secret_access "$R2_SECRET_ACCESS_KEY_SECRET"
  if gcloud secrets describe "$YOUTUBE_COOKIES_SECRET" --project "$PROJECT_ID" >/dev/null 2>&1; then
    grant_secret_access "$YOUTUBE_COOKIES_SECRET"
  fi

  if ! gcloud artifacts repositories describe "$ARTIFACT_REGISTRY_REPO" \
    --project "$PROJECT_ID" \
    --location "$REGION" >/dev/null 2>&1; then
    log "Creating Artifact Registry repository: ${ARTIFACT_REGISTRY_REPO}"
    gcloud artifacts repositories create "$ARTIFACT_REGISTRY_REPO" \
      --project "$PROJECT_ID" \
      --location "$REGION" \
      --repository-format docker \
      --description "PodSync job images" >/dev/null
  fi

  IMAGE_TAG="${IMAGE_TAG:-$(date +%Y%m%d%H%M%S)}"
  IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${ARTIFACT_REGISTRY_REPO}/${IMAGE_NAME}:${IMAGE_TAG}"

  log "Building image with Cloud Build: ${IMAGE}"
  gcloud builds submit "$ROOT_DIR" \
    --project "$PROJECT_ID" \
    --tag "$IMAGE"

  ENV_FILE="$(mktemp)"
  trap 'rm -f "$ENV_FILE"' EXIT
  write_env_file "$ENV_FILE"

  log "Deploying Cloud Run Job: ${JOB_NAME}"
  gcloud run jobs deploy "$JOB_NAME" \
    --project "$PROJECT_ID" \
    --region "$REGION" \
    --image "$IMAGE" \
    --service-account "$SA_EMAIL" \
    --tasks 1 \
    --parallelism 1 \
    --max-retries 1 \
    --task-timeout "$TASK_TIMEOUT" \
    --cpu 2 \
    --memory 2Gi \
    --env-vars-file "$ENV_FILE" \
    --set-secrets "$secrets_arg"

  gcloud run jobs add-iam-policy-binding "$JOB_NAME" \
    --project "$PROJECT_ID" \
    --region "$REGION" \
    --member "serviceAccount:${SA_EMAIL}" \
    --role "roles/run.invoker" \
    --quiet >/dev/null

  local run_uri="https://run.googleapis.com/v2/projects/${PROJECT_ID}/locations/${REGION}/jobs/${JOB_NAME}:run"
  if gcloud scheduler jobs describe "$SCHEDULER_JOB_NAME" \
    --project "$PROJECT_ID" \
    --location "$REGION" >/dev/null 2>&1; then
    log "Updating Cloud Scheduler job: ${SCHEDULER_JOB_NAME}"
    gcloud scheduler jobs update http "$SCHEDULER_JOB_NAME" \
      --project "$PROJECT_ID" \
      --location "$REGION" \
      --schedule "$SCHEDULE" \
      --time-zone "$TIME_ZONE" \
      --uri "$run_uri" \
      --http-method POST \
      --oauth-service-account-email "$SA_EMAIL" \
      --oauth-token-scope "https://www.googleapis.com/auth/cloud-platform" >/dev/null
  else
    log "Creating Cloud Scheduler job: ${SCHEDULER_JOB_NAME}"
    gcloud scheduler jobs create http "$SCHEDULER_JOB_NAME" \
      --project "$PROJECT_ID" \
      --location "$REGION" \
      --schedule "$SCHEDULE" \
      --time-zone "$TIME_ZONE" \
      --uri "$run_uri" \
      --http-method POST \
      --oauth-service-account-email "$SA_EMAIL" \
      --oauth-token-scope "https://www.googleapis.com/auth/cloud-platform" >/dev/null
  fi

  if [[ "$EXECUTE_NOW" == "true" ]]; then
    log "Executing Cloud Run Job now"
    gcloud run jobs execute "$JOB_NAME" \
      --project "$PROJECT_ID" \
      --region "$REGION" \
      --wait
  fi

  log "RSS URL: ${PODSYNC_PUBLIC_BASE_URL%/}/${PODSYNC_FEED_ID}.xml"
  log "OPML URL: ${PODSYNC_PUBLIC_BASE_URL%/}/podsync.opml"
  log "GCP project number: ${PROJECT_NUMBER}"
}

main "$@"
