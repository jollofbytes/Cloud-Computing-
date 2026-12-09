variable "project_id" {
  description = "GCP project to deploy into"
  type        = string
  default     = "solar-attic-508721-n0"
}

variable "region" {
  description = "Region for everything (both web zones must be in it)"
  type        = string
  default     = "us-central1"
}

variable "web_zones" {
  description = "One web-server VM is created in each zone (two different zones, same region)"
  type        = map(string)
  default = {
    a = "us-central1-a"
    b = "us-central1-b"
  }
}

variable "listener_zone" {
  description = "Zone of the VM that runs the Pub/Sub listener and the course http-client"
  type        = string
  default     = "us-central1-c"
}

variable "web_machine_type" {
  type    = string
  default = "e2-small"
}

variable "listener_machine_type" {
  type    = string
  default = "e2-small"
}

variable "vm_image" {
  description = "Ubuntu 24.04 ships Python 3.12, which the course client (3.12 bytecode) needs"
  type        = string
  default     = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
}

variable "hw2_bucket" {
  description = "EXISTING HW2 bucket with the web pages. Read only; Terraform never creates or deletes it."
  type        = string
  default     = "cs528hww2"
}

variable "web_dir" {
  description = "Folder of HW2 pages inside the HW2 bucket"
  type        = string
  default     = "CS528-HW_2-output-x2Yenv"
}

variable "db_tier" {
  description = "Cloud SQL machine type. db-f1-micro is the cheapest; this DB only gets a few dozen rows."
  type        = string
  default     = "db-f1-micro"
}

variable "health_check_interval_sec" {
  description = "Load balancer health check: seconds between probes (also the probe timeout)"
  type        = number
  default     = 2
}

variable "unhealthy_threshold" {
  description = "Failed probes in a row before a backend is taken out of rotation"
  type        = number
  default     = 2
}

variable "ssh_source_ranges" {
  description = "Who may SSH to the HW10 VMs (used by test.sh to run the client and show the tables)"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}
