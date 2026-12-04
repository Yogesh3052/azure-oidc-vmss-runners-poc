locals {
  jit_secret_id = "jit-${var.runner_name}"
}

resource "google_secret_manager_secret" "jit_config" {
  secret_id = local.jit_secret_id

  replication {
    auto {}
  }

  labels = {
    managed_by = "gha_runner"
    run_id     = var.run_id
  }
}

resource "google_secret_manager_secret_version" "jit_config" {
  secret      = google_secret_manager_secret.jit_config.id
  secret_data = var.jit_config
}

resource "google_secret_manager_secret_iam_member" "runner_access" {
  secret_id = google_secret_manager_secret.jit_config.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.runner_service_account}"
}

resource "google_compute_instance" "runner" {
  name         = var.runner_name
  machine_type = "e2-standard-2"
  zone         = var.zone
  tags         = ["github-ephemeral-runner"]

  labels = {
    managed_by = "gha_runner"
    run_id     = var.run_id
  }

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
    email  = var.runner_service_account
    scopes = ["cloud-platform"]
  }

  metadata = {
    "disable-legacy-endpoints" = "true"
  }

  metadata_startup_script = templatefile("${path.module}/startup.sh.tftpl", {
    project_id     = var.project_id
    jit_secret_id  = google_secret_manager_secret.jit_config.secret_id
    runner_name    = var.runner_name
    github_repo    = var.github_repository
    runner_version = "2.338.2"
    runner_sha256  = "baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40"
  })

  allow_stopping_for_update = false
  deletion_protection       = false

  depends_on = [
    google_secret_manager_secret_version.jit_config,
    google_secret_manager_secret_iam_member.runner_access,
  ]
}
