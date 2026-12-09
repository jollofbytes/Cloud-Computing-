output "lb_ip" {
  description = "Load balancer address: http://<lb_ip>/<web_dir>/1.html"
  value       = google_compute_address.lb.address
}

output "web_dir" {
  value = var.web_dir
}

output "web_vms" {
  description = "web VM name => zone"
  value       = { for k, vm in google_compute_instance.web : vm.name => vm.zone }
}

output "listener_vm" {
  value = { name = google_compute_instance.listener.name, zone = google_compute_instance.listener.zone }
}

output "db_instance" {
  value = google_sql_database_instance.db.name
}

output "db_connection" {
  value = google_sql_database_instance.db.connection_name
}

output "code_bucket" {
  value = google_storage_bucket.code.name
}

output "topic" {
  value = google_pubsub_topic.forbidden.name
}

output "subscription" {
  value = google_pubsub_subscription.forbidden.name
}
