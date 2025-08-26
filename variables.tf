variable "gcp_project_id" {
  type    = any
  default = "sligro-sbx"
}

variable "gcp_region" {
  description = "The GCP region for all resources."
  type        = string
  default     = "europe-west4"
}
