variable "project_id" {
  description = "Google Cloud project used for ephemeral runners."
  type        = string
}

variable "region" {
  description = "Region for the shared private runner network and state bucket."
  type        = string
}

variable "github_repository_owner_id" {
  description = "Immutable GitHub account ID (personal account or organization) allowed to use this WIF provider."
  type        = string
}

variable "github_repository_ids" {
  description = "Immutable IDs of approved GitHub repositories."
  type        = list(string)

  validation {
    condition     = length(var.github_repository_ids) > 0
    error_message = "At least one approved GitHub repository ID is required."
  }
}

variable "github_workflow_paths" {
  description = "Approved workflow paths allowed to impersonate the deployer service account."
  type        = list(string)

  validation {
    condition     = length(var.github_workflow_paths) > 0
    error_message = "At least one approved workflow path is required."
  }
}

variable "github_branch" {
  description = "Protected branch allowed to use the GitHub OIDC provider."
  type        = string
}

variable "workload_identity_pool_id" {
  description = "Workload Identity Pool identifier."
  type        = string
  default     = "github-actions"
}

variable "workload_identity_provider_id" {
  description = "Workload Identity Provider identifier."
  type        = string
  default     = "github"
}

variable "deployer_service_account_id" {
  description = "Service account ID used by GitHub Actions to provision runners."
  type        = string
  default     = "github-runner-deployer"
}

variable "state_bucket_name" {
  description = "Globally unique GCS bucket name for Terraform run state."
  type        = string
}

variable "network_name" {
  description = "Name of the shared private VPC."
  type        = string
  default     = "github-runner-network"
}

variable "subnetwork_name" {
  description = "Name of the private runner subnet."
  type        = string
  default     = "github-runner-subnet"
}

variable "subnetwork_cidr" {
  description = "IPv4 range for the private runner subnet."
  type        = string
  default     = "10.40.0.0/20"
}
