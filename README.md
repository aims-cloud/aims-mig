# ZConverter Migration Platform

마이크로 데이터센터(MDC) 및 이기종 클라우드 환경의 서비스 마이그레이션·재해복구 제어 플랫폼.

원본 서버의 디스크 이미지를 떠서 대상 클라우드에 가상머신을 만들고, 그 위에 복원해 기동시키는
과정을 요청 한 건으로 수행한다. 플랫폼마다 관리 VM 1대 안에 제어·큐·DB·프로비저닝이 모두 들어간다.

## 기술 스택

| 항목 | 버전 |
|------|------|
| Node.js (rest-api) | 22 (TypeScript, Express) |
| Python (MQ 서버, 프로비저닝) | 3.12 |
| Go (client agent) | 1.20 |
| DB | MariaDB 11 |
| 메시지 브로커 | RabbitMQ 4 |
| IaC | OpenTofu 1.12.6 |
| 번들 서버 | nginx (alpine) |
| 컨테이너 | Docker Engine 29.8.0, Docker Compose v5.5.1 |
| CDC (선택) | Apache Kafka 4.1.0, Debezium Connect 3.6.0 |

DB 는 업무용 `cloud_dr_manager` 와 큐용 `mig_manager` 두 개를 쓴다. CDC 는 compose profile
`cdc` 에 있어 기본 기동에서는 뜨지 않는다.

Go 1.20 고정은 agent 의 Windows 지원 하한(Server 2012 R2) 때문이다. Go 1.21+ 는 Windows 10 /
Server 2016 이상만 지원한다. Linux 지원 하한은 CentOS 7 이다.

## 프로젝트 구조

```
.
├── api/                        # rest-api. 제어 모듈이자 DB 창구, 보고 수신처
│   ├── src/
│   │   ├── api/                #   조작 창구 (/api/v1): 토큰, 정책, 작업, 저장소, 서버, 신원, 자격증명
│   │   ├── report/             #   보고 수신 (/report/v1): 등록, 진행률, 완료, 인벤토리, 로그
│   │   ├── migrate/            #   작업 오케스트레이션: 명령 발행, 프로비저닝, 복구, 자원 회수
│   │   ├── openstack/          #   대상 클라우드 자격증명, 인벤토리 캐시
│   │   └── config.ts           #   환경 변수 정의와 기본값
│   └── tofu-prov/              # 프로비저닝 실행 컨테이너 (요청 1건당 1개)
│       ├── prov/               #   OpenTofu 실행, 결과 판정
│       └── tofu/openstack/     #   .tf 템플릿
├── mq/new_agent/
│   ├── mig_agent/              # client VM 안에서 도는 agent (Go 정적 바이너리)
│   │   └── internal/           #   inbox 수신, 프로그램 실행, 진행률 보고, 신원, 인벤토리
│   └── mq_server/              # MQ 서버 (mig-mq-*). 명령 큐
│       └── mig_mq_server/      #   api(inbox, ack, peek), workers, migrations
├── db/
│   ├── init/                   # 볼륨 최초 생성 시 1회 (스키마, 계정, binlog)
│   └── migrations/             # 번호순 스키마 변경 (0001~)
├── deploy/                     # 운영 배포 (data 계층, app 계층, 현장 설치 꾸러미)
├── scripts/                    # 기동, 점검, 모니터링 도구
├── test/                       # 마이그레이션 전 구간 시나리오 스크립트
├── env/                        # 환경 파일 (*.env.example 만 추적)
└── compose.yaml                # 개발용 전체 스택
```

## 아키텍처

```
                        ┌─────────────────────────────┐
                        │   운영자 (CLI · TUI · API)   │
                        └──────────────┬──────────────┘
                                       │ REST
┌──────────────────────────────────────▼───────────────────────────────────┐
│                          관리 VM (플랫폼마다 1대)                          │
│                                                                          │
│   ┌──────────────┐   명령 발행    ┌──────────────┐                        │
│   │  rest-api    │──────────────►│   MQ 서버     │                        │
│   │  (제어 모듈)  │◄──────────────│ (mig-mq-*)   │                        │
│   └──┬────────┬──┘   전달 보고    └──────▲───────┘                        │
│      │        │                         │ long-poll (VM 이 당겨간다)       │
│      │        │ 컨테이너 기동            │                                 │
│      │   ┌────▼──────┐              ┌────┴──────┐                        │
│      │   │ tofu-prov │              │  번들 서버  │                        │
│      │   │ (요청 1:1) │              │  (nginx)  │                        │
│      │   └────┬──────┘              └───────────┘                        │
│      │        │                                                          │
│   ┌──▼────────▼──────────────────────────────────┐                       │
│   │  MariaDB   cloud_dr_manager + mig_manager    │                       │
│   └──────────────────────────────────────────────┘                       │
└──────┬──────────────────────────────────────▲────────────────────────────┘
       │ OpenTofu apply/destroy               │ 보고 (등록, 진행률, 완료, 인벤토리)
┌──────▼────────────┐              ┌──────────┴─────────────┐
│  대상 클라우드      │              │  client VM (agent)     │
│  (OpenStack)      │─── 생성 ────►│  원본 / 복원된 대상       │
└───────────────────┘              └────────────────────────┘
```

**명령**은 제어 모듈에서 대기열로 내려가고, **보고**는 대상 서버에서 제어 모듈로 올라온다.
agent 가 명령을 long-poll 로 당겨가므로 대상 서버로 들어오는 접속을 열지 않으며, 폐쇄망과
NAT 환경에서 동작한다.

플랫폼 밖에서 관리 VM 으로는 rest-api 만 통한다. 같은 플랫폼의 client VM 은 rest-api 로 보고하고
MQ 서버에서 명령을 받는다.

## 빌드 및 실행

```bash
# 전체 설치. clone 직후 한 번 돌린다
scripts/setup.sh

# 무엇을 할지만 확인 (아무것도 바꾸지 않는다)
scripts/setup.sh --check

# 기동 없이 빌드만
scripts/setup.sh --no-run
```

`setup.sh` 의 단계는 다음과 같다.

| 단계 | 하는 일 |
|------|---------|
| 0. 사전 점검 | docker, docker compose, tar, python3, 데몬 접근 |
| 1. env | `env/root.env.example` 에서 `env/root.env` 생성, `.env` 링크 |
| 2. images | `mig-mq-server`, `tofu-prov` 빌드 |
| 3. bundle | agent 번들 빌드, `.env` 에 번들 주소와 해시 기록 |
| 4. provider | OpenTofu provider 미러를 받아 `api/tofu-prov/plugins` 에 설치 |
| 5. run | `scripts/first_run.sh` 로 기동 |

끝난 단계는 건너뛴다. 두 번 돌려도 결과가 같고, 이미 있는 `env/root.env` 는 수정하지 않는다.
다시 만들려면 `--rebuild`, 중간부터 돌리려면 `--from provider` 를 준다.

client VM 이 보는 주소는 자동으로 탐지한다. NAT 나 터널 뒤에 있으면 `--ip 10.0.0.5` 로 지정한다.

4단계가 provider 를 레지스트리에서 받고 docker build 가 기반 이미지와 패키지를 받으므로
인터넷이 필요하다. 폐쇄망 사이트는 아래 「다른 사이트에 세우기」 절차를 쓴다.

### 기동만 따로

```bash
scripts/first_run.sh                # env, image, secrets, tfdir, dbcheck,
                                    # up, migrate, bootstrap, finish
scripts/first_run.sh --only env     # 그 단계만
scripts/first_run.sh --from migrate # 그 단계부터 끝까지
```

### 평소

```bash
scripts/stack.sh up            # 사전 점검, compose up -d --build, 준비 대기, verify
scripts/stack.sh verify        # 기동된 스택 점검
scripts/stack.sh status        # 컨테이너 상태
scripts/stack.sh logs api      # 로그 따라가기
scripts/stack.sh down          # 정지 (--volumes 면 볼륨까지)
scripts/stack.sh up --cdc      # CDC 계층까지 포함
```

### 구성요소별

```bash
# rest-api
cd api && npm install && npm run typecheck && npm run build

# client agent
cd mq/new_agent/mig_agent && go build ./... && go test ./...

# 프로비저닝 컨테이너
cd api/tofu-prov && python3 -m pytest -q tests

# MQ 서버
cd mq/new_agent/mq_server && python3 -m pytest -q mig_mq_server/tests
```

`internal/agent`, `internal/identity`, `internal/program` 의 Go 테스트는 프로그램 디렉토리가
root 소유인지 검사한다. 일반 사용자로 돌리면 `program_bad_owner` 로 실패하므로 그 세 패키지는
`sudo -E go test` 로 돌린다.

### 마이그레이션 한 건 돌려 보기

```bash
cd test
cp config.env.example config.env     # API 주소, 대상 플랫폼, 저장소를 채운다
printf %s 'mus_...' > token && chmod 600 token
./migrate_full.sh
```

진행 상황은 `scripts/migrate_watch.sh <작업번호>` 또는 TUI `scripts/control.sh` 로 본다.

### 다른 사이트에 세우기

`setup.sh` 는 인터넷이 있는 기계에서 쓴다. 폐쇄망 사이트에는 돌아가는 관리 VM 에서 꾸러미를
만들어 옮긴다. 이미지, agent 번들, provider 미러가 모두 들어가므로 받는 쪽에 네트워크가 필요
없다.

```bash
# 돌아가는 관리 VM 에서
deploy/site/package.sh                  # dist/site-<날짜>/ 에 꾸러미 생성

# 새 VM 에서
deploy/site/prereq.sh                   # docker 등 사전 준비
./install.sh --check                    # 점검만
./install.sh                            # 소스 전개, 이미지 적재, env/root.env 생성
scripts/first_run.sh                    # 기동
```

꾸러미에는 비밀이 들어가지 않는다. `package.sh` 는 묶은 뒤 결과물을 다시 훑어 금지 경로가
들어갔는지 검사하고, 걸리면 꾸러미를 지우고 종료 코드 1 을 돌려준다. `install.sh` 는 컨테이너를
띄우지 않으며 기동은 `first_run.sh` 가 한다.

## 네트워크 요건

client VM 이 관리 VM 의 세 포트에 닿아야 한다. 셋 다 역할이 다르고, 하나라도 막히면 다른
방식으로 실패한다.

| 포트 | 누가 → 누구 | 무엇 | 막히면 |
|------|------------|------|--------|
| 3000 | client VM → 관리 VM | rest-api. 등록과 진행률 보고 | 프로비저닝한 VM 이 등록을 못 해 작업이 펜딩에 남는다 |
| 8000 | client VM → 관리 VM | MQ 서버. 명령 long-poll | 등록은 되고 명령이 영영 안 내려간다 |
| 8088 | 새 VM → 관리 VM | agent 번들 서버 | cloud-init 이 번들을 못 받아 agent 가 안 깔린다 |
| 2049, 111 | client VM → 관리 VM | NFS 저장소 | 백업 이미지를 쌓을 곳이 없다 |
| 22 | 운영자 → 관리 VM | 접속 | — |

관리 VM 에서 나가는 쪽도 필요하다. 대상 클라우드의 인증·API 주소(OpenStack 이면 Keystone)와,
`setup.sh` 를 돌리는 동안 Docker Hub 와 OpenTofu 레지스트리다. 폐쇄망이면 꾸러미로 옮긴다.

`BIND_ADDR` 이 3000 · 8000 · 8088 을 묶을 주소를 정한다. 기본값은 `127.0.0.1` 이고, 그대로
두면 client VM 에서 보이지 않는다. client VM 이 보는 주소로 적는다. `setup.sh` 는 전역 IPv4 를
찾아 자동으로 채운다.

DB(3306)와 RabbitMQ 관리 UI(15672)도 같은 주소에만 열린다. client VM 에서 DB 클라이언트로
붙는 쓰임새는 그대로 되고, 터널이나 공인 NIC 에서는 보이지 않는다.

**Docker 가 연 포트는 호스트 방화벽을 우회한다.** `ufw` 나 `firewalld` 규칙으로는 닫히지
않으므로, 더 좁히려면 보안 그룹이나 상위 방화벽에서 막는다.

## 세팅 후 할 일

`setup.sh` 가 끝나면 스택은 떠 있지만 **아직 작업을 받을 수 없다.** 아래 셋을 채워야 한다.
`setup.sh` 는 끝에 같은 목록을 찍어 준다.

**① 저장소(NFS)를 연다.** `prereq.sh` 가 `/srv/mig-repository` 와 nfs 서버를 만들지만
`/etc/exports` 는 건드리지 않는다 — 열어 줄 대역을 알 수 없기 때문이다. 직접 한 줄 넣는다.
`setup.sh` 는 끝에 이 호스트의 넷마스크로 계산한 대역을 넣어 찍어 준다.

```bash
grep -q '/srv/mig-repository' /etc/exports 2>/dev/null \
  || echo '/srv/mig-repository  <client 대역>(rw,sync,no_subtree_check,no_root_squash)' \
     | sudo tee -a /etc/exports
sudo exportfs -ra
sudo exportfs -v          # 들어갔는지 확인
```

`grep -q` 를 앞에 두는 것은 두 번 돌려도 줄이 겹치지 않게 하려는 것이다.

옵션은 각각 이유가 있다.

| 옵션 | 왜 |
|------|------|
| `<client 대역>` | 이 대역에서만 마운트를 받는다. 원본 VM 과 프로비저닝된 대상 VM 이 들어가야 한다 |
| `rw` | 대상 VM 이 백업 이미지를 **쓴다** |
| `sync` | 쓰기를 확인하고 응답한다. 느리지만 전원 사고에 안전하다 |
| `no_subtree_check` | 큰 파일을 오래 쓰는 동안 디렉토리가 바뀌어도 핸들이 깨지지 않는다 |
| `no_root_squash` | **agent 가 root 로 돈다.** 없으면 root 쓰기가 `nobody` 로 떨어져 권한 오류가 난다 |

**`no_root_squash` 는 권한을 주는 설정이다.** 허용된 대역의 root 가 서버에서도 root 로 쓴다.
그래서 대역을 좁게 적는다 — `*` 로 열면 안 된다.

넣은 뒤에는 **원본 VM 에서 실제로 마운트해 본다.** exports 가 들어간 것과 쓰기가 되는 것은
다른 문제다.

```bash
showmount -e <관리 VM>
sudo mount -t nfs <관리 VM>:/srv/mig-repository /mnt/t && sudo touch /mnt/t/.probe \
  && sudo rm /mnt/t/.probe && sudo umount /mnt/t
```

원본 VM 에 `nfs-common`(RHEL 계열은 `nfs-utils`)이 있어야 한다. 없으면 `enroll_agent.sh` 가
끝에 알려 준다.

**①-2 저장소를 등록한다.** `/etc/exports` 는 NFS 를 여는 것이고, 그 저장소를 플랫폼이
쓰려면 DB 에 등록해야 한다. 돌려받는 id 가 `test/config.env` 의 `REPO=` 에 넣는 값이다.
`REPO_PATH` 는 `<관리 VM>:/srv/mig-repository` 꼴이다.

```
POST /api/v1/repositories      type=nfs       (admin 권한)
GET  /api/v1/repositories      등록된 id 확인
```

**② `MIG_CMD_API_KEY` 를 채운다 — `setup.sh` 로 세웠으면 이미 채워져 있다.** rest-api 가 MQ 에
명령을 넣을 때 쓰는 operator 키이고, MQ 의 `api_key` 표에 등록된 값이어야 한다. 비어 있으면
기동은 되고 **첫 작업 등록에서 막힌다** — 쓰는 시점에 검사하기 때문이다.

꾸러미(`install.sh`)로 세웠으면 직접 발급해 넣는다. 운영 사이트에서는 자격증명 발급을 사람이
검토하는 편이 맞아 자동화하지 않았다.

```bash
docker compose run --rm -T mig-mq-cli create-api-key --role operator --name rest-api
${EDITOR:-vi} env/root.env     # MIG_CMD_API_KEY= 에 그 값을 붙인다
docker compose up -d api
```

`MIG_SECRET_KEY` 는 `first_run.sh` 가 채우므로 손대지 않는다.

**③ 대상 클라우드 자격증명을 등록한다.** env 파일이 아니라 DB 로 들어간다. 이 창구로 넣어야
`OPENSTACK_SECRET_KEY` 로 암호화돼 저장된다.

```
POST /api/v1/cloud-credentials      (admin 권한)
```

`env/` 의 `openstack.cloud.yaml` · `openstackrc.sh` 는 사람이 보는 참고본이고 코드가 읽지
않는다. openrc 파서는 아직 없으므로 칸을 직접 채워 보낸다.

화면(`scripts/control.sh`)을 쓰려면 rest-api 용 admin 토큰이 하나 더 필요하다. ②의 MQ 키와
다른 것이다.

```bash
scripts/bootstrap_admin_token.sh    # 찍힌 mus_... 를 test/token 에 넣는다 (한 번만 보인다)
```

끝나면 `scripts/stack.sh verify` 로 확인한다. 마이그레이션 한 건은 「빌드 및 실행」의
`test/migrate_full.sh` 를 쓴다.

## 환경 설정

모든 설정은 `.env` 로 주입한다. `.env` 는 `env/root.env` 로 가는 심볼릭 링크다. 기본값은 코드에
두므로 compose 는 변수를 비워 넘겨도 된다. 아래 값은 기본값이 없어 반드시 채워야 한다.

| 환경변수 | 설명 | 견본 값 |
|----------|------|---------|
| `DB_ROOT_PASSWORD` | MariaDB root 비밀번호 | `root` |
| `DB_USER` / `DB_PASSWORD` | 업무 DB 계정 | `mig_api` / `manager` |
| `DB_PORT` | 호스트에 노출할 DB 포트 | `3306` |
| `API_DB_NAME` | 업무 DB 이름 | `cloud_dr_manager` |
| `MQ_DB_NAME` | 큐 DB 이름 | `mig_manager` |
| `API_PORT` | rest-api 포트 | `3000` |
| `RABBITMQ_USER` / `RABBITMQ_PASSWORD` | 브로커 계정 | `app` / `app` |
| `RABBITMQ_UI_PORT` | 관리 UI 포트 | `15672` |
| `QUEUE_NAME` | 왕복 점검용 큐 이름 | `ping` |
| `CDC_DB_USER` / `CDC_DB_PASSWORD` | CDC 전용 읽기 계정 | `mig_cdc` |

주요 선택 값은 다음과 같다.

| 환경변수 | 설명 | 기본값 |
|----------|------|--------|
| `BIND_ADDR` | 포트를 노출할 주소 | `127.0.0.1` |
| `MIG_API_PORT` | MQ 서버 포트 | `8000` |
| `MIG_BUNDLE_PORT` | agent 번들 서버 포트 | `8088` |
| `OPENSTACK_SECRET_KEY` | 자격증명 암호화 키. 32바이트를 base64 또는 hex 로 (`openssl rand -base64 32`). 비우면 자격증명 저장이 막힌다 | (없음) |
| `REPORT_REGISTRATION` | `open` 은 토큰 없는 등록을 받고 VM 토큰을 발급한다. `token` 은 1회용 enroll 토큰을 요구한다 | `open` |
| `MIG_PROVISION_REPORT_URL` | 새 VM 의 agent 가 보고할 주소 | (없음) |
| `MIG_PROVISION_MQ_URL` | 새 VM 의 agent 가 명령을 받을 주소 | (없음) |
| `OPENSTACK_SYNC_INTERVAL_HOURS` | 대상 클라우드 인벤토리 동기화 주기. `0` 이면 끈다 | `24` |

운영 2계층 배포에는 `env/deploy-app.env.example` 과 `env/deploy-data.env.example` 를 쓴다.

## API 경로 요약

라우트 42개. `/api/v1` 은 운영자와 도구가 쓰는 조작 창구이고, `/report/v1` 은 client VM 이 보고를
올리는 면이다. 두 면은 서로 다른 토큰을 쓴다.

| 경로 | 설명 |
|------|------|
| `GET /health`, `POST /ping` | 헬스체크, 브로커 왕복 점검 |
| `/api/v1/tokens` | API 키 발급과 폐기 (`readonly` < `operator` < `admin`) |
| `/api/v1/platforms`, `/api/v1/policies/:kind` | 대상 클라우드 자원 카탈로그 (image, flavor, network) |
| `/api/v1/migrations` | 이동 요청 접수, 조회, 중단, 정리, 삭제 |
| `/api/v1/migrations/:id/progress-log`, `/log-files` | 진행 이력과 실행 출력 보존본 |
| `/api/v1/repositories` | 백업 이미지 저장소 (nfs, cifs, local) 등록과 검증 |
| `/api/v1/servers` | 등록된 서버 목록, 상세, 삭제 |
| `/api/v1/servers/:vmId/identity`, `/api/v1/vm-identity-events` | 서버 신원 이력 |
| `/api/v1/cloud-credentials` | 대상 클라우드 자격증명. 비밀은 응답에 포함되지 않는다 |
| `/report/v1/register` | agent 등록. 복원본 판정이 여기서 난다 |
| `/report/v1/jobs/progress`, `/jobs/:commandId/events` | 진행률과 생애주기 보고 |
| `/report/v1/jobs/:commandId/output` | 실행 출력 전문 업로드 |
| `/report/v1/resources` | 자원, 디스크, 파티션, 네트워크 인벤토리 |
| `/report/v1/ready` | 재기동 완료 신호 |
