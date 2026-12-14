# Authentication comes from the OS_* environment rest-api puts on the container and
# prov/cloud.py checks (decision 67): OS_AUTH_URL, OS_APPLICATION_CREDENTIAL_ID,
# OS_APPLICATION_CREDENTIAL_SECRET, OS_AUTH_TYPE, OS_USERNAME, OS_PASSWORD,
# OS_USER_DOMAIN_NAME, OS_PROJECT_*, OS_REGION_NAME, OS_INTERFACE.
#
# **TLS is the exception: it has to be written here, not left to the environment.**
# The provider reads authentication from OS_* but it does **not** read OS_INSECURE or
# OS_CACERT -- measured against 3.4.0 on 2026-09-29:
#
#   OS_INSECURE=true in the environment      -> "tls: failed to verify certificate:
#                                               x509: certificate signed by unknown authority"
#   insecure = true in this block            -> 401 from Keystone (TLS was bypassed)
#
# That is why a whole `tofu apply` died on an untrusted certificate while every link in the
# chain from the database column to the container environment looked correct. The value was
# arriving; nothing was reading it.
#
# So run.py passes these two as tfvars, taken from the same OS_INSECURE / OS_CACERT that
# cloud.py already validates. They are **connection settings, not VM settings**: they are
# injected on every operation from the current credential, and deliberately kept out of
# mig_spec so a destroy uses today's credential rather than the one the VM was created with.

provider "openstack" {
  insecure = var.insecure
  # null leaves the provider's own default; "" would be read as "use this path" and fail.
  cacert_file = var.cacert_file != "" ? var.cacert_file : null
}
