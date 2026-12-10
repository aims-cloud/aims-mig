# Contract shared by every target (TOFU_PROV.md "template contract"):
#   vm_id / vm_name / access_ip_v4 / fixed_ips  -> what run.py writes into /state/resources.json
#   mig_spec                                    -> the non-secret variables, the only source
#                                                  MIG_OP=update merges into (decision 76)
#   mig_template                                -> target name and contract version

output "vm_id" {
  value = terraform_data.vm.id
}

output "vm_name" {
  value = var.name
}

output "access_ip_v4" {
  value = ""
}

output "fixed_ips" {
  value = []
}

output "boot_volume_id" {
  value = var.boot_volume_gb > 0 && var.boot_volume_precreate ? terraform_data.boot_volume[0].id : ""
}

output "data_volume_ids" {
  value = terraform_data.data_volume[*].id
}

output "floating_ip" {
  value = var.floating_ip_pool != "" ? "198.51.100.10" : ""
}

output "floating_ip_id" {
  value = var.floating_ip_pool != "" ? terraform_data.floating_ip[0].id : ""
}

output "mig_spec" {
  description = "every non-secret variable; enroll_token and user_data are never echoed"
  value = {
    name                  = var.name
    image_id              = var.image_id
    image_name            = var.image_name
    flavor_id             = var.flavor_id
    flavor_name           = var.flavor_name
    networks              = var.networks
    security_groups       = var.security_groups
    key_pair              = var.key_pair
    availability_zone     = var.availability_zone
    boot_volume_gb        = var.boot_volume_gb
    boot_volume_precreate = var.boot_volume_precreate
    boot_volume_type      = var.boot_volume_type
    data_volumes          = var.data_volumes
    floating_ip_pool      = var.floating_ip_pool
    volume_create_timeout = var.volume_create_timeout
    config_drive          = var.config_drive
    metadata              = var.metadata
    tags                  = var.tags
    mig_server            = var.mig_server
    mig_report            = var.mig_report
    mig_request           = var.mig_request
    mig_seq               = var.mig_seq
    create_timeout        = var.create_timeout
    update_timeout        = var.update_timeout
    delete_timeout        = var.delete_timeout
  }
}

output "mig_template" {
  value = "local/1"
}
