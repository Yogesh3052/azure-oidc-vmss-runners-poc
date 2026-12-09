locals {
  resource_key      = "repo-${var.repository_id}-run-${var.run_id}-attempt-${var.run_attempt}"
  runner_name       = "gcp-${var.repository_id}-${var.run_id}-${var.run_attempt}"
  secret_id         = "jit-${local.resource_key}"
  runner_account_id = "gha-runner-${substr(sha256(local.resource_key), 0, 16)}"
  resource_labels = {
    managed_by    = "gha_runner"
    repository_id = var.repository_id
    run_id        = var.run_id
    run_attempt   = var.run_attempt
    runner_name   = local.runner_name
    created_at    = var.created_at
    expires_at    = var.expires_at
  }
}

resource "google_service_account" "runner" {
  account_id   = local.runner_account_id
  display_name = "Ephemeral GitHub Actions runner ${local.runner_name}"
  project      = var.project_id
  description  = "gha_runner|${var.repository_id}|${var.run_id}|${var.run_attempt}"
}

resource "google_secret_manager_secret" "jit_config" {
  secret_id = local.secret_id
  project   = var.project_id

  replication {
    auto {}
  }

  labels = local.resource_labels
}

resource "google_secret_manager_secret_iam_member" "runner_access" {
  count     = var.enable_secret_access ? 1 : 0
  secret_id = google_secret_manager_secret.jit_config.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.runner.email}"
}

resource "google_service_account_iam_member" "deployer_can_attach_runner" {
  service_account_id = google_service_account.runner.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${var.deployer_service_account}"
}

resource "google_compute_instance" "runner" {
  count        = var.create_instance ? 1 : 0
  name         = local.runner_name
  machine_type = "e2-standard-2"
  zone         = var.zone
  tags         = ["github-ephemeral-runner"]

  labels = local.resource_labels

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 30
      type  = "pd-balanced"
    }
  }

  network_interface {
    network    = var.network_name
    subnetwork = var.subnetwork_name
  }

  service_account {
    email  = google_service_account.runner.email
    scopes = ["cloud-platform"]
  }

  metadata = {
    "disable-legacy-endpoints" = "true"
  }

  metadata_startup_script = templatefile("${path.module}/startup.sh.tftpl", {
    project_id     = var.project_id
    jit_secret_id  = google_secret_manager_secret.jit_config.secret_id
    runner_name    = local.runner_name
    runner_version = "2.338.2"
    runner_sha256  = "baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40"
  })

  allow_stopping_for_update = false
  deletion_protection       = false

  depends_on = [
    google_secret_manager_secret_iam_member.runner_access,
    google_service_account_iam_member.deployer_can_attach_runner,
  ]
}
