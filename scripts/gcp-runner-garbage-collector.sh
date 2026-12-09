#!/usr/bin/env bash
set -Eeuo pipefail

: "${GITHUB_ORGANIZATION:?GITHUB_ORGANIZATION is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"
: "${GCP_PROJECT_ID:?GCP_PROJECT_ID is required}"
: "${GCP_REGION:?GCP_REGION is required}"
: "${GCP_ZONE:?GCP_ZONE is required}"
: "${GCP_STATE_BUCKET:?GCP_STATE_BUCKET is required}"
: "${GCP_NETWORK:?GCP_NETWORK is required}"
: "${GCP_SUBNET:?GCP_SUBNET is required}"
: "${GCP_DEPLOYER_SERVICE_ACCOUNT:?GCP_DEPLOYER_SERVICE_ACCOUNT is required}"

GRACE_PERIOD_MINUTES="${GRACE_PERIOD_MINUTES:-60}"
MAX_VM_LIFETIME_HOURS="${MAX_VM_LIFETIME_HOURS:-4}"

[[ "$GRACE_PERIOD_MINUTES" =~ ^[1-9][0-9]*$ ]] || {
  echo "GRACE_PERIOD_MINUTES must be a positive integer." >&2
  exit 1
}
[[ "$MAX_VM_LIFETIME_HOURS" =~ ^[1-9][0-9]*$ ]] || {
  echo "MAX_VM_LIFETIME_HOURS must be a positive integer." >&2
  exit 1
}

declare -A REPOSITORY_NAME
declare -A STATE_PREFIX
declare -A RUN_LOOKED_UP
declare -A RUN_STATE
declare -A RUN_UPDATED_AT
declare -A RUN_STARTED_AT
declare -A DESTROY_FAILED
declare -A DESTROY_SUCCEEDED

repo_file="$(mktemp)"
state_file="$(mktemp)"
vm_file="$(mktemp)"
secret_file="$(mktemp)"
service_account_file="$(mktemp)"
trap 'rm -f "$repo_file" "$state_file" "$vm_file" "$secret_file" "$service_account_file"' EXIT
chmod 600 "$repo_file" "$state_file" "$vm_file" "$secret_file" "$service_account_file"

echo "Loading organization repository IDs for run-status checks."
page=1
while [ "$page" -le 100 ]; do
  if ! response="$(curl --fail --silent --show-error \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/orgs/${GITHUB_ORGANIZATION}/repos?type=all&per_page=100&page=${page}")"; then
    echo "Could not list organization repositories; deferring cleanup." >&2
    exit 1
  fi
  jq -r '.[] | [.id, .full_name] | @tsv' <<< "$response" >> "$repo_file"
  count="$(jq -r 'length' <<< "$response")"
  [ "$count" -eq 100 ] || break
  page=$((page + 1))
done

while IFS=$'\t' read -r repository_id repository_name; do
  [ -n "$repository_id" ] || continue
  REPOSITORY_NAME["$repository_id"]="$repository_name"
done < "$repo_file"

get_run_state() {
  local repository_id="$1"
  local run_id="$2"
  local run_attempt="$3"
  local key="${repository_id}/${run_id}/${run_attempt}"
  local repository_name response_file status_code

  if [ -n "${RUN_LOOKED_UP[$key]+x}" ]; then
    return
  fi
  RUN_LOOKED_UP["$key"]=1
  RUN_STATE["$key"]="unknown"

  repository_name="${REPOSITORY_NAME[$repository_id]-}"
  if [ -z "$repository_name" ]; then
    echo "Deferring ${key}: repository ID is not in the organization's accessible repository list."
    return
  fi

  response_file="$(mktemp)"
  chmod 600 "$response_file"
  if ! status_code="$(curl --silent --show-error \
    -o "$response_file" \
    -w '%{http_code}' \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/repos/${repository_name}/actions/runs/${run_id}/attempts/${run_attempt}")"; then
    rm -f "$response_file"
    echo "Deferring ${key}: GitHub run status could not be queried."
    return
  fi

  if [ "$status_code" != "200" ]; then
    rm -f "$response_file"
    echo "Deferring ${key}: run-status API returned HTTP ${status_code}."
    return
  fi

  RUN_STATE["$key"]="$(jq -r '.status // "unknown"' "$response_file")"
  RUN_UPDATED_AT["$key"]="$(jq -r '.updated_at // empty' "$response_file")"
  RUN_STARTED_AT["$key"]="$(jq -r '.run_started_at // empty' "$response_file")"
  rm -f "$response_file"
}

run_is_past_grace_period() {
  local key="$1"
  local updated_at="${RUN_UPDATED_AT[$key]-}"
  local updated_epoch now_epoch

  if [ "${RUN_STATE[$key]-unknown}" != "completed" ] || [ -z "$updated_at" ]; then
    return 1
  fi
  if ! updated_epoch="$(date -u -d "$updated_at" +%s 2>/dev/null)"; then
    return 1
  fi
  now_epoch="$(date -u +%s)"
  [ $((now_epoch - updated_epoch)) -ge "$((GRACE_PERIOD_MINUTES * 60))" ]
}

run_resource_key() {
  printf '%s/%s/%s' "$1" "$2" "$3"
}

destroy_state_prefix() {
  local repository_id="$1"
  local run_id="$2"
  local run_attempt="$3"
  local key state_prefix created_at expires_at repository_name source_revision source_dir archive terraform_dir marker_file

  key="$(run_resource_key "$repository_id" "$run_id" "$run_attempt")"
  state_prefix="${STATE_PREFIX[$key]}"
  repository_name="${REPOSITORY_NAME[$repository_id]-}"
  if [ -z "${RUN_STARTED_AT[$key]-}" ]; then
    echo "Deferring ${key}: run start time is unavailable for Terraform inputs."
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  if [ -z "$repository_name" ]; then
    echo "Deferring ${key}: repository name is unavailable for Terraform source checkout."
    DESTROY_FAILED["$key"]=1
    return 1
  fi

  if ! source_revision="$(gcloud storage cat "gs://${GCP_STATE_BUCKET}/${state_prefix}/source_revision")"; then
    echo "Could not read the Terraform source revision for ${key}; preserving state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  if [[ ! "$source_revision" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Invalid Terraform source revision for ${key}; preserving state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi

  if ! created_at="$(date -u -d "${RUN_STARTED_AT[$key]}" +'%Y%m%d-%H%M%S')" \
    || ! expires_at="$(date -u -d "${RUN_STARTED_AT[$key]} + ${MAX_VM_LIFETIME_HOURS} hours" +'%Y%m%d-%H%M%S')"; then
    echo "Could not reconstruct Terraform time labels for ${key}; preserving state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  export TF_VAR_project_id="$GCP_PROJECT_ID"
  export TF_VAR_region="$GCP_REGION"
  export TF_VAR_zone="$GCP_ZONE"
  export TF_VAR_network_name="$GCP_NETWORK"
  export TF_VAR_subnetwork_name="$GCP_SUBNET"
  export TF_VAR_deployer_service_account="$GCP_DEPLOYER_SERVICE_ACCOUNT"
  export TF_VAR_repository_id="$repository_id"
  export TF_VAR_run_id="$run_id"
  export TF_VAR_run_attempt="$run_attempt"
  export TF_VAR_created_at="$created_at"
  export TF_VAR_expires_at="$expires_at"
  export TF_VAR_enable_secret_access="false"

  source_dir="$(mktemp -d)"
  archive="${source_dir}/terraform-source.tar.gz"
  if ! curl --fail --silent --show-error --location \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/repos/${repository_name}/tarball/${source_revision}" \
    --output "$archive"; then
    rm -rf -- "$source_dir"
    echo "Could not retrieve Terraform source ${source_revision} for ${key}; preserving state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  if ! tar -xzf "$archive" -C "$source_dir" --strip-components=1; then
    rm -rf -- "$source_dir"
    echo "Could not extract Terraform source for ${key}; preserving state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  terraform_dir="${source_dir}/infra/gcp/runner"
  if [ ! -f "${terraform_dir}/main.tf" ]; then
    rm -rf -- "$source_dir"
    echo "Terraform source is missing infra/gcp/runner for ${key}; preserving state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi

  echo "Destroying inactive run resources for ${key} using its Terraform state."
  if ! terraform -chdir="$terraform_dir" init -input=false -reconfigure \
    -backend-config="bucket=${GCP_STATE_BUCKET}" \
    -backend-config="prefix=${state_prefix}"; then
    rm -rf -- "$source_dir"
    echo "Terraform init failed for ${key}; preserving its state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  if ! terraform -chdir="$terraform_dir" destroy -input=false -auto-approve \
    -var="create_instance=true" \
    -var="enable_secret_access=false"; then
    rm -rf -- "$source_dir"
    echo "Terraform destroy failed for ${key}; preserving its state." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi

  marker_file="$(mktemp)"
  printf 'destroyed_at=%s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$marker_file"
  if ! gcloud storage cp "$marker_file" "gs://${GCP_STATE_BUCKET}/${state_prefix}/destroyed"; then
    rm -f "$marker_file"
    rm -rf -- "$source_dir"
    echo "Could not record successful destroy for ${key}; retaining state for retry." >&2
    DESTROY_FAILED["$key"]=1
    return 1
  fi
  rm -f "$marker_file"
  rm -rf -- "$source_dir"
  DESTROY_SUCCEEDED["$key"]=1
  echo "Terraform destroy succeeded for ${key}; state is retained and marked destroyed."
  return 0
}

echo "Discovering per-run Terraform state prefixes."
if ! gcloud storage ls --recursive "gs://${GCP_STATE_BUCKET}/runner-runs/" > "$state_file"; then
  echo "Could not list Terraform state objects; deferring cleanup." >&2
  exit 1
fi

while IFS= read -r state_uri; do
  [[ "$state_uri" == */default.tfstate ]] || continue
  object_path="${state_uri#gs://${GCP_STATE_BUCKET}/}"
  [[ "$object_path" == runner-runs/* ]] || continue
  resource_path="${object_path#runner-runs/}"
  IFS='/' read -r repository_id run_id run_attempt extra <<< "$resource_path"
  [[ -n "$repository_id" && -n "$run_id" && -n "$run_attempt" && -z "${extra:-}" ]] || {
    echo "Ignoring unrecognized state path: ${object_path}"
    continue
  }
  [[ "$repository_id" =~ ^[0-9]+$ && "$run_id" =~ ^[0-9]+$ && "$run_attempt" =~ ^[0-9]+$ ]] || {
    echo "Ignoring state path with invalid run identifiers: ${object_path}"
    continue
  }

  key="$(run_resource_key "$repository_id" "$run_id" "$run_attempt")"
  STATE_PREFIX["$key"]="runner-runs/${repository_id}/${run_id}/${run_attempt}"
  if gcloud storage ls "gs://${GCP_STATE_BUCKET}/${STATE_PREFIX[$key]}/destroyed" >/dev/null 2>&1; then
    DESTROY_SUCCEEDED["$key"]=1
    echo "Terraform state for ${key} is retained with a successful-destroy marker."
    continue
  fi
  get_run_state "$repository_id" "$run_id" "$run_attempt"
  if run_is_past_grace_period "$key"; then
    destroy_state_prefix "$repository_id" "$run_id" "$run_attempt" || true
  else
    echo "Retaining state for ${key}: run is active, status is uncertain, or the grace period has not elapsed."
  fi
done < "$state_file"

echo "Discovering labeled runner resources without successful Terraform cleanup."
if ! gcloud compute instances list --project "$GCP_PROJECT_ID" --format=json \
  | jq -r '.[] | select(.labels.managed_by == "gha_runner") | [.labels.repository_id, .labels.run_id, .labels.run_attempt, .name, (.zone | split("/")[-1]), .creationTimestamp] | @tsv' > "$vm_file"; then
  echo "Could not list runner VMs; deferring orphan cleanup." >&2
  exit 1
fi
if ! gcloud secrets list --project "$GCP_PROJECT_ID" --format=json \
  | jq -r '.[] | select(.labels.managed_by == "gha_runner") | [.labels.repository_id, .labels.run_id, .labels.run_attempt, (.name | split("/")[-1])] | @tsv' > "$secret_file"; then
  echo "Could not list runner secrets; deferring orphan cleanup." >&2
  exit 1
fi
if ! gcloud iam service-accounts list --project "$GCP_PROJECT_ID" --format=json \
  | jq -r '.[] | select((.description // "") | startswith("gha_runner|")) | (.description | split("|")) as $parts | [$parts[1], $parts[2], $parts[3], .email] | @tsv' > "$service_account_file"; then
  echo "Could not list runner service accounts; deferring orphan cleanup." >&2
  exit 1
fi

while IFS=$'\t' read -r repository_id run_id run_attempt instance zone creation_timestamp; do
  [ -n "$repository_id" ] || continue
  key="$(run_resource_key "$repository_id" "$run_id" "$run_attempt")"
  get_run_state "$repository_id" "$run_id" "$run_attempt"
  if [ -n "${DESTROY_FAILED[$key]+x}" ]; then
    echo "Preserving VM ${instance}: Terraform destroy failed for ${key}."
    continue
  fi
  if [ "${RUN_STATE[$key]-unknown}" != "completed" ]; then
    echo "Preserving VM ${instance}: associated run is active or its status is uncertain."
    if [[ "$creation_timestamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
      created_epoch="$(date -u -d "$creation_timestamp" +%s)"
      max_age_seconds="$((MAX_VM_LIFETIME_HOURS * 3600))"
      if [ "$(( $(date -u +%s) - created_epoch ))" -gt "$max_age_seconds" ]; then
        echo "WARNING: VM ${instance} exceeded the configured hard lifetime but is retained because its run is not confirmed inactive."
      fi
    fi
    continue
  fi
  if ! run_is_past_grace_period "$key"; then
    echo "Preserving VM ${instance}: grace period has not elapsed."
    continue
  fi
  if [ -n "${STATE_PREFIX[$key]-}" ] && [ -z "${DESTROY_SUCCEEDED[$key]+x}" ]; then
    echo "Preserving VM ${instance}: Terraform state cleanup has not succeeded."
    continue
  fi
  if gcloud compute instances describe "$instance" --project "$GCP_PROJECT_ID" --zone "$zone" >/dev/null 2>&1; then
    gcloud compute instances delete "$instance" --project "$GCP_PROJECT_ID" --zone "$zone" --quiet
    echo "Deleted orphan VM ${instance} for inactive run ${key}."
  fi
done < "$vm_file"

while IFS=$'\t' read -r repository_id run_id run_attempt secret_id; do
  [ -n "$repository_id" ] || continue
  key="$(run_resource_key "$repository_id" "$run_id" "$run_attempt")"
  get_run_state "$repository_id" "$run_id" "$run_attempt"
  if [ -n "${DESTROY_FAILED[$key]+x}" ] || [ "${RUN_STATE[$key]-unknown}" != "completed" ] \
    || ! run_is_past_grace_period "$key"; then
    echo "Preserving secret ${secret_id}: run is active, status is uncertain, grace has not elapsed, or Terraform destroy failed."
    continue
  fi
  if [ -n "${STATE_PREFIX[$key]-}" ] && [ -z "${DESTROY_SUCCEEDED[$key]+x}" ]; then
    echo "Preserving secret ${secret_id}: Terraform state cleanup has not succeeded."
    continue
  fi
  if gcloud secrets describe "$secret_id" --project "$GCP_PROJECT_ID" >/dev/null 2>&1; then
    gcloud secrets delete "$secret_id" --project "$GCP_PROJECT_ID" --quiet
    echo "Deleted orphan Secret Manager secret ${secret_id} for inactive run ${key}."
  fi
done < "$secret_file"

while IFS=$'\t' read -r repository_id run_id run_attempt service_account; do
  [ -n "$repository_id" ] || continue
  key="$(run_resource_key "$repository_id" "$run_id" "$run_attempt")"
  get_run_state "$repository_id" "$run_id" "$run_attempt"
  if [ -n "${DESTROY_FAILED[$key]+x}" ] || [ "${RUN_STATE[$key]-unknown}" != "completed" ] \
    || ! run_is_past_grace_period "$key"; then
    echo "Preserving service account ${service_account}: run is active, status is uncertain, grace has not elapsed, or Terraform destroy failed."
    continue
  fi
  if [ -n "${STATE_PREFIX[$key]-}" ] && [ -z "${DESTROY_SUCCEEDED[$key]+x}" ]; then
    echo "Preserving service account ${service_account}: Terraform state cleanup has not succeeded."
    continue
  fi
  if gcloud iam service-accounts describe "$service_account" --project "$GCP_PROJECT_ID" >/dev/null 2>&1; then
    gcloud iam service-accounts delete "$service_account" --project "$GCP_PROJECT_ID" --quiet
    echo "Deleted orphan runner service account for inactive run ${key}."
  fi
done < "$service_account_file"

echo "Reconciling stale offline organization runner registrations."
page=1
while [ "$page" -le 100 ]; do
  response="$(curl --fail --silent --show-error \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/orgs/${GITHUB_ORGANIZATION}/actions/runners?per_page=100&page=${page}")"
  while IFS=$'\t' read -r runner_id runner_name runner_status runner_busy; do
    [[ "$runner_name" =~ ^gcp-([0-9]+)-([0-9]+)-([0-9]+)$ ]] || continue
    repository_id="${BASH_REMATCH[1]}"
    run_id="${BASH_REMATCH[2]}"
    run_attempt="${BASH_REMATCH[3]}"
    key="$(run_resource_key "$repository_id" "$run_id" "$run_attempt")"
    [ "$runner_status" = "offline" ] || continue
    [ "$runner_busy" = "false" ] || continue
    get_run_state "$repository_id" "$run_id" "$run_attempt"
    if [ -n "${DESTROY_FAILED[$key]+x}" ] || ! run_is_past_grace_period "$key"; then
      echo "Preserving runner registration ${runner_name}: run is active, status is uncertain, grace has not elapsed, or Terraform destroy failed."
      continue
    fi
    curl --fail --silent --show-error \
      -X DELETE \
      -H "Authorization: Bearer ${GH_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/orgs/${GITHUB_ORGANIZATION}/actions/runners/${runner_id}"
    echo "Removed stale offline organization runner ${runner_name}."
  done < <(jq -r '.runners[] | [.id, .name, .status, (.busy | tostring)] | @tsv' <<< "$response")

  count="$(jq -r '.runners | length' <<< "$response")"
  [ "$count" -eq 100 ] || break
  page=$((page + 1))
done

echo "Garbage collection completed. Active and uncertain runs were retained."
