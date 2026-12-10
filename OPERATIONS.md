# 운영자 안내

`scripts/setup.sh` 가 끝난 뒤에 사람이 채우는 것들이다. 스택은 떠 있지만 그 상태로는 작업을
받지 못한다.

설치는 `README.md` 의 「빌드 및 실행」, 포트와 망 요건은 「네트워크 요건」에 있다.

| 절 | 내용 | 빠뜨리면 |
|------|------|------|
| 1 | 관리자 토큰 | API 를 부를 수 없다 |
| 2 | 저장소 열기 | 백업 이미지를 쌓을 곳이 없다 |
| 3 | 저장소 등록 | 작업이 저장소를 고를 수 없다 |
| 4 | 대상 클라우드 자격증명 | 대상 VM 을 만들 수 없다 |
| 5 | 에이전트 등록 | 원본이 목록에 없다 |
| 6 | 작업 걸기 | — |
| 7 | 문제 찾기 | — |

`<관리 VM>` 은 client VM 이 보는 주소다. `grep BIND_ADDR env/root.env` 로 확인한다.

---

## 1. 관리자 토큰

관리 VM 에서 발급한다.

```bash
cd /project
scripts/bootstrap_admin_token.sh
```

찍힌 `mus_...` 를 파일에 넣는다. 원문은 한 번만 보인다. DB 에는 해시만 들어간다.

```bash
printf %s 'mus_...' > test/token && chmod 600 test/token
```

아래 예시는 이 값을 쓴다.

```bash
TOKEN=$(cat /project/test/token)
API=http://<관리 VM>:3000/api/v1
```

### 이미 토큰이 있다고 거부될 때

```
[실패] 살아 있는 admin 토큰이 이미 1개 있다
```

원문을 갖고 있으면 그것을 쓴다. 잃었으면 새로 만들고 옛 것을 폐기한다.

```bash
scripts/bootstrap_admin_token.sh --force
printf %s 'mus_...' > test/token && chmod 600 test/token

curl -sS "$API/tokens" -H "Authorization: Bearer $TOKEN"
curl -sS -X DELETE "$API/tokens/<옛 id>" -H "Authorization: Bearer $TOKEN"
```

폐기는 행을 지우지 않고 `revoked_at` 을 박는다. 목록에 `active: false` 로 남는다.

### 토큰이 두 종류다

| 키 | 접두 | 쓰는 곳 |
|------|------|------|
| rest-api 토큰 | `mus_` | 사람과 화면이 rest-api 를 부를 때 |
| MQ API 키 | `mgt_` | rest-api 가 MQ 에 명령을 넣을 때 (`MIG_CMD_API_KEY`) |

`mgt_` 는 `setup.sh` 가 발급해 `env/root.env` 에 넣어 둔다. 꾸러미(`install.sh`)로 세웠으면
직접 넣는다.

```bash
docker compose run --rm -T mig-mq-cli create-api-key --role operator --name rest-api
${EDITOR:-vi} env/root.env     # MIG_CMD_API_KEY=
docker compose up -d api
```

비어 있으면 기동은 된다. 첫 작업 등록에서 막힌다.

---

## 2. 저장소 열기

`prereq.sh` 가 `/srv/mig-repository` 와 nfs 서버를 만든다. `/etc/exports` 는 손대지 않는다.
관리 VM 에서 한 줄 넣는다.

```bash
grep -q '/srv/mig-repository' /etc/exports 2>/dev/null \
  || echo '/srv/mig-repository  <client 대역>(rw,sync,no_subtree_check,no_root_squash)' \
     | sudo tee -a /etc/exports
sudo exportfs -ra
sudo exportfs -v
```

`<client 대역>` 은 원본 VM 과 대상 VM 이 들어가는 대역이다. `setup.sh` 가 끝에 이 호스트의
넷마스크로 계산한 값을 찍어 준다.

| 옵션 | 이유 |
|------|------|
| `rw` | 대상 VM 이 백업 이미지를 쓴다 |
| `sync` | 쓰기를 확인하고 응답한다 |
| `no_subtree_check` | 큰 파일을 오래 쓰는 동안 핸들이 깨지지 않는다 |
| `no_root_squash` | agent 가 root 로 돈다. 없으면 root 쓰기가 `nobody` 로 떨어진다 |

`no_root_squash` 는 허용 대역의 root 에게 서버 root 권한을 준다. 대역을 좁게 적는다.
`*` 로 열지 않는다.

### 마운트 확인

원본 VM 에서 한다. exports 가 들어간 것과 쓰기가 되는 것은 다르다.

```bash
showmount -e <관리 VM>
sudo mkdir -p /mnt/t
sudo mount -t nfs <관리 VM>:/srv/mig-repository /mnt/t
sudo touch /mnt/t/.probe && ls -l /mnt/t/.probe
sudo rm /mnt/t/.probe && sudo umount /mnt/t
```

파일 소유자가 `root` 여야 한다. `nobody` 면 `no_root_squash` 가 빠졌다.

원본 VM 에 `nfs-common`(RHEL 계열은 `nfs-utils`)이 필요하다. 없으면 `enroll_agent.sh` 가
끝에 알려 준다.

---

## 3. 저장소 등록

`/etc/exports` 는 NFS 를 여는 것이다. 플랫폼이 쓰려면 DB 에 등록한다. `operator` 권한.

```bash
curl -sS -X POST "$API/repositories" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{
    "type": "nfs",
    "system_name": "mig-repo",
    "ip": "<관리 VM>",
    "remote_path": "/srv/mig-repository"
  }'
```

| 칸 | 필수 | 값 |
|------|------|------|
| `type` | ● | `nfs` · `cifs` · `local` |
| `system_name` | ● | 목록에 보일 이름 |
| `ip` | | 서버 주소 (`nfs`·`cifs`) |
| `remote_path` | | 서버 쪽 경로 |
| `remote_user` · `remote_password` · `remote_domain` | | `cifs` |
| `local_path` | | `local` |

돌려받은 id 가 `config.env` 의 `REPO=` 다.

```bash
curl -sS "$API/repositories" -H "Authorization: Bearer $TOKEN"
```

`POST /repositories/verify` 는 형식만 본다. 마운트는 하지 않는다.

---

## 4. 대상 클라우드 자격증명

env 파일이 아니라 DB 로 들어간다. `env/openstack.cloud.yaml` 과 `env/openstackrc.sh` 는
참고본이고 코드가 읽지 않는다. 등록한 값은 `OPENSTACK_SECRET_KEY` 로 암호화된다.
`admin` 권한.

### 받아 올 것

| 종류 | 권장 |
|------|------|
| application credential (id + secret) | ● 범위가 발급 시점에 박힌다. 프로젝트·도메인 칸이 필요 없다 |
| openrc 파일 (`OS_*`) | 비밀번호가 DB 에 저장된다 |

openrc 를 그대로 넣는 기능은 없다. 칸을 손으로 옮긴다.

### application credential 발급

openrc 가 선행 조건이다. 로그인한 사용자가 자기 권한의 일부를 떼어 주는 방식이다.
그 비밀번호는 한 번만 쓰고 DB 에는 들어가지 않는다.

```bash
apt-get install -y python3-openstackclient    # 없으면

source openrc.sh
openstack token issue >/dev/null && echo "로그인 OK"
openstack application credential create zconverter
```

`id` 와 `secret` 이 나온다. `secret` 은 한 번만 보인다.

로그인 없이 발급만 하면 이렇게 거부된다.

```
Missing value auth-url required for auth plugin password
```

CLI 를 계속 쓸 거면 `~/.config/openstack/clouds.yaml` 에 둔다. 권한 `600`.

```yaml
clouds:
  zc:
    auth_type: v3applicationcredential
    auth:
      auth_url: http://<keystone>:5000/v3
      application_credential_id: ...
      application_credential_secret: ...
    region_name: RegionOne
    interface: public
    identity_api_version: 3
```

`export OS_CLOUD=zc` 로 쓴다. 우리 API 가 보여 주지 않는 것(서브넷 CIDR 등)을 볼 때 쓴다.

### openrc ↔ 요청 필드

| openrc | 필드 |
|---|---|
| `OS_AUTH_URL` | `auth_url` |
| `OS_USERNAME` | `username` |
| `OS_PASSWORD` | `password` |
| `OS_PROJECT_ID` | `project_id` |
| `OS_PROJECT_NAME` | `project_name` |
| `OS_USER_DOMAIN_NAME` | `user_domain_name` |
| `OS_PROJECT_DOMAIN_NAME` | `project_domain_name` |
| `OS_PROJECT_DOMAIN_ID` | `project_domain_id` |
| `OS_REGION_NAME` | `region` |
| `OS_INTERFACE` | `interface` |
| `OS_IDENTITY_API_VERSION` | 보내지 않는다. v3 고정 |

`auth_url` 은 Keystone 주소다. 관리 VM 주소가 아니다.

`http://` 도 받는다. 응답에 「비밀번호가 그대로 흐른다」 경고가 함께 온다. 정상이다.

### 등록 — application credential

```bash
curl -sS -X POST "$API/cloud-credentials" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{
    "display_name": "mdc-openstack",
    "auth_url": "http://<keystone>:5000/v3",
    "app_credential_id": "...",
    "app_credential_secret": "...",
    "region": "RegionOne",
    "interface": "public"
  }'
```

### 등록 — 비밀번호

`auth_type` 을 주고 프로젝트 범위를 적는다.

```bash
curl -sS -X POST "$API/cloud-credentials" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{
    "display_name": "mdc-openstack",
    "auth_type": "v3password",
    "auth_url": "http://<keystone>:5000/v3",
    "username": "...",
    "password": "...",
    "project_name": "...",
    "user_domain_name": "Default",
    "project_domain_name": "Default",
    "region": "RegionOne"
  }'
```

`project_id` 와 `project_name` 이 둘 다 없으면 거부된다. 범위 없는 토큰으로는 자원이 보이지
않는다. application credential 은 범위가 박혀 있어 적지 않는다.

두 방식의 칸을 섞으면 거부된다.

| 칸 | 필수 | 값 |
|------|------|------|
| `auth_url` | ● | Keystone v3 주소 |
| `auth_type` | | `v3applicationcredential`(기본) · `v3password` |
| `app_credential_id` · `app_credential_secret` | 방식에 따라 | application credential |
| `username` · `password` | 방식에 따라 | 비밀번호 |
| `project_id` 또는 `project_name` | 비밀번호 방식 ● | 범위 |
| `user_domain_name` · `project_domain_name` · `project_domain_id` | | 도메인 |
| `display_name` · `region` | | 표시 이름, 리전 |
| `interface` | | `public` · `internal` · `admin` |
| `ca_cert` | | PEM 전문 |
| `insecure` | | `true` 면 인증서 검증을 건너뛴다 |
| `floating_ip_pool` · `boot_volume_precreate` | | 프로비저닝 동작 |

`OPENSTACK_SECRET_KEY` 를 잃으면 저장된 자격증명을 되살릴 수 없다. `env/root.env` 를 백업
대상에 둔다.

### 등록 직후에는 목록이 비어 있다

자원 목록은 캐시에서 읽는다. 캐시를 채우는 동기화는 두 때에만 돈다.

| 언제 |
|------|
| api 기동 60초 뒤 한 번 |
| 그 뒤 `OPENSTACK_SYNC_INTERVAL_HOURS` 마다 (기본 24시간) |

수동 트리거는 없다. 스택을 띄운 뒤에 자격증명을 넣으면 그 60초가 이미 지나 있다. 등록이
`201` 인데 목록이 `0개` 면 이 경우다. api 를 다시 띄운다.

```bash
cd /project && docker compose restart api
sleep 70
docker compose logs --since=3m api | grep openstack
```

```
[openstack] 자격증명 1 동기화: 112건 확인, 0건 은퇴, 실패 volume_type
```

종류가 「건너뜀」으로 나오는 것은 그 OpenStack 의 카탈로그에 해당 엔드포인트가 없다는
뜻이다. 쓰지 않는 종류면 넘어간다.

### 자원 고르기

```bash
curl -sS "$API/platforms" -H "Authorization: Bearer $TOKEN"
curl -sS "$API/policies/image?platform=1" -H "Authorization: Bearer $TOKEN"
```

종류는 `image` · `flavor` · `network` · `security_group` · `volume_type` ·
`availability_zone` · `floating_ip_pool` 이다.

후보가 여럿인 칸은 자동으로 고르지 않는다. 아래 셋은 틀리면 조용히 실패한다.

**IMAGE — 원본의 OS 와 펌웨어가 같은 것.** 이미지 이름에 `bios` / `uefi` 가 붙어 있다.
펌웨어가 어긋나면 옮긴 디스크로 부팅하지 못한다. 원본에서 확인한다.

```bash
grep PRETTY_NAME /etc/os-release
[ -d /sys/firmware/efi ] && echo UEFI || echo BIOS
lsblk -bndo SIZE /dev/vda | awk '{printf "%.0fG\n", $1/1024/1024/1024}'
```

`IMAGE` 에는 uuid 를 넣는다.

**NETWORK — 관리 VM 에 닿는 대역.** 대상 VM 은 뜬 뒤 관리 VM 의 `3000`·`8000`·`8088` 에
붙는다. 다른 대역이면 등록이 오지 않는다. 우리 API 는 서브넷 uuid 만 보여 준다.

```bash
export OS_CLOUD=zc
openstack server list -f value -c Name -c Networks     # 관리 VM 이 쓰는 네트워크
openstack subnet list -f value -c Name -c Subnet
```

`NETWORK` 에는 이름을 넣는다.

**SECURITY_GROUP — uuid 를 쓴다.** `default` 는 프로젝트마다 있어 목록에 여러 개로 나온다.
이름으로는 가릴 수 없다.

```bash
export OS_CLOUD=zc
PROJ=$(openstack token issue -f value -c project_id)
openstack security group list -f value -c ID -c Name -c Project | grep "$PROJ"
```

**FLAVOR — 비워 둔다.** 비우면 rest-api 가 원본 스펙을 담는 가장 작은 flavor 를 고른다. 그
flavor 가 쓸 수 없는 것일 때만 적는다. GPU flavor 가 잡혀 인스턴스가 ACTIVE 가 되지 못한
사례가 있다.

**AVAILABILITY_ZONE** 은 후보가 하나뿐이면 그것을 넣는다. 보통 `nova`.

### 꾸러미로 세운 경우

`site.env` 에 `OS_*` 를 적으면 `install.sh` 가 자격증명 등록, 플랫폼·정책 조회, `config.env`
채우기까지 한다. 후보가 여럿인 칸만 비워 두고 목록을 찍어 준다.

복제(`setup.sh`)로 세우면 `site.env` 가 없으므로 이 절을 손으로 한다.

---

## 5. 에이전트 등록

원본 VM 에서 돌린다. 관리 VM 의 IP 하나만 준다. 번들 주소와 해시는 거기서 받아온다.

```bash
scp root@<관리 VM>:/project/deploy/site/enroll_agent.sh /tmp/
scp root@<관리 VM>:/project/scripts/install_agent.sh    /tmp/
cd /tmp && chmod +x enroll_agent.sh

./enroll_agent.sh <관리 VM> --check
./enroll_agent.sh <관리 VM>
```

`install_agent.sh` 를 같이 옮기는 것은 `enroll_agent.sh` 가 같은 디렉토리에서 찾기 때문이다.

등록 토큰은 필요 없다. `REPORT_REGISTRATION` 기본값이 `open` 이라 토큰 없는 첫 등록을 받고,
agent 가 받은 VM 토큰을 저장한다.

끝에 `vm_id` 를 찍는다. 그 값이 `config.env` 의 `SOURCE=` 다.

```
✓ 등록 완료 — vm_id = vm-2404791111f4
```

### 이미 깔려 있을 때

번들의 `install.sh` 는 기존 `agent.conf` 를 덮어쓰지 않는다. 옛 관리 VM 을 보던 VM 에 다시
깔면 바이너리만 바뀌고 주소는 옛 곳을 가리킨다. 설치는 성공으로 보이고 등록은 안 된다.
`enroll_agent.sh` 는 설치 뒤 `command_url`·`report_url` 을 확인하고 맞춘다.

바이너리까지 다시 깔려면 `--force` 를 준다.

**주소가 바뀌면** `enroll_agent.sh` 가 옛 `state/` 를 `state.old-site.<시각>` 으로 비켜 둔다
(지우지 않는다). 토큰·vm id·명령 커서가 거기 있다.

**주소가 그대로인데 관리 VM 을 다시 깔았으면 `--reset-state` 를 줘야 한다.**

```bash
sudo ./enroll_agent.sh <관리 VM IP> --reset-state
```

주소가 같으면 위 검사가 「고칠 것 없음」으로 끝나 `state/` 를 비키지 않는다. 그런데 관리 VM
을 다시 깔면 DB 가 새것이라 **그 vm id 를 아무도 모른다.** 스크립트는 관리 VM 의 DB 를 볼
수단이 없어 이것을 가릴 수 없다 — 그래서 운영자가 알려 준다.

빠뜨리면 이렇게 된다.

| 남는 것 | 결과 |
|------|------|
| `state/vm.json` 의 옛 vm id | 보고가 `422 vm_id_mismatch` 로 거부된다 |
| `state/inbox.json` 의 옛 명령 커서 | 새 관리 VM 은 seq 1 부터 발행하는데 커서가 앞서 있으면 그 명령들이 **배달되지 않는다**(MQ 가 `nSeq > after` 로만 내보낸다) — 작업이 imaging 에서 멈추고 **오류가 한 줄도 안 난다.** MQ 쪽 판에 따라 더 나빠질 수 있다 — 아래 「MQ 서버 판에 따라 다른 것」을 보라 |
| `state/seen.jsonl` 의 옛 명령 기록 | 끝낸 명령의 기록이다. **중복 제거 키가 번들 판에 따라 다르다** — 아래 「번들 판에 따라 다른 것」을 보라. 옛 키(`command_id`)로 도는 agent 는 관리 VM 을 다시 깔면 MQ 의 `vm_command.nID`(DB `mig_manager`)가 1 부터 다시 나오므로 **id 가 겹치는 새 명령을 「이미 했다」로 보고 실행 없이 ack** 한다. **위 커서와 증상이 같고 원인이 다르다** — 커서는 앞선 구간만 삼키지만 이쪽은 id 가 겹치는 동안 계속 삼킨다 |

**번들 판에 따라 다른 것.** `--reset-state` 는 어느 판에서도 필요하다. 아래는 빠뜨렸을 때
무엇이 자동으로 걸러지는지의 차이다.

| | b29 이전 | b29 이후 |
|------|------|------|
| `seen.jsonl` 중복 제거 키 | `command_id`(MQ `vm_command.nID`) — 재설치로 1 부터 다시 나오면 겹친다 | 봉투의 `message_id`(uuid) — 재설치로 겹치지 않는다 |
| `inbox.json` 커서 | 백엔드 기록이 없다 | 커서에 백엔드를 함께 적고, 백엔드가 바뀌면 **스스로 0 으로 되돌린다** |

**둘 다 옛 파일에는 안 듣는다.** `seen.jsonl` 의 b29 이전에 쓰인 줄은 uuid 가 없어 계속
`command_id` 로 대조되므로 **그 줄들이 보관 기간으로 사라지기 전까지 옛 충돌이 남는다.**
`inbox.json` 도 b29 이전에 쓰인 커서 파일은 백엔드 기록이 없어 **판단 대상이 아니다** —
그 agent 가 b29 로 올라간 뒤 **커서를 한 번 저장한 다음부터** 걸린다(명령 하나를 처리하면
일어난다). **그래서 번들을 올렸다고 이 절을 건너뛰면 안 된다.**

**MQ 서버 판에 따라 다른 것.** 위 표는 **agent 번들**의 차이다. 커서 쪽에는 **MQ 서버**의
차이가 하나 더 있고, 번들과 **따로 배포된다**(관리 VM 의 MQ 컨테이너를 다시 빌드할 때 바뀐다).

| | 가드 이전 | 가드 이후 |
|------|------|------|
| 앞선 커서로 폴링할 때 | MQ 가 **배달되지 않은 명령까지** `implicit` 으로 ack 했다 — 명령이 **아예 사라진다** | 배달된 행만 ack 한다(`nDeliveryCount > 0`) — 미배달 명령은 **ack 되지 않고 남는다** |

**증상은 양쪽이 같다**(imaging 멈춤, 오류 0줄). 다른 것은 **명령이 남아 있는지**다. 가드 이후에는
`vm_command` 에 그 행이 `dtAckedAt IS NULL` · `nDeliveryCount = 0` 으로 보이므로 **DB 에서 원인이
보인다.** 가드 이전에는 `dtAckedAt` 이 찍히고 `sAckMode = 'implicit'` 이라 「처리된 명령」으로
읽혔다 — 그것이 원인에서 가장 먼 모양이었다.

끝에 **「새로 받은 id 입니다」**가 붙으면 비키고 새로 등록된 것이다. 「기존 vm_id 를 그대로
씁니다」는 **등록을 건너뛴 것**이고, 관리 VM 을 그대로 쓰는 중이면 그것이 정상이다
(`state/` 에 쓸 수 있는 vm id 가 있으면 agent 는 등록하지 않는다).

자세한 것은 7절의 「관리 VM 을 다시 깔았을 때」.

### 목록 확인

```bash
curl -sS "$API/servers" -H "Authorization: Bearer $TOKEN"
```

---

## 6. 작업 걸기

```bash
cd /project/test
cp config.env.example config.env
```

`config.env` 를 채운다. 앞 절들에서 나온 값이 모인다.

| 칸 | 값 | 얻는 곳 |
|------|------|------|
| `API` | `http://<관리 VM>:3000/api/v1` | — |
| `TOKEN_FILE` | `token` | 1절 |
| `PLATFORM` | 번호 | `GET /platforms` |
| `IMAGE` | uuid | `GET /policies/image?platform=1` |
| `NETWORK` | 이름 | `openstack server list` |
| `SECURITY_GROUP` | uuid | `openstack security group list` |
| `AVAILABILITY_ZONE` | 보통 `nova` | `GET /policies/availability_zone?platform=1` |
| `FLAVOR` | 비워 둔다 | — |
| `SOURCE` | `vm_id` | 5절, 또는 `GET /servers` |
| `REPO` | id | `GET /repositories` |
| `REPO_TYPE` | `nfs` | 3절 |
| `REPO_PATH` | `<관리 VM>:/srv/mig-repository` | — |
| `REPO_MOUNT_PATH` | `/mnt/repository` | 대상 VM 안에서 붙을 자리 |

빈 칸이 `FLAVOR` 하나인지 본다.

```bash
grep -nE '^[A-Z_]+=$' config.env
```

### 채운 예

```
API=http://192.168.3.167:3000/api/v1
TOKEN_FILE=token
PLATFORM=1
IMAGE=81b17675-5738-4cec-a7bf-976477c1599f     # ubuntu24.04_x64_uefi
NETWORK=external_net                            # 192.168.0.0/22
SECURITY_GROUP=791909c2-275d-4791-85d2-1623b4a6ef57
AVAILABILITY_ZONE=nova
FLAVOR=
SOURCE=vm-6b7cc329ca58
REPO=21
REPO_TYPE=nfs
REPO_PATH=192.168.3.167:/srv/mig-repository
REPO_MOUNT_PATH=/mnt/repository
```

### 실행

```bash
./migrate_full.sh
```

요청부터 모니터링까지 한 줄로 한다. 끝나면 스스로 끊는다.

---

## 7. 문제 찾기

```bash
cd /project
scripts/stack.sh status        # 서비스가 떠 있나
scripts/stack.sh verify        # 구성요소끼리 닿나
scripts/control.sh             # 화면
```

### 로그를 어디서 보나

작업이 끝나면 `migrate_full.sh` 가 한곳에 모아 둔다. **먼저 볼 것은 `timeline.log` 다.**

```
test/out/<작업이름>/logs/
├── timeline.log           사람이 읽는 시간순 기록
├── migration.json         최종 상태·명령별 시각
├── progress-log.json      벤더 줄 원문
├── prov-01-spec.json      프로비저닝에 보낸 사양
├── prov-01-result.json    프로비저닝 결과 — 실패 원인이 여기 있다
└── container-구간.log     api·mq 로그의 이 작업 구간
```

**프로비저닝이 실패하면 `prov-01-result.json` 을 본다.** `timeline.log` 에는 증상만 남고
원인은 그 파일의 `error.detail` 에 있다.

그 밖의 자리.

| 무엇 | 어디 |
|------|------|
| agent | 원본·대상 VM 의 `/opt/mig/agent/logs/agent.log` |
| 서비스 | `docker compose logs api` · `logs mig-mq-api` |
| tofu 실행 | `/var/lib/mig/prov/<요청 id>-01/logs/` |

### 겪은 오류와 대응

**설치·기동**

| 메시지 | 원인 | 대응 |
|------|------|------|
| `docker 가 없습니다` 로 0단계가 멈춘다 | 맨 VM | `setup.sh --yes` 로 돌리면 `prereq.sh` 를 불러 설치한다 |
| `비대화형 실행에서는 --yes 없이 진행하지 않는다` | `first_run.sh` 가 `.env` 를 고치려는데 tty 가 없다 | `setup.sh --yes` 로 돌린다 |
| `ubuntu` 가 `setup.sh` 를 읽지 못한다 | 복제할 때 umask 가 077 이어서 `/project` 가 `0700` | `umask 022` 로 다시 복제한다 |
| `required variable MIG_PROVISION_IMAGE is missing a value` | `.env` 에 그 칸이 없다. compose 는 기본값을 두지 않는다 | `docker image ls \| grep tofu-prov` 의 태그를 `env/root.env` 에 적는다 |

**토큰·자격증명**

| 메시지 | 원인 | 대응 |
|------|------|------|
| `[실패] 살아 있는 admin 토큰이 이미 1개 있다` | 이미 발급됐다. 원문은 다시 볼 수 없다 | `--force` 로 새로 만들고 옛 id 를 `DELETE /tokens/<id>` 로 폐기 (1절) |
| `Missing value auth-url required for auth plugin password` | `openstack` 명령이 로그인되지 않았다 | `source openrc.sh` 를 먼저 한다 (4절) |
| `auth_url 이 평문 http 다` 경고 | http 로 등록했다 | 경고이고 거부가 아니다. 그대로 저장된다 |
| 자원 목록이 전부 `0개` | 동기화가 아직 안 돌았다. 기동 60초 뒤 1회 + 24시간 간격 | `docker compose restart api` 하고 70초 기다린다 (4절) |

**작업 실행**

| 메시지 | 원인 | 대응 |
|------|------|------|
| `MIG_CMD_API_KEY 가 없어 MQ 서버에 명령을 넣을 수 없다` | 비워 둔 칸이 그대로다 | operator 키를 발급해 `env/root.env` 에 넣고 `up -d api` (1절) |
| 작업이 「시작됨」에 남고 VM 이 생기지 않는다 | `MIG_PROVISION_MODE` 가 `disabled` | `.env` 에서 `docker` 로 바꾸고 `up -d api` |
| `No such image: tofu-prov:2.0.0-bNN` | `.env` 의 태그와 실제 이미지가 다르다 | `docker image ls \| grep tofu-prov` 의 태그로 맞추고 `up -d api` |
| `cannot read the provider mirror ... (PermissionError)` | 미러 디렉토리가 `0700` 이다. 컨테이너는 `mig`(uid 10001)로 돈다 | `chmod -R a+rX api/tofu-prov/plugins` |
| `resources.json 이 없다 — 컨테이너가 쓰기 전에 죽었을 수 있다` | 증상이다. 원인은 따로 있다 | `prov-01-result.json` 의 `error.detail` 을 본다 |
| `tofu init` 이 조용히 실패한다 | `MIG_PROVISION_PLUGIN_DIR` 이 없는 경로를 가리킨다 | 실재하는 미러 경로로 맞춘다 |
| 작업이 imaging 에서 멈춘다. **오류가 한 줄도 안 난다** | **원인이 둘이고 증상이 같다.** ① 옛 `state/inbox.json` 커서가 남았다 — 새 관리 VM 은 seq 1 부터 발행하는데 커서가 앞서 있으면 그 명령들이 **배달되지 않는다**(옛 MQ 서버는 배달되지 않은 명령까지 implicit ack 해 **명령을 없앴고**, 가드가 들어온 뒤로는 미배달로 **남는다** — 증상은 같다) ② 옛 `state/seen.jsonl` 이 남았다 — **b29 이전 판은 중복 제거 키가 `command_id`** 이고 새 DB 는 MQ 의 `vm_command.nID`(DB `mig_manager`)를 1 부터 다시 내주므로 **id 가 겹치는 새 명령이 「이미 했다」로 재ack** 된다. 이쪽은 MQ 가 아니라 **에이전트가 배달받은 뒤 다시 ack** 하는 것이다. **b29 이후 판은 키가 `message_id`(uuid)라 겹치지 않지만 b29 이전에 쓰인 줄은 계속 `command_id` 로 대조된다**(5절 「번들 판에 따라 다른 것」). **①만 지우고 ②를 남겨 그대로 막힌 적이 있다**(2026-12-06) | 그 VM 에서 `enroll_agent.sh <관리 VM> --reset-state` (5절). `state/` 를 통째로 비키므로 ①②가 함께 간다 — **파일을 골라 지우지 마라** |
| `복구 뒤 재부팅을 602초 기다렸으나 VM 이 돌아오지 않았다` | 먼저 복원본이 실제로 떠 있는지 본다. **떠 있으면** 제어 평면이 복원본을 알아보지 못한 것이다 | 복원본에 들어가 보고, 떠 있으면 아래 「복원본을 알아보지 못할 때」를 본다 |

**VM 과 저장소**

| 증상 | 원인 | 대응 |
|------|------|------|
| 대상 VM 이 생겼는데 등록이 오지 않는다 | 그 VM 에서 `<관리 VM>:3000` 에 닿지 않는다 | 네트워크가 관리 VM 과 같은 대역인지, 보안그룹이 열렸는지 |
| 등록은 됐는데 명령이 내려오지 않는다 | `:8000` 이 막혔다. `:3000` 과 다른 서비스다 | 그 포트를 연다 |
| cloud-init 이 번들을 받지 못한다 | `:8088` 이 막혔거나 `.sha256` 이 없다 | `curl` 로 번들과 해시를 받아 본다 |
| 옮긴 VM 이 부팅하지 않는다 | `IMAGE` 의 펌웨어가 원본과 다르다 | 원본이 UEFI 면 UEFI 이미지를 쓴다 (4절) |
| 백업이 저장소 마운트에서 막힌다 | `nfs-common` 이 없거나 exports 가 없다 | 2절의 마운트 확인을 한다 |
| 마운트한 파일 소유자가 `nobody` 다 | `no_root_squash` 가 빠졌다 | exports 줄에 넣고 `exportfs -ra` |

### 같은 모양의 함정

위 표의 「작업 실행」 넷은 원인이 하나다. **`setup.sh` 가 만든 산출물과 `.env` 의 값이
어긋나는 것이다.** 어긋나도 `first_run.sh` 와 `stack.sh verify` 는 전부 통과하고, **첫 작업에서**
죽는다. 기동 검증은 서비스가 떠서 서로 닿는지만 보기 때문이다.

작업을 걸기 전에 이 넷을 직접 본다.

```bash
cd /project
grep -E '^MIG_PROVISION_(MODE|IMAGE|PLUGIN_DIR)=|^MIG_CMD_API_KEY=' env/root.env
docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^tofu-prov:'
stat -c '%A %n' api/tofu-prov/plugins
```

`MIG_PROVISION_IMAGE` 가 `docker image ls` 의 태그와 같고, `plugins` 가 `drwxr-xr-x` 이고,
`MODE` 가 `docker` 이고, `MIG_CMD_API_KEY` 가 비어 있지 않으면 된다.

### 복원본을 알아보지 못할 때

복구가 끝나면 복원본이 다시 등록하고, 그 등록이 `restored` 로 판정되어야 작업이 닫힌다.
판정이 안 나면 **복원본이 멀쩡히 떠 있어도** `MIG_REBOOT_WAIT_SEC`(기본 600초) 상한에서
실패한다.

판정을 직접 본다.

```bash
cd /project
P=$(grep -m1 '^DB_ROOT_PASSWORD=' env/root.env | cut -d= -f2-)
docker compose exec -T db mariadb -uroot -p"$P" cloud_dr_manager -e \
  "SELECT nID,sVerdict,bAccepted,sReason,sPreviousVMID,tDiff,dtAt
     FROM vm_identity_event WHERE sVMID='<대상 vm_id>' ORDER BY nID;"
```

| 판정 | 뜻 |
|------|------|
| `restored` · `bAccepted=1` | 정상이다. 이 뒤에 작업이 닫힌다 |
| `same` · `tDiff: []` | 지문이 하나도 안 달라졌다. **원본과 대상이 같은 골든 이미지에서 나온 경우다** |
| `disk_clone` · `bAccepted=0` | `machine_uuid` 는 바뀌었는데 `instance_uuid` 를 비교하지 못했다. 대상에서 클라우드 메타데이터를 못 읽는다 |

`same` 이 나오는 이유: `machine_uuid` 는 `/etc/machine-id` 이고 **이미지에 구워져 복제된다.**
원본과 대상이 그 이미지를 공유하면 복구로 디스크가 바뀌어도 값이 안 바뀐다.

지금은 복원 디스크가 들고 온 **원본의 `vm_id`** 를 보조 기준선으로 함께 보므로 이 경우도
`restored` 가 난다. 그래도 `same` 이 나오면 둘을 본다.

```sql
SELECT sSourceVMID FROM migration WHERE nID = <작업 번호>;   -- 비어 있으면 보조 기준선을 못 쓴다
```

그리고 그 VM 의 `/opt/mig/agent/logs/agent.log` 에 `MISMATCH` 줄이 있는지 본다 — 없으면
agent 가 복원본임을 신고하지 못한 것이다.

**이미지를 만들 때 `/etc/machine-id` 를 비워 두면 이 부류가 생기지 않는다.**

```bash
truncate -s 0 /etc/machine-id        # 골든 이미지를 만들 때
rm -f /etc/machine-id && systemd-machine-id-setup && reboot   # 이미 띄운 VM
```

### 관리 VM 을 다시 깔았을 때

**원본·대상 VM 을 다시 등록해야 한다.** 설치를 되돌리면 DB 가 지워져 그 VM 들의 `vm_id` 가
무효가 되는데, agent 는 `state/` 에 옛 `vm_id` 와 **명령 커서**를 계속 들고 있다.

**주소가 그대로면 `enroll_agent.sh` 가 그것을 가릴 수 없다** — 관리 VM 의 DB 를 볼 수단이
없기 때문이다. 그래서 운영자가 알려 준다.

```bash
sudo ./enroll_agent.sh <관리 VM IP> --reset-state
```

빠뜨리면 **등록이 성공으로 보이고 작업이 imaging 에서 멈춘다.** 오류가 안 난다.

`--reset-state` 를 주면 `state/` 를 `state.old-site.<시각>` 으로 비켜 두고(지우지 않는다)
새 `vm_id` 를 받는다. 끝에 「새로 받은 id 입니다」가 붙으면 제대로 된 것이다.

**멈추는 원인이 둘이고 증상이 같다.** 둘 다 「오류 한 줄 없이 imaging 에서 멈춤」으로 나온다.

| 남은 파일 | 왜 삼키나 |
|------|------|
| `state/inbox.json` | 옛 사이트의 **명령 커서**. 새 관리 VM 은 seq 1 부터 발행하는데 커서가 앞서 있으면 그 명령들이 **배달되지 않는다**(`_FETCH_SQL` 이 `nSeq > after`). **옛 MQ 서버는 거기서 더 나아가 배달되지 않은 명령까지 implicit ack 해 명령 자체를 없앴다** — 가드가 들어온 뒤로는 ack 되지 않고 미배달로 남는다(아래). 커서를 지웠으면(`after=0`) MQ 는 아무것도 ack 하지 않는다 |
| `state/seen.jsonl` | 끝낸 명령의 기록이다. **b29 이전 판은 중복 제거 키가 `command_id`** 라, 관리 VM 을 다시 깔면 MQ 의 `vm_command.nID`(DB `mig_manager`)가 1 부터 다시 나와 **id 가 겹치는 새 명령을 「이미 했다」로 보고 실행 없이 ack** 한다. 이쪽은 MQ 가 아니라 **에이전트가 자기 journal 을 믿고 배달받은 뒤 다시 ack** 하는 것이다 — 커서는 앞선 구간만 삼키지만 이쪽은 **id 가 겹치는 동안 계속** 삼킨다. **b29 이후 판은 키가 `message_id`(uuid)라 겹치지 않는다** |

**손으로 재지정하지 마라.** `state/` 안에서 파일을 골라 지우면 빠뜨린다 — 실제로
`agent.conf` 를 직접 고쳐 주소만 바꾸고 `vm.json`·`identity.json` 을 지우면서
**`inbox.json`·`seen.jsonl` 둘을 남겨** 위 두 경로에 함께 걸린 적이 있다(2026-12-06).
도구를 못 쓰는 상황이면 **개별 파일이 아니라 `state/` 를 통째로 옮겨라.** 그래야 어느
파일이 목록에 있었는지 외울 필요가 없다.

`--reset-state` 가 하는 일이 정확히 그것이다(`deploy/site/enroll_agent.sh` 가 `state/` 를
`mv` 로 비킨다) — 그래서 도구를 쓰면 둘을 따로 생각할 일이 없다.

**번들이 b29 이후여도 이 절을 건너뛰지 마라.** b29 는 두 경로를 코드로 막지만 **옛 파일에는
듣지 않는다** — `seen.jsonl` 의 b29 이전 줄은 계속 `command_id` 로 대조되고, 백엔드 기록이
없는 커서 파일은 판단 대상이 아니다. 차이는 5절 「번들 판에 따라 다른 것」에 있다.

## 되돌리기

```bash
sudo deploy/site/uninstall.sh --check              # 지울 것만 본다
sudo deploy/site/uninstall.sh                      # 상태만
sudo deploy/site/uninstall.sh --all                # 소스 트리·적재 이미지까지
sudo deploy/site/uninstall.sh --all --repository   # 저장소의 백업 이미지까지
```

`--repository` 는 되돌릴 수 없다. 백업 이미지를 버리면 복구 시험을 다시 돌릴 수 없다.

docker 자체는 지우지 않는다.
