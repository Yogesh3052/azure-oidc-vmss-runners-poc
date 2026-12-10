# Ephemeral GitHub Actions runners on GCP

This repository contains an Azure VMSS proof of concept and a reusable GCP ephemeral-runner implementation for a GitHub repository under either a personal account or an organization. The GCP path uses GitHub OIDC Workload Identity Federation and a repository-scoped GitHub App installation token; it does not use service-account JSON keys or personal access tokens.

## System design
![Ephemeral GitHub Actions runner on GCP system design](<Ephemeral GitHub Actions Runner on GCP diagram.svg>)

## Launch highlight

<video controls width="100%">
  <source src="brag.mp4" type="video/mp4">
  Your browser does not support embedded video.
</video>

[Watch or download the launch video](brag-output/brag.mp4).

## Workflow architecture

The lifecycle is split at the **workflow** level:

1. [application-cicd.yml](.github/workflows/application-cicd.yml) is the parent workflow. It calls the provision reusable workflow, runs a dummy application CI/CD job on the new GCP runner, and calls teardown with `always()`.
2. [provision-gcp-runner.yml](.github/workflows/provision-gcp-runner.yml) runs on a GitHub-hosted runner. It creates per-run Terraform resources, generates repository-level JIT configuration, stores that payload in Secret Manager, and then starts the VM.
3. [teardown-gcp-runner.yml](.github/workflows/teardown-gcp-runner.yml) runs on a GitHub-hosted runner and destroys the per-run resources, then removes any remaining repository runner registration.
4. [gcp-stale-runner-cleanup.yml](.github/workflows/gcp-stale-runner-cleanup.yml) runs every 30 minutes as an independent recovery path.

Only the application job runs on the ephemeral GCP self-hosted runner. The parent workflow currently uses `workflow_dispatch` and does not run on pull requests, so untrusted fork PRs are not sent to these runners.

## Per-run provisioning and secret handling

Each execution is identified by the immutable repository ID, workflow run ID, and run attempt. These values distinguish its VM, repository runner name/label, runtime service account, Secret Manager secret, Terraform state prefix, and resource labels. Google service accounts do not support the same resource labels in the Terraform provider, so the per-run IDs are kept in the service-account description instead.

Provisioning follows this sequence:

1. Terraform creates the unique runtime service account, JIT secret, and secret IAM binding, but not the VM.
2. A repository-scoped GitHub App token generates a JIT configuration through the repository runners API.
3. The workflow sends the JIT payload directly to Secret Manager. The payload is not a Terraform variable, Terraform state value, workflow output, log entry, or artifact.
4. Terraform creates the VM only after the secret version exists and its access binding is ready.
5. The VM retrieves its own payload at startup. Once GitHub reports the runner online, the hosted provisioning workflow applies Terraform again to remove that VM's Secret Manager access binding before the parent allows the application job to start.

The runner VM has no external IP and uses the existing private subnet and Cloud NAT. Its runtime service account has access only to its own bootstrap secret, and that access is revoked before application work begins. The runner is configured as ephemeral and is not reused.

## Cleanup and Terraform state

Teardown runs on a GitHub-hosted runner, whether the application job succeeds or fails. It runs Terraform destroy with the same project, region, zone, network, subnet, per-run identifiers, backend bucket, and state prefix used during provisioning.

The state prefix is:

```text
runner-runs/<repository-id>/<run-id>/<run-attempt>
```

Terraform state is retained after Terraform destroy succeeds and a `destroyed` marker records completion. If destroy fails, no marker is written and the state remains available for recovery. The bootstrap enables GCS Object Versioning for state history. Do not configure lifecycle expiration for `runner-runs/`.

Each prefix also stores the nonsecret `source_revision` used to provision the resources. Teardown verifies it matches the caller workflow revision. The collector downloads that exact repository commit before running Terraform destroy, so infrastructure is removed with the configuration that created it. The collector's GitHub App needs read-only contents access to this repository for recovery.

The garbage collector queries the associated GitHub Actions run before deleting resources. It defers cleanup when the API returns an error, the run cannot be identified, the run is active, or the configured grace period has not elapsed. It attempts Terraform destroy for state-backed runs and preserves state on failure. Labeled resources without state are only cleaned after the run is confirmed completed and past grace. The hard maximum lifetime is an alert/cleanup safeguard for inactive runs; active runs are retained rather than deleted.

## Required configuration

Configure these GitHub Actions **secrets** in the repository:

| Secret | Purpose |
| --- | --- |
| `GCP_PROJECT_ID` | GCP project containing the runner infrastructure |
| `GCP_REGION` | Region for the shared network and state bucket |
| `GCP_ZONE` | Zone for ephemeral VMs |
| `GCP_STATE_BUCKET` | Private GCS Terraform backend bucket |
| `GCP_NETWORK` | Existing runner VPC |
| `GCP_SUBNET` | Existing private runner subnet |
| `GCP_WIF_PROVIDER` | Full Workload Identity Provider resource name |
| `GCP_DEPLOYER_SERVICE_ACCOUNT` | Infrastructure provisioning service account |
| `RUNNER_APP_ID` | GitHub App ID |
| `RUNNER_APP_PRIVATE_KEY` | GitHub App private key |

Configure these GitHub Actions **variables**:

| Variable | Purpose |
| --- | --- |
| `GCP_RUNNER_MAX_LIFETIME_HOURS` | Maximum VM lifetime label; defaults to `4` |
| `GCP_RUNNER_CLEANUP_GRACE_MINUTES` | Minimum time after run completion before GC cleanup; defaults to `60` |

Repository-level runners do not support organization runner-group restrictions. Any workflow in this repository that can target the runner labels may be eligible to use the runner; unique labels are collision avoidance, not an authorization boundary. This setup cannot guarantee that an untrusted pull-request workflow in the same repository will never target the runner. Use it only when repository workflows and contributors are trusted, keep pull-request jobs on GitHub-hosted runners, and protect/review workflow changes. For GitHub-enforced workflow-level runner access restrictions or untrusted PR workloads, an organization with restricted runner groups is required.

Install the GitHub App on this repository and grant it repository `Administration: write` for runner management, `Actions: read` for run-status checks, and `Contents: read` for exact-revision recovery. The generated installation token is scoped to the current repository.

The JIT API still requires a runner-group ID. Repository-scoped registration uses GitHub's built-in default group (ID `1`); this is not an organization runner group and needs no group setup.

## Bootstrap notes

The Terraform bootstrap root creates the shared private network, Cloud NAT, GCS state bucket, WIF provider, and infrastructure service account. Set the required bootstrap inputs explicitly; account-owner and repository IDs are immutable numeric GitHub IDs, not owner/repository names. `github_repository_owner_id` is the personal-account ID or organization ID that owns the repository:

- `project_id`, `region`, and `state_bucket_name`
- `github_repository_owner_id`
- `github_repository_ids` (JSON list of approved repository IDs)
- `github_branch` (protected branch used for workflow identity)
- `github_workflow_paths` (JSON list of approved workflow paths, including the parent CI/CD and cleanup workflows)

The WIF provider checks the owner ID, repository ID allowlist, branch, and workflow path. Configure the repository ID list and workflow-path list to match the actual approved callers. Provisioning and cleanup workflows require the configured state bucket and networking secrets above.

Bootstrap operations may modify project IAM and shared infrastructure. Review the Terraform plan and obtain the appropriate GCP administrator approval before applying it. Never apply or destroy production infrastructure without explicit approval.

### Migration from the previous GCP workflow

The previous repository-level workflow passed JIT configuration through a workflow step output into Terraform, so existing per-run Terraform state may contain sensitive JIT payloads. Treat those state objects as credentials: restrict access, do not print or export them, and do not assume the new collector can safely infer their repository IDs. The old workflow is removed by this refactor; stop any outstanding runs and stop using its repository-level runners. Have an administrator review and clean up its remaining VMs, secrets, registrations, and old state using the old layout. The bootstrap change removes automatic one-day expiration for new runner state; apply that change only after reviewing its plan.

## Repository setup

For each application repository (including repositories under a personal account):

1. Add the parent and reusable workflow files, plus `infra/gcp/runner` and its startup template, or configure the reusable workflows to check out a trusted platform repository that contains those files.
2. Add its immutable repository ID to the WIF allowlist and configure its repository Actions secrets/variables.
3. Keep pull-request validation on GitHub-hosted runners. Do not add a `pull_request` trigger to the self-hosted workflow unless its trust model is separately reviewed.

The reusable workflows currently use local workflow references and the Terraform root in the caller repository. This keeps the example self-contained; a centralized reusable-workflow repository should explicitly pin its workflow ref and checkout its trusted Terraform source before use by other repositories.

## Validation and testing

From the repository root, run:

```text
terraform -chdir=infra/gcp/bootstrap fmt -check -recursive
terraform -chdir=infra/gcp/bootstrap init -backend=false
terraform -chdir=infra/gcp/bootstrap validate
terraform -chdir=infra/gcp/runner fmt -check -recursive
terraform -chdir=infra/gcp/runner init -backend=false
terraform -chdir=infra/gcp/runner validate
bash -n scripts/gcp-runner-garbage-collector.sh
```

After configuration is complete, inspect Terraform plans and test workflow execution in a non-production project. This repository's application job is intentionally a placeholder; replace it with application-specific tests and deployment steps, keeping deployment identity and credentials separate from runner infrastructure permissions.

The existing [scripts/](scripts) and [settting.json](settting.json) remain part of the Azure VMSS proof of concept and are not used by the GCP workflows.
