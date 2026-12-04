# Ephemeral GitHub Actions runners on GCP

This repository contains an Azure VMSS runner proof of concept and a GCP workflow that creates one private, ephemeral runner for each manually dispatched deployment run. The GCP path uses GitHub OIDC Workload Identity Federation for cloud access and a GitHub App-generated JIT runner configuration; it does not use a long-lived runner registration PAT.

## GCP workflow

`.github/workflows/gcp-ephemeral-runner.yml` runs these jobs in order:

1. `provision` exchanges the workflow's OIDC token for Google Cloud credentials, creates a one-time GitHub JIT runner configuration, and applies the per-run Terraform root.
2. `deploy` waits for the VM's unique `run-<run_id>-<attempt>` label and runs the repository's existing runner diagnostics and checkout steps on that VM.
3. `teardown` runs with `always()` and destroys the per-run VM and JIT secret, removes any unclaimed GitHub runner registration, then removes that run attempt's Terraform state prefix.

The VM has no external IP. A shared private subnet and Cloud NAT provide outbound access to GitHub and Google APIs. The VM's service account can access only its per-run JIT secret. The runner is a non-root user, and the runner archive is SHA-256 verified before extraction.

The per-run Terraform state contains the short-lived JIT config while a run is active. The state bucket is private and the bootstrap configures a one-day object lifecycle as cleanup for abandoned run state; treat the bucket as sensitive.

`.github/workflows/gcp-runner-sweeper.yml` runs every 30 minutes and removes GCP runner VMs, JIT secrets, and stale offline GitHub runner registrations older than four hours. This is a backstop for forced cancellation or teardown failures; cleanup is scheduled rather than instantaneous.

## One-time GCP bootstrap

The bootstrap root creates:

- A private VPC subnet, Cloud Router, and Cloud NAT.
- A private GCS bucket for per-run Terraform state.
- A GitHub Workload Identity Pool/provider restricted to this repository and branch.
- A deployer service account with the permissions required to create/delete runner VMs and short-lived JIT secrets.
- A separate, minimally privileged service account for the runner VM.

The bootstrap is intentionally separate because the GitHub OIDC provider and state bucket must exist before GitHub Actions can authenticate and create a runner. Run it once from an operator machine with Google Cloud credentials that can manage project IAM, APIs, networking, and storage. Bootstrap state is local by default; keep its state file secure and backed up.

```powershell
Set-Location infra\gcp\bootstrap
terraform init
terraform apply -var="project_id=YOUR_GCP_PROJECT_ID" -var="state_bucket_name=YOUR_GLOBALLY_UNIQUE_BUCKET"
```

Defaults bind federation to `Yogesh3052/azure-oidc-vmss-runners-poc` on `main`. For a fork, set `github_repository` and `github_branch` during `terraform apply`. The GCP project must have billing enabled. Cloud NAT and the runner VM incur GCP charges.

After applying, configure these **repository Actions variables** from the Terraform outputs:

| Variable | Value |
| --- | --- |
| `GCP_PROJECT_ID` | `project_id` |
| `GCP_REGION` | `region` |
| `GCP_ZONE` | A zone in that region, for example `us-central1-a` |
| `GCP_STATE_BUCKET` | `state_bucket` |
| `GCP_NETWORK` | `network_name` |
| `GCP_SUBNET` | `subnetwork_name` |
| `GCP_DEPLOYER_SERVICE_ACCOUNT` | `deployer_service_account` |
| `GCP_RUNNER_SERVICE_ACCOUNT` | `runner_service_account` |
| `GCP_WIF_PROVIDER` | `workload_identity_provider` |

`GCP_WIF_PROVIDER` must be the full provider resource name output by Terraform, not just its ID.

Create a GitHub App installed in this repository with **Administration: write** and **Actions: read** permissions, then add these repository Actions secrets:

| Secret | Value |
| --- | --- |
| `RUNNER_APP_ID` | The GitHub App ID |
| `RUNNER_APP_PRIVATE_KEY` | A private key for that App |

The GitHub App is used only by the hosted provision job to request the one-time runner config. Do not expose the self-hosted runner to untrusted pull request workflows, and do not print environment variables or credentials in runner jobs.

Once configured, run **Actions → GCP ephemeral runner deploy → Run workflow** on the allowed branch. Replace the diagnostic steps in that workflow's `deploy` job with the deployment commands for your project.

## Terraform layout

- `infra/gcp/bootstrap`: one-time WIF, state, IAM, and network setup.
- `infra/gcp/runner`: per-run VM and temporary JIT secret; state is stored under a prefix containing the GitHub run ID and attempt number.

The existing `scripts/` and `settting.json` are for the Azure VMSS proof of concept. They are not used by the GCP workflow.
