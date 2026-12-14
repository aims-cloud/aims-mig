#!/usr/bin/env bash
# control.sh — 관리 VM 을 앉아서 보는 화면. 마이그레이션과 client VM 을 한 자리에서 본다.
#
# **이 파일은 `migrate_tui.sh` 였다**(2026-10-13 에 사용자 지시로 이름을 바꿨다). 더 이상
# 마이그레이션 전용이 아니기 때문이다 — 안에서 쓰는 **컨트롤타워**로 키운다. 지난 기록에
# 남은 옛 이름은 **고치지 않는다.**
# 그때 그 이름으로 한 것이 사실이다.
#
# 지금 있는 화면 — `Tab` 으로 셋을 돈다(목록 → 서버 → 서비스 → 목록)
#   마이그레이션 목록 → 상세     진행·단계·로그, 거기서 정지·정리
#   서버(client VM) 목록         에이전트가 등록한 VM — 원본/대상, 에이전트 판, 마지막 보고
#   서비스 → 로그                관리 VM 안에서 도는 compose 서비스 — 상태·health·가동, 최근 로그
#
# **서비스 화면은 읽기만 한다.** start·stop·restart 는 없다 — 그쪽은 `compose.yaml`·`deploy/`
# 를 쥐는 일이라 이 도구의 범위를 벗어나고, 등급 분리(보기 / 마이그레이션 조작 / 인프라 조작)를
# 먼저 정해야 한다.
#
# `migrate_watch.sh` 와 무엇이 다른가 — **둘은 용도가 다르다. 하나로 합치지 마라.**
#
#   migrate_watch.sh   한 줄씩 **덧붙이는** 출력. 파이프·리다이렉트로 받으면 그것이 로그다.
#                      `test/migrate_full.sh` 가 **자식으로 띄우고 `SIGTERM` 으로 끊는다.**
#                      그 배선 때문에 10-06 에 `exec python3` 로 pid 를 하나로 만들었다.
#   control.sh         사람이 **앉아서 보는** 화면. 출력이 화면이라 파이프로 받을 것이 없다.
#
#   **그래서 `migrate_watch.sh` 에 `--tui` 를 더하지 않았다.** 더하면 자동화가 쓰는 그 파일의
#   출력·신호 성질을 건드린다 — 고아 `python3` 로 시험 다섯 번이 멈춘 전례가 있다(10-06).
#   그 파일은 **배경으로 띄워지므로 터미널을 읽게 만들어서도 안 된다**(그러면 사용자의 키를
#   조용히 가로챈다 — `test/migrate_full.sh:406`, 2026-10-13 실측).
#
# 사용법
#   scripts/control.sh                  # 마이그레이션 목록에서 고른다
#   scripts/control.sh 62               # 62 로 바로 들어간다
#   scripts/control.sh --request mig-…  # sRequestID 로 찾아 들어간다
#   scripts/control.sh --servers        # 서버 목록으로 시작한다
#   scripts/control.sh --services       # 서비스 목록으로 시작한다
#   scripts/control.sh --interval 2     # 갱신 간격(초, 기본 1)
#   scripts/control.sh --read-only      # 정지·정리를 아예 막는다
#   scripts/control.sh --no-logs        # 끝난 작업의 기록을 자동으로 모으지 않는다
#
# 키 — **그 화면에서 되는 것만 적는다**. 안내만 있고 아무 일도
#      하지 않는 키는 「키가 안 먹는다」로 읽힌다. 아래 셋이 전부다.
#   마이그레이션 목록  j/k ↑↓ 이동 · Enter 들어가기 · Tab 서버 목록 · q 종료
#   서버 목록          j/k ↑↓ 이동 · Enter 이 VM 의 마이그레이션 보기 · n 신규 작업(바로 보낸다)
#                      d 미리보기(보내지 않는다) · r 다시 재기 · h 칸 설명
#                      Tab 서비스 상태 · q 종료
#                      (`n`·`d` 는 조작이 가능할 때만 보인다)
#                      **칸 설명은 `h` 에 있다**(사용자 지시 2026-10-15) — 표 위에 늘
#                      찍어 두던 것을 옮기고 그 자리에 셈을 올렸다. `?` 도 같은 상자를 연다.
#   서비스             j/k ↑↓ 이동 · Enter 최근 로그 · Tab 마이그레이션 목록 · q 종료
#   서비스 로그        j/k ↑↓ 스크롤 · g/G 처음·끝 · PgUp/PgDn · [ ] 줄 수 · p 멈춤
#                      Esc 서비스 목록 · q 종료
#   신규 작업          y 보내기(미리보기 화면에서만) · Esc 닫기 · Enter 만든 것으로 들어가기
#   상세               j/k ↑↓ 스크롤 · g/G 처음·끝 · PgUp/PgDn · / 찾기 · f 필터 · p 멈춤
#                      s 정지 · c 정지+정리 · Esc 목록으로 · q 종료 · h 도움(`?` 도 같다)
#                      **`h` 상자는 3쪽이다** — 1쪽 이 작업
#                      (요청 id · 요청자 · 작업 이름 · 저장소 · 원본·이미지 크기),
#                      2쪽 키, 3쪽 설명. `h` 를 다시 누르면 다음 쪽으로 넘어간다.
#
# 신규 작업 — **요청 본문을 이 파일이 만들지 않는다**
#   `test/migrate_full.sh` 를 `--source`·`--job` 으로 부른다. 그 본문은 rest-api 소유의
#   계약이고, 원본 VM 의 파티션에서 `backup[]`·`recovery[]` 를 만들어야 한다 — 두 곳에서
#   만들면 스키마가 바뀔 때 한쪽이 조용히 틀린다. 자세한 이유는 `lib/control_create.py`.
#   **`n` 은 바로 보내고 `d` 는 미리보기만 한다**. 턱은 **작업
#   이름 입력** 하나이고, 입력창 머리글이 어느 쪽인지 말해 준다. `d` 로 본 뒤 그 화면에서
#   `y` 를 누르면 같은 값으로 보낸다 — 보여 준 것과 보내는 것이 달라지지 않게 다시 묻지
#   않는다. `--dry-run` 은 아무것도 보내지 않는다(실측: `test/out/` 잔여 0).
#
# 서비스 — **healthcheck 가 없는 것에 「정상」을 찍지 않는다**
#   `healthcheck` 가 붙은 서비스는 넷뿐이다(`db`·`rabbitmq`·`mig-mq-api`·`mig-mq-rest-api`,
#   2026-10-14 실측). 나머지는 `running` 까지만 알 수 있고 그 안에서 일을 하는지는 모르므로
#   health 칸을 `—` 로 둔다. 그리고 **안 도는 것 셋을 구분한다** — 상주(`unless-stopped`,
#   안 돌면 사고) · 1회성(`restart: "no"`, `Exited (0)` 이 정상) · 휴면(`profiles`, 꺼져
#   있는 게 설계다). 구분하지 않으면 **안 도는 게 정상인 줄까지 붉게** 뜨고(지금 구성에서
#   `mig-mq-migrate`·`mig-mq-cli` 둘), 늘 붉은 줄이 있으면 진짜 붉은 줄이 묻힌다.
#   `tofu-prov` 는 compose 서비스가 아니라 **요청 1건당 컨테이너 1개**이고 끝나면 지워지므로
#   이 목록에 안 나온다 — 끝난 프로비저닝의 기록은 DB 에 있고 상세 화면이 읽는다.
#
# 기록 수집 — **옵션을 쓰지 않아도 모은다**(사용자 지시 2026-10-14)
#   이 화면을 띄워 둔 사이에 어떤 마이그레이션이 **끝나면**(completed·failed·stopped…)
#   `test/collect_logs.sh <번호>` 를 자동으로 불러 `test/out/<작업이름>/logs/` 에 모은다.
#   끄려면 `--no-logs`.
#
#   **왜 이 화면이 모으나** — `test/migrate_full.sh` 는 **감시를 할 때만** 끝에서 그것을
#   부른다(그쪽도 자동이 기본이고 `--no-logs` 로 끈다). 그런데 이 화면은 요청을
#   `--no-watch` 로 보내고 감시를 자기가 하므로 **그 자동 수집이 돌 자리가 없어진다.**
#   그래서 감시하는 쪽이 모은다. 그 안내문(「기록을 파일로 모으려면 --logs …」)이 신규
#   작업 화면에 뜨는 것도 그 경로이기 때문이다.
#
#   **모으는 것이 「없어지기 전에 건지는 일」은 아니다 — 2026-10-14 에 다시 재고 고쳤다.**
#   전에 이 자리에 「원본 셋이 전부 사라진다(DB 진행 로그 7일 · VM stdout 7일 · 컨테이너
#   로그는 재생성 즉시)」고 적어 뒀는데 **그 전제가 낡았다.** 실측:
#     · `migration_log_file` 기록 층이 돌고 있다 — 179행, **전부 `bComplete=1`**
#       (api 보고 65 · agent stdout 39 · stderr 39 · tofu 36). migration 69 는 18개 74 KB.
#     · `migration_progress_log` 3,853행이 10-02 부터 안 지워졌다
#       (`REPORT_PROGRESS_LOG_RETENTION_DAYS=0` = 끔).
#     · **둘 다 영구 보관이다**(`api/src/report/logfile.ts` 머리말).
#   그래서 **놓쳐도 잃는 것이 없다.** 이 수집이 주는 것은 그 기록을 **사람이 읽는 꼴로
#   한자리에 떨어뜨리는 것**이다(`timeline.log` · `prov-*` · 컨테이너 로그 구간). 「그때 왜
#   실패했지」는 모으지 않아도 DB 로 답할 수 있다.
#
#   **다만 셋 중 하나는 지금도 참이다 — 컨테이너 로그는 사본이 하나뿐이면 사라진다.**
#   근거는 `api/src/report/logfile.ts` 머리말이다: 2026-10-06 에
#   **실제로 잃었다** — api 컨테이너를 재생성하자 `migration 55` 의 api 로그가 7줄만 남았다.
#   그래서 DB 사본이 **두 번째 사본**이고 둘이 서로를 메운다. 이 수집기가 컨테이너 로그
#   구간을 함께 떠 두는 값이 거기 있다.
#
#   **처음 본 것은 모으지 않는다 — 「안 끝남 → 끝남」으로 바뀌는 것을 본 것만 모은다.**
#   안 그러면 화면을 띄우는 순간 이미 끝나 있던 수십 건을 한꺼번에 긁는다. 그리고 상태가
#   바뀐 뒤 **25초를 기다린다** — 늦게 오는 사건을 담기 위한 것이고, `migrate_full.sh` 의
#   `--grace` 기본값과 같은 이유다.
#
#   읽기 전용(`--read-only`)이거나 `test/config.env` 가 없으면 **모으지 않는다** —
#   그 스크립트도 그 파일의 토큰을 쓴다. 그때는 화면이 **꺼져 있다고 적는다.**
#
#   **한계 — 이 화면을 닫으면 모으지 않는다.** 전이를 볼 주체가 없어진다. 2026-10-14 에
#   실제로 그랬다: `migration 69` 가 04:28:55 에 끝났는데 그 시점에 이 화면이 떠 있지
#   않아 아무것도 모이지 않았다(놓친 뒤 `test/collect_logs.sh 69` 로 건졌다 — 그때까지
#   컨테이너 로그 구간이 남아 있었다). 그래서 신규 작업을 보낸 자리에 **띄워 두라고
#   적는다.** 화면과 무관하게 모으려면 작업마다 배경 감시자를 띄워야 하고, 그것은
#   이 도구의 범위를 넘는다.
#
# 조작 — **되돌릴 수 없는 쪽에 턱을 둔다**
#   `s`(정지)는 VM 을 남긴다. `c`(정지+정리)는 **VM·디스크를 지우고 되돌릴 수 없다.**
#   그래서 `c` 는 **지울 VM id 를 보여 주고 마이그레이션 번호를 직접 입력**해야 실행된다.
#   y/N 한 번으로 지워지는 경로를 만들지 않는다 — 2026-10-12 에 `--cleanup` 한 번이
#   DB 에 하나뿐이던 `completed` 행을 덮을 뻔했다(그때는 rest-api 가 넣은 가드가 버텼다).
#
# 읽기만 할 때는 토큰이 필요 없다. 조작에만 `test/config.env` 의 `API`·`TOKEN_FILE` 이 쓰이고,
# 그 둘이 없으면 **읽기 전용으로 뜬다**(화면 아래에 그렇게 적힌다).
#
# **토큰 원문은 환경변수·argv 에 올리지 않는다** — 파일 경로만 넘기고 python 이 읽는다.
# `/proc/<pid>/environ` 과 `ps` 로 새는 자리를 하나 줄이는 것이다.
#
# 종료 코드: 0 (q·Ctrl-C 포함), 2 사용법·환경 오류
#
# 로그 칸의 출처 — **기록 표가 1차, 컨테이너 로그가 폴백**(사용자 지시 2026-10-14)
#   ① DB 상태 전이 · ② 진행률 표본(`migration_progress_log`) · ③ **기록 층
#   (`migration_log_file`) 전문** — agent stdout·stderr · api 보고 · tofu init/apply/output.
#   ③에 그 마이그레이션 행이 **있으면** 그것을 쓰고 `docker compose logs` 는 **긁지 않는다.**
#   행이 없으면(옛 작업) 지금까지처럼 컨테이너 로그로 돈다. **화면이 어느 쪽인지 적는다.**
#
#   왜 바꿨나 — 컨테이너 로그는 ⓐ 귀속이 추정이고(같은 원본을 쓰는 남의 실행 줄이 섞여
#   `~` 로 표시해야 했다) ⓑ **컨테이너를 다시 만들면 사라진다**(10-13 01:36 에 전날 것이
#   통째로 날아갔다). 기록 층은 행에 `nMigrationID`·`nCommandID` 가 박혀 있어 **귀속이
#   사실**이고, DB 라서 영구 보관이며, `bComplete`·바이트·sha256 이 붙은 **완전본**이다.
#   전환 순서는 ① 쓰는 쪽 먼저 ② 폴백 유지 ③ 행이 있을 때만 이다.
#
# 보는 시각은 `migrate_watch.sh` 와 같다 — **폴링한 시각이 아니라 DB 에 기록된 사건 시각**이다.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)

# 머리말을 그대로 도움말로 쓴다. **줄 번호를 박지 않는다** — `migrate_watch.sh` 에서
# `sed -n '2,36p'` 가 머리말이 자라면서 설명을 잘랐다(10-06). 주석이 끝나는 곳까지 읽는다.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

mig_id=""
request=""
interval=1
read_only=0
collect=1
start_servers=0
start_services=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --request)   request="${2:-}"; shift 2 || usage 2 ;;
    --interval)  interval="${2:-}"; shift 2 || usage 2 ;;
    --read-only) read_only=1; shift ;;
    --no-logs)   collect=0; shift ;;
    --servers)   start_servers=1; shift ;;
    --services)  start_services=1; shift ;;
    -h|--help)   usage 0 ;;
    -*)          echo "모르는 옵션입니다: $1" >&2; usage 2 ;;
    *)           mig_id="$1"; shift ;;
  esac
done

[[ "$interval" =~ ^[0-9]+$ ]] && (( interval >= 1 )) || { echo "--interval 은 1 이상의 정수로 주셔야 합니다" >&2; exit 2; }
[[ -z "$mig_id" || "$mig_id" =~ ^[0-9]+$ ]] || { echo "마이그레이션 id 는 숫자로 주셔야 합니다 (받은 값: $mig_id)" >&2; exit 2; }

[[ -t 1 ]] || { echo "이것은 화면 프로그램입니다 — 파이프·리다이렉트로는 쓸 수 없습니다." >&2
                echo "로그로 남기려면 scripts/migrate_watch.sh --append 를 쓰십시오." >&2; exit 2; }

# ── DB 접속값. `migrate_watch.sh` 와 같은 자리에서 읽는다. 값은 찍지 않는다.
ENV_FILE="${WATCH_ENV_FILE:-$ROOT/env/root.env}"
[[ -r "$ENV_FILE" ]] || { echo "환경 파일을 읽을 수 없습니다: $ENV_FILE" >&2; exit 2; }
set -a; . "$ENV_FILE"; set +a
: "${DB_USER:?env 에 DB_USER 가 없습니다}"
: "${DB_PASSWORD:?env 에 DB_PASSWORD 가 없습니다}"

# ── 조작용 API. **없으면 읽기 전용으로 뜬다** — 여기서 멈추지 않는다.
#    `test/config.env` 를 쓰는 이유: `test/migrate_full.sh` 가 이미 그 자리를 쓴다.
#    새 설정 자리를 만들면 둘이 갈라지고, 갈라진 값은 반드시 한쪽이 낡는다.
api=""
token_file=""
if [[ -r "$ROOT/test/config.env" ]]; then
  # 서브셸에서 읽는다 — 이 스크립트의 변수를 `config.env` 가 덮어쓰지 않게 한다.
  api=$(set -a; . "$ROOT/test/config.env"; set +a; printf '%s' "${API:-}")
  tf=$(set -a; . "$ROOT/test/config.env"; set +a; printf '%s' "${TOKEN_FILE:-}")
  # `TOKEN_FILE` 은 `test/` 기준 상대 경로다(`migrate_full.sh` 가 그 디렉토리에서 돈다).
  if [[ -n "$tf" ]]; then
    [[ "$tf" == /* ]] && token_file="$tf" || token_file="$ROOT/test/$tf"
  fi
fi
(( read_only )) && { api=""; token_file=""; }
[[ -n "$token_file" && -r "$token_file" ]] || token_file=""

export TUI_MIG="$mig_id"
export TUI_REQUEST="$request"
export TUI_INTERVAL="$interval"
export TUI_BIZ_DB="${DB_NAME:-cloud_dr_manager}"
export TUI_ROOT="$ROOT"
export TUI_API="$api"
export TUI_TOKEN_FILE="$token_file"
export TUI_READ_ONLY="$read_only"
export TUI_COLLECT="$collect"
export TUI_START_SERVERS="$start_servers"
export TUI_START_SERVICES="$start_services"

# **`exec` 다 — pid 를 하나로 만든다.** `migrate_watch.sh` 와 같은 이유다: 껍데기 bash 를
# 남기면 밖에서 신호를 보냈을 때 bash 만 죽고 화면을 쥔 python 이 고아로 남는다.
#
# **본문을 `-`(stdin) 로 주지 마라 — 그러면 키가 하나도 안 먹는다.** `migrate_watch.sh` 는
# `python3 - <<'PY'` 로 두어도 되지만(stdin 을 안 읽는다) 이쪽은 curses 가 **fd 0 에서**
# 키를 읽는다. heredoc 이 fd 0 을 차지하면 python 이 본문을 다 읽은 뒤 fd 0 은 EOF 라서
# `getch()` 가 **매번 -1** 을 돌려준다 — 화면은 정상으로 그려지고(출력은 터미널) 입력만
# 죽으므로 증상이 「멈춤」이 아니라 「키가 안 먹음」이다. 2026-10-13 실측: 이 자리를
# `python3 - <<` 로 두면 getch 6회가 전부 `-1`, `/dev/fd/3` 으로 주면 `j`·`q` 가 들어온다.
# 그래서 **본문은 fd 3 으로 주고 fd 0 은 터미널로 남긴다.**
if [[ ! -t 0 ]]; then
  echo "이 화면은 터미널에서 띄워야 합니다 — 표준입력이 터미널이 아니면 키를 못 읽습니다." >&2
  echo "(값만 뽑으려면 scripts/migrate_watch.sh 를 쓰십시오)" >&2
  exit 2
fi
exec python3 /dev/fd/3 3<<'PY'
# -*- coding: utf-8 -*-
import curses, datetime, glob, json, os, re, subprocess, sys, threading, time
import unicodedata
import urllib.error, urllib.request

# **공용 부분은 `scripts/lib/migrate_common.py` 에 있다** — `migrate_watch.sh` 와 **같은 답을
# 내야 하는 것들**이다(귀속 판정 · 시각 · 폭 · 가리기 · DB 호출). 2026-10-12 에 「같은 원본
# VM 을 쓰는 남의 마이그레이션 줄이 섞인다」를 두 파일이 **각자** 고쳐 185줄이 겹친 것을
# 2026-10-13 에 빼냈다. 한쪽만 고쳐 갈라지는 것을 막는 것이 목적이다.
#
# **없으면 종료 2 로 끝낸다.** `test/migrate_full.sh` 는 `migrate_watch.sh` 가 0 이 아니면
# API 전용 감시로 넘어가므로(그 파일 424-425행) 조용히 깨지지 않는다.
sys.path.insert(0, os.path.join(os.environ["TUI_ROOT"], "scripts", "lib"))
try:
    import migrate_common as mc
except ImportError as exc:
    sys.stderr.write("scripts/lib/migrate_common.py 를 불러오지 못했습니다: %s\n" % exc)
    sys.exit(2)

# 서버(client VM) 화면의 조회. **이쪽은 없어도 돌게 둔다** — 마이그레이션 화면은 이것 없이
# 완결이고, 새 화면 하나 때문에 옛 화면까지 못 뜨면 손해다. `None` 이면 그 화면이 이유를
# 적어 띄운다(조용히 빈 목록을 보여 주지 않는다).
try:
    import control_servers as cs
except ImportError as exc:
    cs = None
    CS_ERR = str(exc)
else:
    CS_ERR = ""

# 서비스 화면의 조회. 역시 **없어도 돌게 둔다** — 새 화면 하나가 옛 화면을 못 띄우게
# 만들면 손해다.
try:
    import control_services as sv
except ImportError as exc:
    sv = None
    SV_ERR = str(exc)
else:
    SV_ERR = ""

# 상세 화면 로그 칸의 1차 출처(`migration_log_file`). **없으면 폴백으로 돈다** —
# 폴백이 지금까지의 동작(컨테이너 로그)이라 이것이 없어도 화면은 완결이다.
try:
    import control_records as rec
except ImportError as exc:
    rec = None
    REC_ERR = str(exc)
else:
    REC_ERR = ""

# 신규 마이그레이션 실행기. 이것도 **없어도 돌게 둔다**.
try:
    import control_create as cr
except ImportError as exc:
    cr = None
    CR_ERR = str(exc)
else:
    CR_ERR = ""

MIG0      = os.environ.get("TUI_MIG") or ""
REQUEST0  = os.environ.get("TUI_REQUEST") or ""
INTERVAL  = max(1, int(os.environ.get("TUI_INTERVAL") or "1"))
BIZ       = os.environ["TUI_BIZ_DB"]
ROOT      = os.environ["TUI_ROOT"]
USER      = os.environ["DB_USER"]
PWD       = os.environ["DB_PASSWORD"]
START_SERVERS = (os.environ.get("TUI_START_SERVERS") or "0") == "1"
START_SERVICES = (os.environ.get("TUI_START_SERVICES") or "0") == "1"
API       = os.environ.get("TUI_API") or ""
TOKEN_FILE = os.environ.get("TUI_TOKEN_FILE") or ""

# 토큰은 **여기서 파일로 읽는다.** env·argv 에 원문을 올리지 않는 이유는 머리말에 있다.
TOKEN = ""
if TOKEN_FILE:
    try:
        with open(TOKEN_FILE) as f:
            TOKEN = f.read().strip()
    except OSError:
        TOKEN = ""
CAN_ACT = bool(API and TOKEN)

# 끝난 작업의 기록을 자동으로 모을까. **조작이 가능할 때만 모은다** — `collect_logs.sh`
# 도 `test/config.env` 의 토큰을 쓰므로 그것이 없으면 어차피 못 모은다.
COLLECT = (os.environ.get("TUI_COLLECT") or "1") == "1" and CAN_ACT
# 상태가 끝으로 바뀐 뒤 이만큼 기다리고 모은다. **늦게 오는 사건을 담기 위한 것이다** —
# `test/migrate_full.sh` 의 `--grace` 기본값(25초)과 같은 이유다.
COLLECT_GRACE_SEC = 25
# 모았다는 줄을 목록 화면 꼬리말에 이만큼 띄운다(상세 화면은 로그 줄로 남는다).
COLLECT_HOLD_SEC = 30

# 화면을 다시 그리는 주기. **`prompt()` 가 이 값을 되돌려 놓는 데도 쓴다** — 한 자리에
# 두지 않으면 둘이 갈라진다.
REDRAW_MS = 400

# ESC 를 받은 뒤 **뒤 바이트를 기다리는 시간.** 화살표는 `ESC O B` 꼴 세 바이트로 오는데
# 느린 링크에서 쪼개진다(실측 2026-10-16: 50ms·120ms 로 벌리면 ESC 가 샜다). `read_key()`
# 가 이 값만큼 기다려 쪼개진 것을 다시 묶는다. **단독 ESC 가 그만큼 늦게 듣는 대가**이고,
# 150ms 는 화면을 떠나는 키에서 느껴지지 않는다.
ESC_TAIL_MS = 150

TERMINAL = {"completed", "failed", "stopped", "canceled", "cancelled"}

# 단계 순서와 옛 이름 표. **`api/src/api/migrations.ts` 의 `PHASE_ORDER` ·
# `PHASE_ALIAS` 와 같은 값이어야 한다**(그쪽이 원본이고 `phase_rollup` 을 그 규칙으로
# 답한다). 같은 규칙을 두 곳에 적는 셈이라 적어 둔다 — **api 가 순서를 바꾸면 여기도
# 바꿔야 하고, 안 바꾸면 화면과 조회 답이 갈라진다.** 어휘를 바꿀 일이 생기면 그쪽에
# 먼저 묻는다(그 파일은 rest-api 쪽이다).
PHASE_ORDER = ("imaging", "provisioning", "converting", "done")
PHASE_ALIAS = {"preparing_vm": "provisioning", "deploy": "imaging"}

# 준비 2단계는 한 줄로 묶는다 — `migrate_watch.sh` 와 같은 판단이다. 사용자에게는
# "`converting` 준비가 도는가" 만 의미가 있고, 실패했을 때 어느 단계였는지는 로그에 남는다.


# 로그 종류 — 필터가 이 값으로 고른다.
K_EVENT, K_PROG, K_API, K_MQ, K_WARN = "전이", "프로그램", "api", "mq", "경고"
# 기록 층 줄의 종류. **그 모듈이 쓰는 값을 그대로 받는다** — 두 곳에 적으면 갈라진다.
K_REC = rec.KIND if rec is not None else "기록"
FILTERS = [("전부", None),
           ("기록 표(전문)", {K_REC}),
           ("프로그램 줄", {K_PROG}),
           ("상태 전이", {K_EVENT, K_WARN}),
           ("컨테이너 로그", {K_API, K_MQ})]

# ── 공용 모듈 별칭 ──────────────────────────────────────────────────
# 이름을 그대로 두는 이유: **호출부를 건드리지 않는다.** 200줄을 지우면서 호출을 같이 고치면
# 어디가 틀렸는지 가릴 수 없다 — 지우는 것과 고치는 것을 한 번에 하지 않는다.
dwidth, dpad, dcut = mc.dwidth, mc.dpad, mc.dcut
ts, dt, utcnow, human, span, since = mc.ts, mc.dt, mc.utcnow, mc.human, mc.span, mc.since
log_window = mc.log_window
KIND, PREP_KINDS, ORDER = mc.KIND, mc.PREP_KINDS, mc.ORDER
NFS_KINDS = mc.NFS_KINDS
LOG_SERVICES = mc.LOG_SERVICES

mc.init(ROOT, USER, PWD)

BAR_W = 16                 # 단계 칸이 좁다. `migrate_watch.sh` 는 22 다

# job -> (바이트, 잰 시각). 저장소에 쌓이는 이미지의 증가 속도를 내는 데 쓴다.
img_seen = {}
nfs_seen = {}       # 대상 IP -> (바이트, 잰 시각). 복구가 읽는 속도를 낸다
# **읽음 줄을 지금은 숨긴다 — 사용자 지시 2026-10-16.** 올라오는 분자가 「원본을 읽은
# 양」이 아니라 **프로그램 프로세스 그룹이 읽은 양**이어서 원본보다 크게 찍힌다(실측
# migration 3, 원본 4.5 GB 기준: `backup.start` 8.3 GB = 1.8배 · `recovery.start`
# 32.5 GB = 7.2배). 이유는 `tar -z` 가 `gzip` 을 자식으로 띄워 **같은 바이트를 파이프에서
# 또 읽기** 때문이고(그룹 합산 상한 2.0배), 복구는 성질이 또 달라 그 위로 간다.
#
# **고정 배수가 없어 보정이 성립하지 않는다** — 항목마다 파이프라인이
# 새로 떠서 짧은 항목은 표본을 놓친다. 그래서 상수 하나로 1.0 으로 되돌릴 수 없고,
# client 가 **디스크 파일을 읽는 fd 만 세는 쪽**으로 값 자체를 고치는 중이다. 그러면
# 1.0배가 되고 분수·퍼센트·ETA 까지 함께 살아난다.
#
# **그때 이 값을 True 로 바꾸면 한 줄도 더 안 고치고 돌아온다** — 호출 자리는 그대로 있고
# 분모도 그대로 넘긴다. 루트의 `migrate_common.READ_FRACTION_OK` 와 짝이다(그쪽은 분수,
# 이쪽은 줄 자체).
SHOW_READ_LINE = False

# 명령 id -> [(바이트, 시각)]. 읽은 양의 속도·ETA 를 내는 창이고 `mc.read_note()` 가 쓴다.
# **키를 명령 id 로 둔다** — 한 작업에 `backup.start` 와 `recovery.start` 가 둘 다 이 값을
# 올리고 속도 자릿수가 다르다(실측 77: 이미징 2.8 MB/s · 복구 16~25 MB/s). 작업 단위로
# 묶으면 두 구간의 표본이 섞여 ETA 가 크게 틀린다.
read_seen = {}


def bar(pct):
    return mc.bar(pct, BAR_W)


def q(db, sql):
    """**값 안의 줄바꿈을 공백으로 되돌린다** — curses 화면에서 줄바꿈 한 글자가 칸을 깨뜨린다.
    `migrate_watch.sh` 는 줄을 덧붙이는 출력이라 실제 줄바꿈을 쓴다. 그 차이가 `nl` 이다."""
    return mc.q(db, sql, nl=" ")


def fetch_logs(s, since_iso):
    """공용 `fetch_logs` 를 이 화면이 쓰는 모양(시각·글·종류)으로 바꾼다.

    **증명되지 않은 줄에 `~` 를 붙인다.** 그 표시가 없으면 화면이 「이 작업의 것」으로
    단정하게 되고, 그것이 `migration 62` 에 63·64 의 줄이 섞여 보인 그 거짓이다.
    """
    out = []
    for when, body, svc, unproven in mc.fetch_logs(
            s["id"], s["request"], s["source"], s["started"], s["created"], s["ended"],
            since_iso, BIZ):
        tag = (mc.WEAK_MARK + " ") if unproven else ""
        out.append((when, "%s[%s] %s" % (tag, svc, body),
                    K_API if svc == "api" else K_MQ))
    return out


# ── 폭 계산. 한글은 터미널에서 2칸이다. `ljust`(문자 수)로 채우면 열이 어긋난다.
























# ── 조회 ─────────────────────────────────────────────────────────────
def phase_rollup(mig_phase, target_phases):
    """대상들의 단계를 하나로 줄인다 — **가장 뒤처진 것**이 대표다.

    진행이 겹치기 때문이다(설계서 §2) — 원본 이미징과 프로비저닝은 같이 시작하고
    `converting` 은 대상별로 순차로 돈다. 그래서 작업의 단계는 단일 값이 아니다.

    **`migration.sPhase` 를 그대로 쓰면 틀린 값이 나온다.** api 는 그 칼럼에
    `imaging` 과 `done` 두 값만 적는다(`api/src/migrate/service.ts` 의 세 자리).
    실제로 어디까지 갔는지는 `migration_target.sPhase` 에 있다 — 실측 2026-10-15:
    33건 중 **11건**이 어긋났고, 그중 migration 67 은 목록에 `imaging`(실제로는
    프로비저닝에서 멈춘 건)으로, 74 는 `done`(실제로는 복구 중에 터진 건)으로 보였다.

    **모르는 값은 건너뛰고, 하나도 못 알아보면 `migration.sPhase` 로 떨어뜨린다.**
    건너뛰기만 하면 알아본 것이 없을 때 초기값이 그대로 나가고, 그 값이 무엇이든
    **오류도 로그도 없이 거짓**이 된다(api 가 그 자리에서 `done` 으로 당했다).
    """
    slowest = -1
    for raw in target_phases:
        raw = PHASE_ALIAS.get(raw, raw)
        if raw in PHASE_ORDER:
            i = PHASE_ORDER.index(raw)
            slowest = i if slowest < 0 else min(slowest, i)
    return PHASE_ORDER[slowest] if slowest >= 0 else mig_phase


def list_migrations(limit=200):
    """목록 한 줄씩. **「지워졌나」를 같은 질의에서 가져온다.**

    **「`destroy` 가 `ok` 로 끝났다」로는 안 된다 — 그것은 지웠다는 뜻이 아니다.**
    프로비저닝이 실패한 요청에도 되돌리기 destroy 가 돌고, 그것도 `ok` 로 끝난다. 실측
    (2026-10-13): migration 65·66 은 **VM 이 만들어진 적이 없는데**(`sCloudVMID` 없음)
    `destroy`/`ok` 가 있다. 그 조건으로 적으면 **없던 VM 을 「삭제됨」으로 적는다.**

    그래서 **무엇을 지웠는지**를 본다 — `sResultJSON` 의 `result.destroyed` 배열이다.
    실측: 68(실제 삭제)은 `[compute_instance, blockstorage_volume]` 둘, 66(VM 없음)은
    **`[]`** 다. `JSON_LENGTH(...) > 0` 이 「실제로 지운 것이 있다」의 **양성 증거**다.
    같은 날 rest-api 도 `destroyed=[]` 라는 **음성** 증거에서 벗어나 양성 증거로 옮겼다 —
    방향이 같다.

    **별도 질의로 빼지 않는 이유는 호출 비용이다** — 이 목록은 매 주기마다 돌고, 한 번의
    `docker compose exec` 가 이 화면에서 가장 비싼 호출이다. `EXISTS` 로 한 질의에 붙인다.
    """
    rows, err = q(BIZ, """
        SELECT m.nID, IFNULL(m.sStatus,''), IFNULL(m.sPhase,''), IFNULL(m.sSourceVMID,''),
               IFNULL(m.nTargetCount,0), IFNULL(m.dtCreatedAt,''), IFNULL(m.dtStartedAt,''),
               IFNULL(m.dtEndedAt,''), IFNULL(m.sRequestID,''),
               EXISTS(SELECT 1 FROM vm_prov_run p
                       WHERE p.sRequestID = m.sRequestID
                         AND p.sOp = 'destroy' AND p.sStatus = 'ok'
                         AND JSON_LENGTH(JSON_EXTRACT(p.sResultJSON,
                                                      '$.result.destroyed')) > 0),
               IFNULL((SELECT GROUP_CONCAT(t.sPhase) FROM migration_target t
                        WHERE t.nMigrationID = m.nID), '')
          FROM migration m ORDER BY m.nID DESC LIMIT %d;""" % limit)
    if err:
        return None, err
    out = []
    for r in rows or []:
        st = ts(r[6]) or ts(r[5])
        en = ts(r[7])
        gone = (len(r) > 9 and str(r[9]) == "1")
        tph = [p for p in (r[10] or "").split(",") if p] if len(r) > 10 else []
        # **원래 단계를 지우지 않는다.** `phase` 는 DB 가 적은 값 그대로 두고, 화면에
        # 보일 값만 `shown` 으로 따로 든다 — 상세 화면은 진행 단계를 그대로 보여야 한다.
        # 그 `shown` 은 **대상 롤업**이다(`phase_rollup`) — 목록 한 칸으로 줄여 보여 줄
        # 때 `migration.sPhase` 는 `imaging`·`done` 둘뿐이라 어디까지 갔는지를 말하지
        # 못한다. 상세 화면은 둘 다 보여 준다(`상태:` 줄이 작업 값, `target<n>:` 줄이
        # 대상 값) — 그래서 **목록만 롤업으로 바꾼다.**
        out.append(dict(id=int(r[0]), status=r[1], phase=r[2], source=r[3],
                        targets=r[4], created=ts(r[5]), started=st, ended=en,
                        request=r[8], took=span(st, en), destroyed=gone,
                        shown=("delete" if gone else phase_rollup(r[2], tph))))
    return out, None


def resolve_initial():
    if REQUEST0:
        rows, err = q(BIZ, "SELECT nID FROM migration WHERE sRequestID='%s' "
                           "ORDER BY nID DESC LIMIT 1;" % REQUEST0.replace("'", ""))
        if rows:
            return int(rows[0][0])
    if MIG0:
        rows, err = q(BIZ, "SELECT nID FROM migration WHERE nID=%s;" % MIG0)
        if rows:
            return int(rows[0][0])
    return None


def collect(mig):
    """한 마이그레이션의 지금 상태. `migrate_watch.sh` 의 collect() 와 같은 표·같은 판단이다."""
    rows, err = q(BIZ, """
        SELECT nID, sRequestID, IFNULL(sStatus,''), IFNULL(sPhase,''), IFNULL(sSourceVMID,''),
               IFNULL(sPlatform,''), IFNULL(nTargetCount,0), IFNULL(sCreatedBy,''),
               IFNULL(dtCreatedAt,''), IFNULL(dtStartedAt,''), IFNULL(dtEndedAt,''),
               IFNULL(sError,''),
               -- **원본 VM 의 이름.** 서버 화면의 「이름」 칸과 **같은 칼럼**을 쓴다
               -- (`vm_identity.sHostname`). `server_basic.sSystemNameDisplay` 도 같은
               -- 값이지만(실측 2026-10-16: 43행 전부 같고 다른 행 0개, 원본 셋도 같음)
               -- **두 화면이 서로 다른 칼럼에서 같은 이름을 읽게 두지 않는다** — 그러면
               -- 한쪽이 바뀌는 날 둘이 갈라지고, 갈라진 줄을 보고는 어느 쪽이 맞는지 모른다.
               -- `server_basic` 에는 `sVMID` 칸이 없어 거쳐 가는 길이 하나 더 필요하다
               -- (`vm_server.sVMID` → `nServerID` → `server_basic.nID`).
               IFNULL((SELECT v.sHostname FROM vm_identity v
                        WHERE v.sVMID = migration.sSourceVMID LIMIT 1), '')
          FROM migration WHERE nID=%d;""" % mig)
    if err:
        return None, err
    if not rows:
        return None, "migration %d 이 사라졌습니다" % mig
    r = rows[0]
    s = dict(id=int(r[0]), request=r[1], status=r[2], phase=r[3], source=r[4],
             platform=r[5], targets=r[6], by=r[7], created=ts(r[8]),
             started=ts(r[9]), ended=ts(r[10]), error=r[11],
             source_name=(r[12] if len(r) > 12 else ""))

    prows, _e = q(BIZ, """
        SELECT nSeq, IFNULL(sStatus,''), IFNULL(nExitCode,-1), IFNULL(sStartedAt,''),
               IFNULL(sFinishedAt,''), IFNULL(sAccessIP,'')
          FROM vm_prov_run WHERE sRequestID='%s' AND sOp='create' ORDER BY nSeq;"""
                     % s["request"].replace("'", ""))
    provs = []
    for pr in (prows or []):
        st, en = ts(pr[3]), ts(pr[4])
        provs.append(dict(seq=pr[0], status=pr[1], exit=int(pr[2]), started=st,
                          ended=en, ip=pr[5], took=span(st, en)))

    trows, _e = q(BIZ, """
        SELECT nID, nSeq, IFNULL(sStatus,''), IFNULL(sPhase,''), IFNULL(nPercent,0),
               IFNULL(sCloudIP,''), IFNULL(dtRegisteredAt,''), IFNULL(dtReadyAt,''),
               IFNULL(sError,''), IFNULL(sCloudVMID,'')
          FROM migration_target WHERE nMigrationID=%d ORDER BY nSeq;""" % mig)
    # **대상 오류는 순번별로 든다. 「첫 오류 하나」로 들면 대상이 여럿일 때 거짓이 된다.**
    # 전에는 `target_err` 에 첫 오류만 담고 단계 실패 줄이 그것을 돌려 썼다 — 대상이
    # 하나일 때는 맞았지만, **셋이면 A 대상의 실패 줄에 B 대상의 오류가 붙는다.**
    # 실측 2026-10-14: migration 70 은 target3 만 실패인데(`recovery target overlaps
    # mounted filesystem: /`) 그 문구가 다른 대상 줄로 갈 수 있었다. 귀속 오류는 이
    # 저장소에서 가장 비싸게 치른 종류다(`~` 표시가 생긴 이유도 그것이다).
    targets, target_err, err_by_seq = [], "", {}
    for t in (trows or []):
        seq = int(t[1] or 0)
        targets.append(dict(id=int(t[0]), seq=t[1], status=t[2], phase=t[3], pct=t[4],
                            ip=t[5], registered=ts(t[6]), ready=ts(t[7]), error=t[8],
                            vmid=t[9]))
        if t[8]:
            err_by_seq[seq] = t[8]
    # **대상이 하나일 때만** 「그 하나의 오류」를 통째로 쓸 수 있다. 여럿이면 비워 둔다 —
    # 모르는 것을 그럴듯하게 채우지 않는다.
    if len(targets) == 1:
        target_err = targets[0]["error"]
    seq_by_tid = {t["id"]: int(t["seq"] or 0) for t in targets}

    crows, _e = q(BIZ, """
        SELECT nID, sKind, IFNULL(sRunStatus,''), IFNULL(nPercent,-1),
               IFNULL(dtRunStartedAt,''), IFNULL(dtRunEndedAt,''), IFNULL(dtProgressAt,''),
               IFNULL(sError,''), IFNULL(sProgressPhase,''), IFNULL(sProgressMessage,''),
               IFNULL(nCommandID,0),
               -- **맨 끝에 더한다**: 가운데 끼우면 아래 인덱스가 전부 밀린다.
               IFNULL(nTargetID,0),
               -- agent 가 올리는 **원본을 읽은 누적 바이트**(b23 이상 번들만 보낸다).
               -- **`-1` 이 NULL 이고 `0` 과 뜻이 다르다** — NULL 은 「숫자가 없다」이고
               -- 0 은 rest-api 가 세대 시작에서 비운 것이다. agent 는 0 을 보내지 않는다
               -- (와이어가 `omitempty`, 조건이 `> 0`).
               IFNULL(nSourceReadBytes,-1)
          FROM migration_command WHERE nMigrationID=%d ORDER BY nID;""" % mig)
    raw = []
    for c in (crows or []):
        raw.append(dict(id=int(c[0]), kind=c[1], run=(c[2] or "").lower(), pct=int(c[3]),
                        started=ts(c[4]), ended=ts(c[5]), progress=ts(c[6]), error=c[7],
                        phase=c[8], message=c[9], mqid=int(c[10] or 0),
                        tseq=seq_by_tid.get(int(c[11] or 0), 0) if len(c) > 11 else 0,
                        read=int(c[12]) if len(c) > 12 else -1))

    # **대상이 여럿이면 단계 이름에 `t<순번>` 을 붙인다**(사용자 지시 2026-10-14).
    # 프로비저닝 줄은 `t1·t2·t3` 으로 갈려 있었는데 `converting` 과 그 준비는 같은 이름
    # 세 줄이 나란히 서서 **어느 대상인지 읽을 수 없었다**(실측: migration 70 의 세
    # `converting` 줄 중 하나만 실패). 대상이 하나면 붙이지 않는다 — 없는 구분을 적을
    # 이유가 없다.
    multi = len(targets) > 1

    def label(base, tseq):
        return "%s t%d" % (base, tseq) if (multi and tseq) else base

    # **이미징 줄에 쓸 작업 이름.** 저장소에 쌓이는 이미지를 직접 재서 보여 준다 —
    # 퍼센트가 벤더의 `monit` 사이에서 멈춰 보이는 자리를 메운다.
    job = mc.job_name(mig, BIZ)
    # 원본에서 읽을 양. **이미지와 분수로 묶지 마라** — 단위가 다르다(함수 주석).
    srcb = mc.source_bytes(mig, BIZ) if job else None

    # 단계 줄에 붙일 대상 IP. `tseq` 로 찾는다 — 대상이 여럿이면 각자 자기 것을 쓴다.
    ip_by_tseq = {t["seq"]: t["ip"] for t in targets if t.get("ip")}

    stages, prep = [], [c for c in raw if c["kind"] in PREP_KINDS]
    for c in raw:
        if c["kind"] in PREP_KINDS:
            continue
        stages.append(dict(key="c%d" % c["id"],
                           name=label(KIND.get(c["kind"], c["kind"]), c["tseq"]),
                           order=ORDER.get(c["kind"], 5), run=c["run"], pct=c["pct"],
                           started=c["started"], ended=c["ended"], progress=c["progress"],
                           error=c["error"], cid=c["id"], kind=c["kind"], tseq=c["tseq"],
                           nfs=c["kind"] in NFS_KINDS,
                           phase=c["phase"], message=c["message"],
                           job=job if c["kind"] == "backup.start" else "",
                           srcb=srcb if c["kind"] == "backup.start" else None,
                           # **읽은 양은 모든 명령에 그대로 둔다** — 분모(`srcb`)만
                           # `backup.start` 것이다. 복구도 이 값을 올리는데 그때는 읽는
                           # 대상이 이미지라 분모가 다르고, `read_note` 가 분모 없이
                           # 「읽음 9.8 GB」만 적는다.
                           read=c["read"],
                           mqids=[c["mqid"]] if c["mqid"] else []))
    # **준비 단계도 대상별로 묶는다.** 전에는 준비 명령 전부를 한 줄로 합쳤다 — 대상이
    # 셋이면 여섯 명령이 한 줄이 되어 **어느 대상의 준비가 실패했는지 사라진다**
    # (실측: migration 71 이 「`converting` 준비 실패」 한 줄이었다).
    groups = {}
    for c in prep:
        groups.setdefault(c["tseq"], []).append(c)
    for tseq in sorted(groups):
        grp = groups[tseq]
        st = min([c["started"] for c in grp if c["started"]], default=None)
        runs = [c["run"] for c in grp]
        errs = [c["error"] for c in grp if c["error"]]
        failed = any(r in ("fail", "failed", "error", "interrupted") for r in runs)
        alldone = all(r in ("complete", "completed", "done") for r in runs) and len(grp) >= 2
        en = max([c["ended"] for c in grp if c["ended"]], default=None) if (alldone or failed) else None
        stages.append(dict(key="prep%d" % tseq, name=label("converting 준비", tseq), order=1,
                           run="fail" if failed else ("complete" if alldone else ("start" if st else "")),
                           pct=-1, started=st, ended=en, progress=None,
                           error="; ".join(errs), cid=0, kind="", tseq=tseq,
                           nfs=True,     # 접힌 준비 둘은 둘 다 NFS 를 읽는다
                           phase=next((c["phase"] for c in reversed(grp) if c["phase"]), ""),
                           message=next((c["message"] for c in reversed(grp) if c["message"]), ""),
                           mqids=[c["mqid"] for c in grp if c["mqid"]]))
    stages.sort(key=lambda x: (x["order"], x["key"]))

    return dict(s=s, provs=provs, targets=targets, stages=stages,
                target_err=target_err, err_by_seq=err_by_seq,
                # **대상 순번 → IP.** `stage_lines()` 가 복구 구간의 NFS 속도를 낼 때 쓴다.
                # **스냅샷에 담아 넘긴다** — 2026-10-16 에 이 표가 `collect()` 의 지역
                # 변수인 채 `stage_lines()` 에서 쓰여 **도는 단계가 하나라도 있으면
                # `NameError` 로 화면이 죽었다**(합성 스냅샷으로 재현). 함수 둘이 다른
                # 네임스페이스이므로 **값은 스냅샷으로만 건넨다.**
                ip_by_tseq=ip_by_tseq,
                # 기록 표의 꼬리표·필터가 쓸 표. **MQ 명령 번호 → 대상 순번.**
                cmd_target={c["mqid"]: c["tseq"] for c in raw if c["mqid"] and c["tseq"]}), None


def build_events(snap):
    """상태 전이 사건. 시각은 **DB 에 기록된 사건 시각**이다 — 폴링 시각이 아니다."""
    s, out = snap["s"], []

    def add(when, text, kind=K_EVENT):
        w = ts(when)
        if w:
            out.append((w, text, kind))

    add(s["created"], "요청 접수 (%s)" % s["request"])
    for pv in snap["provs"]:
        add(pv["started"], "target%s provisioning 시작" % pv["seq"])
        if pv["ended"]:
            ok = pv["status"] == "ok" and pv["exit"] == 0
            add(pv["ended"], "target%s provisioning %s%s"
                % (pv["seq"], "완료" if ok else "실패",
                   " (%s)" % pv["ip"] if pv["ip"] else ""))
    for t in snap["targets"]:
        add(t["registered"], "target%s agent 등록 — 관리 대상이 됨" % t["seq"])
    for sg in snap["stages"]:
        add(sg["started"], "%s 시작" % sg["name"])
        if sg["ended"]:
            run = sg["run"]
            word = ("완료" if run in ("complete", "completed", "done")
                    else ("중단" if run == "interrupted" else "실패"))
            add(sg["ended"], "%s %s" % (sg["name"], word))
            if word != "완료":
                # `migration_command.sError` 를 우선한다 — 그 시각에 실패한 그 명령의
                # 사유다. 비어 있으면 대상의 최종 사유로 떨어진다.
                # **그 대상의 오류만 쓴다.** 단계에 자기 오류가 있으면 그것, 없으면
                # **그 단계의 대상** 오류다 — 남의 대상 오류를 끌어오지 않는다.
                why = sg["error"] or snap["err_by_seq"].get(sg.get("tseq") or 0) \
                      or (snap["target_err"] if len(snap["targets"]) == 1 else "")
                if why:
                    add(sg["ended"], why, K_WARN)
    fin = s["ended"] or max([t["ready"] for t in snap["targets"] if t["ready"]], default=None)
    if fin and (s["status"] or "").lower() in ("completed", "failed", "stopped"):
        word = {"completed": "완료", "failed": "실패", "stopped": "정지"}[s["status"].lower()]
        add(fin, "migration %s" % word)
    return out


def build_program_lines(mig, stages):
    """프로그램이 낸 줄. **두 자리에서 읽는다** — 이력 표가 있으면 그것, 없으면 마지막 한 줄.

    이력 표(`migration_progress_log`)는 **표본이다.** 보내는 쪽이 명령당 일정 개수만 들고
    있다가 넘치면 오래된 줄을 버리므로 **긴 작업은 앞부분이 빈다.** 빠진 줄을 결함으로
    읽지 마라 — 빠짐 없는 기록은 `/migrations/<id>/log-files` 쪽이다.
    """
    hist, _e = q(BIZ, """
        SELECT nCommandID, dtAt, IFNULL(sPhase,''), IFNULL(nPercent,-1), IFNULL(sMessage,''),
               IFNULL(sEvent,''), IFNULL(sJobName,'')
          FROM migration_progress_log
         WHERE nMigrationID=%d AND sMessage IS NOT NULL AND sMessage <> ''
         ORDER BY dtAt, nID;""" % mig)
    out = []
    if hist:
        # **`nID` 로 맞추면 안 된다.** 이력 표가 드는 값은 MQ 의 `vm_command.nID`
        # (= `migration_command.nCommandID`)이고 `nID` 와 2 만큼 어긋난다. `nID` 로 맞추면
        # `recoveryready` 의 줄이 `recovery` 로 찍히는 식으로 조용히 틀린다.
        names = {m: sg["name"] for sg in stages for m in sg.get("mqids", [])}
        for row in hist:
            cid, at, ph, msg = int(row[0]), ts(row[1]), row[2], row[4]
            ev = row[5] if len(row) > 5 else ""
            tag = names.get(cid, "명령 %d" % cid)
            if ph:
                tag += " · %s" % ph
            # `event` 는 `log` 가 대부분이라 그것만 생략하고 뜻이 다른 것은 보여 준다.
            if ev and ev != "log":
                tag += " · %s" % ev
            out.append((at or "", "%s: %s" % (tag, msg), K_PROG))
    else:
        for sg in stages:
            if sg.get("message"):
                out.append((sg["progress"] or "", "%s: %s" % (sg["name"], sg["message"]), K_PROG))
    return out


# 계측 줄은 **사건이 아니라 측정**이라 가린다 — 다만 뜻이 있을 때만 남긴다.
# `fetch_logs` 의 패턴에 원본 vm_id 가 들어 있어서 `[report] 진행률 … 6ms` 가 한 실행에
# 수십 줄 끌려와 화면 절반을 먹었다(2026-10-06). **지우지 않고 가린다** — 그 계측이 답을
# 준 적이 있다. news 가 있는 줄만 통과시킨다.








# ── 조작 ─────────────────────────────────────────────────────────────
def post_stop(mig, cleanup):
    """`POST /migrations/<id>/stop[?cleanup=true]`.

    **`cleanup` 은 쿼리로 보낸다. 본문에 넣으면 조용히 무시되고 VM 이 남는다** — 오류도
    나지 않아 "지웠는데 왜 남아 있지?" 로 보인다(레퍼런스 문서에 그렇게 적혀 있다).
    """
    url = "%s/migrations/%d/stop%s" % (API.rstrip("/"), mig, "?cleanup=true" if cleanup else "")
    req = urllib.request.Request(url, data=b"{}", method="POST")
    req.add_header("Authorization", "Bearer " + TOKEN)
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            body = r.read().decode("utf-8", "replace")
            return r.status, body
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as exc:
        return 0, str(exc)


def delete_server(sid):
    """`DELETE /servers/<id>` — 에이전트가 등록한 VM 1대의 **등록을 지운다.**

    **VM 도 에이전트도 지우지 않는다.** 지우는 것은 제품 표 쪽 다섯 개다 —
    `server_disk` · `server_partition` · `server_network` · `vm_server` ·
    `server_basic` 을 한 트랜잭션으로 지운다(`api/src/api/servers.ts`).
    **`vm_identity` 는 남는다** — VM id 자체는 신원 쪽에 그대로 있다.

    그래서 **에이전트가 살아 있으면 다음 인벤토리 보고가 행을 다시 만든다.**
    `report/inventory.ts` 가 `vm_server` 로 server id 를 찾지 못해 INSERT 로 가고,
    그때 `nID` 는 새 번호다. 지운 것이 남아 있는 자리는 **죽은 VM 의 행**이다 —
    확인 상자가 그 구분을 미리 말해 준다.

    권한은 `operator` 다 — `POST /migrations/<id>/stop` 과 같으므로 **정지가 되는
    토큰이면 이것도 된다.** 따로 받을 것이 없다.
    """
    url = "%s/servers/%d" % (API.rstrip("/"), sid)
    req = urllib.request.Request(url, method="DELETE")
    req.add_header("Authorization", "Bearer " + TOKEN)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as exc:
        return 0, str(exc)


def delete_migration(mig):
    """`DELETE /migrations/<id>` — 작업 기록 1건을 지운다. 권한은 `operator` 다.

    **VM 을 지우는 기능이 아니다.** VM 을 지우는 것은 `c`(정지+정리)이고 이것은 **끝난
    작업의 기록**을 치운다. 그래서 아직 안 끝난 작업에는 **409** 가 온다(아래).

    계약은 rest-api 와 2026-10-16 에 맞췄다:

        200  {id, deleted, removed:{targets,commands,log_files,progress_logs},
              enroll_tokens_revoked, kept:{vm_prov_run}}
        404  {reason:"migration_not_found"}
        409  {reason:"migration_not_finished" | "target_not_finished"
                     | "provisioning_in_flight"}

    **`?force=true` 는 없다 — 일부러 두지 않았다.** 끝나지 않은 작업을 지우는 안전한
    길이 없고, 두면 그것이 기본 습관이 되어 고아 VM 이 남는다(rest-api 판단). 끝내는
    길은 `s`/`c` 다.

    **`vm_prov_run` 은 남는다**(응답의 `kept` 가 그렇게 말한다). 그 표가 「그 VM 이 정말
    지워졌다」의 유일한 증거여서다 — 서버 화면의 `deleted` 칸도 그것으로 판정한다.
    작업 기록을 지우는 기능이 **과금 증거를 지우는 기능**이 되면 안 된다.

    **지운 뒤에 그 작업 번호로 진행 이력이 늘어나는 것은 고장이 아니다**(rest-api 확인
    2026-10-16). 재등록한 VM 이 없어진 명령으로 보고하면 명령·대상 UPDATE 는 0행으로
    지나가는데 `migration_progress_log` 에는 **외래 키가 없어 그대로 들어간다.** 즉 없는
    작업의 이력 행이 쌓인다. 입구를 막는 장치는 지금 없고, 그것은 별건이다. 이 화면에는
    그 작업이 목록에 없으므로 보이지 않는다 — **DB 를 직접 들여다볼 때만 보인다.**
    """
    url = "%s/migrations/%d" % (API.rstrip("/"), mig)
    req = urllib.request.Request(url, method="DELETE")
    req.add_header("Authorization", "Bearer " + TOKEN)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as exc:
        return 0, str(exc)


# **409 의 `reason` 을 사람 말로.** 그냥 찍으면 `provisioning_in_flight` 가 화면에 뜨고,
# 그것만 보고는 **무엇을 해야 하는지** 알 수 없다. 그래서 낱말마다 다음 할 일을 적는다.
DEL_409 = {
    "migration_not_finished": "아직 끝나지 않은 작업입니다 — 먼저 s(정지) 또는 c(정지+정리)",
    "target_not_finished": "대상이 아직 끝나지 않았습니다 — 먼저 s(정지) 또는 c(정지+정리)",
    # **이것이 가장 비싼 자리다.** 프로비저닝 컨테이너가 도는 중에 지우면 결과를 적을
    # 자리가 없어지고, VM 이 이미 만들어졌으면 **우리가 모르는 고아 VM 이 남아 과금된다.**
    "provisioning_in_flight": "프로비저닝이 아직 돌고 있습니다 — 끝나기를 기다리십시오 "
                              "(지금 지우면 고아 VM 이 남습니다)",
}


def del_note(code, body):
    """삭제 응답 한 줄. **무엇이 지워졌고 무엇이 남았는지**를 말한다."""
    try:
        d = json.loads(body or "{}")
    except Exception:
        d = {}
    reason = d.get("reason") or ""
    if code == 409:
        return DEL_409.get(reason, "지울 수 없습니다 (%s)" % (reason or "409"))
    if code == 404:
        return "그 작업이 없습니다 — 이미 지워졌을 수 있습니다"
    if not (200 <= code < 300):
        # `code == 0` 은 **HTTP 응답이 아니다** — 연결 자체가 안 된 것이다. 그래서
        # 「HTTP 연결 실패」로 붙지 않게 가른다.
        where = "HTTP %d" % code if code else "연결 실패"
        return "실패 (%s) %s" % (where, reason or (body or "")[:80])
    rm = d.get("removed") or {}
    n = sum(v for v in rm.values() if isinstance(v, int))
    out = "지웠습니다 — 기록 %d건" % n
    # **`enroll_tokens_revoked` 는 화면에 적지 않는다 — 숫자는 사실인데 뜻이 거짓으로 읽힌다.**
    # 「토큰 1개 폐기」를 보면 **그 VM 의 보고 권한이 끊겼다**고 읽는다. 아니다.
    #
    # 실측 2026-10-16(`api_token` 을 세고 코드로 확인했다):
    # `nMigrationID` 는 **`enroll` 토큰에만** 붙는다(`service.ts:501` 이 넣고,
    # `vm` 토큰을 만드는 `tokens.ts:156` 은 넣지 않는다). 삭제 라우트는
    # `WHERE nMigrationID = ?` 로 폐기하므로 **걸리는 것은 등록 토큰 하나뿐**이고,
    # **보고에 쓰는 `vm` 토큰은 그대로 `live` 다.**
    #
    #     vm-2aa933419dfb  enroll  revoked 09:51:44     ← 작업 삭제가 걸렸다
    #     vm-2aa933419dfb  vm      live                 ← 안 걸렸다
    #
    # 그래서 그 VM 은 **401 도 재등록도 없이 공백 없이 계속 보고한다.** 「폐기」라는
    # 낱말이 화면에서 할 수 있는 일은 **잘못 안심시키는 것뿐**이라 뺀다. 지우기 전에
    # 읽는 확인 상자가 「VM 은 계속 보고한다」를 이미 말한다 — 그쪽이 맞는 자리다.
    #
    # 되살리려면 **낱말을 좁혀라** — 「등록 토큰 n개 폐기(보고 권한은 그대로)」. 읽을
    # 키는 **`enroll_tokens_revoked`** 다.
    #
    # **이름이 그렇게 바뀐 것이 이 결정의 결과다**(rest-api, 2026-10-16). 뺄 때는 칸
    # 이름이 `tokens_revoked` 여서 **종류를 말하지 않았고**, 화면이 종류를 단정하면
    # rest-api 가 범위를 넓히는 날 조용히 틀리기 때문에 좁히지 않고 뺐다. 그 지적을
    # 받아 rest-api 가 **동작은 그대로 두고 이름을 사실에 맞췄다**.
    # 그래서 지금은 이름이 종류를 말한다 — 되살려도 틀리지 않는다.
    #
    # **다만 넓히는 날에는 이름도 함께 넓혀야 한다**(rest-api 코드 주석에도 같은 줄이
    # 박혀 있다). 조건이 `nMigrationID` 에서 `sVMID` 로 바뀌면 그 키는 더 이상
    # `enroll` 만이 아니다 — 그때 이 자리도 다시 봐라.
    kept = (d.get("kept") or {}).get("vm_prov_run")
    if kept:
        # **남은 것을 말한다.** 안 말하면 다음에 「왜 프로비저닝 기록은 안 지워졌지」로
        # 들어온다 — 그것은 일부러 남긴 것이다.
        #
        # **그 수는 「전체」다 — 이 작업 몫이 아니다**(rest-api 확인 2026-10-16). `vm_prov_run`
        # 에는 `nMigrationID` 가 없어 **작업별로 세는 길이 아예 없다**(`sRequestID` 로만
        # 묶인다). 그래서 「프로비저닝 기록 5건은 남김」처럼 적으면 **이 작업의 5건으로
        # 읽히고 그것은 거짓**이다 — 실측으로 그 5행이 작업 셋에 흩어져 있었다. 괄호로
        # 「전체」를 박아 그 오독을 막는다.
        out += " · 프로비저닝 기록은 남김(전체 %d건)" % kept
    return out


# ── 화면 ─────────────────────────────────────────────────────────────
class Data:
    """백그라운드로 모은다. **화면 입력이 DB·docker 호출에 막히지 않게** 하려는 것이다."""

    def __init__(self):
        self.lock = threading.Lock()
        self.mig = None
        self.snap = None
        self.err = None
        self.lines = []          # (시각, 글, 종류) — 시각순
        self.listing = None
        self.list_err = None
        self.vms = None          # 서버(client VM) 목록. `None` 은 **아직 안 읽었다** 다.
        self.vms_err = None
        self.alive = {}          # ip → ping 이 닿나. 없는 키는 **모름**이다.
        self.servers_seen = None # 서버 화면을 마지막으로 그린 시각
        # **`r` 이 세우는 깃발.** 수집 thread 가 다음 바퀴에서 보고 내린다 — 키를 받은
        # 쪽(화면 thread)에서 직접 질의하지 않는다. `docker compose exec` 가 1초 가까이
        # 걸리므로 화면 thread 에서 부르면 **그 사이 키가 안 먹는다**(멈춘 것으로 보인다).
        self.vms_force = False
        self.svcs = None         # compose 서비스 목록. `None` 은 **아직 안 읽었다** 다.
        self.svcs_err = None
        self.svcs_seen = None    # 서비스 화면을 마지막으로 그린 시각
        # 로그 화면이 보고 있는 컨테이너 **하나**. 비어 있으면 로그를 안 긁는다 —
        # 안 보는 화면 때문에 `docker logs` 를 1초마다 쏠 이유가 없다.
        self.log_cid = ""
        self.log_tail = 0        # 0 이면 모듈 기본값
        self.loglines = None
        self.log_err = None
        self.window = []
        self.stop = threading.Event()
        self.paused = False
        self.notes = []          # 조작 결과처럼 화면에만 남길 줄
        self.seen = set()
        self.log_since = None
        self.rec_stats = None    # 기록 층의 셈. `None` 은 아직 안 읽었다, `files=0` 은 행이 없다
        self.rec_err = None
        self.rec_was_on = False  # 표본 → 기록 표 전환을 한 번만 하려고 들고 있다
        self.tick = 0
        self.seen_status = {}    # mig id → 마지막으로 본 상태. **전이**를 보려고 들고 있다
        self.collected = set()   # 기록을 모았거나 모으는 중인 mig id
        self.last_collect = None # (시각, 글) — 목록 화면 꼬리말에 잠깐 띄운다

    def _collect_finished(self, listing):
        """**방금 끝난 것만** 기록을 모은다 — `test/collect_logs.sh`.

        **처음 본 행은 모으지 않는다.** 화면을 띄우는 순간 이미 끝나 있던 수십 건을 한꺼번에
        긁게 되고, 그것은 「방금 끝난 일의 기록」이 아니다. `안 끝남 → 끝남` 으로 **바뀌는
        것을 본** 행만 모은다. 그래서 띄워 둔 사이에 끝난 것만 걸린다.
        """
        for r in listing:
            mid = r["id"]
            st = (r["status"] or "").lower()
            prev = self.seen_status.get(mid)
            self.seen_status[mid] = st
            if prev is None or prev in TERMINAL or st not in TERMINAL:
                continue
            if mid in self.collected:
                continue
            self.collected.add(mid)
            # **조사(이/가)를 쓰지 않는다** — 숫자 읽기에 따라 갈려서(68「이」· 9999「가」)
            # 어느 쪽으로 적어도 한쪽이 틀린다. 줄표로 끊는다.
            self.note("migration %d — %s 로 끝났습니다. %d초 뒤 기록을 모읍니다"
                      "(늦게 오는 사건을 기다립니다)" % (mid, st, COLLECT_GRACE_SEC), K_EVENT)
            threading.Thread(target=self._collect_one, args=(mid,), daemon=True).start()

    def _collect_one(self, mid):
        """기다린 뒤 모으고, **어디에 모았는지까지** 알린다.

        실패하면 **다시 할 명령을 적는다** — 알리고 끝내면 사용자가 할 수 있는 것이 없다.
        여기서 다시 시도하지는 않는다(같은 전이를 두 번 보지 않으므로 조용히 반복되지 않는다).
        """
        if self.stop.wait(COLLECT_GRACE_SEC):
            return                          # 화면이 닫혔다
        run = cr.collect(ROOT, mid)
        while not run.done:
            if self.stop.wait(0.4):
                return                      # **자식은 죽이지 않는다** — 끝까지 가게 둔다
        if run.rc == 0:
            spot = cr.where(run)
            text = "migration %d 기록을 모았습니다 — %s" % (mid, spot or "test/out/ 아래")
            kind = K_EVENT
        else:
            text = ("migration %d 기록 수집이 실패했습니다(종료 %s) — "
                    "test/collect_logs.sh %d 로 다시 하실 수 있습니다" % (mid, run.rc, mid))
            kind = K_WARN
        self.note(text, kind)
        with self.lock:
            self.last_collect = (utcnow(), text)

    def note(self, text, kind=K_WARN):
        with self.lock:
            self.notes.append((utcnow().strftime("%Y-%m-%d %H:%M:%S"), text, kind))

    def select(self, mig):
        with self.lock:
            self.mig = mig
            self.snap = None
            self.err = None
            self.lines = []
            self.notes = []
            self.seen = set()
            self.log_since = None
            self.rec_stats = None
            self.rec_err = None
            self.rec_was_on = False

    def run(self):
        self.window = log_window()
        while not self.stop.is_set():
            if not self.paused:
                try:
                    self._once()
                except Exception as exc:                 # 화면을 띄우는 것이 목적이다
                    with self.lock:
                        self.err = "수집 실패: %s" % exc
            self.tick += 1
            self.stop.wait(INTERVAL)

    def _once(self):
        lst, lerr = list_migrations()
        with self.lock:
            if lst is not None:
                self.listing = lst
            self.list_err = lerr
            mig = self.mig
        if COLLECT and cr is not None and lst is not None:
            self._collect_finished(lst)
        # 서버 목록은 **매 주기마다 읽지 않는다.** 한 번에 질의가 둘이고 호출은
        # `docker compose exec` 라 가장 비싼 축인데, 이 값들은 분 단위로나 움직인다
        # (`sLastUpdateTime` 은 에이전트 보고 때만 바뀐다). 첫 주기에는 읽는다 —
        # 안 그러면 `--servers` 로 띄운 사람이 몇 초 동안 빈 화면을 본다.
        # **서버 화면을 보고 있지 않으면 아예 읽지 않는다.** 질의 둘과 ping 24발을 안 보는
        # 화면 때문에 5초마다 쏠 이유가 없다. 화면을 그릴 때 `servers_seen` 이 찍힌다.
        seen = self.servers_seen
        fresh = seen is not None and (utcnow() - seen).total_seconds() < 60
        with self.lock:
            forced = self.vms_force
            self.vms_force = False
        if cs is not None and fresh and (self.tick % 5 == 0 or self.vms is None or forced):
            vms, verr = cs.fetch(BIZ)
            with self.lock:
                if vms is not None:
                    self.vms = vms
                self.vms_err = verr
                rows = list(self.vms or [])
            # ping 도 **이 thread 에서** 쏜다 — 화면은 그 사이에도 돈다(24대 1초).
            got = cs.probe(rows)
            with self.lock:
                self.alive = got
        # 서비스도 **보고 있을 때만** 읽는다(서버 화면과 같은 판단이다). 호출 셋이
        # 0.1초로 싸지만, 안 보는 화면 때문에 1초마다 compose 를 부를 이유는 없다.
        sseen = self.svcs_seen
        sfresh = sseen is not None and (utcnow() - sseen).total_seconds() < 60
        if sv is not None and sfresh and (self.tick % 2 == 0 or self.svcs is None):
            got, serr = sv.fetch()
            with self.lock:
                if got is not None:
                    self.svcs = got
                self.svcs_err = serr
        with self.lock:
            cid, tail = self.log_cid, self.log_tail
        if sv is not None and cid:
            # **매 주기 다시 긁어 갈아 끼운다.** `-f` 로 따라붙지 않는 이유는 그 자식의
            # 생사를 이 화면이 관리해야 하기 때문이다 — `--tail` 재조회가 0.02초다.
            lines, lerr = sv.logs(cid, tail or sv.LOG_TAIL)
            with self.lock:
                if lines is not None:
                    self.loglines = lines
                self.log_err = lerr
        if mig is None:
            return
        snap, err = collect(mig)
        if err:
            with self.lock:
                self.err = err
            return
        got = build_events(snap)
        # **기록 층이 1차 출처다**(`migration_log_file`). 귀속이 사실이고(행에 번호가 박혀
        # 있다) 영구 보관이며 완전본이다 — 이유는 `lib/control_records.py` 머리말.
        # 매 주기 긁지 않는다: 명령이 끝날 때 파일이 하나씩 늘고, 완전본은 불변이라 그
        # 모듈이 id 로 캐시한다(실측: 첫 읽기 0.25초, 그 뒤 0.12초).
        rec_on = False
        if rec is not None and (self.tick % 3 == 0 or self.rec_stats is None):
            # **명령 → 대상 순번 표를 넘긴다** — 꼬리표의 `t2` 와 대상별 필터가 그 값으로
            # 만들어진다. `collect()` 가 이미 명령을 읽었으므로 같은 질의를 또 하지 않는다.
            rlines, rstats, rerr = rec.fetch(BIZ, mig, snap.get("cmd_target"))
            with self.lock:
                self.rec_stats, self.rec_err = rstats, rerr
            if rlines:
                got += rlines
        with self.lock:
            rec_on = bool(self.rec_stats and self.rec_stats.get("files"))
        # **진행률 표본은 기록 표가 있으면 쓰지 않는다 — 같은 스트림의 표본이기 때문이다.**
        # 둘을 함께 찍으면 벤더 줄이 두 번 보인다(2026-10-14 실측: 69 의 표본 272줄 중
        # 최소 177줄이 기록 표에도 있었다. 나머지도 rest-api 가 파싱해 꼴만 다른 같은 줄로
        # 보이지만, **꼴이 달라 글자로는 맞출 수 없었다** — 그래서 세어서 지우는 대신
        # **출처 하나만 쓴다**). 표본은 명령당 512줄 상한의 표본이고 기록 표는 완전본이라,
        # 남길 쪽은 기록 표다. 단계·백분율은 위쪽 단계 표가 따로 보여 준다.
        if not rec_on:
            got += build_program_lines(mig, snap["stages"])
        elif not self.rec_was_on:
            # **표본이 먼저 들어온 뒤에 기록 표가 붙는 경우가 실제로 있다** — 첫 명령이
            # 끝나는 순간 첫 파일이 올라오기 때문이다. 그때 이미 쌓인 표본 줄을 치운다.
            # (`seen` 에는 남겨 둔다 — 그래야 다시 들어오지 않는다.)
            with self.lock:
                self.lines = [t for t in self.lines if t[2] != K_PROG]
            self.rec_was_on = True
        # 컨테이너 로그는 **그 표에 행이 없을 때만** 긁는다(폴백 — 전환 순서 ②③).
        # `docker compose logs` 가 이 화면에서 가장 느린 호출이고, 귀속이 추정이다.
        if not rec_on and self.tick % 3 == 0:
            now = utcnow()
            # 명령 번호는 공용 모듈이 스스로 모아 캐시한다(`cmd_id_set`) — 두 번호를 다 넣는
            # 그 판단이 거기 있다.
            got += fetch_logs(snap["s"], self.log_since)
            self.log_since = (now - datetime.timedelta(seconds=40)).strftime("%Y-%m-%dT%H:%M:%S")
        with self.lock:
            self.snap, self.err = snap, None
            for when, text, kind in got:
                # 같은 문장이 다른 시각에 다시 올 수 있다(벤더가 반복해서 낸다).
                # 시각까지 키에 넣어 **반복을 지우지 않는다** — 두 번 일어난 일은 두 번 보여야 한다.
                k = (when, text, kind)
                if k in self.seen:
                    continue
                self.seen.add(k)
                self.lines.append((when, text, kind))
            self.lines.sort(key=lambda x: x[0] or "")


def summary_lines(snap, now, width):
    s = snap["s"]
    started = dt(s["started"]) or dt(s["created"])
    end = dt(s["ended"]) or now
    elapsed = human((end - started).total_seconds()) if started and end else "—"
    when = "완료까지" if s["ended"] else "지금까지"
    out = []

    def kv(label, value):
        out.append("  %s %s" % (dpad(label + ":", 12), value))

    # **줄을 접은 이유 — 단계 줄에 폭을 넘겨주기 위해서다**(사용자 지시 2026-10-16).
    # 전에는 식별 블록이 다섯 줄이었고 단계 블록이 **오른쪽 절반**에 갇혀 글자가 잘렸다
    # (실측: `… · 이미지 2.1 GB · roo` 에서 끊겼다). 「요청자」를 첫 줄에, 「소요 시간」을
    # 「상태」 줄에 붙여 **다섯 줄을 셋으로** 줄였고, 그만큼으로 단계 블록을 아래로 내려
    # **전체 폭**을 쓰게 했다. 대상이 하나일 때 화면 높이는 전과 같다.
    #
    # **그 뒤 「마이그레이션」 줄을 아예 없앴다**(사용자 지시 2026-10-16 — "요청자·요청 id
    # 처럼 거의 안 보는 값은 h 쪽으로 더 밀어내기"). 그 줄에 있던 것은 셋이었다:
    #
    #     #77           → **제목 줄에 이미 있다**(`migration #77   running / imaging`)
    #     요청 id       → `h` 도움 상자로. 조회·로그 대조에 쓰는 값이고 매 프레임 볼 것이 아니다
    #     요청자        → `h` 도움 상자로. 한 번 보면 바뀌지 않는다
    #
    # **중복을 지운 것이 줄을 줄인 것보다 중요하다** — 같은 값을 두 자리에 찍으면 한쪽이
    # 낡고, 읽는 사람은 어느 쪽이 맞는지 모른다. 대상 1개짜리는 이것으로 3줄이 됐다.
    # **이름을 앞에, id 를 괄호에**(사용자 지시 2026-10-16 — "vm의 이름(vm id)").
    # **이름이 없거나 id 와 같으면 id 만 찍는다** — 괄호 안팎이 같은 값이면 칸만 먹는다.
    name = s.get("source_name") or ""
    src = s["source"] or "—"
    kv("source VM", "%s (%s)" % (name, src) if (name and name != src) else src)
    for t in snap["targets"]:
        kv("target%s" % t["seq"],
           "%s%s  %s%s" % (t["status"] or "—",
                           " / %s" % t["phase"] if t["phase"] else "",
                           t["ip"] or "—",
                           "  %s" % t["vmid"] if t["vmid"] else ""))
        # **실패한 대상은 왜 실패했는지 그 자리에 적는다**(사용자 지시 2026-10-14).
        # 전에는 `failed / done  IP  vmid` 까지만 보였다 — 사유는 DB 에 있는데 화면에
        # 없었고, 그러면 **로그를 뒤져야 알 수 있는 것**이 된다. 줄은 `put` 이 폭에서
        # 자르므로 **사유 앞부분이 먼저 보인다**(뒤가 잘린다).
        if t["error"]:
            out.append("    └ %s" % t["error"])
    # **상태와 소요 시간은 맨 아래 한 줄로.** 대상 줄 뒤에 두는 이유 — 이 둘은 「지금
    # 전체가 어디까지 왔나」이고, 바로 아래 단계 블록이 그 내역이라 붙여 두면 읽는
    # 순서가 이어진다.
    # **라벨은 영문으로 맞춘다**. 이 블록에 이미 `target1:` 이
    # 있었고 `source VM` 을 영문으로 바꾸면서 섞이는 것을 없앴다 — 10-15 어휘 통일과
    # 같은 결이다(`복구용 VM` → `target VM`). **단계 줄의 상태 낱말(완료·진행중·실패·
    # 중단·대기)은 그대로 둔다** — 그것은 라벨이 아니라 값이고, 바꾸려면 `migrate_watch.sh`
    # 까지 같이 봐야 한다(사용자가 그 범위를 말하면 그때 한다).
    kv("status", "%s%s   elapsed: %s (%s)" % (
        s["status"] or "—", " / %s" % s["phase"] if s["phase"] else "", elapsed, when))
    return out


def stage_lines(snap, now):
    out = []
    st = snap["s"]
    # **작업이 끝났으면 「진행중」인 단계가 없다.** 끝 시각이 있거나 상태가 종결이면
    # 아래의 `since(…, now)` 를 쓰지 않는다 — 그 값은 **지금**을 기준으로 재므로 화면을
    # 열어 둔 만큼 계속 올라간다.
    #
    # **실측 2026-10-16, migration 76**(사용자가 `c` 로 정지+정리). 시각이 전부 있다:
    #
    #     01:07:18  backup.start 가 원본에서 시작
    #     01:36:23  사용자 `c` → backup.cancel 발행 + destroy 시작
    #     01:36:49  destroy ok — **대상** VM 삭제. migration 은 `stopped` + 끝 시각 01:36:49
    #     01:51:58  backup.cancel 완료
    #     01:52:35  backup.start 가 `fail`(종료 2)로 끝 — 행이 그때 닫혔다
    #
    # 그 사이 **15분 9초** 동안 `migration` 에는 끝 시각이 있는데 `migration_command` 의
    # `backup.start` 는 `sRunStatus='start'` · 끝 시각 없음이었고, 화면은 그 행만 보고
    # **imaging 을 「진행중」으로 그리며 시간을 계속 올렸다**(사용자 신고).
    #
    # **왜 바로 안 닫히는가 — 지워지는 VM 과 이미징하는 VM 이 다르다.** `c` 가 지우는
    # 것은 프로비저닝한 **대상**이고, `backup.start` 는 **원본**에서 돈다. 원본 에이전트는
    # 살아 있으므로 그 행은 **결국 자기가 닫는다** — 다만 취소가 가 닿고 백업 프로세스가
    # 죽을 때까지다. 이번에는 15분이었다. (`sRunStatus='interrupted'` 는 에이전트가
    # 재시작하며 적는 또 다른 경로다 — `mq/new_agent/.../state/jobs.go`.)
    #
    # 그래서 화면은 **명령 행 하나만 보지 않고 작업의 종결을 같이 본다.** 없는 신호를
    # 꾸미는 것이 아니다 — 작업이 끝났다는 것은 DB 에 적혀 있고, **그 뒤로 올라가는
    # 시간은 어떤 일의 소요도 아니다.** 늦게 닫히든 안 닫히든 화면은 같은 답을 낸다.
    over_at = st["ended"]
    over = bool(over_at) or (st["status"] or "").lower() in TERMINAL

    def frozen(started):
        """끝난 작업에서 열린 채 남은 단계의 소요. **지금을 쓰지 않는다.**"""
        return "(%s)" % (span(started, over_at) or "—") if over_at else ""

    # **상태 낱말도 DB 가 쓰는 말로 맞췄다**(사용자 지시 2026-10-16). 라벨을 영문으로
    # 바꾸고 나니 **값만 한글**이라 한 줄 안에서 섞였다 — `converting 준비 t1  완료`.
    #
    #     대기 → pending       `migration_target.sStatus` 의 값이다
    #     진행중 → running     `migration.sStatus` 의 값이다
    #     완료 → done          `sPhase` 의 마지막 값이다 — **이 표의 이름 칸이 그 어휘를
    #                          쓰므로**(imaging · provisioning · converting) 표 안에서
    #                          이름과 상태가 한 어휘로 이어진다
    #     실패 → failed        `migration.sStatus` · `migration_target.sStatus` 의 값
    #     중단 → interrupted   에이전트가 적는 `sRunStatus` 의 값이다
    #
    # **`complete`·`fail`(`sRunStatus`)·`ok`(`vm_prov_run.sStatus`)를 쓰지 않은 이유** —
    # 이 표는 **두 칼럼을 함께** 그린다(프로비저닝 줄은 `vm_prov_run`, 나머지는
    # `migration_command`). 각 칼럼의 말을 그대로 쓰면 한 칸에 `ok` 와 `complete` 가
    # 같이 나와 **같은 뜻이 두 낱말**이 된다. 그래서 둘 다 덮는 한 어휘를 골랐다.
    #
    # **이벤트 줄(아래 `build_events`)의 「완료·실패·정지」는 그대로 둔다** — 그것은 표의
    # 값이 아니라 시각이 붙은 문장이고, 문장 가운데를 영문으로 바꾸면 더 읽기 나쁘다.
    def row(name, state, extra=""):
        # **이름 칸이 20이다 — 18 이면 붙는다.** 단계 어휘를 DB 와 같은 말로 바꾸면서
        # (2026-10-15 어휘 통일) 가장 긴 라벨이
        # `converting 준비 t1` = **18칸**이 됐고, `dpad(18)` 은 **남는 칸을 0으로** 만들어
        # 화면에 `converting 준비 t1완료` 로 붙어 나왔다(실측, 재구성한 화면).
        # 20이면 `t10`(19칸)까지 한 칸이 남는다. 폭은 오른쪽 절반에 들어가고 80칸
        # 터미널에서도 `20 + 7 + 10 = 37` 로 맞는다(실측).
        return "  %s%s%s" % (dpad(name, 20), dpad(state, 12), extra)

    for pv in snap["provs"]:
        nm = "provisioning t%s" % pv["seq"]
        if pv["ended"]:
            ok = pv["status"] == "ok" and pv["exit"] == 0
            out.append(row(nm, "done" if ok else "failed",
                           "(%s)" % pv["took"] if pv["took"] else ""))
        elif pv["started"]:
            if over:
                out.append(row(nm, "interrupted", frozen(pv["started"])))
            else:
                out.append(row(nm, "running", since(pv["started"], now)))
        else:
            out.append(row(nm, "pending"))
    for sg in snap["stages"]:
        run, name = sg["run"], sg["name"]
        if run in ("complete", "completed", "done"):
            out.append(row(name, "done", "(%s)" % (span(sg["started"], sg["ended"]) or "—")))
        elif run in ("fail", "failed", "error"):
            out.append(row(name, "failed"))
        elif run == "interrupted":
            # 에이전트가 재시작하며 적은 값. 소요는 **그 작업이 끝난 시각까지**로 얼린다.
            out.append(row(name, "interrupted", frozen(sg["started"])))
        elif not sg["started"]:
            out.append(row(name, "pending"))
        else:
            pct = sg["pct"] if sg["pct"] >= 0 else None
            # **끝난 작업이면 여기서 끊는다.** 아래 줄들(이미지 쌓이는 중 · 벤더 항목
            # 이름)은 **지금 도는 중일 때만** 뜻이 있다 — 끝난 작업에 붙이면 아직 무언가
            # 하고 있다고 말하는 것이 된다.
            if over:
                extra = frozen(sg["started"])
                if pct is not None:
                    extra = ("%s · 마지막 %d%%" % (extra, pct)).strip(" ·")
                out.append(row(name, "interrupted", extra))
                continue
            extra = since(sg["started"], now)
            if pct is not None:
                extra = "%s %3d%% %s" % (bar(pct), pct, extra)
            # **퍼센트가 멈춰 보일 때 「정말 멈췄나」에 답하는 줄이다.** 벤더가 `monit` 을
            # 낼 때까지 퍼센트는 한 값에 머무는데 그 동안에도 이미지는 쌓인다. 저장소가
            # 이 호스트에 없으면 아무것도 붙지 않는다.
            note = mc.image_note(sg.get("job"), img_seen) if sg.get("job") else ""
            if note:
                extra += " · %s" % note
                # **화살표로 적는 이유 — 분수로 읽히면 안 된다.** 왼쪽은 압축된 결과이고
                # 오른쪽은 읽을 원본이라, 「3.9 / 16.3」 처럼 적으면 24% 로 보이는데 실제
                # 진행은 그보다 앞서 있다. 그리고 이미지는 저 숫자에 닿지 않는다.
                if sg.get("srcb"):
                    extra += " ← 원본 %s 압축" % mc.mib(sg["srcb"])
            # **복구 구간의 숫자.** 이미징은 쌓이는 파일을 재지만 복구는 **읽는 쪽**이라
            # 새 파일이 없다. 관리 VM 이 그 NFS 서버이므로 **그 대상에게 보낸 바이트**를
            # 그대로 센다 — 2026-10-16 에 복구 시작 뒤 5분간 보고가 0건인데 대상은
            # 16 MB/s 로 읽고 있었다. 보고가 없는 것과 멈춘 것은 다르다.
            tip = (snap.get("ip_by_tseq") or {}).get(sg.get("tseq"))
            if tip and sg.get("nfs"):
                n = mc.nfs_note(tip, nfs_seen)
                if n:
                    extra += " · %s" % n
            # **`phase` 가 작업 이름과 같으면 감춘다.** 벤더는 `backup_name` 한 칸에 항목
            # 이름과 작업 이름을 섞어 넣는다 — 진행 중에는 `root`·`boot` 처럼 어느 항목을
            # 하는 중인지 주지만, 요약 줄에서는 그 칸에 `recovery` 를 넣는다. 단계 라벨이
            # 이미 「복구」이므로 붙이면 같은 말을 두 번 한다.
            ph = (sg.get("phase") or "").strip()
            if ph and ph.lower() != (sg.get("kind") or "").split(".")[0].lower():
                extra += " · %s" % ph
            out.append(row(name, "running", extra))
            # **읽은 양 한 줄.** 위의 `이미지 … ← 원본 … 압축` 과 **분수로 묶지 않는다** —
            # 그쪽은 압축된 산출물이고 이것은 원본을 읽은 양이다(섞으면 60%가 170%로
            # 보인다). 계산·속도·ETA·멈춤 판정은 전부 `mc.read_note()`
            # 안에 있다.
            #
            # **숫자가 없으면 아무 말도 하지 않는다**(그 함수가 빈 문자열을 준다).
            # 「—」나 `0%` 를 찍지 않는 이유: NULL 인 사정이 셋인데 화면에서 갈리지 않는다
            # — ⓐ b23 미만 번들(2026-10-16 기준 43대 중 41대) ⓑ `agent.conf` 의
            # `progress_source=program`(전달 게이트가 꺼진다) ⓒ 아직 첫 표본 전.
            # **증상은 같고 갈리는 것은 진단이다** — 「—」를 찍으면 원인이 ⓑ일 때 사람에게
            # 번들을 올리라고 시킨다.
            # `SHOW_READ_LINE` 이 거짓이면 **부르지 않는다** — 부르고 버리면 표본만 쌓인다.
            if SHOW_READ_LINE:
                rn = mc.read_note(sg.get("read", -1), sg.get("srcb"), read_seen, sg["cid"])
                if rn:
                    out.append("    └ %s" % rn)
            # **증가 이력 줄(`30초마다 +159 +762 MB`)은 뺐다 — 사용자 지시 2026-10-16.**
            # 같은 날 아침에 넣었다가 그날 뺀 것이다. 넣은 이유는 「지금 속도 하나로는
            # 느려지는 중인지 회복 중인지 안 보인다」였는데, 단계 줄에 이미 퍼센트·소요·
            # 이미지 크기가 있어 **`└` 가 두 줄이 되고 그 둘이 같은 것을 다르게 말했다.**
            # 다시 넣으려면 먼저 그 자리에 줄을 하나 더 쓸 값이 있는지 보여라.
            #
            # **`mc.image_hist()` 는 지금 아무도 그리지 않는다**(2026-10-16). 루트도 같은
            # 지시로 `migrate_watch.sh` 에서 뺐다(그쪽 501행에 되살리는 자리만 주석으로
            # 남아 있다). **함수는 지우지 마라** — 양쪽이 되살릴 자리를 들고 있고, 지우면
            # 되살리는 쪽이 구현부터 다시 써야 한다.
            #
            # 전에 이 자리에 「`migrate_watch.sh` 가 쓴다」고 적어 두었는데 **그 전제가
            # 같은 날 깨졌다** — 남의 파일을 근거로 적은 주석은 그쪽이 바뀌면 조용히
            # 거짓이 된다. 루트가 알려 줘서 고쳤다.
    return out


class UI:
    def __init__(self, scr, data):
        self.scr = scr
        self.d = data
        self.screen = "list"
        self.back = "list"       # 상세에서 `Esc` 로 돌아갈 목록. **들어온 쪽으로 돌려준다.**
        self.cursor = 0
        self.vcursor = 0         # 서버 목록은 커서를 따로 둔다 — 두 목록이 길이가 다르다
        self.vscroll = 0
        self.scursor = 0         # 서비스 목록 커서. 같은 이유로 또 따로 둔다
        self.sscroll = 0
        self.lscroll = 0         # 서비스 로그 스크롤
        self.lfollow = True      # 끝을 따라간다
        self.lsvc = None         # 로그를 보고 있는 서비스 행
        self.lrecreated = False  # 보는 사이에 그 컨테이너가 다시 만들어졌나
        self.new = None          # 신규 작업 화면의 상태(원본·작업 이름·단계·실행기)
        self.act = None          # 보낸 정지/정리 요청 하나. **끝날 때까지 들고 있는다.**
        self.vdel = None         # 보낸 등록 삭제 요청 하나. 같은 이유로 들고 있는다 —
                                 # 끝나기 전에 또 보내면 같은 행에 DELETE 가 두 번 간다.
        self.mdel = None         # 보낸 작업 삭제 요청 하나. 위와 같다.
        self.scroll = 0
        self.follow = True
        self.filter = 0
        self.search = ""
        self.msg = ""
        self.has_color = False

    # ── 그리기 도구. **모든 출력을 클리핑한다** — curses 는 폭을 넘기면 예외를 던진다.
    def put(self, y, x, text, attr=0):
        h, w = self.scr.getmaxyx()
        if y < 0 or y >= h or x >= w:
            return
        try:
            self.scr.addstr(y, x, dcut(text, w - x - 1), attr)
        except curses.error:
            pass

    def hline(self, y, ch="─"):
        h, w = self.scr.getmaxyx()
        if 0 <= y < h:
            self.put(y, 0, ch * (w - 1), self.c(6))

    def c(self, n):
        return curses.color_pair(n) if self.has_color else 0

    def kind_attr(self, kind):
        # 기록 표 줄은 종류가 `기록` 또는 `기록 t2` 다 — **앞머리로 본다.** 대상마다
        # 종류를 새로 만들었으므로 표로 찾으면 색이 빠진다.
        if kind and kind.startswith(K_REC):
            return self.c(4)
        return {K_PROG: self.c(2), K_API: self.c(4), K_MQ: self.c(4),
                K_WARN: self.c(3) | curses.A_BOLD, K_EVENT: self.c(1)}.get(kind, 0)

    # ── 목록 화면
    def draw_list(self):
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        with self.d.lock:
            rows = None if self.d.listing is None else list(self.d.listing)
            err = self.d.list_err
        self.put(0, 0, " 마이그레이션 목록 — Enter 들어가기 · Tab 서버 목록 · q 종료",
                 self.c(5) | curses.A_BOLD)
        self.hline(1)
        # **단계 칸은 13이다 — 9 면 잘린다.** 값이 `dcut(폭-1)` 을 거치므로 9 는 **8칸**만
        # 남긴다. 어휘 통일 뒤 그 칸에 올 수 있는 값은 제약이 정한 넷이고
        # (`db/migrations/0020_phase_vocab_contract.sql`) 가장 긴 것이 `provisioning`
        # = **12칸**이다 → 13이어야 한 글자도 안 잘린다(`provisio` 로 보이던 종류의
        # 거짓말을 막는다). 목록을 롤업으로 바꾸면서 그 값이 **실제로 이 칸에 올라왔다** —
        # 전에는 `imaging`(7칸)·`done` 뿐이라 9 로도 우연히 맞았다.
        self.put(2, 0, "  %s%s%s%s%s%s" % (dpad("nID", 7), dpad("상태", 12), dpad("단계", 13),
                                           dpad("시작", 21), dpad("소요", 16), "원본"),
                 curses.A_BOLD)
        if err:
            self.put(4, 2, "조회 오류: %s" % err, self.c(3))
            return
        # **「아직 안 읽었다」와 「없다」를 가른다.** 수집은 다른 thread 가 하므로 첫 프레임에는
        # `listing` 이 `None` 이다. 그때 "없습니다" 를 찍으면 **한 프레임 동안 거짓을 보여 준다**
        # (실측: 떴다가 바로 목록으로 덮였다). 빈 목록(`[]`)만 "없다" 다.
        if rows is None:
            self.put(4, 2, "불러오는 중…", self.c(6))
            return
        if not rows:
            self.put(4, 2, "마이그레이션이 없습니다.", self.c(6))
            return
        # **커서를 행 수 안으로 당긴다 — 2026-10-16 에 넣었다.** 서버 화면은 처음부터
        # 이 보호가 있었는데(`vcursor`) 이 화면에는 없었다. **전에는 목록이 줄어들 일이
        # 없었기 때문**이다 — 작업은 늘기만 했다. `x`(기록 삭제)를 넣으면서 **줄어드는
        # 경로가 생겼고**, 그러면 커서가 마지막 행 뒤를 가리킨 채로 남아 Enter 의
        # `rows[self.cursor]` 가 IndexError 로 화면을 죽인다(끝 행을 지우면 바로 그 자리다).
        self.cursor = max(0, min(self.cursor, len(rows) - 1))
        body = h - 5
        if self.cursor < self.scroll:
            self.scroll = self.cursor
        if self.cursor >= self.scroll + body:
            self.scroll = self.cursor - body + 1
        for i in range(self.scroll, min(len(rows), self.scroll + body)):
            r = rows[i]
            y = 3 + (i - self.scroll)
            sel = (i == self.cursor)
            st = (r["status"] or "—").lower()
            attr = self.c(1) if st == "completed" else (self.c(3) if st == "failed" else 0)
            if sel:
                attr = curses.A_REVERSE
            # **칸마다 `dcut` 을 먼저 거친다.** 폭을 넘긴 값은 `dpad` 가 채우지 않으므로
            # 다음 칸과 붙어 버린다 — 실측: 「5시간 6분 3초」(폭 13)가 소요 칸을 꽉 채워
            # 원본 VM id 와 한 덩어리로 보였다. 소요가 긴 이유는 따로다(정리가 종료 시각을
            # 덮는다, §1.4) — 그래도 화면이 붙어 보일 이유는 없다.
            def cell(v, width):
                return dpad(dcut(str(v) if v else "—", width - 1), width)

            self.put(y, 0, "%s%s%s%s%s%s%s"
                     % ("> " if sel else "  ", cell(r["id"], 7),
                        cell(r["status"], 12), cell(r["shown"], 13),
                        cell(r["started"], 21), cell(r["took"], 16),
                        r["source"] or "—"), attr)
        # **모았다는 말을 목록 화면에서도 한다.** `note` 는 상세 화면의 로그 줄로만 보이는데,
        # 작업이 끝날 때 사용자가 목록에 있을 수 있다 — 그러면 모은 것을 **아무도 못 본다.**
        # `x` 는 쓸 수 있을 때만 적는다 — 안 되는 키를 안내하지 않는다.
        tail = (" %d건 · j/k ↑↓ 이동 · Enter 들어가기%s · Tab 서버 목록 · q 종료"
                % (len(rows), " · x 기록 삭제" if CAN_ACT else ""))
        with self.d.lock:
            last = self.d.last_collect
        # **`self.msg` 를 먼저 그린다 — 2026-10-16 에 이 화면만 안 그리고 있었다.**
        # 서버·상세 화면은 `self.msg or tail` 인데 여기는 `tail` 만 찍었다. 그래서 `x`
        # 삭제의 결과가 **어디에도 안 보였다**(pty 로 취소해 보고 알았다) — 특히 409
        # 안내("먼저 정지하십시오")가 사라지면 사용자는 같은 키를 다시 누른다.
        #
        # 메시지는 `r` 로 치운다(아래 키 처리). 모았다는 알림을 가릴 수 있지만 그 알림은
        # 로그판의 `note` 에도 남고, 지금 당장 읽어야 하는 쪽은 방금 누른 키의 결과다.
        if self.msg:
            self.put(h - 1, 0, dcut(self.msg, w - 1), self.c(6))
        elif last and (utcnow() - last[0]).total_seconds() < COLLECT_HOLD_SEC:
            self.put(h - 1, 0, " " + dcut(last[1], w - 2), self.c(1))
        else:
            self.put(h - 1, 0, tail, self.c(6))

    # ── 서버(client VM) 화면
    def draw_servers(self):
        """에이전트가 등록한 VM 들.

        **「마지막 보고」를 생존으로 읽히게 만들지 않는다.** 이 DB 에 heartbeat 표가 없다
        (`server_basic.sStatus` 는 22행 전부 `NULL` 이다 — 2026-10-13 실측). 그래서 색으로
        ●/○ 를 찍지 않고, 머리 아래에 **그 값이 무엇인지** 적는다. 없는 신호를 꾸미면
        `provisioned` 를 성공으로 읽던 것과 같은 거짓말이 된다.

        **설명은 폭에 맞춰 줄을 나눈다 — 한 줄로 붙여 두면 끝이 잘린다.** 2026-10-13 에
        실제로 당했다: 설명을 한 줄(144칸)로 적었더니 표는 85칸인데 설명만 폭을 넘겨,
        **줄 끝에 있던 「등록」 설명이 통째로 잘려** 사용자가 「여전히 1, 3 으로만 보인다」
        고 다시 물었다. **화면에 적는 것과 화면에 보이는 것은 다르다** — 적었다고 전달된
        것이 아니다. 그래서 칸 자체도 `3회` 로 단위를 붙여 **설명 없이도 읽히게** 한다.
        """
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        with self.d.lock:
            rows = None if self.d.vms is None else list(self.d.vms)
            err = self.d.vms_err
            alive = dict(self.d.alive)
            self.d.servers_seen = utcnow()      # 이 화면을 보고 있다고 수집 thread 에 알린다
        self.put(0, 0, " 서버(client VM) — Enter 이 VM 의 마이그레이션 보기 · "
                       "h 칸 설명 · Tab 서비스 상태 · q 종료",
                 self.c(5) | curses.A_BOLD)
        self.hline(1)
        if cs is None:
            self.put(3, 2, "scripts/lib/control_servers.py 를 불러오지 못했습니다: %s" % CS_ERR,
                     self.c(3))
            self.put(4, 2, "마이그레이션 화면은 그대로 씁니다 — Tab 으로 돌아가십시오.", self.c(6))
            self.put(h - 1, 0, " Tab 서비스 상태 · q 종료", self.c(6))
            return
        # **칸이 무엇인지 화면이 말한다 — 그리고 잘리지 않게 나눠 적는다.**
        # 줄이 여럿이면 **묻게 되는 쪽을 앞**에 둔다. 잘리면 뒤가 잘리기 때문이다.
        #
        # **「등록」 칸은 뺐다.** `vm_identity.nRegisterCount` 였는데
        # **횟수 자체에 뜻이 없다.** 3 이 나오는 이유는 마이그레이션 구조다(실측,
        # `vm_identity_event`): ① 프로비저닝된 빈 VM 이 `first_seen` 으로 등록 → ② 복구된
        # 디스크로 부팅해 `machine_uuid` 가 **원본 것으로 보여** `identity_mismatch` →
        # `restored`(`sPreviousVMID` 에 원본 VM id) → ③ 그 뒤 `same` 으로 다시 등록.
        # 즉 **「복구 단계를 지났나」의 조잡한 대리값**이고, 그 사실은 `sVerdict` 에 제대로
        # 적혀 있다. 사용자가 그 칸의 뜻을 **두 번** 물었다 — **설명이 필요한 칸은 목록에서
        # 값보다 비용이 크다.** 다시 넣고 싶으면 횟수가 아니라 판정을 넣어라.
        # **칸 설명은 `h` 로 옮기고 그 자리에 셈을 올린다**(사용자 지시 2026-10-15).
        # 설명 셋을 늘 찍어 두었는데 — **같은 글을 두 번째 보는 사람에게는 자리만
        # 차지한다.** 그 자리에서 매번 바뀌는 숫자가 더 쓸모 있고, 설명은 필요할 때
        # 꺼내면 된다. 꼬리말에 있던 셈을 여기로 올렸으니 **아래에서는 뺀다** —
        # 두 곳에 같은 숫자를 찍으면 한쪽이 낡는다.
        summary = ""
        if rows:
            total, src, tgt, unk, fresh, dead = cs.tally(rows)
            # **셈에서 지워진 것을 뺀다.** 안 빼면 줄은 `deleted` 인데 셈은 그 줄을
            # `connect` 로 세어, 화면이 자기 말과 다른 말을 한다.
            up = sum(1 for r in rows
                     if not r.get("deleted") and r["ip"] and alive.get(r["ip"]))
            down = sum(1 for r in rows
                       if not r.get("deleted") and r["ip"] and alive.get(r["ip"]) is False)
            summary = ("%d대 · connect %d · disconnect %d · deleted %d · source %d · target %d%s"
                       % (total, up, down, dead, src, tgt,
                          (" · unknown %d" % unk) if unk else ""))
            self.put(2, 2, dcut(summary, w - 4), curses.A_BOLD)
        head_y = 3
        # **칸 폭은 실측으로 잡는다**(2026-10-15, 40행). 값의 최대 폭 + 빈칸이고,
        # 값은 `cell` 에서 `dcut(폭-1)` 을 거치므로 **폭 = 최대 + 1 이면 딱 붙는다.**
        #
        #     VM id 15 → 17   이름 27 → 24(일부러 모자라게)   구분 10 → 15
        #     에이전트 9 → 11   마지막 보고 8 → 12(머리말이 11칸)   OS 12 → 14   IP 11 → 16
        #
        # **「이름」만 값보다 좁게 둔다.** 전부 담으려면 28이 필요한데 그러면 줄이 127칸이
        # 되고, 긴 이름은 `mig-stoptest10120751-ubuntu` 처럼 **뒤가 `-ubuntu` 로 끝나
        # 앞쪽이 구분자**다(실측: 40행 중 23칸 이하가 35행). 그래서 뒤를 자른다.
        #
        # **IP 는 값(11)보다 넓게 16으로 둔다** — IPv4 는 15칸까지 가고, IP 가 잘리면
        # 그 칸의 쓸모가 사라진다. 지금 데이터에 맞춰 좁히면 다음 주소에서 깨진다.
        self.put(head_y, 0, "  %s%s%s%s%s%s%s%s"
                 % (dpad("VM id", 17), dpad("이름", 24), dpad("구분", 15),
                    dpad("에이전트", 11), dpad("마지막 보고", 12), dpad("OS", 14),
                    dpad("IP", 16), "ping"),
                 curses.A_BOLD)
        if err:
            self.put(head_y + 2, 2, "조회 오류: %s" % err, self.c(3))
            return
        # 「아직 안 읽었다」와 「없다」를 가른다 — 마이그레이션 목록과 같은 이유다.
        if rows is None:
            self.put(head_y + 2, 2, "불러오는 중…", self.c(6))
            return
        if not rows:
            self.put(head_y + 2, 2, "등록된 VM 이 없습니다.", self.c(6))
            return
        now = utcnow()
        body = max(1, h - head_y - 2)
        self.vcursor = max(0, min(self.vcursor, len(rows) - 1))
        if self.vcursor < self.vscroll:
            self.vscroll = self.vcursor
        if self.vcursor >= self.vscroll + body:
            self.vscroll = self.vcursor - body + 1
        for i in range(self.vscroll, min(len(rows), self.vscroll + body)):
            r = rows[i]
            ry = head_y + 1 + (i - self.vscroll)
            sel = (i == self.vcursor)
            # **줄 색은 닿는지로 정한다** — 닿으면 초록, 안 닿으면
            # 붉게. `None` 은 **모름**이고 색을 주지 않는다(IP 가 없거나 아직 안 쟀다).
            #
            # **단, 삭제 기록이 ping 보다 앞선다**(사용자 지시 2026-10-15). 지워진 VM 은
            # 색을 주지 않고 `deleted` 로 적는다 — ping 이 닿아도 그것은 **그 IP 를
            # 물려받은 남의 기계**다(실측: mig 56 의 지워진 대상이 mig 75 의 대상과 같은
            # `10.77.0.48` 을 들고 초록으로 떴다). 초록으로 두면 **지워진 것을 살아 있다고
            # 말하는 것**이고, 그 거짓이 가장 오래 남는다.
            gone = bool(r.get("deleted"))
            ok = None if gone else (alive.get(r["ip"]) if r["ip"] else None)
            attr = self.c(1) if ok else (self.c(3) if ok is False else 0)
            if gone:
                attr = self.c(6)
            if sel:
                attr = curses.A_REVERSE

            def cell(v, width):
                return dpad(dcut(str(v) if v not in (None, "") else "—", width - 1), width)

            role = r["role"]
            if r["mig"]:
                role = "%s #%d" % (role, r["mig"])
            if gone:
                status = "deleted"
            else:
                status = "connect" if ok else ("disconnect" if ok is False else "—")
            # **이름은 `vm_identity.sHostname` 이다**(사용자 지시 2026-10-15 — "id 만으로는
            # 뭐가뭔지 모름"). `server_basic.sSystemName` 이 아니다 — **그 칼럼은 VM id 와
            # 같은 값**이다(실측: 40행 전부 `sSystemName = sVMID`). 이름은 이미
            # `fetch()` 가 들고 있었고 화면만 안 쓰고 있었다.
            self.put(ry, 0, "%s%s%s%s%s%s%s%s%s"
                     % ("> " if sel else "  ", cell(r["vm"], 17),
                        cell(r["hostname"], 24), cell(role, 15),
                        cell(r["agent"], 11), cell(cs.ago(r["last"], now), 12),
                        cell(r["os"], 14), cell(r["ip"], 16), status), attr)
        # `n` 은 **쓸 수 있을 때만 적는다** — 안내만 있고 안 되는 키를 만들지 않는다.
        newkey = " · n 신규 작업 · d 미리보기" if (CAN_ACT and cr is not None) else ""
        # `x` 도 같은 규칙이다 — 토큰이 없으면 적지 않는다.
        delkey = " · x 등록 삭제" if CAN_ACT else ""
        # **셈은 위에 있다 — 여기는 키만 적는다.** 꼬리말이 길어지면 폭에서 잘리고,
        # 잘리는 쪽은 뒤(= 종료 키)다.
        tail = (" j/k ↑↓ 이동 · Enter 이 VM 의 마이그레이션%s%s · r 다시 재기 · "
                "h 칸 설명 · Tab 서비스 상태 · q 종료" % (newkey, delkey))
        self.put(h - 1, 0, self.msg or tail, self.c(6))

    # ── 서비스 화면
    def draw_services(self):
        """관리 VM 안에서 도는 compose 서비스들.

        **없는 신호를 꾸미지 않는다** — healthcheck 가 넷뿐이므로 나머지의 health 칸은
        `—` 다. 그리고 **안 도는 것 셋을 구분한다**(상주 · 1회성 · 휴면). 구분하지 않으면
        **안 도는 게 정상인 줄까지 붉게** 뜨고(지금 구성에서 `mig-mq-migrate`·`mig-mq-cli`
        둘), 늘 붉은 줄이 있으면 **진짜 붉은 줄이 묻힌다.**
        판정의 근거는 `lib/control_services.py` 머리말에 있다.
        """
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        with self.d.lock:
            rows = None if self.d.svcs is None else list(self.d.svcs)
            err = self.d.svcs_err
            self.d.svcs_seen = utcnow()   # 이 화면을 보고 있다고 수집 thread 에 알린다
            self.d.log_cid = ""           # 이 화면에서는 로그를 긁지 않는다
        self.put(0, 0, " 서비스 — Enter 최근 로그 · Tab 마이그레이션 목록 · q 종료",
                 self.c(5) | curses.A_BOLD)
        self.hline(1)
        if sv is None:
            self.put(3, 2, "scripts/lib/control_services.py 를 불러오지 못했습니다: %s" % SV_ERR,
                     self.c(3))
            self.put(4, 2, "다른 화면은 그대로 씁니다 — Tab 으로 넘어가십시오.", self.c(6))
            self.put(h - 1, 0, " Tab 마이그레이션 목록 · q 종료", self.c(6))
            return
        if err:
            self.put(3, 2, "조회 오류: %s" % err, self.c(3))
            self.put(h - 1, 0, " Tab 마이그레이션 목록 · q 종료", self.c(6))
            return
        if rows is None:
            self.put(3, 2, "불러오는 중…", self.c(6))
            self.put(h - 1, 0, " Tab 마이그레이션 목록 · q 종료", self.c(6))
            return
        live, up, once, dorm, hc, bad, gone = sv.tally(rows)
        # **`cdc` 프로필(Kafka·CDC)은 안 보여준다**(사용자 지시 2026-10-14) — 쓰지 않는
        # 것이 설계라서 운영 중인 것을 보는 화면에 섞이면 볼 것이 아닌 줄이 늘 떠 있다.
        # **몇 개를 가렸는지는 꼬리말에 적는다** — 조용히 빼면 「없는 것」과 「가린 것」이
        # 화면에서 똑같아진다. 걸러내기는 `sv.visible()` 한 자리에 있다(입력 처리도 같은
        # 것을 쓴다 — 두 곳에서 걸러내면 커서와 `Enter` 가 다른 줄을 가리킨다).
        rows = sv.visible(rows)
        # **칸이 무엇인지 화면이 말한다 — 폭에 맞춰 나눠 적는다**(서버 화면에서 한 줄로
        # 붙였다가 끝이 잘려 사용자가 다시 물은 그 자리와 같은 처리다).
        notes = ["health 는 healthcheck 가 있는 %d개만 나온다 — `running` 은 「살아 있다」까지고 그 안에서 일을 하는지는 모른다." % hc,
                 "1회성(`완료(0)`)과 휴면(`꺼짐`)은 사고가 아니다 — 상주가 안 도는 것만 붉게 나온다."]
        y = 2
        for note in notes:
            self.put(y, 2, note, self.c(6))
            y += 1
        head_y = y
        self.put(head_y, 0, "  %s%s%s%s%s%s%s"
                 % (dpad("서비스", 18), dpad("구분", 8), dpad("상태", 13),
                    dpad("health", 10), dpad("가동", 11), dpad("재시작", 8), "이미지"),
                 curses.A_BOLD)
        if not rows:
            self.put(head_y + 2, 2, "compose 에 선언된 서비스가 없습니다.", self.c(6))
            return
        now = utcnow()
        body = max(1, h - head_y - 2)
        self.scursor = max(0, min(self.scursor, len(rows) - 1))
        if self.scursor < self.sscroll:
            self.sscroll = self.scursor
        if self.scursor >= self.sscroll + body:
            self.sscroll = self.scursor - body + 1
        for i in range(self.sscroll, min(len(rows), self.sscroll + body)):
            r = rows[i]
            ry = head_y + 1 + (i - self.sscroll)
            sel = (i == self.scursor)
            # **`ok is None` 은 색을 주지 않는다** — 「판정하지 않는다」를 색으로 말하는
            # 방법이 그것뿐이다. 중립을 초록으로 칠하면 휴면이 「정상」으로 읽힌다.
            attr = self.c(1) if r["ok"] else (self.c(3) if r["ok"] is False else 0)
            if sel:
                attr = curses.A_REVERSE

            def cell(v, width):
                return dpad(dcut(str(v) if v not in (None, "") else "—", width - 1), width)

            self.put(ry, 0, "%s%s%s%s%s%s%s%s"
                     % ("> " if sel else "  ", cell(r["svc"], 18), cell(r["kind"], 8),
                        cell(r["shown"], 13), cell(r["health"], 10),
                        cell(sv.uptime(r, now), 11),
                        cell(r["restarts"] if r["cid"] else "", 8),
                        dcut(r["image"] or "—", max(8, w - 78))), attr)
        tail = " 상주 %d/%d · 1회성 %d · 휴면 %d%s%s · j/k ↑↓ 이동 · Enter 최근 로그 · Tab 마이그레이션 목록 · q 종료" % (
            up, live, once, dorm, (" · 문제 %d" % bad) if bad else "",
            (" · cdc 프로필 %d개는 안 보여줌" % gone) if gone else "")
        self.put(h - 1, 0, self.msg or tail, self.c(6))

    def open_log(self, r):
        """그 서비스의 로그 화면으로 간다. **들어가는 순간 한 번 읽는다** — 수집 주기를
        기다리면 빈 화면이 1초 보이고, **그 1초가 「로그가 없다」로 읽힌다.**"""
        self.lsvc = r
        self.lfollow = True
        self.lscroll = 0
        self.lrecreated = False
        self.msg = ""
        with self.d.lock:
            self.d.log_cid = r.get("cid", "")
            self.d.loglines = None            # 앞 서비스의 줄을 남기지 않는다
            self.d.log_err = None
            if not self.d.log_tail:
                self.d.log_tail = sv.LOG_TAIL if sv is not None else 400
        self.screen = "svclog"
        self.reload_log()

    def reload_log(self):
        """지금 보고 있는 컨테이너의 로그를 **이 thread 에서** 다시 읽는다(실측 0.02초).

        줄 수를 바꾼 직후처럼 **사용자가 방금 누른 결과**를 보여야 할 때만 쓴다. 평소에는
        수집 thread 가 주기마다 갈아 끼운다.
        """
        if sv is None or not self.lsvc:
            return
        with self.d.lock:
            cid, tail = self.d.log_cid, self.d.log_tail
        if not cid:
            return
        lines, err = sv.logs(cid, tail)
        with self.d.lock:
            if lines is not None:
                self.d.loglines = lines
            self.d.log_err = err

    def draw_svclog(self):
        """한 서비스의 최근 로그.

        **「언제부터의 로그인가」를 머리에 적는다.** `docker logs` 는 그 컨테이너의 로그
        파일을 읽고, 컨테이너를 **다시 만들면 그 파일도 새로 시작한다**(재시작이 아니다).
        실측 2026-10-13 01:36 재생성으로 전날 로그가 통째로 사라져 전날 실측을 재현할 수
        없었다 — **없는 것과 사라진 것은 화면에서 똑같이 보인다.** 그래서 적는다.
        """
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        with self.d.lock:
            rows = list(self.d.svcs or [])
            self.d.svcs_seen = utcnow()   # 이 서비스를 보고 있다 — 목록도 계속 읽어 둔다
        # **보고 있는 사이에 컨테이너가 다시 만들어질 수 있다.** 옛 id 로 계속 긁으면
        # `No such container` 만 나오고 그 문구는 **「로그가 없다」로 읽힌다.** 그래서
        # 서비스 **이름으로 다시 집어** 새 컨테이너를 따라가고, 모아 둔 줄은 버린다 —
        # 그 줄은 없어진 컨테이너의 것이다. 섞어 두면 **두 컨테이너의 로그가 한 화면에
        # 이어진 것처럼** 보인다.
        name = (self.lsvc or {}).get("svc")
        now_row = next((x for x in rows if x["svc"] == name), None)
        if now_row is not None:
            if (self.lsvc or {}).get("cid") != now_row["cid"]:
                if (self.lsvc or {}).get("cid") and now_row["cid"]:
                    self.lrecreated = True
                with self.d.lock:
                    self.d.loglines = None
                    self.d.log_err = None
            self.lsvc = now_row
        r = self.lsvc or {}
        with self.d.lock:
            self.d.log_cid = r.get("cid", "")
            tail = self.d.log_tail
            lines = None if self.d.loglines is None else list(self.d.loglines)
            err = self.d.log_err
            paused = self.d.paused
        head = " 로그 — %s%s · 최근 %d줄%s · Esc 서비스 목록 · q 종료" % (
            r.get("svc") or "?",
            (" (%s)" % r["container"]) if r.get("container") else "",
            tail, " · 멈춤" if paused else "")
        self.put(0, 0, head, self.c(5) | curses.A_BOLD)
        self.hline(1)
        if not r.get("cid"):
            why = ("꺼져 있는 게 설계다 — `profiles` 가 붙은 서비스다(CLAUDE.md §1)."
                   if r.get("kind") == "휴면" else "컨테이너가 만들어진 적이 없거나 지워졌다.")
            self.put(3, 2, "%s 는 컨테이너가 없습니다(%s) — 로그도 없습니다."
                     % (r.get("svc") or "?", r.get("shown") or "없음"), self.c(3))
            self.put(4, 2, why, self.c(6))
            self.put(h - 1, 0, " Esc 서비스 목록 · q 종료", self.c(6))
            return
        y = 2
        if r.get("created"):
            self.put(y, 2, "이 컨테이너는 %s 에 만들어졌다 — 그 전 로그는 docker 에 없다"
                           "(다시 만들면 로그도 새로 시작한다)." % r["created"], self.c(6))
            y += 1
        if self.lrecreated:
            self.put(y, 2, "컨테이너가 다시 만들어졌습니다 — 아래는 「새 컨테이너」의 로그입니다"
                           "(옛 로그는 docker 에 남지 않습니다).", self.c(3))
            y += 1
        if err:
            self.put(y, 2, "로그 조회 오류: %s" % err, self.c(3))
            y += 1
        if lines is None:
            self.put(y + 1, 2, "불러오는 중…", self.c(6))
            self.put(h - 1, 0, " Esc 서비스 목록 · q 종료", self.c(6))
            return
        body = max(1, h - y - 1)
        total = len(lines)
        top = max(0, total - body)
        if self.lfollow:
            self.lscroll = top
        else:
            self.lscroll = max(0, min(self.lscroll, top))
        if not lines:
            self.put(y, 2, "이 컨테이너의 로그가 비어 있습니다.", self.c(6))
        for i in range(self.lscroll, min(total, self.lscroll + body)):
            when, text = lines[i]
            ry = y + (i - self.lscroll)
            # **날짜를 버리지 않는다** — 이 로그는 며칠에 걸쳐 있다. `10-13 08:24:22`.
            if when:
                self.put(ry, 0, when[5:19], self.c(6))
            self.put(ry, 15, text)
        shown_to = min(total, self.lscroll + body)
        tail_txt = " %d줄 중 %d–%d · %s · j/k ↑↓ 스크롤 · g/G 처음·끝 · PgUp/PgDn · [ ] 줄 수 · p 멈춤 · Esc 서비스 목록" % (
            total, (self.lscroll + 1) if total else 0, shown_to,
            "끝 따라감" if self.lfollow else "멈춰 봄")
        self.put(h - 1, 0, self.msg or tail_txt, self.c(6))

    # ── 신규 마이그레이션 화면
    def start_new(self, vms, dry):
        """`n` 은 **바로 보낸다**, `d` 는 미리보기만 한다.

        처음에는 `n` → 미리보기 → `y` 로 두 단을 거치게 만들었는데, **늘 두 번 거쳐야
        하는 턱은 턱이 아니라 번거로움**이라는 지적을 받았다. 그래서 키로 갈랐다 —
        `n` 은 보내는 키, `d` 는 보내지 않는 키다. 남은 턱은 **작업 이름 입력** 하나이고,
        입력창 머리글이 지금 어느 쪽인지 말해 준다. 보내는 쪽에서 취소하려면 빈 값이다.
        """
        if cr is None:
            self.msg = " 신규 작업을 쓸 수 없습니다 — lib/control_create.py: %s" % CR_ERR
            return
        if not CAN_ACT:
            self.msg = (" 신규 작업을 쓸 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 "
                        "없거나 --read-only 로 띄웠습니다.")
            return
        if not vms:
            return
        r = vms[self.vcursor]
        sug = cr.suggest_job(utcnow())
        head = ("  미리보기 — 보내지 않습니다." if dry else
                "  신규 작업 — 바로 보냅니다(대상 VM 이 만들어집니다).")
        job = self.prompt("%s 작업 이름 (제안 %s · 빈 값이면 취소):" % (head, sug))
        if not job:
            self.msg = " 취소했습니다."
            return
        bad = cr.job_error(job)
        if bad:
            self.msg = " " + bad
            return
        self.new = dict(vm=r["vm"], job=job, role=r["role"],
                        stage="preview" if dry else "send",
                        run=(cr.preview if dry else cr.send)(ROOT, r["vm"], job))
        self.screen = "create"
        self.msg = ""

    def draw_create(self):
        """**미리보기를 본 뒤에만 보낼 수 있다.** `--dry-run` 은 아무것도 보내지 않는다."""
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        n = self.new or {}
        run = n.get("run")
        stage = n.get("stage", "preview")
        head = " 신규 마이그레이션 — 원본 %s · 작업 %s%s" % (
            n.get("vm", "—"), n.get("job", "—"),
            "   [미리보기 — 보내지 않았습니다]" if stage == "preview" else "   [보냈습니다]")
        self.put(0, 0, head, self.c(5) | curses.A_BOLD)
        self.hline(1)
        y = 2
        # **원본으로 고른 것이 마이그레이션 대상이면 말해 준다.** 막지는 않는다 —
        # 의도일 수 있다. 다만 조용히 넘기면 잘못 고른 것을 모른다.
        if "target" in (n.get("role") or ""):
            self.put(y, 2, "이 VM 은 마이그레이션으로 만들어진 대상입니다 — 원본으로 쓰는 것이 "
                           "의도인지 확인하십시오.", self.c(5))
            y += 1
        # **보냈으면 기록 수집 조건을 그 자리에서 말한다.** 2026-10-14 에 migration 69 가
        # 끝났는데 아무것도 모이지 않았다 — **그때 이 화면이 떠 있지 않았다.** 자동이라고
        # 믿고 있던 쪽은 끝난 뒤에야 빈 `logs/` 를 본다. **조건이 있는 자동은 조건을
        # 화면에 적어야 자동이다.**
        if stage == "send":
            if COLLECT:
                self.put(y, 2, "끝나면 기록을 자동으로 모읍니다 — 「이 화면을 띄워 두십시오」"
                               "(닫으면 모을 주체가 없습니다). 놓쳤으면 test/collect_logs.sh <번호>.",
                         self.c(5))
            else:
                why = ("읽기 전용으로 띄웠거나 test/config.env 의 API·TOKEN_FILE 이 없습니다"
                       if cr is not None else "lib/control_create.py 를 불러오지 못했습니다")
                self.put(y, 2, "기록 자동 수집이 꺼져 있습니다(%s) — 끝난 뒤 "
                               "test/collect_logs.sh <번호> 로 모으십시오." % why, self.c(3))
            y += 1
        body = max(1, h - y - 3)
        lines = run.tail(body) if run else []
        if not lines:
            self.put(y, 2, "실행을 시작하는 중…", self.c(6))
        for i, line in enumerate(lines):
            attr = self.c(3) if line.strip().startswith("✗") else (
                self.c(1) if line.strip().startswith("✓") else 0)
            self.put(y + i, 2, line, attr)
        if run and run.path:
            self.put(h - 2, 2, "전체 출력: %s" % run.path, self.c(6))
        self.put(h - 1, 0, self.msg or self.create_tail(n, run, stage), self.c(6))

    def create_tail(self, n, run, stage):
        """꼬리말. **그 단계에서 되는 키만 적는다**."""
        if run is None:
            return " Esc 돌아가기"
        if not run.done:
            if stage == "preview":
                return " 미리보기 중… 아무것도 보내지 않습니다 · Esc 취소"
            return (" 보내는 중… 대상 VM 생성까지 1분 넘게 걸립니다 · "
                    "Esc 화면만 닫습니다(요청은 계속됩니다)")
        if run.err:
            return " 실행할 수 없었습니다: %s · Esc 돌아가기" % run.err
        if stage == "preview":
            if run.rc == 0:
                return " 이대로 보내면 대상 VM 이 만들어집니다 — 보내려면 y · Esc 취소"
            return " 미리보기 실패 (종료 %s) — 위 줄을 보십시오 · Esc 돌아가기" % run.rc
        if run.mig:
            return " migration %d 가 생겼습니다 · Enter 들어가기 · Esc 서버 목록" % run.mig
        if run.rc == 0:
            return " 보냈지만 번호를 찾지 못했습니다 — 마이그레이션 목록에서 확인하십시오 · Esc"
        return " 요청이 실패했습니다 (종료 %s) — 위 줄을 보십시오 · Esc 돌아가기" % run.rc

    # ── 상세 화면
    def active_filters(self):
        """지금 **줄이 있는** 필터만. **빈 필터를 돌게 두지 않는다** — 안내된 키가 아무것도
        바꾸지 않으면 「키가 안 먹는다」로 읽힌다(이 화면의 규칙).

        기록 표로 도는 작업은 「프로그램 줄」·「컨테이너 로그」가 비고, 폴백으로 도는
        작업은 「기록 표」가 빈다. 그 둘이 화면마다 다르므로 **그때그때 센다.**
        """
        with self.d.lock:
            kinds = set(k for _w, _t, k in self.d.lines) | set(k for _w, _t, k in self.d.notes)
        # 기록 표 종류는 **대상마다 하나씩 생긴다**(`기록` · `기록 t1` · `기록 t2` …).
        # 그래서 목록을 그때그때 만든다 — 대상이 여럿인 작업에서만 대상별 칸이 생긴다.
        # 정렬은 **숫자로** 한다: 글자로 하면 `t10` 이 `t2` 앞에 선다.
        recs = sorted((k for k in kinds if k.startswith(K_REC)),
                      key=lambda k: int(re.sub(r"\D", "", k) or 0))
        out = [FILTERS[0]]
        if recs:
            out.append(("기록 표(전문)", set(recs)))
            if len(recs) > 1:
                out += [(k, {k}) for k in recs]
        for name, want in FILTERS[2:]:
            if want & kinds:
                out.append((name, want))
        return out

    def visible_lines(self):
        act = self.active_filters()
        self.filter = max(0, min(self.filter, len(act) - 1))
        want = act[self.filter][1]
        with self.d.lock:
            src = self.d.lines + self.d.notes
        out = []
        for when, text, kind in src:
            if want is not None and kind not in want:
                continue
            if self.search and self.search.lower() not in text.lower():
                continue
            out.append((when, text, kind))
        out.sort(key=lambda x: x[0] or "")
        return out

    def draw_detail(self):
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        now = utcnow()
        with self.d.lock:
            snap = self.d.snap
            err = self.d.err
            window = list(self.d.window)
            paused = self.d.paused
        if snap is None:
            self.put(0, 0, " 불러오는 중…" if not err else " 오류: %s" % err)
            self.put(h - 1, 0, " Esc 목록으로 · q 종료", self.c(6))
            return

        s = snap["s"]
        st = (s["status"] or "").lower()
        head_attr = (self.c(1) if st == "completed" else
                     (self.c(3) if st in ("failed",) else self.c(5))) | curses.A_BOLD
        self.put(0, 0, " migration #%s   %s / %s%s"
                 % (s["id"], s["status"] or "—", s["phase"] or "—",
                    "   [멈춤]" if paused else ""), head_attr)
        self.hline(1)

        left = summary_lines(snap, now, w)
        right = stage_lines(snap, now)
        # **위가 식별, 아래가 단계다 — 좌우로 나누지 않는다**(사용자 지시 2026-10-16).
        # 전에는 폭이 100 이상이면 좌우로 갈랐는데, **긴 쪽은 늘 단계 줄**이라 절반에
        # 갇혀 잘렸다(실측: 이미지 크기와 항목 이름이 끊겼다). 식별 블록을 다섯 줄에서
        # 셋으로 접었으므로 **대상이 하나면 전체 높이는 전과 같고**, 단계 줄은 전체 폭을
        # 쓴다. 폭이 아니라 **어느 줄이 긴가**로 정하는 것이 맞다.
        top = 2
        for i, line in enumerate(left):
            self.put(top + i, 0, line)
        for i, line in enumerate(right):
            self.put(top + len(left) + i, 0, line, self.c(2))
        head_rows = len(left) + len(right)

        y = top + head_rows
        if err:
            self.put(y, 0, "  조회 오류: %s" % err, self.c(3))
            y += 1
        # **무엇을 보고 있는지 화면이 말한다.** 1차 출처(기록 층)인지 폴백(컨테이너 로그)
        # 인지에 따라 귀속의 성질이 다르다 — 폴백은 추정이고 재생성으로 사라진다.
        with self.d.lock:
            rstats, rerr = self.d.rec_stats, self.d.rec_err
        rnote = rec.note(rstats) if rec is not None else None
        if rerr:
            self.put(y, 0, "  기록 표 조회 오류: %s — 컨테이너 로그로 돕니다" % rerr, self.c(3))
            y += 1
        elif rnote:
            self.put(y, 0, "  " + rnote, self.c(1))
            y += 1
        elif rec is None:
            self.put(y, 0, "  lib/control_records.py 를 못 불러와 컨테이너 로그로 돕니다: %s"
                     % REC_ERR, self.c(3))
            y += 1
        else:
            self.put(y, 0, "  폴백: 컨테이너 로그(api·mq) — 이 작업은 기록 표에 행이 없다"
                           "(옛 작업이거나 그 층이 생기기 전이다). `~` 줄은 귀속이 증명되지 않았다.",
                     self.c(6))
            y += 1
        # 컨테이너 재생성 경고는 **폴백으로 돌 때만** 뜻이 있다 — 기록 층은 DB 라 재생성과
        # 무관하다. 1차 출처로 돌 때 그 경고를 띄우면 없는 위험을 알리는 셈이다.
        if window and not rnote:
            gaps = [(svc, c) for svc, c in window
                    if dt(s["started"] or s["created"]) and dt(c)
                    and dt(c) > dt(s["started"] or s["created"])]
            if gaps:
                self.put(y, 0, "  ⚠ 컨테이너 재생성(%s) — 그 뒤 로그만 남아 있다. "
                               "아래가 비어도 「일이 없었다」가 아니다"
                         % " · ".join("%s %s" % (sv, c[11:]) for sv, c in gaps),
                         self.c(3))
                y += 1
        self.hline(y)
        y += 1

        lines = self.visible_lines()
        body = h - y - 1
        if body < 1:
            body = 1
        maxscroll = max(0, len(lines) - body)
        if self.follow:
            self.scroll = maxscroll
        self.scroll = max(0, min(self.scroll, maxscroll))
        # **바닥까지 내려오면 다시 따라간다**(사용자 지시 2026-10-18). 스크롤하면
        # `follow` 가 꺼지는데, 바닥에 닿은 뒤에도 꺼진 채로 두면 새 줄이 와도 화면이
        # 멈춰 있어 「고장난 것처럼」 보인다. 위로 올라가 있을 때만 멈춘다.
        if self.scroll >= maxscroll:
            self.follow = True
        for i in range(self.scroll, min(len(lines), self.scroll + body)):
            when, text, kind = lines[i]
            self.put(y + (i - self.scroll), 0,
                     "[%s] %s" % (when[11:] if len(when) > 11 else when, text),
                     self.kind_attr(kind))

        act = "s 정지 · c 정지+정리" if CAN_ACT else "읽기 전용(API·토큰 없음)"
        tail = " %s/%s · 필터 %s%s · %s · h 도움 · Esc 목록 · q 종료" % (
            min(self.scroll + body, len(lines)), len(lines),
            self.active_filters()[min(self.filter, len(self.active_filters()) - 1)][0],
            " · 찾기 '%s'" % self.search if self.search else "",
            act)
        self.put(h - 1, 0, self.action_line() or self.msg or tail, self.c(6))

    # ── 입력창·확인창
    def prompt(self, label):
        """한 줄 입력. **입력 동안 `timeout` 을 끈다 — 끄지 않으면 입력이 통째로 죽는다.**

        2026-10-13 실측: 창에 `timeout(400)` 이 걸린 상태에서 `getstr` 은 **400ms 뒤에
        `''` 를 돌려준다.** 사용자가 무엇을 쳐도 빈 값이다. 그래서 이 함수를 쓰던 두 자리가
        조용히 죽어 있었다 — `/`(찾기)는 항상 해제로 돌았고, `c`(정지+정리)의 「번호를
        입력하십시오」는 **입력과 번호가 같아질 수 없어 언제나 거부**됐다. 파괴적인 쪽이
        안전한 방향으로 죽어 있었던 것은 운이고, 그 운에 기대면 안 된다.

        이것도 「안내는 있는데 아무 일도 하지 않는」 모양이다(§1.5 규칙). 다만 `r` 과
        달리 **안내를 지우는 것이 답이 아니다** — 입력은 되어야 하는 기능이다.
        """
        h, w = self.scr.getmaxyx()
        curses.echo()
        curses.curs_set(1)
        self.put(h - 1, 0, " " * (w - 1))
        self.put(h - 1, 0, label)
        self.scr.refresh()
        self.scr.timeout(-1)                       # 기다린다. 아래에서 반드시 되돌린다.
        try:
            val = self.scr.getstr(h - 1, dwidth(label) + 1, 60).decode("utf-8", "replace")
        except Exception:
            val = ""
        finally:
            self.scr.timeout(REDRAW_MS)
            curses.noecho()
            curses.curs_set(0)
        return val.strip()

    def confirm_destructive(self, mig, snap):
        """**되돌릴 수 없는 쪽.** 지울 VM 을 보여 주고 번호를 직접 입력하게 한다.

        y/N 한 번으로 지워지는 경로를 만들지 않는 이유 — 2026-10-12 에 `--cleanup` 한 번이
        DB 에 하나뿐이던 `completed` 행을 덮을 뻔했다(rest-api 가 넣은 가드가 버텼다).
        """
        vms = [t["vmid"] for t in snap["targets"] if t["vmid"]] or ["(알 수 없음)"]
        box = ["정지 + 정리 — 되돌릴 수 없습니다",
               "",
               "migration %d 를 정지하고 아래 VM·디스크를 지웁니다." % mig,
               ""] + ["  · %s" % v for v in vms] + [
               "",
               "지우려면 마이그레이션 번호(%d)를 입력하십시오." % mig,
               "그 밖의 값이면 아무것도 하지 않습니다."]
        if not self.modal(box):
            return False
        got = self.prompt(" 번호를 입력하십시오 (취소는 그냥 Enter):")
        return got == str(mig)

    def modal(self, box):
        """확인 상자를 **그리기만** 한다. 입력은 부르는 쪽이 `prompt` 로 받는다.

        되돌릴 수 없는 확인이 둘(`정지+정리` · `등록 삭제`)이고 **둘이 같은 모양이어야
        한다.** 각자 창을 그리면 한쪽만 고쳐져 갈라지고, 갈라지는 쪽은 늘 덜 쓰는 쪽이다.

        창을 못 만들면 `False` — 그러면 부르는 쪽이 **묻지 않고 취소한다.** 확인 상자가
        안 보이는 채로 입력을 받으면 무엇을 지우는지 모르고 누르는 자리가 된다.
        """
        h, w = self.scr.getmaxyx()
        bw = min(w - 4, max(dwidth(x) for x in box) + 6)
        bh = len(box) + 4
        y0 = max(0, (h - bh) // 2)
        x0 = max(0, (w - bw) // 2)
        try:
            win = curses.newwin(bh, bw, y0, x0)
        except curses.error:
            return False
        win.erase()
        win.border()
        for i, line in enumerate(box):
            try:
                win.addstr(i + 2, 3, dcut(line, bw - 6),
                           curses.A_BOLD if i == 0 else 0)
            except curses.error:
                pass
        win.refresh()
        return True

    def confirm_delete_vm(self, r, ok):
        """**등록 삭제.** 지울 행을 보여 주고 VM id 를 직접 입력하게 한다.

        번호가 아니라 VM id 를 받는다 — `confirm_destructive` 는 마이그레이션 번호를
        받지만 **이 목록에는 번호 칸이 없다**(`server_id` 를 찍지 않는다). 화면에 없는
        값을 입력하라고 하면 확인이 아니라 수수께끼가 된다. VM id 는 상자 안에 적혀
        있으므로 보고 옮겨 적을 수 있다.
        """
        where = r.get("ip") or "—"
        if r.get("deleted"):
            where += "   (삭제 기록이 있다 — ping 을 쏘지 않는다)"
        elif ok:
            where += "   (ping 닿는다)"
        elif ok is False:
            where += "   (ping 안 닿는다)"
        box = ["등록 삭제 — 되돌릴 수 없습니다",
               "",
               "  VM     %s" % (r.get("vm") or "—"),
               "  이름   %s" % (r.get("hostname") or "—"),
               "  구분   %s" % (r.get("role") or "—"),
               "  IP     %s" % where,
               "",
               "지우는 것은 등록과 인벤토리(디스크·파티션·네트워크)입니다.",
               "VM 과 에이전트는 지우지 않습니다."]
        # **ping 으로 가르지 않는다 — 2026-10-16 에 바로잡았다.** 처음에는 ping 이 닿는
        # 행에만 「다시 생긴다」를 적었다(닿지 않는 행에 적으면 겁주는 말이 된다고 봤다).
        # **그런데 돌아오는 조건은 ping 이 아니라 토큰이다.** `DELETE /servers/:id` 는
        # `api_token` 과 `vm_identity` 를 건드리지 않으므로 **그 VM 의 토큰은 살아 있고,
        # 지금 꺼져 있어도 깨어나면 그대로 보고해 인벤토리가 행을 다시 만든다.**
        #
        # 실증: 사용자가 `x` 로 지운 1294 의 흔적이 **`server_basic`·`vm_server` 만 없고
        # `api_token`(`vm` 토큰 `live`)·`vm_identity` 는 남아 있었다**(rest-api 확인
        # 2026-10-16). 그 행이 안 돌아온 이유는 **그 VM 이 죽어 있어서**이고, ping 이
        # 안 닿았기 때문이 아니다. 두 이유를 섞으면 「꺼진 것」을 「없는 것」으로 읽는다.
        #
        # 그래서 가르는 것은 **삭제 기록**이다 — destroy 가 `ok` 면 VM 자체가 없어
        # 돌아올 수 없고, 그 행에만 이 말을 적지 않는다.
        if r.get("deleted"):
            box += ["",
                    "이 VM 은 삭제 기록이 있어 다시 등록되지 않습니다."]
        else:
            note = ["",
                    "등록을 지워도 그 VM 의 토큰은 살아 있습니다 —",
                    "에이전트가 다시 돌면 인벤토리 보고가 이 행을 다시 만듭니다."]
            if ok:
                note.append("지금 그 IP 는 응답합니다 — 곧 돌아올 수 있습니다.")
            box += note
        box += ["",
                "지우려면 위의 VM id 를 그대로 입력하십시오.",
                "그 밖의 값이면 아무것도 하지 않습니다."]
        if not self.modal(box):
            return False
        got = self.prompt(" VM id 를 입력하십시오 (취소는 그냥 Enter):")
        return bool(r.get("vm")) and got == r["vm"]

    def confirm_delete_mig(self, r):
        """**작업 기록 삭제.** 지울 작업을 보여 주고 번호를 입력하게 한다.

        여기는 번호로 받는다 — 목록에 `nID` 칸이 있어 **화면에서 읽어 옮길 수 있다**
        (서버 화면은 번호 칸이 없어서 VM id 로 받는다).

        **`c`(정지+정리)와 지우는 것이 다르다는 말을 상자에 적는다.** 둘 다 되돌릴 수
        없는데 대상이 다르다 — `c` 는 VM·디스크를, 이쪽은 기록을 지운다. 그 구분을
        상자에서 안 하면 **VM 이 지워질 줄 알고 눌렀다**가 나온다.
        """
        box = ["작업 기록 삭제 — 되돌릴 수 없습니다",
               "",
               "  작업     #%s" % r["id"],
               "  상태     %s" % (r.get("status") or "—"),
               "  원본     %s" % (r.get("source") or "—"),
               "  시작     %s" % (r.get("started") or "—"),
               "",
               "지우는 것은 이 작업의 기록입니다 — 대상·명령·로그·진행 기록.",
               "VM 은 지우지 않습니다(그건 c 정지+정리입니다).",
               "프로비저닝 기록은 남습니다 — VM 이 정말 지워졌다는 증거입니다.",
               "",
               # **「토큰 폐기」를 침묵으로 읽히게 두지 않는다**(rest-api 확인 2026-10-16).
               # 폐기는 자격증명 위생이고 **입을 막는 장치가 아니다.** 폐기된 토큰으로 온
               # 보고는 401 로 거절되는데, 그러면 agent 가 `token_rejected` 로 재등록하고
               # `/register` 가 유예(기본 90일) 안이면 **받아 주고 새 토큰을 준다.** 그
               # 유예를 막으면 수동 설치 VM 이 영영 복구 불가가 되므로 일부러 열려 있다.
               # 그래서 **짧은 공백 뒤 「마지막 보고」가 다시 움직이는 것이 정상**이고,
               # 그 말을 지우기 전에 해 두어야 「지웠는데 왜 또 보고하지」가 안 생긴다.
               # **「재등록해」를 뺐다(2026-10-16 정정).** 처음엔 폐기 → 401 → agent 가
               # 재등록 → 새 토큰 → 보고 재개 로 알고 적었는데, **재등록조차 필요 없다.**
               # `nMigrationID` 는 `enroll` 토큰에만 붙으므로(rest-api 확인: `service.ts`
               # 가 넣고 `vm` 토큰을 만드는 쪽은 넣지 않는다) 삭제가 폐기하는 것은 등록
               # 토큰 하나뿐이고 **보고에 쓰는 토큰은 그대로 `live`** 다 — 401 도 공백도
               # 없이 이어서 보고한다(실측: 작업 2의 `vm` 토큰이 폐기 뒤에도 `live`).
               # 「재등록해」를 남겨 두면 **없는 단계를 그린다.**
               "그 작업의 VM 이 살아 있으면 그대로 계속 보고합니다 —",
               "지워지는 것은 등록 토큰이고 보고용 토큰은 남습니다.",
               "",
               "지우려면 작업 번호(%s)를 입력하십시오." % r["id"],
               "그 밖의 값이면 아무것도 하지 않습니다."]
        if not self.modal(box):
            return False
        got = self.prompt(" 번호를 입력하십시오 (취소는 그냥 Enter):")
        return got == str(r["id"])

    def do_delete_mig(self, rows):
        """목록 화면의 `x`. 커서가 가리키는 작업 **1건**의 기록을 지운다."""
        if not CAN_ACT:
            self.msg = (" 지울 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 없거나 "
                        "--read-only 로 띄웠습니다")
            return
        if not rows:
            self.msg = " 지울 작업이 없습니다"
            return
        if self.mdel and not self.mdel["done"]:
            self.msg = " 앞서 보낸 삭제가 아직 끝나지 않았습니다 — 기다려 주십시오."
            return
        r = rows[min(self.cursor, len(rows) - 1)]
        if not self.confirm_delete_mig(r):
            self.msg = " 취소했습니다 — 아무것도 하지 않았습니다"
            return
        mdel = dict(mig=int(r["id"]), started=utcnow(), done=False, code=None)
        self.mdel = mdel
        self.msg = " 작업 #%d 기록을 지웁니다…" % mdel["mig"]
        threading.Thread(target=self._finish_delete_mig, args=(mdel,), daemon=True).start()

    def _finish_delete_mig(self, mdel):
        """**다른 thread 다.** `_finish_action` 과 같은 이유로 화면을 막지 않는다.

        **409 는 실패가 아니라 「아직 때가 아니다」** 이므로 할 일을 함께 적는다
        (`DEL_409`). 그냥 「실패」로 적으면 사용자가 같은 키를 다시 누른다.
        """
        code, body = delete_migration(mdel["mig"])
        line = del_note(code, body)
        took = int((utcnow() - mdel["started"]).total_seconds())
        self.msg = " 작업 #%d %s" % (mdel["mig"], line)
        self.d.note("작업 #%d 삭제: %s (HTTP %s, %d초)"
                    % (mdel["mig"], line, code or "연결 실패", took),
                    K_EVENT if 200 <= code < 300 else None)
        mdel["code"] = code
        mdel["done"] = True
        if 200 <= code < 300:
            # 지워진 작업이 목록에 남아 있으면 「안 지워졌다」로 보인다. 수집 thread 가
            # 다음 주기에 다시 읽으므로 커서만 안전한 자리로 당겨 둔다.
            self.cursor = max(0, self.cursor - 1)

    def do_delete_vm(self, vms):
        """서버 화면의 `x`. 커서가 가리키는 VM **1대**의 등록을 지운다."""
        if not CAN_ACT:
            self.msg = (" 지울 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 없거나 "
                        "--read-only 로 띄웠습니다")
            return
        if not vms:
            self.msg = " 지울 행이 없습니다"
            return
        if self.vdel and not self.vdel["done"]:
            self.msg = " 앞서 보낸 삭제가 아직 끝나지 않았습니다 — 기다려 주십시오."
            return
        r = vms[min(self.vcursor, len(vms) - 1)]
        sid = int(r.get("server_id") or 0)
        if not sid:
            # 있을 수 없어 보이지만 막아 둔다 — 번호가 없으면 **어느 행인지 고를 수
            # 없고**, 그 상태로 보내면 엉뚱한 행이 지워진다.
            self.msg = " 이 행에는 server id 가 없습니다 — 지우지 않았습니다"
            return
        if r.get("deleted"):
            # 삭제 기록이 있는 행은 ping 을 안 쏘므로 `alive` 에 값이 없다. 그 없음을
            # 「안 닿는다」로 읽히게 두지 않는다.
            ok = None
        else:
            with self.d.lock:
                ok = self.d.alive.get(r["ip"]) if r.get("ip") else None
        if not self.confirm_delete_vm(r, ok):
            self.msg = " 취소했습니다 — 아무것도 하지 않았습니다"
            return
        vdel = dict(vm=r["vm"], sid=sid, started=utcnow(), done=False, code=None)
        self.vdel = vdel
        self.msg = " %s 등록을 지웁니다…" % vdel["vm"]
        threading.Thread(target=self._finish_delete, args=(vdel,), daemon=True).start()

    def _finish_delete(self, vdel):
        """**다른 thread 다** — 여기서 기다리면 화면이 멈춘다(`_finish_action` 과 같은 이유).

        끝나면 **지금 다시 재라고 깃발을 세운다.** 수집 주기(기본 5초)를 기다리면 지운
        행이 몇 초 더 남아 「안 지워졌다」로 보인다 — `r` 키를 넣은 것과 같은 이유다.
        """
        code, body = delete_server(vdel["sid"])
        short = (body or "").replace("\n", " ")[:120]
        took = int((utcnow() - vdel["started"]).total_seconds())
        if 200 <= code < 300:
            self.msg = " %s 등록을 지웠습니다 (HTTP %d, %d초)" % (vdel["vm"], code, took)
            self.d.note("%s 등록 삭제 완료 (HTTP %d, %d초) %s"
                        % (vdel["vm"], code, took, short), K_EVENT)
        else:
            self.msg = (" %s 삭제 실패 (HTTP %s) %s"
                        % (vdel["vm"], code or "연결 실패", short))
            self.d.note("%s 등록 삭제 실패 (HTTP %s, %d초) %s"
                        % (vdel["vm"], code or "연결 실패", took, short))
        vdel["code"] = code
        vdel["done"] = True
        with self.d.lock:
            self.d.vms_force = True

    def help_job(self):
        """도움 1쪽 — **이 작업의 값들.** 머리글에서 밀어낸 것과 크기가 있다.

        **압축률은 적지 않는다**(사용자 지시 2026-10-16). 넣었다가 뺐고, 뺀 자리에
        아무것도 두지 않았다 — **두 크기를 나란히 두면 보는 사람이 직접 나눌 수 있고,
        화면이 대신 나눠 주면 그 숫자가 무엇인지까지 설명해야 한다.**

        전에 적어 둔 경고는 남겨 둔다(근거는
        `migrate_common.source_bytes()` 주석): 압축률은 `최종 이미지 ÷ 읽은 원본`인데
        **도는 중에는 원본을 얼마나 읽었는지 모른다.** 실측: 돌고 있던 migration 77 이
        `6.5 GB ÷ 16.3 GB = 40%` 로 나오지만 그 작업의 압축률이 40% 라는 뜻이 아니다.

        **그리고 끝난 작업의 압축률도 한 값으로 수렴하지 않는다 — 이것이 다시 넣지 않을
        가장 큰 이유다**(잡부 실측 2026-10-16, 이미징 완료 뒤):

            77   원본 16.4 GB → 이미지 9.9 GB    60.6%
            71   원본  4.5 GB → 이미지 2.7 GB    60.5%
            75   원본  1.8 GB → 이미지 694 MB    36.7%

        **같은 제품·같은 명령인데 원본 내용에 따라 두 배 가까이 갈린다.** 그래서 한
        작업의 압축률을 화면에 찍으면, 75 를 본 사람이 77 을 보고 「이상하다」고 읽는다 —
        이상한 것이 없는데 그렇게 읽힌다. **다시 넣을 일이 생기면 끝난 작업에만 적고,
        이 숫자들을 같이 보여라.**

        **「원본」의 뜻도 주의하라** — `source_bytes()` 는 인벤토리의 `nPartUsed` 합이고,
        그것은 파티션 **용량이 아니라 쓰고 있는 양**이다(77 의 `/` 는 용량 106 GB · 사용
        17.5 GB 이고 이 값은 후자다). 그리고 `--one-file-system` 과 `exclude` 때문에
        **실제로 읽는 양은 이보다 적다** — 그래서 이 분모로는 100% 에 닿지 않는 것이 정상이다.

        **같은 이유로 두 크기를 분수로 묶지 않는다.** 사용자가 `이미지 [3.9 / 17] GB` 를
        제안했고 루트가 막았다 — 왼쪽은 **압축된 결과**, 오른쪽은 **읽을 원본**이라 단위가
        다르다. 분수로 두면 23% 처럼 보이는데 실제 진행은 더 앞서 있고, **이미지는 그
        숫자에 영영 닿지 않아** 화면이 「안 끝나는 작업」이 된다. 진짜 분수는 에이전트가
        「읽은 원본 바이트」를 줄 때 생기고, 루트가 그 요청을 client·rest-api 에 넣어 두었다.
        """
        with self.d.lock:
            snap = self.d.snap
        if not snap:
            return []
        js = snap["s"]
        out = ["이 작업",
               "",
               "  요청 id      %s" % (js["request"] or "—"),
               "  요청자       %s" % (js["by"] or "—")]
        job = mc.job_name(js["id"], BIZ)
        if job:
            out.append("  작업 이름    %s" % job)
            # 저장소는 `<REPO_ROOT>/<시스템>/<작업>` 이고 시스템 칸은 벤더 설정이라
            # **여기서 계산하지 않는다** — 실제로 있는 디렉토리를 찾아 적고, 못 찾으면
            # 패턴을 그대로 보여 준다(없는 경로를 단정하지 않는다).
            found = sorted(glob.glob(os.path.join(mc.REPO_ROOT, "*", glob.escape(job))))
            out.append("  저장소       %s" % (found[0] if found else
                                            os.path.join(mc.REPO_ROOT, "*", job)))
        srcb = mc.source_bytes(js["id"], BIZ)
        img = mc.image_bytes(job) if job else None
        if srcb:
            out.append("  원본         %s" % mc.mib(srcb))
        if img:
            out.append("  이미지       %s  (%d개, 압축됨)" % (mc.mib(img[0]), img[1]))
        if not (srcb or img):
            out.append("  크기         저장소가 이 호스트에 없거나 아직 아무것도 없다")
        return out

    def help_box(self):
        """상세 화면의 `h`(= `?`).

        **머리글에서 밀어낸 값이 여기 있다**(사용자 지시 2026-10-16). 요청 id 와 요청자는
        조회·로그 대조에 쓰는 값이라 **필요할 때 한 번** 보면 되고, 매 프레임 머리글 한
        줄을 차지할 이유가 없었다. 밀어내면서 **버리지는 않는다** — 밀어낸 값이 어디에도
        없으면 그것은 지운 것이고, 그러면 `sRequestID` 로 DB 를 뒤질 때 화면이 쓸모가 없다.
        """
        # 폭·높이는 `box_pages()` 가 **쪽마다** 잰다 — 여기서 또 재면 둘이 갈라진다.
        page1 = self.help_job()
        box = ["키",
               "",
               "  j / k / ↑ / ↓     스크롤",
               "  g / G             처음 · 끝(따라가기 켜짐)",
               "  PgUp / PgDn       한 화면",
               "  /                 찾기 (빈 값이면 해제)",
               "  f                 필터 — 전부 · 프로그램 줄 · 상태 전이 · 컨테이너 로그",
               "  p                 멈춤 / 다시",
               ""]
        # **못 쓰는 키는 보여 주지 않는다**. 꼬리말이 읽기 전용에서
        # `s`·`c` 를 빼고 그 자리에 이유를 적던 규칙을 그대로 넓힌 것이다 — **키를 지우고
        # 이유를 남긴다.** 지우기만 하면 "왜 없지" 가 되고, 남기면 "왜 안 먹지" 가 된다.
        box += ["  s                 정지 (VM 을 남긴다)",
                "  c                 정지 + 정리 (VM·디스크를 지운다, 되돌릴 수 없다)",
                ""] if CAN_ACT else \
               ["  (정지·정리는 쓸 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 없습니다)",
                ""]
        box += [
               "  Esc               목록으로",
               "  q                 종료"]
        # ── 3쪽: 설명. **키와 섞지 않는다** — 한 쪽에 두면 39줄이 되어 짧은 창에서
        #    뒤가 잘렸다. 그래서 쪽을 나눴다.
        notes = [
               "설명",
               "",
               "로그 칸의 1차 출처는 기록 표(migration_log_file)다 — 귀속이 사실이고",
               "  영구 보관이며 완전본이다. 그 표에 행이 없는 작업만 컨테이너 로그로 돈다.",
               "  f 로 「기록 표(전문)」만 골라 볼 수 있다.",
               "",
               ("이 화면을 띄워 둔 사이에 작업이 끝나면 기록을 자동으로 모은다"
                if COLLECT else
                "기록 자동 수집이 꺼져 있다 — 읽기 전용이거나 test/config.env 가 없다"),
               ("  (test/collect_logs.sh → test/out/<작업이름>/logs/). --no-logs 로 끈다."
                if COLLECT else
                "  끝난 뒤 test/collect_logs.sh <번호> 로 직접 모을 수 있다."),
               "  「화면을 닫으면 모으지 않는다」 — 전이를 볼 주체가 없다.",
               "",
               "시각은 폴링한 시각이 아니라 DB 에 기록된 사건 시각이다.",
               "프로그램 줄은 표본이다 — 긴 작업은 앞부분이 빌 수 있다.",
               "",
               "  ~ 로 시작하는 로그 줄은 이 작업의 것이라고 증명되지 않았다.",
               "    원본 VM 이 같고 시간이 겹쳐 남겨 둔 것이고, 그 줄에는",
               "    이 작업을 가리키는 키가 없다. 같은 원본으로 여러 번 돌리면 생긴다.",
               "",
               # **1쪽에서 압축률을 뺐으므로(사용자 지시 2026-10-16) 그 설명도 뺀다** —
               # 화면에 없는 것을 설명하는 글이 남으면, 읽는 사람은 어딘가에 그 값이
               # 있는 줄 알고 찾는다. 남기는 것은 **화면에 실제로 있는 것**의 근거뿐이다.
               "단계 줄의 크기는 분수가 아니라 화살표로 적는다",
               # **예시에서 숫자를 뺐다**(2026-10-16). `7.4 GB ← 16.3 GB` 는 초기화 전
               # DB 의 migration 77 실측이었고, 지금 환경과 자릿수가 다르다. 예시로 쓴
               # 숫자는 **읽는 사람에게 측정값으로 보인다** — 설명하려던 것은 수치가
               # 아니라 **화살표의 모양**이므로 모양만 남긴다.
               "  (이미지 … ← 원본 … 압축). 왼쪽은 압축된 결과이고",
               "  오른쪽은 읽을 원본이라 단위가 다르다 — 분수로 묶으면 이미지가",
               "  그 숫자에 영영 닿지 않아 「안 끝나는 작업」으로 보인다."]
        self.box_pages([page1, box, notes])

    def box(self, lines):
        """쪽이 하나인 상자. `box_pages` 의 짧은 이름이다."""
        self.box_pages([lines])

    # 쪽 넘김 키. **`h`·`?` 로 다음 쪽** — 여는 키로 넘기는 것이 기억할 것이 적다.
    BOX_NEXT = (ord("h"), ord("?"), ord(" "), curses.KEY_RIGHT, curses.KEY_NPAGE)
    BOX_PREV = (curses.KEY_LEFT, curses.KEY_PPAGE)

    def box_pages(self, pages):
        """가운데에 상자를 띄운다. **`h` 로 다음 쪽, 다른 키로 닫는다.**

        `help_box()` 와 `help_servers()` 가 같이 쓴다 — **상자 그리는 코드를 두 벌
        두지 않는다.** 두 벌이면 한쪽만 고쳐져 폭 계산이 갈라진다(이 파일에서 이미
        당한 종류다: 숨긴 서비스를 그리는 쪽에서만 걸러 커서가 어긋났다).

        **첫 줄은 제목으로 굵게** 찍고, 화면보다 길면 뒤를 버린다 — 상자가 화면을
        넘치면 `curses.error` 로 아무것도 안 뜬다.

        **쪽을 나눈 이유**: 상세 화면의 도움이 한 쪽일 때
        39줄을 요구해 짧은 창에서 뒤가 잘렸다. 1쪽 작업 정보 · 2쪽 키 · 3쪽 설명으로
        나누면 **각 쪽이 창에 들어간다.** 폭·높이는 **쪽마다 따로** 잰다 — 가장 긴 쪽에
        맞추면 짧은 쪽에 빈 테두리가 남는다.
        """
        pages = [p for p in pages if p]
        if not pages:
            return
        i = 0
        while True:
            lines = list(pages[i])
            if len(pages) > 1:
                lines += ["", "(%d/%d — h 다음 쪽 · 다른 키 닫기)" % (i + 1, len(pages))]
            h, w = self.scr.getmaxyx()
            bw = min(w - 4, max(dwidth(x) for x in lines) + 6)
            bh = min(h - 2, len(lines) + 4)
            try:
                win = curses.newwin(bh, bw, max(0, (h - bh) // 2), max(0, (w - bw) // 2))
            except curses.error:
                return
            win.erase()
            win.border()
        # **잘렸으면 잘렸다고 말한다.** `bh` 가 화면에 맞춰 줄어들면 뒤쪽 줄이 **조용히
        # 사라진다** — 마지막 줄이 "아무 키나 누르면 닫힙니다" 라서 **닫는 법까지 같이
        # 사라진다.** 조용한 손실이 이 파일에서 가장 비싼 종류였다(`docker logs` 의
        # stderr 를 버려 130줄을 잃고도 꼬리말 숫자로만 알아챘다).
            shown = lines[:bh - 4]
            cut = len(lines) - len(shown)
            if cut:
                shown = shown[:-1] + ["(화면이 짧아 %d줄이 잘렸습니다 — 창을 키우십시오. "
                                      "아무 키나 누르면 닫힙니다.)" % (cut + 1)]
            for n, line in enumerate(shown):
                try:
                    win.addstr(n + 2, 3, dcut(line, bw - 6),
                               curses.A_BOLD if n == 0 else 0)
                except curses.error:
                    pass
            win.refresh()
            ch = win.getch()
            if len(pages) > 1 and ch in self.BOX_NEXT:
                i = (i + 1) % len(pages)
            elif len(pages) > 1 and ch in self.BOX_PREV:
                i = (i - 1) % len(pages)
            else:
                return

    def help_servers(self):
        """서버 화면의 `h`. **칸이 무엇인지**가 본문이다.

        전에는 이 설명 셋을 표 위에 늘 찍어 두었는데, 사용자 지시로 `h` 로 옮기고 그
        자리에 셈을 올렸다(2026-10-15) — **늘 보이는 설명은 두 번째부터 자리만 차지하고,
        그 자리에서 매번 바뀌는 숫자가 더 쓸모 있다.**
        """
        box = ["서버(client VM) 화면",
               "",
               "  j/k ↑↓ 이동 · g/G 처음·끝 · PgUp/PgDn 한 화면",
               "  Enter        이 VM 을 만든 마이그레이션으로",
               ("  n / d        신규 작업(바로 보낸다) / 미리보기(보내지 않는다)"
                if (CAN_ACT and cr is not None) else
                "  (신규 작업은 쓸 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 없습니다)"),
               "  r            지금 다시 잰다 (조회 + ping)",
               ("  x            이 VM 의 등록을 지운다 (VM·에이전트는 그대로)"
                if CAN_ACT else
                "  (등록 삭제는 쓸 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 없습니다)"),
               "  Tab 서비스 상태 · Esc 마이그레이션 목록 · q 종료",
               "",
               "칸이 말하는 것",
               "",
               "  ping         그 IP 로 ping 이 닿는지다 — 「에이전트 연결 여부가 아니다」.",
               "               이 DB 에 heartbeat 표가 없다(sStatus 는 전부 NULL).",
               "  deleted      DB 에 삭제 기록이 있는 VM 이다(vm_prov_run 의 destroy).",
               "               그 IP 에 무엇이 응답하든 「이 VM 은 아니다」 — IP 는",
               # **숫자와 날짜를 뺐다**(사용자 지시 2026-10-16). 「겹치는 IP 4쌍」은
               # 초기화 전 DB 의 실측이고 지금 환경에는 그 4쌍이 없다 — **화면에 찍히는
               # 글에 환경이 바뀌면 틀리는 수치를 남기지 않는다.** 사실(재사용된다)은
               # 그대로이고 그 근거는 주석과 CHANGELOG 에 날짜와 함께 남아 있다.
               "               재사용된다.",
               "  마지막 보고   DB 에 적힌 보고 시각이고, 보고할 일이 있을 때만 움직인다.",
               "  이름         vm_identity.sHostname 이다. sSystemName 이 아니다 —",
               "               그 칼럼은 VM id 와 같은 값이다.",
               "  구분         source / target / source+target / unknown.",
               "",
               # **「25초」라고 적어 두었다가 2026-10-16 에 틀린 것을 확인했다.**
               # `INTERVAL` 기본값이 **1초**이고 수집 thread 가 `tick % 5` 에서 쏘므로
               # **5초마다**다. `--interval 5` 로 띄웠을 때가 25초다 — 제 터미널의
               # 기본값으로 말하고 남의 기본값을 안 재는 것이 그 종류의 실수다.
               "ping 은 이 화면을 보고 있는 동안에만 다시 쏜다 — 수집 주기 5번마다이고",
               "  기본값(--interval 1)에서 5초다. r 을 누르면 그 주기를 기다리지 않고",
               "  지금 다시 잰다.",
               "삭제 기록이 있는 행의 IP 로는 쏘지 않는다 — 이미 남의 기계일 수 있다.",
               "",
               "x 가 지우는 것 — 등록(server_basic)과 인벤토리(디스크·파티션·네트워크),",
               "  그리고 vm_server 연결이다. VM 도 에이전트도 지우지 않고 vm_identity 도",
               "  남는다. 그래서 에이전트가 살아 있으면 다음 인벤토리 보고가 행을 다시",
               "  만든다 — 지운 것이 남아 있는 자리는 죽은 VM 의 행이다.",
               "",
               "아무 키나 누르면 닫힙니다."]
        self.box(box)

    # ── 입력 처리
    def handle(self, ch):
        if ch in (ord("q"),):
            return False
        if self.screen == "list":
            with self.d.lock:
                rows = list(self.d.listing or [])
            if ch in (curses.KEY_DOWN, ord("j")):
                self.cursor = min(self.cursor + 1, max(0, len(rows) - 1))
            elif ch in (curses.KEY_UP, ord("k")):
                self.cursor = max(0, self.cursor - 1)
            elif ch in (curses.KEY_NPAGE,):
                self.cursor = min(self.cursor + 10, max(0, len(rows) - 1))
            elif ch in (curses.KEY_PPAGE,):
                self.cursor = max(0, self.cursor - 10)
            elif ch in (ord("g"),):
                self.cursor = 0
            elif ch in (ord("G"),):
                self.cursor = max(0, len(rows) - 1)
            elif ch in (curses.KEY_ENTER, 10, 13):
                if rows:
                    self.d.select(rows[self.cursor]["id"])
                    self.screen = "detail"
                    self.back = "list"
                    self.follow = True
                    self.scroll = 0
                    self.msg = ""
            elif ch in (9, curses.KEY_BTAB):        # Tab — 서버 목록으로
                self.screen = "servers"
                self.msg = ""
            elif ch == ord("x"):
                # **서버 화면과 같은 키다** — 두 목록에서 지우는 키가 다르면 둘 다 못
                # 외운다. 다만 지우는 것이 다르다(여기는 기록, 거기는 등록).
                self.do_delete_mig(rows)
            elif ch in (ord("r"),):
                # 다시 읽는 것은 수집 thread 가 다음 주기에 하므로 할 일이 없다. **그래서
                # 꼬리말·도움에 넣지 않는다**(2026-10-13) — 안내된 키가 아무 일도 안 하면
                # "키가 안 먹는다" 로 읽힌다. 손버릇으로 눌러도 되게 묶음만 남긴다. 다시
                # 안내하려면 먼저 실제로 즉시 다시 읽게 만들어라.
                #
                # **치우는 일은 한다**(2026-10-16) — 꼬리말에 남은 메시지를 지운다. 상세
                # 화면의 `r` 이 그 일을 하고, 서버 화면 주석도 「목록·상세의 r 은 화면에
                # 남은 메시지를 치운다」고 적고 있었다. 이 화면만 안 하고 있었다.
                self.msg = ""
            return True

        if self.screen == "servers":
            with self.d.lock:
                vms = list(self.d.vms or [])
            h, _w = self.scr.getmaxyx()
            vpage = max(1, h - 6)
            if ch in (9, curses.KEY_BTAB):          # Tab — 서비스 상태로(한 바퀴 돈다)
                self.screen = "services"
                self.msg = ""
            elif ch == 27:                          # Esc — 마이그레이션 목록으로
                self.screen = "list"
                self.msg = ""
            elif ch in (curses.KEY_DOWN, ord("j")):
                self.vcursor = min(self.vcursor + 1, max(0, len(vms) - 1))
            elif ch in (curses.KEY_UP, ord("k")):
                self.vcursor = max(0, self.vcursor - 1)
            elif ch == curses.KEY_NPAGE:
                self.vcursor = min(self.vcursor + vpage, max(0, len(vms) - 1))
            elif ch == curses.KEY_PPAGE:
                self.vcursor = max(0, self.vcursor - vpage)
            elif ch == ord("g"):
                self.vcursor = 0
            elif ch == ord("G"):
                self.vcursor = max(0, len(vms) - 1)
            elif ch == ord("r"):
                # **「지금 다시 잰다」**. 수집 주기는 기본값에서
                # 5초라 기다려도 되지만, **`c` 로 지운 직후처럼 방금 바뀐 것을 지금
                # 확인하려는 자리**가 실제로 있었다. 하는 일은 깃발 하나를 세우는 것뿐이고
                # 실제 조회·ping 은 수집 thread 가 한다(위 `vms_force` 주석 참고).
                #
                # **다른 화면의 `r` 과 뜻이 다르다** — 목록·상세의 `r` 은 화면에 남은
                # 메시지를 치운다. 이 화면에는 치울 메시지가 없고 대신 다시 잰다.
                with self.d.lock:
                    self.d.vms_force = True
                self.msg = " 다시 잽니다 — 조회와 ping 을 지금 한 번 더 합니다."
            elif ch in (ord("h"), ord("?")):
                # **`?` 도 받는다** — 상세 화면의 도움 키가 그것이다. 화면마다 도움 키가
                # 다르면 「이 화면에서는 안 먹는다」가 된다. 적어 두는 것은 `h` 하나다
                # (사용자 지시 2026-10-15).
                self.help_servers()
            elif ch == ord("n"):
                self.start_new(vms, dry=False)
            elif ch == ord("d"):
                self.start_new(vms, dry=True)
            elif ch == ord("x"):
                # **`d` 가 아니다.** 이 화면의 `d` 는 미리보기(dry-run)로 이미 차 있고,
                # 지우는 키를 `d` 로 두면 「미리보기」 손버릇이 삭제를 부른다.
                self.do_delete_vm(vms)
            elif ch in (curses.KEY_ENTER, 10, 13):
                # **대상 VM 은 자기를 만든 마이그레이션으로 들어간다.** 원본은 들어갈 곳이
                # 없다 — 거짓으로 아무 마이그레이션이나 열지 않고 왜 없는지 적는다.
                if vms:
                    r = vms[self.vcursor]
                    if r["mig"]:
                        self.d.select(r["mig"])
                        self.screen = "detail"
                        self.back = "servers"
                        self.follow = True
                        self.scroll = 0
                        self.msg = ""
                    elif r["role"] == "source":
                        self.msg = (" %s 는 source 입니다 — 이 VM 을 만든 마이그레이션이 없습니다."
                                    % r["vm"])
                    else:
                        self.msg = (" %s 는 마이그레이션과 이어지지 않습니다(sMigRequest 가 없습니다)."
                                    % r["vm"])
            return True

        if self.screen == "services":
            with self.d.lock:
                rows = list(self.d.svcs or [])
            # **그리는 쪽과 같은 목록을 본다.** 안 그러면 커서가 가리키는 줄과 `Enter` 가
            # 여는 서비스가 달라진다 — 가려둔 행이 셋이므로 세 칸씩 밀린다.
            if sv is not None:
                rows = sv.visible(rows)
            h, _w = self.scr.getmaxyx()
            page = max(1, h - 7)
            if ch in (9, curses.KEY_BTAB, 27):      # Tab · Esc — 마이그레이션 목록으로
                self.screen = "list"
                self.msg = ""
            elif ch in (curses.KEY_DOWN, ord("j")):
                self.scursor = min(self.scursor + 1, max(0, len(rows) - 1))
            elif ch in (curses.KEY_UP, ord("k")):
                self.scursor = max(0, self.scursor - 1)
            elif ch == curses.KEY_NPAGE:
                self.scursor = min(self.scursor + page, max(0, len(rows) - 1))
            elif ch == curses.KEY_PPAGE:
                self.scursor = max(0, self.scursor - page)
            elif ch == ord("g"):
                self.scursor = 0
            elif ch == ord("G"):
                self.scursor = max(0, len(rows) - 1)
            elif ch in (curses.KEY_ENTER, 10, 13):
                if rows and sv is not None:
                    self.open_log(rows[self.scursor])
            return True

        if self.screen == "svclog":
            h, _w = self.scr.getmaxyx()
            page = max(1, h - 5)
            if ch in (27, 9, curses.KEY_BTAB):      # Esc · Tab — 서비스 목록으로
                self.screen = "services"
                self.msg = ""
                with self.d.lock:
                    self.d.log_cid = ""             # 안 보는 로그를 긁지 않는다
            elif ch in (curses.KEY_DOWN, ord("j")):
                self.lscroll += 1
                self.lfollow = False
            elif ch in (curses.KEY_UP, ord("k")):
                self.lscroll = max(0, self.lscroll - 1)
                self.lfollow = False
            elif ch == curses.KEY_NPAGE:
                self.lscroll += page
                self.lfollow = False
            elif ch == curses.KEY_PPAGE:
                self.lscroll = max(0, self.lscroll - page)
                self.lfollow = False
            elif ch == ord("g"):
                self.lscroll = 0
                self.lfollow = False
            elif ch == ord("G"):
                self.lfollow = True
            elif ch == ord("p"):
                self.d.paused = not self.d.paused
            elif ch in (ord("["), ord("]")) and sv is not None:
                # **줄 수를 바꾸면 그 자리에서 다시 읽는다** — 바뀐 것이 1초 뒤에 보이면
                # 키가 안 먹은 것으로 읽힌다.
                with self.d.lock:
                    now_tail = self.d.log_tail or sv.LOG_TAIL
                want = now_tail // 2 if ch == ord("[") else now_tail * 2
                want = max(50, min(want, sv.LOG_TAIL_MAX))
                with self.d.lock:
                    self.d.log_tail = want
                self.lfollow = True
                self.reload_log()
            return True

        if self.screen == "create":
            n = self.new or {}
            run = n.get("run")
            stage = n.get("stage", "preview")
            if ch == 27:                            # Esc — **자식을 죽이지 않는다**
                self.screen = "servers"             #        요청은 끝까지 가야 한다
                self.msg = ""
            elif (ch == ord("y") and stage == "preview" and run is not None
                  and run.done and run.rc == 0 and cr is not None):
                # 미리보기가 성공한 뒤에만 보낸다. 같은 원본·같은 작업 이름으로 보낸다 —
                # **보여 준 것과 보내는 것이 달라지지 않게** 값을 다시 묻지 않는다.
                n["stage"] = "send"
                n["run"] = cr.send(ROOT, n["vm"], n["job"])
                self.msg = ""
            elif (ch in (curses.KEY_ENTER, 10, 13) and stage == "send"
                  and run is not None and run.mig):
                self.d.select(run.mig)
                self.screen = "detail"
                self.back = "servers"
                self.follow = True
                self.scroll = 0
                self.msg = ""
            return True

        # 상세
        h, _w = self.scr.getmaxyx()
        page = max(1, h - 12)
        if ch == 27:                      # Esc — **들어온 목록으로** 돌려준다
            self.screen = self.back
            self.msg = ""
        elif ch in (curses.KEY_DOWN, ord("j")):
            self.scroll += 1
            self.follow = False
        elif ch in (curses.KEY_UP, ord("k")):
            self.scroll = max(0, self.scroll - 1)
            self.follow = False
        elif ch == curses.KEY_NPAGE:
            self.scroll += page
            self.follow = False
        elif ch == curses.KEY_PPAGE:
            self.scroll = max(0, self.scroll - page)
            self.follow = False
        elif ch == ord("g"):
            self.scroll = 0
            self.follow = False
        elif ch == ord("G"):
            self.follow = True
        elif ch == ord("f"):
            self.filter = (self.filter + 1) % len(self.active_filters())
        elif ch == ord("/"):
            self.search = self.prompt(" 찾기 (빈 값이면 해제):")
            self.msg = ""
        elif ch == ord("p"):
            self.d.paused = not self.d.paused
        elif ch == ord("r"):
            self.msg = ""
            # 끝난 조작 표시도 함께 치운다. **진행 중인 것은 건드리지 않는다.**
            if self.act and self.act["done"]:
                self.act = None
        elif ch in (ord("h"), ord("?")):
            # **`h` 도 받는다** — 서버 화면이 `h` 이므로 화면마다 도움 키가 다르면
            # 「이 화면에서는 안 먹는다」가 된다(2026-10-15 에 서버 화면에서 `?` 를 같이
            # 받게 한 것과 같은 판단). 적어 두는 것은 `h` 하나다.
            self.help_box()
        elif ch in (ord("s"), ord("c")):
            self.do_action(cleanup=(ch == ord("c")))
        return True

    def do_action(self, cleanup):
        with self.d.lock:
            snap = self.d.snap
            mig = self.d.mig
        if snap is None or mig is None:
            return
        if not CAN_ACT:
            self.msg = (" 조작할 수 없습니다 — test/config.env 의 API·TOKEN_FILE 이 없거나 "
                        "--read-only 로 띄웠습니다")
            return
        # 보낸 것이 끝나지 않았으면 또 보내지 않는다 — 정리를 두 번 부르는 자리를 만들지 않는다.
        if self.act and not self.act["done"]:
            self.msg = " %s 요청이 아직 끝나지 않았습니다 — 기다려 주십시오." % self.act["what"]
            return
        if cleanup:
            if not self.confirm_destructive(mig, snap):
                self.msg = " 취소했습니다 — 아무것도 하지 않았습니다"
                return
        else:
            got = self.prompt(" migration %d 를 정지합니다 (VM 은 남습니다). y 를 입력:" % mig)
            if got.lower() != "y":
                self.msg = " 취소했습니다"
                return
        what = "정지+정리" if cleanup else "정지"
        # **보내는 것을 다른 thread 로 넘긴다 — 여기서 기다리면 화면이 통째로 멈춘다.**
        # `/stop?cleanup=true` 는 tofu destroy 가 끝나야 답한다. 실측(`vm_prov_run` 42건):
        # **0~86초, 평균 22초.** 전에는 그 시간 동안 화면이 얼어 있었고, 사용자가
        # 「삭제가 끝날 때까지 행 걸린다」고 지적했다(2026-10-13).
        act = dict(what=what, mig=mig, started=utcnow(), done=False, code=None)
        self.act = act
        self.d.note("%s 요청을 보냈습니다 — 끝날 때까지 기다립니다(정리는 보통 20초, "
                    "길면 90초쯤 걸립니다)" % what, K_EVENT)
        self.msg = ""
        threading.Thread(target=self._finish_action, args=(act, mig, cleanup),
                         daemon=True).start()

    def _finish_action(self, act, mig, cleanup):
        """**다른 thread 다.** 화면은 이 사이에도 계속 그려진다.

        결과는 두 곳에 남긴다 — 로그판에 한 줄(`note`)과 `act` 의 상태다. 로그에 남기는
        이유는 **화면을 떠나도 결과가 남아야** 하기 때문이다(목록으로 나갔다 와도 보인다).
        """
        what = act["what"]
        code, body = post_stop(mig, cleanup)
        short = (body or "").replace("\n", " ")[:160]
        took = int((utcnow() - act["started"]).total_seconds())
        if 200 <= code < 300:
            self.d.note("%s 완료 (HTTP %d, %d초) %s" % (what, code, took, short), K_EVENT)
        else:
            self.d.note("%s 실패 (HTTP %s, %d초) %s"
                        % (what, code or "연결 실패", took, short))
        act["code"] = code
        act["done"] = True

    # 끝난 결과를 꼬리말에 몇 초 동안 띄울지. **영구히 두지 않는다** — 그러면 필터·찾기·
    # 키 안내가 영원히 가려진다. 기록은 로그판의 `note` 가 들고 있으므로 사라지지 않는다.
    ACT_HOLD_SEC = 20

    def action_line(self):
        """진행 중인 조작이 있으면 꼬리말에 쓸 한 줄. 없으면 `None`."""
        act = self.act
        if not act:
            return None
        took = int((utcnow() - act["started"]).total_seconds())
        if not act["done"]:
            return " %s 진행 중… %d초 경과 (화면은 계속 돕니다 · 결과는 아래 로그에 남습니다)" % (
                act["what"], took)
        # 끝난 뒤 잠깐만 띄운다. `r` 로 바로 치울 수도 있다.
        if act.get("shown_at") is None:
            act["shown_at"] = utcnow()
        if (utcnow() - act["shown_at"]).total_seconds() > self.ACT_HOLD_SEC:
            return None
        code = act["code"]
        if code and 200 <= code < 300:
            return " %s 완료 — HTTP %d, %d초 걸렸습니다 (자세한 것은 아래 로그)" % (
                act["what"], code, took)
        return " %s 실패 — HTTP %s (아래 로그를 보십시오)" % (act["what"], code or "연결 실패")

    def read_key(self):
        """키 하나. **`ESC [ B` 꼴 화살표를 직접 풀어 준다.**

        curses 는 `keypad(True)` 로 터미널을 application 모드로 바꾸고, 그러면 화살표가
        `ESC O B` 로 와서 ncurses 가 `KEY_DOWN` 으로 준다(실측 확인). **그런데 그 모드를
        따르지 않는 터미널·멀티플렉서가 있고, 그때는 `ESC [ B` 로 온다.** 그 꼴은 지금
        터미널 설정에서 ncurses 가 알아보지 못해 **`ESC` · `[` · `B` 세 키로 쪼개진다** —
        `ESC` 는 「목록으로」라서 **화살표를 눌렀는데 화면이 튀고, 그다음 글자들이 키로
        먹힌다.** 2026-10-14 에 사용자가 「키가 안 먹는다」고 본 모양이 이것일 수 있다
        (`j`·`k` 자체는 정상이었다 — 키 로그로 확인).

        그래서 `ESC` 를 받으면 **뒤가 바로 더 왔는지 보고** 화살표면 그것으로 바꾼다.
        못 알아본 바이트는 **되돌려 놓는다**(삼키면 조용히 사라진다).
        """
        ch = self.scr.getch()
        if ch != 27:
            return ch
        # **뒤 바이트를 `nodelay` 로 보면 안 된다 — 아직 안 왔을 뿐인데 「단독 ESC」로
        # 단정한다.** 2026-10-16 에 사용자가 「로그에서 화살표를 계속 누르다 보면 목록으로
        # 나와진다」고 신고했고, 가짜 터미널로 재현해 자리를 확정했다:
        #
        #     바이트 간격 0ms·10ms  → 258(KEY_DOWN)      정상
        #     바이트 간격 50ms·120ms → 27 · 79 · 66       **ESC 가 샌다**
        #
        # 샌 `27` 은 「목록으로」라서 화면이 튀고, 뒤 `79`·`66` 이 평범한 키로 먹힌다.
        # `ESC O B`(application)와 `ESC [ B`(normal) 양쪽에서 같았다. 누르고 있으면 자동
        # 반복이 링크를 채워 **쪼개질 확률이 올라간다** — 그래서 「한참 누르다 보면」이다.
        #
        # 그래서 `timeout` 으로 **짧게 기다린다.** 단독 ESC 는 그만큼 늦게 듣지만
        # (화면을 떠나는 키라 150ms 는 느껴지지 않는다), 쪼개진 화살표는 살아난다.
        self.scr.timeout(ESC_TAIL_MS)
        try:
            a = self.scr.getch()
            b = self.scr.getch() if a in (0x5B, 0x4F) else -1      # '[' 또는 'O'
        finally:
            self.scr.timeout(REDRAW_MS)
        if a == -1:
            return 27                                             # 단독 ESC
        arrows = {0x41: curses.KEY_UP, 0x42: curses.KEY_DOWN,
                  0x43: curses.KEY_RIGHT, 0x44: curses.KEY_LEFT}
        if a in (0x5B, 0x4F) and b in arrows:
            return arrows[b]

        # **`ESC [` 로 시작했으면 그것은 단독 ESC 가 아니다 — 27 을 돌려주면 안 된다.**
        #
        # 전에는 못 알아본 꼬리를 되돌려 놓고 `27` 을 돌려줬다. 그런데 `27` 은 화면을
        # 떠나는 키라, 뒤 바이트가 늦게 오기만 해도 **보고 있던 화면에서 튕겨 나간다.**
        # 2026-10-18 에 사용자가 「스크롤을 빠르게 하면 모니터링 화면에서 나가진다」고
        # 다시 신고했다 — `ESC_TAIL_MS` 를 늘리는 것은 확률을 낮출 뿐 없애지 못한다.
        #
        # 단독 ESC 뒤에 `[` 나 `O` 가 붙는 경우는 **없다.** 그러니 그 꼴을 봤으면
        # 「알아보지 못한 이스케이프 시퀀스」이지 「ESC 키」가 아니다. 삼키고 -1 을
        # 돌려준다(-1 은 이 루프에서 「입력 없음」이라 아무 일도 안 일어난다).
        #
        # 마우스 휠도 여기로 온다 — `ESC [ M …`(X10, 뒤 3바이트)와
        # `ESC [ < … M|m`(SGR). 꼬리를 끝까지 비워야 그 바이트들이 다음 키로 안 먹힌다.
        if a in (0x5B, 0x4F):
            self.scr.timeout(ESC_TAIL_MS)
            try:
                if b == 0x4D:                     # 'M' — X10 마우스, 3바이트가 더 온다
                    for _ in range(3):
                        self.scr.getch()
                elif b == 0x3C:                   # '<' — SGR 마우스, M 이나 m 까지
                    for _ in range(32):
                        t = self.scr.getch()
                        if t in (0x4D, 0x6D, -1):
                            break
                else:
                    # CSI 는 0x40~0x7E 로 끝난다. 거기까지만 비운다.
                    t = b
                    while t != -1 and not (0x40 <= t <= 0x7E):
                        t = self.scr.getch()
            finally:
                self.scr.timeout(REDRAW_MS)
            return -1

        # `[`·`O` 가 아니면 진짜 ESC 뒤에 다른 키가 바로 눌린 것이다 — 그 키는 돌려 놓는다.
        for c in (b, a):
            if c != -1:
                try:
                    curses.ungetch(c)
                except curses.error:
                    pass
        return 27

    def loop(self):
        while True:
            if self.screen == "list":
                self.draw_list()
            elif self.screen == "servers":
                self.draw_servers()
            elif self.screen == "services":
                self.draw_services()
            elif self.screen == "svclog":
                self.draw_svclog()
            elif self.screen == "create":
                self.draw_create()
            else:
                self.draw_detail()
            self.scr.refresh()
            ch = self.read_key()
            if ch == -1:
                continue
            if ch == curses.KEY_RESIZE:
                continue
            if not self.handle(ch):
                return


def main(scr):
    # **ESC 판별 대기를 재그림 주기보다 짧게 줄인다 — 줄이지 않으면 화살표가 깨진다.**
    #
    # 화살표·PgUp/PgDn 은 `ESC [ B` 처럼 **여러 바이트**로 온다. ncurses 는 `ESC` 를 받으면
    # 뒤가 더 오는지 `ESCDELAY`(기본 1000ms)만큼 기다리는데, 창에 `timeout(400)` 이 걸려
    # 있으면 **400ms 가 먼저 끝나 `ESC` 만 돌려준다.** 남은 `[`·`B` 는 그다음에 각각 평범한
    # 키로 들어온다. 2026-10-14 실측: 서버 화면에서 `↓` 를 누르면 `27`(→ Esc 로 처리돼
    # 목록으로 튄다) · `91` · `66` 세 번이 들어왔다. **꼬리말은 `↑↓` 를 안내하고 있었다.**
    #
    # 25ms 면 한 묶음으로 온 시퀀스를 판별하기에 충분하고, 단독 `ESC` 도 그만큼만 늦는다.
    try:
        curses.set_escdelay(25)
    except (AttributeError, curses.error):      # 3.9 미만이면 환경변수로 같은 것을 한다
        os.environ.setdefault("ESCDELAY", "25")
    curses.curs_set(0)
    scr.nodelay(False)
    scr.timeout(REDRAW_MS)                # 그 주기마다 다시 그린다 — 소요 시간이 움직인다
    ui = UI(scr, DATA)
    try:
        if curses.has_colors():
            curses.start_color()
            curses.use_default_colors()
            for i, fg in enumerate((curses.COLOR_GREEN, curses.COLOR_CYAN, curses.COLOR_RED,
                                    curses.COLOR_BLUE, curses.COLOR_YELLOW, curses.COLOR_WHITE),
                                   start=1):
                curses.init_pair(i, fg, -1)
            ui.has_color = True
    except curses.error:
        ui.has_color = False
    if DATA.mig is not None:
        ui.screen = "detail"
    elif START_SERVERS:
        ui.screen = "servers"
        ui.back = "servers"
    elif START_SERVICES:
        ui.screen = "services"
    ui.loop()


DATA = Data()
start = resolve_initial()
if start is not None:
    DATA.select(start)
elif MIG0 or REQUEST0:
    sys.stderr.write("그 마이그레이션을 찾지 못했습니다 — 목록에서 고르십시오.\n")

worker = threading.Thread(target=DATA.run, daemon=True)
worker.start()

rc = 0
try:
    curses.wrapper(main)
except KeyboardInterrupt:
    rc = 0
finally:
    DATA.stop.set()

print("마이그레이션은 이 화면과 무관하게 계속 진행됩니다.")
sys.exit(rc)
PY
