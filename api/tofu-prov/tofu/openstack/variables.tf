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
  description = "image name; the provider resolves it (boot_volume_gb > 0 needs image_id instead)"
  type        = string
  default     = ""
}

# Two ways to say the same thing. The field OpenStack deployments hand out is the UUID
# (OPENSTACK/variables.tf took flavor_id only), but a name is what people type, and
# 고려사항.ini records that sites add their own flavors, so there is no name standard.
# Exactly one of the two is set; main.tf enforces that.
variable "flavor_id" {
  description = "flavor UUID; empty when flavor_name is used (resize = in-place change, decision 70)"
  type        = string
  default     = ""
}

variable "flavor_name" {
  description = "flavor name; empty when flavor_id is used (resize = in-place change, decision 70)"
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

# Two ways to get a boot volume. Nova can build one from the image while it builds the
# instance (one resource, and Nova waits for it); or Cinder can build it first and the
# instance boots from a volume that already exists (two resources, and the volume gets a
# timeout of its own). OPENSTACK/modules/instance used the second one "대용량 이미지를 위해".
# Site images here are 1 GB (Linux) to 6 GB (Windows), which Nova handles, so the simple
# path is the default and this is the way out when an image is too big for it.
variable "boot_volume_precreate" {
  description = "build the boot volume in Cinder first instead of letting Nova do it (ForceNew)"
  type        = bool
  default     = false
}

variable "boot_volume_type" {
  description = "Cinder volume type for the boot volume; empty leaves the deployment default"
  type        = string
  default     = ""
}

# 복구용 추가 디스크. 마이그레이션 흐름에서 rest-api 가 source VM 의 디스크 스펙을 그대로
# 따라 붙이고 마지막에 복구용 20GB 를 더한다(20GB 고정).
#
# 수명 — **delete_on_termination 이라는 설정은 이 구조에 없다.** 3.4.0 스키마를 직접 뽑아
# 확인했다: openstack_compute_volume_attach_v2 는 device·instance_id·volume_id·multiattach·
# region·tag 뿐이고 openstack_blockstorage_volume_v3 에도 그 속성이 없다. 그 설정은 인스턴스의
# block_device 안에만 있다.
#
# 그래서 결과가 둘로 갈린다 — **같은 값으로 보이지만 근거가 다르니 함께 바꾸지 마라**:
#
#   Nova 가 인스턴스를 지울 때  → 볼륨은 남는다. 설정이 아니라 **구조** 때문이다. 이 볼륨은
#                                 인스턴스의 block_device 가 아니라 따로 attach 된 Cinder
#                                 자원이므로 Nova 가 건드릴 대상이 아니다.
#                                 (부팅 볼륨이 delete_on_termination=false 인 이유는 다르다 —
#                                  거기서는 Nova 가 먼저 지우면 tofu 의 삭제가 404 를 만난다.)
#   `tofu destroy` 를 부를 때   → **볼륨은 지워진다.** tofu 가 자원으로 들고 있으니 의존
#                                 그래프대로 detach 뒤 삭제한다.
#
# 뒤쪽이 주의할 자리다. 사용자는 복구용 20GB 가 "복구 후에도 남아야 한다" 고 확정했다
# (2026-09-29). `tofu destroy` 는 이 디스크를 지우므로, 남는다는 보장은 **destroy 가 불리지
# 않는다는 것**에서 온다. rest-api 가 destroy 를 부르는 경우는 둘뿐이다:
#
#   (가) 사용자가 정지에 `cleanup` 을 명시했다 — `sStateDir IS NOT NULL` 인 target
#   (나) 고아 보상 — `bProvPending = 1` 인 미완성 target (reaper)
#
# 성공한 target 은 (나)에서 빠진다. apply 가 종료 0 으로 끝나면 rest-api 가 그 표시를 내린다
# (`api/src/migrate/service.ts` 의 성공 분기). **그 코드가 없어서 2026-09-29 에 결함이 하나
# 있었다** — 표시가 성공 뒤에도 남고 보상 질의가 `m.sStatus IN (...,'completed')` 를 포함해서,
# 마이그레이션이 정상 완료되는 순간 reaper 가 이 디스크를 지웠다. 오늘까지 프로비저닝이 성공한
# 적이 없어 실패 경로만 돌았고 그래서 드러나지 않았다. 지금은 고쳐졌다.
#
# 남은 것은 (가)뿐이고 그것은 사람이 명시적으로 요청한 삭제다.
#
# VM 과 함께 사라지게 만들려면 인스턴스의 block_device 로 옮기면 되지만, 그러면 resources.json
# 에 볼륨 행이 남지 않아 실패한 실행이 흘린 볼륨을 아무도 못 찾는다.
#
# count 기반이라 중간 원소를 빼면 이후 원소가 재생성된다. update 에서 거부하므로 문제 없다.
variable "data_volumes" {
  description = "extra Cinder volumes attached in order; the last one is the recovery disk"
  type        = list(object({ size_gb = number, volume_type = optional(string, "") }))
  default     = []
}

# TLS toward the OpenStack API. **Not a VM setting** -- see provider.tf for why these cannot
# be left to OS_INSECURE / OS_CACERT in the environment.
variable "insecure" {
  description = "skip certificate verification toward the OpenStack API (OS_INSECURE)"
  type        = bool
  default     = false
}

variable "cacert_file" {
  description = "path *inside the container* to a PEM bundle for the OpenStack API (OS_CACERT)"
  type        = string
  default     = ""
}

variable "volume_create_timeout" {
  description = "how long to wait for a Cinder volume; a large image takes longer than an instance"
  type        = string
  default     = "60m"
}

# A floating IP is created for this VM and released with it. 고려사항.ini: "IP 는 Floating IP
# 새로 생성". The agent talks outward to MIG_SERVER, so this is only needed when something has
# to reach the VM; an empty pool means no floating IP at all.
variable "floating_ip_pool" {
  description = "external network to take a floating IP from; empty means none"
  type        = string
  default     = ""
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

# 보고용 주소. agent 가 등록·진행·완료를 보내는 곳이고 **mig_server(MQ)와 다른 서비스다.**
# cloud-init 이 없는 게스트는 메타데이터의 이 키만 보고 report_url 을 정한다(install.sh 가
# `mig_report` 를 읽는다) — 2026-09-29 첫 실기동에서 이 키가 빠져 있었다.
variable "mig_report" {
  description = "rest-api base url the agent reports to (metadata key mig_report)"
  type        = string
  default     = ""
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

# Field timings, taken from what OPENSTACK/modules/instance measured on a real deployment:
# 30m was not enough for large images, and Windows needed twice as long as Linux. rest-api
# raises them per request through the spec; these are the defaults a bare `docker run` gets.
variable "create_timeout" {
  description = "how long to wait for the instance to become ACTIVE"
  type        = string
  default     = "60m"
}

variable "update_timeout" {
  description = "how long to wait for an in-place change (a resize reboots the guest)"
  type        = string
  default     = "30m"
}

variable "delete_timeout" {
  description = "how long to wait for the instance to disappear"
  type        = string
  default     = "45m"
}
