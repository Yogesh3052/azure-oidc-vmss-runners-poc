variable "project_id" {
  description = "Google Cloud project used for ephemeral runners."
  type        = string
}

variable "region" {
  description = "Region for the shared private runner network and state bucket."
  type        = string
  default     = "us-central1"
}

variable "github_repository" {
  description = "GitHub repository allowed to impersonate the deployer service account."
  type        = string
  default     = "Yogesh3052/azure-oidc-vmss-runners-poc"
}

variable "github_branch" {
  description = "Branch allowed to use the GitHub OIDC provider."
  type        = string
  default     = "main"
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

variable "runner_service_account_id" {
  description = "Service account ID attached to ephemeral runner VMs."
  type        = string
  default     = "github-ephemeral-runner"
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
