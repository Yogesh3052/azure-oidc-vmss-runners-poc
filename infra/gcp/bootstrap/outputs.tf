output "project_id" {
  value = var.project_id
}

output "region" {
  value = var.region
}

output "state_bucket" {
  value = google_storage_bucket.terraform_state.name
}

output "network_name" {
  value = google_compute_network.runners.name
}

output "subnetwork_name" {
  value = google_compute_subnetwork.runners.name
}

output "deployer_service_account" {
  value = google_service_account.deployer.email
}

output "runner_service_account" {
  value = google_service_account.runner.email
}

output "workload_identity_provider" {
  value = google_iam_workload_identity_pool_provider.github.name
}
