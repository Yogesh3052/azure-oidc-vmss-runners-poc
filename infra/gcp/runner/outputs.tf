output "jit_secret_id" {
  description = "Secret Manager secret ID for this runner's JIT bootstrap payload."
  value       = google_secret_manager_secret.jit_config.secret_id
}

output "runner_name" {
  description = "Unique organization runner name."
  value       = local.runner_name
}

