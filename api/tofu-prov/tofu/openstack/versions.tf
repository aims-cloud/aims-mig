# OpenStack VM template — required providers and state backend (REDESIGN_PLAN_v2 §5.8, decisions 64/68).
#
# The provider version is pinned exactly (`= 3.4.0`, decision 68): the mirror under
# /opt/mig/tofu/plugins and the .terraform.lock.hcl baked into the image must agree,
# and `~>` would let a resynced mirror drift away from the lock.
#
# The backend block is empty on purpose — `prov/run.py` passes the state path at init time
# (`-backend-config=path=/state/terraform.tfstate`, TOFU_PROV.md "state"). The state lives on the
# /state volume rest-api mounts, so the container itself keeps nothing.

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    openstack = {
      source  = "registry.opentofu.org/terraform-provider-openstack/openstack"
      version = "= 3.4.0"
    }
  }

  backend "local" {}
}
