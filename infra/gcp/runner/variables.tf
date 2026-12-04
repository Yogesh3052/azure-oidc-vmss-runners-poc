variable "project_id" {
  description = "Google Cloud project hosting this run's runner."
  type        = string
}

variable "region" {
  description = "Region containing the shared runner subnet."
  type        = string
}

variable "zone" {
  description = "Zone for the ephemeral runner VM."
  type        = string
}

variable "network_name" {
  description = "Shared private VPC created by the bootstrap root."
  type        = string
}

variable "subnetwork_name" {
  description = "Shared private subnet created by the bootstrap root."
  type        = string
}

variable "runner_service_account" {
  description = "Service account attached to the runner VM."
  type        = string
}

variable "github_repository" {
  description = "GitHub repository that owns the runner."
  type        = string
}

variable "runner_name" {
  description = "Unique name for this run's JIT runner."
  type        = string
}

variable "run_id" {
  description = "GitHub Actions run ID used to tag the instance."
  type        = string
}

variable "jit_config" {
  description = "One-time GitHub JIT runner configuration; stored in Secret Manager."
  type        = string
  sensitive   = true
  default     = ""
}
