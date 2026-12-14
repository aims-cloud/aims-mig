# Contract shared by every target (TOFU_PROV.md "template contract"):
#   vm_id / vm_name / access_ip_v4 / fixed_ips  -> what run.py writes into /state/resources.json
#   mig_spec                                    -> the non-secret variables, the only source
#                                                  MIG_OP=update merges into (decision 76)
#   mig_template                                -> target name and contract version

output "vm_id" {
  value = openstack_compute_instance_v2.vm.id
}

output "vm_name" {
  value = openstack_compute_instance_v2.vm.name
}

output "access_ip_v4" {
  value = openstack_compute_instance_v2.vm.access_ip_v4
}

output "fixed_ips" {
  value = [for n in openstack_compute_instance_v2.vm.network : n.fixed_ip_v4 if n.fixed_ip_v4 != ""]
}

# Dependent resources rest-api has to be able to clean up if this VM is torn down; empty
# strings when the feature is off, so the shape of the output never changes.
output "boot_volume_id" {
  value = var.boot_volume_gb > 0 && var.boot_volume_precreate ? openstack_blockstorage_volume_v3.boot[0].id : ""
}

# 목록이다 — 빈 목록이면 추가 디스크가 없다. run.py 가 원소마다 resources.json 행을 만든다.
output "data_volume_ids" {
  value = openstack_blockstorage_volume_v3.data[*].id
}

output "floating_ip" {
  value = var.floating_ip_pool != "" ? openstack_networking_floatingip_v2.vm[0].address : ""
}

output "floating_ip_id" {
  value = var.floating_ip_pool != "" ? openstack_networking_floatingip_v2.vm[0].id : ""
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
  value = "openstack/1"
}
