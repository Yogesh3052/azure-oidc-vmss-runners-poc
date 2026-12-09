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

variable "deployer_service_account" {
  description = "Infrastructure service account used by GitHub Actions."
  type        = string
}

variable "repository_id" {
  description = "Immutable GitHub repository ID associated with this run."
  type        = string
}

variable "run_id" {
  description = "GitHub Actions run ID."
  type        = string
}

variable "run_attempt" {
  description = "GitHub Actions run attempt."
  type        = string
}

variable "create_instance" {
  description = "Whether the VM should exist. Keep false until the secret payload is installed."
  type        = bool
  default     = false
}

variable "enable_secret_access" {
  description = "Temporarily grant the VM service account access to its JIT secret during bootstrap."
  type        = bool
  default     = true
}

variable "created_at" {
  description = "UTC creation time label in YYYYMMDD-HHMMSS format."
  type        = string
}

variable "expires_at" {
  description = "UTC expiration time label in YYYYMMDD-HHMMSS format."
  type        = string
}
