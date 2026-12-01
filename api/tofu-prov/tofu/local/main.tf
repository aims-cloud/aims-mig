# Provider-less stand-in for a cloud target (§5.8 smoke target "local").
#
# Same variables, same outputs and the same template.json contract as a real target, but it
# creates nothing outside the state. It is what the test suite provisions against (no
# OpenStack in CI) and what `tofu init -backend=false` checks at start-up when no provider
# mirror is mounted. `terraform_data` needs no provider at all, so it works in an empty image.
#
# It mirrors what the OpenStack provider does with the same inputs (decision 70):
#   in place -> flavor, metadata, security groups, tags, name        (resource `input`)
#   ForceNew -> image, networks, key pair, AZ, boot volume, config drive  (`triggers_replace`)
#   ignored  -> user_data and the enrollment token                   (referenced by neither)

locals {
  # mig_token is deliberately absent: the real template keeps it out of later plans with
  # `lifecycle { ignore_changes = [metadata["mig_token"]] }`, the injected value lives in
  # the VM's metadata, not in what an update compares.
  metadata = merge(var.metadata, {
    mig_server  = var.mig_server
    mig_request = var.mig_request
    mig_seq     = var.mig_seq
  })
}

resource "terraform_data" "vm" {
  input = {
    name            = var.name
    flavor_name     = var.flavor_id != "" ? var.flavor_id : var.flavor_name
    security_groups = var.security_groups
    tags            = var.tags
    metadata        = local.metadata
  }

  # `test_replace` stands in for a metadata key a real provider treats as ForceNew, so the plan
  # guard of MIG_OP=update (decision 70) can be exercised without a cloud.
  triggers_replace = [
    var.image_id,
    var.image_name,
    join(",", var.networks),
    var.key_pair,
    var.availability_zone,
    tostring(var.boot_volume_gb),
    tostring(var.boot_volume_precreate),
    tostring(var.config_drive),
    lookup(var.metadata, "test_replace", ""),
  ]
}

# apply fails *after* terraform_data.vm is in the state: decision 71 (the marker run.py writes
# into /state/resources.json before apply is what still tells rest-api to destroy). Driven through
# a metadata key so run.py needs no escape hatch for setting arbitrary variables.
resource "terraform_data" "fail" {
  count      = lookup(var.metadata, "test_fail_after_create", "") != "" ? 1 : 0
  depends_on = [terraform_data.vm]

  provisioner "local-exec" {
    command = "exit 1"
  }
}


# Stand-ins for the dependent resources a cloud target creates. They hold no cloud object,
# but they give run.py something to record and destroy, which is what is being tested.
resource "terraform_data" "boot_volume" {
  count = var.boot_volume_gb > 0 && var.boot_volume_precreate ? 1 : 0
  input = { name = "${var.name}-boot", size = var.boot_volume_gb, type = var.boot_volume_type }
}

resource "terraform_data" "data_volume" {
  count = length(var.data_volumes)
  input = { name = "${var.name}-data-${count.index + 1}", size = var.data_volumes[count.index].size_gb }
}

resource "terraform_data" "floating_ip" {
  count = var.floating_ip_pool != "" ? 1 : 0
  input = { pool = var.floating_ip_pool, vm = terraform_data.vm.id }
}
