# The "local" target needs no provider at all: `terraform_data` is built into OpenTofu.
# That is what makes it usable as the start-up preflight template (decision 69) and in the test
# suite, where no provider mirror is mounted.
#
# The backend block is empty on purpose — `prov/run.py` passes the state path at init time
# (`-backend-config=path=/state/terraform.tfstate`).

terraform {
  required_version = ">= 1.12.0"

  required_providers {}

  backend "local" {}
}
