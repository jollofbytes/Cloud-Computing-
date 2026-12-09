terraform {
  required_version = ">= 1.6"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.46"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
  }
}

# Credentials: deploy.sh sets GOOGLE_OAUTH_ACCESS_TOKEN from `gcloud auth print-access-token`,
# so no key file is needed (and none is ever written).
provider "google" {
  project = var.project_id
  region  = var.region
}
