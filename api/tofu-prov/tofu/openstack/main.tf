# One VM, exactly the changes decision 70 allows in place. See TOFU_PROV.md.

locals {
  # the four keys §3.5 relies on; they win over anything the job set
  mig_metadata = {
    mig_token   = var.enroll_token
    mig_server  = var.mig_server
    mig_report  = var.mig_report
    mig_request = var.mig_request
    mig_seq     = var.mig_seq
  }
}

# No image data source on purpose. `tofu destroy` reads data sources during its refresh, so a
# lookup here would have to succeed just to delete a VM - and it would fail once the image was
# retired. The provider resolves `image_name` itself, and boot-from-volume needs a real id, which
# the module requires up front (`--image` must be a UUID with `--boot-volume-gb`).

# Only built when boot_volume_precreate is on. delete_on_termination is left off for it below,
# so the volume is torn down by its own resource in dependency order rather than by Nova, which
# would delete it out from under the state.
resource "openstack_blockstorage_volume_v3" "boot" {
  count       = var.boot_volume_gb > 0 && var.boot_volume_precreate ? 1 : 0
  name        = "${var.name}-boot"
  size        = var.boot_volume_gb
  image_id    = var.image_id
  volume_type = var.boot_volume_type != "" ? var.boot_volume_type : null

  timeouts {
    create = var.volume_create_timeout
    delete = var.delete_timeout
  }
}

# 추가 디스크. 인스턴스보다 먼저 만들어지고(attach 가 인스턴스에 의존) destroy 에서는
# detach -> 볼륨 삭제 순으로 풀린다 — 의존 그래프가 순서를 보장하므로 depends_on 이 필요 없다.
resource "openstack_blockstorage_volume_v3" "data" {
  count       = length(var.data_volumes)
  name        = "${var.name}-data-${count.index + 1}"
  size        = var.data_volumes[count.index].size_gb
  volume_type = var.data_volumes[count.index].volume_type != "" ? var.data_volumes[count.index].volume_type : null

  timeouts {
    create = var.volume_create_timeout
    delete = var.delete_timeout
  }
}

# device 를 지정하지 않는다. 게스트 안의 이름(/dev/vdb...)은 attach 순서에 따르고 어차피
# 보장되지 않는데, 지정하면 그 이름이 안 쓰이는 하이퍼바이저에서 실패한다.
resource "openstack_compute_volume_attach_v2" "data" {
  count       = length(var.data_volumes)
  instance_id = openstack_compute_instance_v2.vm.id
  volume_id   = openstack_blockstorage_volume_v3.data[count.index].id
}

resource "openstack_compute_instance_v2" "vm" {
  name              = var.name
  flavor_id         = var.flavor_id != "" ? var.flavor_id : null
  flavor_name       = var.flavor_id == "" ? var.flavor_name : null
  image_id          = var.boot_volume_gb > 0 || var.image_id == "" ? null : var.image_id
  image_name        = var.boot_volume_gb > 0 || var.image_name == "" ? null : var.image_name
  key_pair          = var.key_pair != "" ? var.key_pair : null
  availability_zone = var.availability_zone != "" ? var.availability_zone : null
  config_drive      = var.config_drive
  security_groups   = length(var.security_groups) > 0 ? var.security_groups : null
  tags              = length(var.tags) > 0 ? var.tags : null
  user_data         = var.user_data != "" ? var.user_data : null
  metadata          = merge(var.metadata, local.mig_metadata)

  dynamic "network" {
    for_each = var.networks
    content {
      uuid = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
      network.value)) ? network.value : null
      name = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
      network.value)) ? null : network.value
    }
  }

  dynamic "block_device" {
    for_each = var.boot_volume_gb > 0 ? [1] : []
    content {
      uuid             = var.boot_volume_precreate ? openstack_blockstorage_volume_v3.boot[0].id : var.image_id
      source_type      = var.boot_volume_precreate ? "volume" : "image"
      destination_type = "volume"
      # a volume that already exists brings its own size and type
      volume_size = var.boot_volume_precreate ? null : var.boot_volume_gb
      volume_type = var.boot_volume_precreate || var.boot_volume_type == "" ? null : var.boot_volume_type
      boot_index  = 0
      # Nova's volume is Nova's to delete; Cinder's belongs to the resource above
      delete_on_termination = !var.boot_volume_precreate
    }
  }

  # a VM that is shut down cleanly before it is deleted does not corrupt the guest file system
  stop_before_destroy = true

  # a VM whose guest hangs still has to be deletable; OPENSTACK/modules/instance set this too
  force_delete = true

  timeouts {
    create = var.create_timeout
    update = var.update_timeout
    delete = var.delete_timeout
  }

  lifecycle {
    # the enrollment token is single use and job scoped; a later update must not rewrite the
    # cloud-init payload of a running VM (and must not replace it because the token differs).
    #
    # power_state is the one that bites: it defaults to "active", so an operator who shuts a
    # VM down outside of us turns every later update into an in-place change back to "active".
    # plan_is_safe() counts that as safe and applies it - and the VM someone deliberately
    # stopped mid-migration comes back up. Powering VMs on and off is not this container's
    # job (decision 70), so the field is simply not ours to reconcile.
    ignore_changes = [user_data, metadata["mig_token"], power_state]

    # exactly one of the two flavor fields. Checked here rather than in a variable validation
    # block because a validation cannot look at another variable.
    precondition {
      condition     = (var.flavor_id != "") != (var.flavor_name != "")
      error_message = "set exactly one of flavor_id (a UUID) and flavor_name."
    }
  }
}


# One resource, not two. The provider's floating IP takes a port_id, so creating it and
# attaching it is a single step: one thing to fail, and the release happens in dependency
# order without a separate association resource. Reusing an existing floating IP would need
# the two-resource form, and 고려사항.ini asks for a new one each time.
resource "openstack_networking_floatingip_v2" "vm" {
  count       = var.floating_ip_pool != "" ? 1 : 0
  pool        = var.floating_ip_pool
  description = var.name
  # the port the instance got on its first network; guarded because a plan that runs before
  # the instance exists (or against a template with no networks) has nothing to index
  port_id = length(openstack_compute_instance_v2.vm.network) > 0 ? openstack_compute_instance_v2.vm.network[0].port : null

  timeouts {
    create = var.create_timeout
    delete = var.delete_timeout
  }
}
