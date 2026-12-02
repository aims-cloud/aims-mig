# test/ — 마이그레이션을 한 번에 걸고 따라가기

요청부터 모니터링까지 **명령 한 줄**로 한다. 이 디렉토리 안에서 실행한다.

```sh
cd /project/test
./migrate_full.sh
```

전에는 `curl` 로 본문을 보내고, 받은 번호를 다시 `scripts/migrate_watch.sh` 에 넘겨야 했다.
그 둘을 붙인 것이다.

---

## 처음 한 번만 — 준비

```sh
cd /project/test
cp config.env.example config.env     # ① 값 틀을 복사한다
```

`config.env` 를 열어 값을 채운다. 어떤 값을 어디서 얻는지는 그 파일에 적혀 있다. 관리 VM 을
아직 세우지 않았으면 저장소 최상단 `README.md` 의 「세팅 후 할 일」 절을 먼저 본다.

```sh
printf %s '<mus_로 시작하는 키>' > token && chmod 600 token    # ② 키를 넣는다
```

> 키를 `config.env` 에 적는 것보다 **파일에 넣는 쪽을 권한다** — 셸 기록(`history`)에 남지
> 않는다. 키가 아직 없으면 시나리오 문서 §1·§2 를 본다.

준비가 됐는지는 아무것도 만들지 않고 확인할 수 있다.

```sh
./migrate_full.sh --dry-run
```

사전 점검을 전부 돌리고, **보낼 본문을 만들어 보여 주고 끝낸다.** VM 은 생기지 않는다.

---

## 쓰는 법

| 명령 | 하는 일 |
|---|---|
| `./migrate_full.sh` | 요청하고 바로 따라간다 |
| `./migrate_full.sh --job test31` | 작업 이름을 직접 정한다 |
| `./migrate_full.sh --dry-run` | 보낼 본문만 보여 주고 끝낸다 |
| `./migrate_full.sh --no-watch` | 요청만 하고 끝낸다(번호를 찍어 준다) |
| `./migrate_full.sh --watch 54` | 돌고 있는 것을 따라간다 |
| `./migrate_full.sh --watch last` | 방금 낸 요청을 다시 따라간다 |
| `./migrate_full.sh --watch-api 54` | **API 만으로** 따라간다 (DB·docker 불필요) |
| `./migrate_full.sh --cleanup 54` | 끝난 것의 대상 VM 을 지운다 |
| `./migrate_full.sh --cleanup last` | 방금 낸 것의 대상 VM 을 지운다 |
| `./migrate_full.sh --list` | 최근 마이그레이션 목록 |
| `./migrate_full.sh --no-exit` | 끝나도 감시를 끊지 않는다(옛 동작) |
| `./migrate_full.sh --grace 60` | 끝난 뒤 몇 초 더 받을지 (기본 25) |

그때그때 값을 바꾸고 싶으면 `--source` · `--image` · `--network` · `--name` 을 준다
(`config.env` 보다 우선한다).

**작업이 끝나면 스크립트가 스스로 끝난다.** 종료 상태(`completed`·`failed`·`stopped`)를
보면 늦게 오는 줄을 **25초** 더 받고 감시를 끊은 뒤, 기록을 모으고 종료한다. `Ctrl-C` 를
누를 필요가 없다.

> **왜 25초를 더 기다리나.** 상태가 찍힌 뒤에도 마지막 줄들이 조금 더 흘러든다(보고
> 간격 1초 + 받는 쪽 일괄 처리). 바로 끊으면 화면에서 그 꼬리가 잘린다. `--grace 0` 으로
> 없앨 수 있고, `--no-exit` 로 옛 동작(계속 보기)으로 되돌릴 수 있다.
>
> **"완료 뒤에 도착하는 사건" 때문에 일찍 끊기지는 않는다.** 마이그레이션은 모든 target 이
> 끝나야 종료 상태가 되고, target 은 `ready_at` 이 들어갈 때 비로소 끝난 것이 된다. 그 값이
> 늦으면(migration 40 에서 1시간 30분 늦었다) 마이그레이션은 아직 `running` 이므로 감시가
> 계속된다.

**중간에 `Ctrl-C` 로 끊어도 작업은 계속 진행된다.** 다시 보려면 `--watch last`.

---

## 기록은 파일로 남는다

모니터링이 끝나면 **자동으로** `out/<작업이름>/logs/` 에 모은다(`--no-logs` 로 끌 수 있다).
나중에 다시 모으려면:

```sh
./migrate_full.sh --logs 55        # 또는  ./collect_logs.sh 55
```

| 파일 | 어디서 왔나 |
|---|---|
| `timeline.log` | **사람이 읽는 시간순 기록.** 화면에 흐른 것과 같은 모양 |
| `progress-log.json` | DB — 벤더 줄 원문(`raw`)이 들어간 전체 행 (**표본**이다) |
| `migration.json` | DB — 최종 상태와 명령별 시각 |
| `prov-<순번>-tofu-*.log` | 관리 VM — **VM 생성이 왜 실패했는지는 여기** |
| `prov-<순번>-{spec,result,resources}.json` | 관리 VM — 보낸 사양·결과·만든 자원 |
| `container-구간.log` | api·mq 컨테이너 로그의 이 마이그레이션 구간 |
| `agent-stdout-<명령>.log` | 그 VM — **벤더 출력 전문**(빠짐 없는 유일한 기록) |
| `agent-stderr-<명령>.log` | 그 VM — 명령별 에러 출력 |
| `agent-log-구간.log` | 그 VM — agent 자기 로그의 이 실행 구간 |
| `유실점검.txt` | 전문과 DB 의 줄 수 비교 |

뒤의 셋은 `FETCH_AGENT_LOGS=1` 일 때만 받아 옵니다. 키로 붙지 못하는 환경이면 암호를
출력하는 스크립트를 `AGENT_SSH_ASKPASS` 로 주면 됩니다 — 암호가 명령줄에 실리지 않습니다.

```sh
FETCH_AGENT_LOGS=1 AGENT_SSH_ASKPASS=/경로/askpass.sh ./collect_logs.sh 55
```

**명령줄에서 준 값이 `config.env` 를 이깁니다.** 한 번만 다르게 하고 싶을 때 그쪽이
자연스러운 쓰임인데, 전에는 `config.env` 가 조용히 덮어썼습니다.

**DB 의 기록 층(`/migrations/{id}/log-files`)과 겹치지만 대체하지 않는다.** 그쪽은 받는 쪽이
저장한 사본이고 이쪽은 **원본 파일**이다 — `유실점검.txt` 가 둘을 맞춰 보는 것이 그래서 뜻이
있다.

**왜 모아야 하나 — 원본이 셋 다 사라진다:**

```
DB migration_progress_log      7일 뒤 쓸려 나간다
VM 의 work/<명령>/stdout.log    7일 뒤 지워진다
api·mq 컨테이너 로그           컨테이너를 다시 만들면 즉시 사라진다
```

마지막 것은 실측이다(2026-10-06: api 재생성 뒤 로그 7줄만 남음). **api 컨테이너는 기록처가
아니라 휘발성 뷰다.** 화면을 긁지 않고 DB 에서 다시 읽는 이유도 같다 — 화면은 뷰이고
정본은 DB 다.

---

## 감시가 두 길인 이유

| | 요구하는 것 | 보여 주는 것 |
|---|---|---|
| `scripts/migrate_watch.sh` (기본) | `env/root.env` 의 DB 자격증명 + `docker exec` → **관리 VM 안에서만** | 화면이 더 좋다. 컨테이너 로그까지 섞는다 |
| `watch_api.py` (`--watch-api`) | **API 와 토큰만** → 어디서든 | 기록과 **같은 소스**(DB)만 |

기본은 앞쪽을 쓰고, **DB 자격증명이나 docker 가 없으면 조용히 실패하지 않고 뒤쪽으로
떨어진다.** 이유를 한 줄 찍어 준다.

**둘 다 끝나면 멈추지만 멈추는 주체가 다르다.** `watch_api.py` 는 스스로 멈춘다.
`scripts/migrate_watch.sh` 는 **일부러 멈추지 않게** 만들어진 파일이라
그대로 두고, `migrate_full.sh` 가 옆에서 상태를 보다가 `SIGTERM` 으로 끊는다
(`SIGKILL` 이 아니다 — 그래야 그 스크립트가 스크롤 영역을 되돌리고 나간다).

**둘의 차이가 중요한 자리가 하나 있다.** `migrate_watch.sh` 의 아래쪽 로그 칸은 컨테이너
로그를 섞는데, **그것은 컨테이너를 다시 만들면 사라진다**(실측 2026-10-06: api 재생성 뒤
migration 55 의 줄이 전부 없어졌다). 그래서 **지난 실행을 다시 볼 때는 그 칸이 비어 있다.**
`--watch-api` 는 DB 에 남은 것만 보여 주므로 **지난 실행에서도 같은 것을 보여 준다** — 그리고
그것이 `collect_logs.sh` 가 파일로 떠 두는 것과 같은 소스다.

---

## 끝나면 지운다

```sh
./migrate_full.sh --cleanup last
```

**테스트로 만든 VM 은 그냥 두면 계속 돈다.** `--cleanup` 은 지운 뒤 남은 고아 자원 개수까지
찍어 준다. 그 숫자가 0이 아니면 아무 마이그레이션도 쓰지 않는 VM 이 클라우드에 떠 있다는
뜻이다.

---

## 무엇이 들어 있나

| | |
|---|---|
| `migrate_full.sh` | 본체 |
| `config.env.example` | 값 틀. 복사해서 `config.env` 로 쓴다 |
| `config.env` | **내 환경의 값**(직접 만든다) |
| `token` | **키**(직접 만든다). `chmod 600` |
| `template/migration.json` | 보낼 본문의 틀. 자리표시자가 들어 있다 |
| `collect_logs.sh` | 기록을 파일로 모은다 (자동 호출됨) |
| `watch_api.py` | API 전용 감시 (`--watch-api`) |
| `out/<작업이름>/` | 실행마다 남는 기록 |

`out/<작업이름>/` 에 남는 것:

| 파일 | |
|---|---|
| `request.json` | **실제로 보낸 본문** |
| `response.json` | 받은 응답 |
| `items.json` | 파티션에서 만든 백업·복구 항목 |
| `source-inventory.json` | 그때 읽은 원본 VM 구성 |
| `migration-id` | 마이그레이션 번호 |

**"무엇을 보냈더라" 를 나중에 답할 수 있어야 해서 남긴다.** 실패를 쫓을 때 가장 먼저 보는
것이 이 네 파일이다.

---

## 본문을 직접 만들고 싶을 때

보통은 필요 없다 — 스크립트가 **원본 VM 의 파티션 구성을 API 에서 읽어** `backup[]` 과
`recovery[]` 를 만든다. `recovery_device` 를 손으로 적다가 틀리는 것이 이 요청에서 가장
흔하고 가장 늦게 드러나는 실수라서 그렇게 해 둔 것이다.

그래도 직접 만들어야 하면:

```sh
cp template/migration.json 내것.json
# 자리표시자를 손으로 채운다
./migrate_full.sh --body 내것.json
```

`--body` 를 주면 **자리 채우기를 하지 않고 그 파일을 그대로 보낸다.**

---

## 사전 점검이 무엇을 보나

요청을 보내기 **전에** 아래를 확인하고, 하나라도 어긋나면 **쓸 수 있는 값을 보여 주고 멈춘다.**

| 점검 | 어긋나면 |
|---|---|
| rest-api `/health` | `docker compose ps` 로 확인하라고 알려 준다 |
| 키가 통하는지 | 401·403 이면 멈춘다 |
| `PLATFORM`·`REPO` 가 실재하는지 | 쓸 수 있는 id 목록을 보여 준다 |
| `IMAGE`·`NETWORK`·`SECURITY_GROUP`·`AVAILABILITY_ZONE` | 쓸 수 있는 값 목록을 보여 준다 |
| 원본 VM 이 등록돼 있는지 | agent 설치 안내로 보낸다 |
| 원본 agent 버전 | `2.0.0+b12` 미만이면 **경고한다** — 백업 구간의 상세 로그가 화면에 안 나온다 |
| 원본 파티션 정보가 있는지 | 없으면 멈춘다(agent 가 인벤토리를 아직 안 보낸 것) |
| `mount_point` 가 29바이트 이내인지 | 넘으면 멈춘다 — 벤더가 거기서 잘라 읽어 **다른 것을 백업하고 성공이라고 말한다** |
| 작업 이름을 쓴 적 있는지 | `out/` 에 같은 이름이 있으면 멈춘다(저장소의 옛 이미지와 섞인다) |

---

## 막혔을 때

| 증상 | |
|---|---|
| `config.env 가 없습니다` | 위 "처음 한 번만" 을 한다 |
| `키가 없습니다` | `token` 파일을 만든다 |
| `키가 거부됐습니다(401/403)` | 키가 만료됐거나 권한이 낮다. `operator` 이상이 필요하다 |
| `... 이 /platforms 에 없습니다` | 메시지에 쓸 수 있는 값이 함께 나온다. `config.env` 를 고친다 |
| `원본 VM ... 이 등록돼 있지 않습니다` | 그 VM 에 agent 를 설치한다(시나리오 문서 §5) |
| `out/<이름> 이 이미 있습니다` | `--job` 으로 다른 이름을 준다 |
| `요청이 거부됐습니다 (HTTP 4xx)` | 이유와 설명을 찍어 준다. 본문은 `out/<이름>/request.json` 에 있다 |

관리 VM 쪽 준비(저장소 열기 · 명령 키 · 자격증명)는 저장소 최상단 `README.md` 의
「세팅 후 할 일」 절에 있다.
