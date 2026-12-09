resource "google_project_service" "required" {
  for_each = toset([
    "compute.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "secretmanager.googleapis.com",
    "serviceusage.googleapis.com",
    "storage.googleapis.com",
    "sts.googleapis.com",
  ])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_storage_bucket" "terraform_state" {
  name                        = var.state_bucket_name
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  labels = {
    purpose = "terraform-state"
  }

  versioning {
    enabled = true
  }

  depends_on = [google_project_service.required]
}

resource "google_compute_network" "runners" {
  name                    = var.network_name
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.required]
}

resource "google_compute_subnetwork" "runners" {
  name                     = var.subnetwork_name
  region                   = var.region
  network                  = google_compute_network.runners.id
  ip_cidr_range            = var.subnetwork_cidr
  private_ip_google_access = true
}

resource "google_compute_router" "runners" {
  name    = "${var.network_name}-router"
  region  = var.region
  network = google_compute_network.runners.id
}

resource "google_compute_router_nat" "runners" {
  name                               = "${var.network_name}-nat"
  router                             = google_compute_router.runners.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

resource "google_service_account" "deployer" {
  account_id   = var.deployer_service_account_id
  display_name = "GitHub Actions ephemeral runner deployer"

  depends_on = [google_project_service.required]
}

resource "google_project_iam_custom_role" "runner_secret_manager" {
  role_id     = "githubRunnerSecretManager"
  title       = "GitHub runner temporary secret management"
  description = "Manage per-run JIT runner configuration secrets."
  permissions = [
    "secretmanager.secrets.create",
    "secretmanager.secrets.delete",
    "secretmanager.secrets.get",
    "secretmanager.secrets.getIamPolicy",
    "secretmanager.secrets.list",
    "secretmanager.secrets.setIamPolicy",
    "secretmanager.versions.add",
  ]
}

resource "google_project_iam_custom_role" "runner_compute" {
  role_id     = "githubRunnerCompute"
  title       = "GitHub runner VM lifecycle"
  description = "Create, inspect, label, and delete ephemeral runner VMs."
  permissions = [
    "compute.disks.create",
    "compute.disks.delete",
    "compute.disks.get",
    "compute.disks.setLabels",
    "compute.disks.use",
    "compute.images.get",
    "compute.instances.create",
    "compute.instances.delete",
    "compute.instances.get",
    "compute.instances.list",
    "compute.instances.setLabels",
    "compute.instances.setMetadata",
    "compute.instances.setServiceAccount",
    "compute.instances.setTags",
    "compute.instances.use",
    "compute.machineTypes.get",
    "compute.networks.get",
    "compute.projects.get",
    "compute.subnetworks.get",
    "compute.subnetworks.use",
    "compute.zones.get",
  ]
}

resource "google_project_iam_custom_role" "runner_identity" {
  role_id     = "githubRunnerIdentity"
  title       = "GitHub runner execution identity lifecycle"
  description = "Create and remove isolated ephemeral runner service accounts."
  permissions = [
    "iam.serviceAccounts.create",
    "iam.serviceAccounts.delete",
    "iam.serviceAccounts.get",
    "iam.serviceAccounts.getIamPolicy",
    "iam.serviceAccounts.list",
    "iam.serviceAccounts.setIamPolicy",
  ]
}

resource "google_project_iam_member" "deployer_compute" {
  project = var.project_id
  role    = google_project_iam_custom_role.runner_compute.name
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_project_iam_member" "deployer_identity" {
  project = var.project_id
  role    = google_project_iam_custom_role.runner_identity.name
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_project_iam_member" "deployer_service_usage" {
  project = var.project_id
  role    = "roles/serviceusage.serviceUsageConsumer"
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_project_iam_member" "deployer_secret_manager" {
  project = var.project_id
  role    = google_project_iam_custom_role.runner_secret_manager.name
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_compute_subnetwork_iam_member" "deployer_network_user" {
  project    = var.project_id
  region     = var.region
  subnetwork = google_compute_subnetwork.runners.name
  role       = "roles/compute.networkUser"
  member     = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_storage_bucket_iam_member" "deployer_state" {
  bucket = google_storage_bucket.terraform_state.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = var.workload_identity_pool_id
  display_name              = "GitHub Actions"

  depends_on = [google_project_service.required]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = var.workload_identity_provider_id
  display_name                       = "GitHub Actions"

  attribute_mapping = {
    "google.subject"                = "assertion.sub"
    "attribute.repository_id"       = "assertion.repository_id"
    "attribute.repository_owner_id" = "assertion.repository_owner_id"
    "attribute.workflow_ref"        = "assertion.workflow_ref"
    "attribute.ref"                 = "assertion.ref"
  }

  attribute_condition = "assertion.repository_owner_id == '${var.github_repository_owner_id}' && assertion.repository_id in [${join(", ", [for repository_id in var.github_repository_ids : "'${repository_id}'"])}] && assertion.ref == 'refs/heads/${var.github_branch}' && (${join(" || ", [for workflow_path in var.github_workflow_paths : "assertion.workflow_ref.endsWith('/${workflow_path}@refs/heads/${var.github_branch}')"])})"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }

  depends_on = [google_project_service.required]
}

resource "google_service_account_iam_member" "github_workload_identity" {
  for_each = toset(var.github_repository_ids)

  service_account_id = google_service_account.deployer.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository_id/${each.value}"
}
