# 운영자 안내

`scripts/setup.sh` 가 끝난 뒤 **사람이 채워야 하는 것**들을 순서대로 적는다. 스택은 이미
떠 있지만 그 상태로는 작업을 받지 못한다.

설치 자체는 `README.md` 의 「빌드 및 실행」에 있다. 포트와 망 요건은 「네트워크 요건」에 있다.

| 절 | 무엇 | 없으면 |
|------|------|--------|
| 1 | 관리자 토큰 발급 | API 를 부를 수 없다 |
| 2 | 저장소(NFS) 열기 | 백업 이미지를 쌓을 곳이 없다 |
| 3 | 저장소 등록하기 | 작업이 저장소를 고를 수 없다 |
| 4 | 대상 클라우드 자격증명 등록하기 | 대상 VM 을 만들 수 없다 |
| 5 | 에이전트 등록하기 | 옮길 원본이 목록에 없다 |
| 6 | 마이그레이션 한 건 걸기 | — |
| 7 | 막혔을 때 볼 곳 | — |

아래 `<관리 VM>` 은 client VM 이 보는 주소다. `setup.sh` 가 자동으로 찾아 `.env` 의
`BIND_ADDR` 에 넣은 값이고, `grep BIND_ADDR env/root.env` 로 확인한다.

---

## 1. 관리자 토큰 발급

rest-api 를 부를 토큰이다. 관리 VM 에서 돌린다.

```bash
cd /project
scripts/bootstrap_admin_token.sh
```

찍힌 `mus_...` 를 `test/token` 에 넣는다. **한 번만 보인다** — DB 에는 해시만 들어간다.

```bash
printf %s 'mus_...' > test/token && chmod 600 test/token
```

아래 예시의 `$TOKEN` 은 이 값이다.

```bash
TOKEN=$(cat /project/test/token)
API=http://<관리 VM>:3000/api/v1
```

### MQ 키와 다른 것이다

관리 VM 에는 **두 종류의 키**가 있고 쓰임이 다르다. 섞으면 인증 오류가 난다.

| 키 | 접두 | 누가 쓰나 |
|------|------|------|
| rest-api 토큰 | `mus_` | 사람과 화면(`scripts/control.sh`)이 rest-api 를 부를 때 |
| MQ API 키 | `mgt_` | rest-api 가 MQ 에 명령을 넣을 때 (`MIG_CMD_API_KEY`) |

`mgt_` 쪽은 `setup.sh` 가 발급해 `env/root.env` 에 이미 넣어 두었다. 꾸러미(`install.sh`)로
세웠으면 직접 넣어야 한다 — 운영 사이트에서는 자격증명 발급을 사람이 검토하는 편이 맞아
자동화하지 않았다.

```bash
# install.sh 로 세운 경우에만
docker compose run --rm -T mig-mq-cli create-api-key --role operator --name rest-api
${EDITOR:-vi} env/root.env     # MIG_CMD_API_KEY= 에 붙인다
docker compose up -d api
```

비어 있으면 **기동은 된다.** 첫 작업 등록에서 「MQ 서버에 명령을 넣을 수 없다」로 막힌다 —
쓰는 시점에 검사하기 때문이다.

---

## 2. 저장소(NFS) 열기

`prereq.sh` 가 `/srv/mig-repository` 와 nfs 서버를 만들지만 `/etc/exports` 는 건드리지
않는다. 열어 줄 대역을 알 수 없기 때문이다. 관리 VM 에서 한 줄 넣는다.

```bash
grep -q '/srv/mig-repository' /etc/exports 2>/dev/null \
  || echo '/srv/mig-repository  <client 대역>(rw,sync,no_subtree_check,no_root_squash)' \
     | sudo tee -a /etc/exports
sudo exportfs -ra
sudo exportfs -v
```

`<client 대역>` 은 원본 VM 과 프로비저닝될 대상 VM 이 들어가는 대역이다. `setup.sh` 가 끝에
이 호스트의 넷마스크로 계산한 값을 넣어 찍어 준다.

| 옵션 | 왜 |
|------|------|
| `rw` | 대상 VM 이 백업 이미지를 쓴다 |
| `sync` | 쓰기를 확인하고 응답한다. 느리지만 전원 사고에 안전하다 |
| `no_subtree_check` | 큰 파일을 오래 쓰는 동안 디렉토리가 바뀌어도 핸들이 깨지지 않는다 |
| `no_root_squash` | **agent 가 root 로 돈다.** 없으면 root 쓰기가 `nobody` 로 떨어져 권한 오류가 난다 |

**`no_root_squash` 는 권한을 주는 설정이다.** 허용된 대역의 root 가 서버에서도 root 로 쓴다.
그래서 대역을 좁게 적는다 — `*` 로 열면 안 된다.

### 실제로 마운트해 본다

exports 가 들어간 것과 쓰기가 되는 것은 다른 문제다. **원본 VM 에서** 확인한다.

```bash
showmount -e <관리 VM>
sudo mkdir -p /mnt/t
sudo mount -t nfs <관리 VM>:/srv/mig-repository /mnt/t
sudo touch /mnt/t/.probe && ls -l /mnt/t/.probe   # 소유자가 root 여야 한다
sudo rm /mnt/t/.probe && sudo umount /mnt/t
```

소유자가 `nobody` 로 나오면 `no_root_squash` 가 빠진 것이다.

원본 VM 에 `nfs-common`(RHEL 계열은 `nfs-utils`)이 있어야 한다. 없으면 `enroll_agent.sh` 가
끝에 알려 준다.

---

## 3. 저장소 등록하기

`/etc/exports` 는 NFS 를 여는 것이고, 플랫폼이 그 저장소를 쓰려면 **DB 에 등록**해야 한다.
`operator` 권한이면 된다.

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

| 칸 | 필수 | 뜻 |
|------|------|------|
| `type` | ● | `nfs` · `cifs` · `local` 중 하나 |
| `system_name` | ● | 목록에 보일 이름 |
| `ip` | | 서버 주소. `nfs`·`cifs` 에 쓴다 |
| `remote_path` | | 서버 쪽 경로 |
| `remote_user` · `remote_password` · `remote_domain` | | `cifs` 에 쓴다 |
| `local_path` | | `local` 에 쓴다 |

등록된 id 를 확인한다. 그 id 가 `test/config.env` 의 `REPO=` 에 넣는 값이다.

```bash
curl -sS "$API/repositories" -H "Authorization: Bearer $TOKEN"
```

형식만 미리 보려면 `POST /repositories/verify` 가 있다. **실제로 마운트해 보지는 않는다** —
rest-api 에는 그 경로가 없다. 마운트 확인은 2절의 방법으로 한다.

---

## 4. 대상 클라우드 자격증명 등록하기

**env 파일이 아니라 DB 로 들어간다.** `env/` 의 `openstack.cloud.yaml`·`openstackrc.sh` 는
사람이 보는 참고본이고 **코드가 읽지 않는다**(2026-10-17 실측: 참조 0건). 이 창구로 넣어야
`OPENSTACK_SECRET_KEY` 로 암호화돼 저장된다. `admin` 권한이 필요하다.

### 무엇을 받아 와야 하나

대상 클라우드 관리자에게서 둘 중 하나를 받는다. **openrc 파일을 그대로 넣는 기능은 없다** —
파서가 없어서 칸을 손으로 옮긴다. 아래 대응 표가 그것이다.

| 받는 것 | 어떻게 | 권장 |
|------|------|------|
| **application credential** | Horizon → Identity → Application Credentials, 또는 `openstack application credential create <이름>` | ● 범위가 발급 시점에 박혀 프로젝트·도메인 칸을 맞출 필요가 없다 |
| openrc 파일 (`OS_*`) | Horizon → API Access → Download OpenStack RC File | 비밀번호가 그대로 저장된다 |

### openrc ↔ 요청 필드

| openrc | 요청 필드 |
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
| `OS_IDENTITY_API_VERSION` | 보내지 않는다 — v3 고정 |

`auth_url` 은 **Keystone 주소이고 관리 VM 과 다른 기계다.** 헷갈리기 쉬운 자리다.

**`http://` 도 받는다.** 사내 Keystone 이 평문으로만 열린 곳이 있어 일부러 막지 않았다. 대신
응답에 「비밀번호가 그대로 흐른다」는 경고가 같이 온다 — **그 경고가 오는 것이 정상이다.**

인증 방식이 둘이고, **한쪽 칸을 다른 쪽에 섞으면 거부된다.**

### application credential (기본값)

```bash
curl -sS -X POST "$API/cloud-credentials" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{
    "display_name": "mdc-openstack",
    "auth_url": "https://<keystone>:5000/v3",
    "app_credential_id": "...",
    "app_credential_secret": "...",
    "region": "RegionOne",
    "interface": "public"
  }'
```

### 비밀번호 방식

`auth_type` 을 `v3password` 로 주고, **프로젝트 범위를 반드시 적는다.**

```bash
curl -sS -X POST "$API/cloud-credentials" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{
    "display_name": "mdc-openstack",
    "auth_type": "v3password",
    "auth_url": "https://<keystone>:5000/v3",
    "username": "...",
    "password": "...",
    "project_name": "...",
    "user_domain_name": "Default",
    "project_domain_name": "Default",
    "region": "RegionOne"
  }'
```

`project_id` 와 `project_name` 이 **둘 다 없으면 거부된다.** 둘 다 없을 때 Keystone 이 범위
없는 토큰을 주고, 그 토큰으로는 아무 자원도 보이지 않기 때문이다. application credential 은
발급 시점에 범위가 박히므로 적지 않아도 된다.

| 칸 | 필수 | 값 |
|------|------|------|
| `auth_url` | ● | Keystone v3 주소 |
| `auth_type` | | `v3applicationcredential`(기본) · `v3password` |
| `app_credential_id` · `app_credential_secret` | 방식에 따라 ● | application credential 방식 |
| `username` · `password` | 방식에 따라 ● | 비밀번호 방식 |
| `project_id` 또는 `project_name` | 비밀번호 방식에 ● | 범위 |
| `user_domain_name` · `project_domain_name` · `project_domain_id` | | 도메인 |
| `display_name` · `region` | | 표시 이름, 리전 |
| `interface` | | `public` · `internal` · `admin` |
| `ca_cert` | | PEM 전문. `-----BEGIN CERTIFICATE-----` 가 없으면 거부된다 |
| `insecure` | | `true` 면 인증서 검증을 건너뛴다 |
| `floating_ip_pool` · `boot_volume_precreate` | | 프로비저닝 동작 |

**`OPENSTACK_SECRET_KEY` 를 잃으면 저장된 자격증명을 되살릴 수 없다.** 다시 넣어야 한다.
`env/root.env` 를 백업 대상에 둔다.

### 들어갔는지 확인

```bash
curl -sS "$API/cloud-credentials" -H "Authorization: Bearer $TOKEN"
curl -sS "$API/platforms"         -H "Authorization: Bearer $TOKEN"
```

자격증명이 없으면 `platforms` 가 `{"items":[]}` 로 온다. 비어 있지 않으면 대상 클라우드가
보이는 것이고, 거기서 나오는 id 가 `test/config.env` 의 `PLATFORM=` 이다.

### 어느 이미지·네트워크로 띄울지는 사람이 고른다

자격증명이 들어가면 플랫폼의 자원 목록을 캐시해 둔다. 조회는 종류별로 한다.

```bash
curl -sS "$API/policies/image?platform=<번호>"   -H "Authorization: Bearer $TOKEN"
curl -sS "$API/policies/network?platform=<번호>" -H "Authorization: Bearer $TOKEN"
```

종류는 `image` · `flavor` · `network` · `security_group` · `volume_type` ·
`availability_zone` · `floating_ip_pool` 이다.

**후보가 여럿인 칸은 자동으로 고르지 않는다.** 실측으로 image 8개 · network 2개 ·
availability_zone 2개였다(security_group 만 1개였다). 어느 이미지로 대상 VM 을 띄울지는
사람이 정할 일이다.

고른 값을 `test/config.env` 에 넣는다. `IMAGE` 는 **이름이 아니라 uuid** 이고 `NETWORK` 는
**이름**이다 — 종류마다 다르므로 조회 결과의 어느 칸인지 보고 넣는다.

`FLAVOR` 는 **비워 두는 것이 기본이다.** 비우면 rest-api 가 원본 스펙(vCPU·메모리)을 담는
가장 작은 flavor 를 고른다. 그 「가장 작은」 것이 쓸 수 없는 것일 때만 적는다 — 2026-10-18 에
그것이 GPU flavor 로 잡혀 GPU 자리가 없어 인스턴스가 ACTIVE 가 되지 못한 적이 있다.

### 꾸러미(`install.sh`)로 세운 경우에는 자동이다

`site.env` 에 `OS_*` 를 적어 두면 `install.sh` 가 자격증명을 등록하고, 플랫폼 번호와 정책
후보까지 조회해 `test/config.env` 를 채운다. 후보가 여럿인 칸만 비워 두고 **목록을 이름·uuid
와 함께 찍어 준다.**

복제(`setup.sh`)로 세운 경우에는 `site.env` 가 없으므로 이 절을 손으로 한다.

---

## 5. 에이전트 등록하기

**원본 VM 에서** 돌린다. 관리 VM 의 IP 하나만 주면 나머지는 거기서 받아온다 — 번들 주소와
64자 해시를 손으로 옮기다 틀리는 것이 이 작업에서 가장 흔한 실패였다.

스크립트는 관리 VM 의 저장소 안에 있으니 원본으로 옮긴 뒤 돌린다.

```bash
# 원본 VM 에서
scp root@<관리 VM>:/project/deploy/site/enroll_agent.sh /tmp/
scp root@<관리 VM>:/project/scripts/install_agent.sh    /tmp/
cd /tmp && chmod +x enroll_agent.sh

./enroll_agent.sh <관리 VM> --check     # 무엇을 할지만 본다
./enroll_agent.sh <관리 VM>             # 설치하고 등록한다
```

`install_agent.sh` 를 같이 옮기는 것은 `enroll_agent.sh` 가 그것을 같은 디렉토리에서 찾기
때문이다. 없으면 관리 VM 에서 가져오라고 알려 준다.

**등록 토큰은 필요 없다.** rest-api 의 `REPORT_REGISTRATION` 기본값이 `open` 이라 토큰 없는
첫 등록을 받고, agent 가 받은 VM 토큰을 스스로 저장한다.

끝에 `vm_id` 를 찍어 준다. 그 값이 `test/config.env` 의 `SOURCE=` 에 넣는 값이다.

```
✓ 등록 완료 — vm_id = vm-2404791111f4
```

### 이미 깔려 있을 때

번들의 `install.sh` 는 **기존 `agent.conf` 를 덮어쓰지 않는다.** 그래서 옛 관리 VM 을 보던
VM 에 다시 깔면 바이너리만 바뀌고 주소는 옛 곳을 계속 가리킨다 — 설치는 성공으로 보이고
등록은 안 된다. `enroll_agent.sh` 는 설치 뒤 `command_url`·`report_url` 을 직접 확인하고
맞춘다. 바이너리까지 다시 깔려면 `--force` 를 준다.

다른 관리 VM 으로 옮기는 경우에는 옛 `state/` 를 비켜 둔다. 토큰·vm id·명령 커서가 전부
거기 있고, 반쯤 남은 상태가 가장 나쁘기 때문이다.

### 목록에서 확인

```bash
curl -sS "$API/servers" -H "Authorization: Bearer $TOKEN"
```

---

## 6. 마이그레이션 한 건 걸기

`test/` 안에서 한다.

```bash
cd /project/test
cp config.env.example config.env
```

`config.env` 를 채운다. 어느 값을 어디서 얻는지는 그 파일에 적혀 있다. 위 절들에서 나온
값들이 여기로 들어간다.

| 칸 | 어디서 |
|------|------|
| `API` | `http://<관리 VM>:3000/api/v1` |
| `TOKEN_FILE` | 1절의 `test/token` |
| `PLATFORM` | 4절의 `GET /platforms` |
| `IMAGE` · `NETWORK` | `GET /policies/image?platform=...` · `/policies/network?platform=...` |
| `SOURCE` | 5절이 찍어 준 `vm_id` |
| `REPO` | 3절의 `GET /repositories` |
| `REPO_PATH` | `<관리 VM>:/srv/mig-repository` |

`FLAVOR` 는 **비워 두는 것이 기본이다.** 비우면 rest-api 가 원본 스펙을 담는 가장 작은
flavor 를 고른다. 그 「가장 작은」 것이 쓸 수 없는 것일 때만 적는다.

```bash
./migrate_full.sh
```

요청부터 모니터링까지 한 줄로 한다. 끝나면 스스로 끊는다.

---

## 7. 막혔을 때 볼 곳

```bash
cd /project
scripts/stack.sh status        # 서비스가 떠 있나
scripts/stack.sh verify        # 구성요소끼리 닿나 (성공·실패·건너뜀을 센다)
scripts/control.sh             # 화면
```

| 증상 | 먼저 볼 곳 |
|------|------|
| 작업 등록이 500 으로 죽는다 | `MIG_CMD_API_KEY` 가 비어 있는지 (1절) |
| VM 은 생겼는데 등록이 안 온다 | 원본·대상에서 `<관리 VM>:3000` 에 닿는지 |
| 등록은 됐는데 명령이 안 내려간다 | 같은 곳의 `:8000`. 둘은 다른 서비스다 |
| cloud-init 이 번들을 못 받는다 | `:8088`. `curl` 로 번들과 `.sha256` 이 받아지는지 |
| 백업이 저장소 마운트에서 막힌다 | 2절의 마운트 시험. 원본에 `nfs-common` 이 있는지 |
| `tofu init` 이 조용히 실패한다 | `MIG_PROVISION_PLUGIN_DIR` 이 실재하는 미러를 가리키는지 |
| 작업이 imaging 에서 영영 멈춘다 | 옛 사이트의 `state/inbox.json` 커서가 남았는지 (5절) |
| agent 쪽 | 원본 VM 의 `/opt/mig/agent/logs/agent.log` |
| 서비스 쪽 | `docker compose logs api` · `logs mig-mq-api` |

프로비저닝이 꺼져 있으면 작업이 「시작됨」으로 남고 VM 은 생기지 않는다. 흔적도 없다.
`.env` 의 `MIG_PROVISION_MODE` 가 `docker` 인지 본다 — `setup.sh` 는 `docker` 로 넣는다.

---

## 되돌리기

```bash
sudo deploy/site/uninstall.sh --check              # 무엇을 지울지만 본다
sudo deploy/site/uninstall.sh                      # 상태만 — 다시 설치할 수 있게
sudo deploy/site/uninstall.sh --all                # 소스 트리·적재한 이미지까지
sudo deploy/site/uninstall.sh --all --repository   # 저장소의 백업 이미지까지
```

**`--repository` 는 되돌릴 수 없다.** 백업 이미지를 버리면 복구 시험을 다시 돌릴 수 없다.
docker 자체는 지우지 않는다.
