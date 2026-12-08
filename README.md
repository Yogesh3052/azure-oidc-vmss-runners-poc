# Ephemeral GitHub Actions runners on GCP

This repository contains an Azure VMSS runner proof of concept and a GCP workflow that creates one private, ephemeral runner for each manually dispatched deployment run. The GCP path uses GitHub OIDC Workload Identity Federation for cloud access and a GitHub App-generated JIT runner configuration; it does not use a long-lived runner registration PAT.

## GCP workflow

`.github/workflows/gcp-ephemeral-runner.yml` runs these jobs in order:

1. `provision` exchanges the workflow's OIDC token for Google Cloud credentials, creates a one-time GitHub JIT runner configuration, and applies the per-run Terraform root.
2. `deploy` waits for the VM's unique `run-<run_id>-<attempt>` label and runs the repository's existing runner diagnostics and checkout steps on that VM.
3. `teardown` runs with `always()` and destroys the per-run VM and JIT secret, removes any unclaimed GitHub runner registration, then removes that run attempt's Terraform state prefix.

The VM has no external IP. A shared private subnet and Cloud NAT provide outbound access to GitHub and Google APIs. The VM's service account can access only its per-run JIT secret. The runner is a non-root user, and the runner archive is SHA-256 verified before extraction.

The per-run Terraform state contains the short-lived JIT config while a run is active. The state bucket is private and the bootstrap configures a one-day object lifecycle only for the `runner-runs/` prefix, as cleanup for abandoned run state; the bootstrap Terraform state is kept separately under `bootstrap/`. Treat the bucket as sensitive.

`.github/workflows/gcp-runner-sweeper.yml` runs every 30 minutes and removes GCP runner VMs, JIT secrets, and stale offline GitHub runner registrations older than four hours. This is a backstop for forced cancellation or teardown failures; cleanup is scheduled rather than instantaneous.

## One-time GCP setup

Bootstrap once from Cloud Shell or your workstation using your own Google Cloud login and Application Default Credentials. This avoids creating or storing a GCP service-account key. Your user still needs permission to enable APIs and create the project IAM, service accounts, Workload Identity resources, network, NAT, and storage resources; ask a project admin if those operations are denied.

Enable billing on the GCP project. Then, from the repository root in Command Prompt, replace the project ID and region and run:

```cmd
gcloud auth login
gcloud auth application-default login
gcloud config set project YOUR_GCP_PROJECT_ID
set PROJECT_ID=YOUR_GCP_PROJECT_ID
set REGION=us-central1
set ZONE=us-central1-a
set STATE_BUCKET=github-runner-%PROJECT_ID%-tfstate
gcloud services enable compute.googleapis.com storage.googleapis.com --project=%PROJECT_ID%
gcloud storage buckets create gs://%STATE_BUCKET% --project=%PROJECT_ID% --location=%REGION% --uniform-bucket-level-access --public-access-prevention
terraform -chdir=infra\gcp\bootstrap init -backend-config="bucket=%STATE_BUCKET%" -backend-config="prefix=bootstrap"
terraform -chdir=infra\gcp\bootstrap import -var="project_id=%PROJECT_ID%" -var="region=%REGION%" -var="state_bucket_name=%STATE_BUCKET%" google_storage_bucket.terraform_state %STATE_BUCKET%
terraform -chdir=infra\gcp\bootstrap apply -auto-approve -var="project_id=%PROJECT_ID%" -var="region=%REGION%" -var="state_bucket_name=%STATE_BUCKET%"
```

The bucket name must be globally unique. If it already exists in your project, skip the bucket-create command. If the bucket is already in Terraform state, skip the import command.

Create a GitHub App installed in this repository with **Administration: write** and **Actions: read** permissions, then add these repository Actions secrets:

| Secret | Value |
| --- | --- |
| `RUNNER_APP_ID` | The GitHub App ID |
| `RUNNER_APP_PRIVATE_KEY` | A private key for that App |

Save the bootstrap outputs as repository Actions secrets using GitHub CLI. Set `GCP_ZONE` to the zone you selected above:

```cmd
gh auth login
gh secret set GCP_PROJECT_ID --body %PROJECT_ID%
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw region') do gh secret set GCP_REGION --body "%V"
gh secret set GCP_ZONE --body %ZONE%
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw state_bucket') do gh secret set GCP_STATE_BUCKET --body "%V"
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw network_name') do gh secret set GCP_NETWORK --body "%V"
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw subnetwork_name') do gh secret set GCP_SUBNET --body "%V"
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw deployer_service_account') do gh secret set GCP_DEPLOYER_SERVICE_ACCOUNT --body "%V"
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw runner_service_account') do gh secret set GCP_RUNNER_SERVICE_ACCOUNT --body "%V"
for /f "delims=" %V in ('terraform -chdir=infra\gcp\bootstrap output -raw workload_identity_provider') do gh secret set GCP_WIF_PROVIDER --body "%V"
```

The hosted deploy and sweeper workflows use Workload Identity Federation and do not need a GCP key. The GitHub App private key is still needed for JIT runner registration. Do not expose the self-hosted runner to untrusted pull request workflows, and do not print environment variables or credentials in runner jobs. Cloud NAT and runner VMs incur GCP charges.

For a fork, update `github_repository` and `github_branch` defaults in `infra/gcp/bootstrap/variables.tf` before running setup.

Once configured, run **Actions → GCP ephemeral runner deploy → Run workflow** on the allowed branch. Replace the diagnostic steps in that workflow's `deploy` job with the deployment commands for your project.

## Terraform layout

- `infra/gcp/bootstrap`: one-time WIF, state, IAM, and network setup.
- `infra/gcp/runner`: per-run VM and temporary JIT secret; state is stored under a prefix containing the GitHub run ID and attempt number.

The existing `scripts/` and `settting.json` are for the Azure VMSS proof of concept. They are not used by the GCP workflow.
