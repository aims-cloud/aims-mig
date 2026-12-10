# prov/run.py writes every value into /state/tf/mig.auto.tfvars.json (0600); nothing is
# passed on the command line, so no secret ever appears in a process listing.

variable "name" {
  description = "instance name"
  type        = string
}

variable "image_id" {
  description = "image UUID; empty when image_name is used"
  type        = string
  default     = ""
}

variable "image_name" {
  description = "image name; resolved through a data source when image_id is empty"
  type        = string
  default     = ""
}

# The smoke target has no cloud behind it, so it only has to accept the same shape the
# real targets do: run.py sends a UUID as flavor_id and anything else as flavor_name.
variable "flavor_id" {
  description = "flavor UUID; empty when flavor_name is used"
  type        = string
  default     = ""
}

variable "flavor_name" {
  description = "flavor name; empty when flavor_id is used"
  type        = string
  default     = ""
}

variable "networks" {
  description = "networks to attach, each a UUID or a network name"
  type        = list(string)
  default     = []
}

variable "security_groups" {
  description = "security group names (in-place change)"
  type        = list(string)
  default     = []
}

variable "key_pair" {
  description = "nova key pair name (ForceNew)"
  type        = string
  default     = ""
}

variable "availability_zone" {
  description = "availability zone (ForceNew)"
  type        = string
  default     = ""
}

variable "boot_volume_gb" {
  description = "> 0 boots from a new volume of this size instead of the ephemeral disk (ForceNew)"
  type        = number
  default     = 0
}

variable "config_drive" {
  description = "attach a config drive for guests without metadata service access (ForceNew)"
  type        = bool
  default     = false
}

variable "metadata" {
  description = "instance metadata; the mig_* keys below are merged on top"
  type        = map(string)
  default     = {}
}

variable "tags" {
  description = "instance tags (in-place change)"
  type        = list(string)
  default     = []
}

variable "enroll_token" {
  description = "job scoped enrollment token (§3.5); ignored on later runs"
  type        = string
  sensitive   = true
  default     = ""
}

variable "user_data" {
  description = "#cloud-config written by the module (decision 73); ignored on later runs"
  type        = string
  sensitive   = true
  default     = ""
}

variable "mig_server" {
  description = "server URL the agent in the VM talks to"
  type        = string
  default     = ""
}

variable "mig_report" {
  type    = string
  default = ""
}

variable "mig_request" {
  description = "job that created the VM"
  type        = string
  default     = ""
}

variable "mig_seq" {
  description = "action that created the VM"
  type        = string
  default     = ""
}

# The "local" target has no extra variables: the two test hooks it understands are metadata keys
# (`test_replace` forces a replacement, `test_fail_after_create` makes apply fail after the vm
# exists), so a job can reach them through the module's ordinary --metadata argument.

# Declared so the smoke target accepts the same tfvars the cloud targets do; there is no
# cloud here to wait for, so nothing reads them.
variable "create_timeout" {
  description = "unused here; the real targets wait this long for the instance"
  type        = string
  default     = "60m"
}

variable "update_timeout" {
  description = "unused here; the real targets wait this long for an in-place change"
  type        = string
  default     = "30m"
}

variable "delete_timeout" {
  description = "unused here; the real targets wait this long for the instance to disappear"
  type        = string
  default     = "45m"
}

# Mirrored from the cloud targets so the smoke target accepts the same specification. It
# creates nothing, but it does produce the dependent-resource outputs, so the rows run.py
# writes into /state/resources.json can be exercised without a cloud.
variable "boot_volume_precreate" {
  description = "stands in for a Cinder boot volume built before the instance"
  type        = bool
  default     = false
}

# openstack 타겟과 같은 모양을 지킨다 — run.py 가 두 타겟에 같은 tfvars 를 넘기므로,
# 여기 없으면 local 로 도는 시험이 "모르는 변수" 로 죽는다.
variable "data_volumes" {
  description = "mirror of the openstack variable; the stand-in below records it"
  type        = list(object({ size_gb = number, volume_type = optional(string, "") }))
  default     = []
}

# openstack 타겟과 같은 모양을 지킨다 — run.py 가 두 타겟에 같은 tfvars 를 넘긴다.
# local 에는 provider 가 없으니 쓰이지 않지만, 없으면 "모르는 변수" 로 죽는다.
variable "insecure" {
  type    = bool
  default = false
}

variable "cacert_file" {
  type    = string
  default = ""
}

variable "boot_volume_type" {
  description = "unused here; the volume type a real target would ask Cinder for"
  type        = string
  default     = ""
}

variable "volume_create_timeout" {
  description = "unused here; how long a real target waits for a volume"
  type        = string
  default     = "60m"
}

variable "floating_ip_pool" {
  description = "stands in for the external network a floating IP is taken from"
  type        = string
  default     = ""
}
