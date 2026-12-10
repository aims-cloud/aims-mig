#!/usr/bin/env bash
# next_target_seq.sh — 대상 VM 이름에 붙일 다음 번호를 찍는다.
#
#   scripts/next_target_seq.sh mig-source
#     1   `mig-source` 가 비어 있다        → 부르는 쪽이 번호 없이 `mig-source` 를 쓴다
#     2   `mig-source` 가 살아 있다        → `mig-source-2`
#     3   `mig-source`·`mig-source-2` 생존 → `mig-source-3`
#
# **「지금 살아 있는 이름들 사이의 가장 작은 빈자리」를 찍는다**.
# 전에는 「지금까지 쓴 가장 큰 번호 + 1」이었고 번호를 되돌리지 않았다. 그래서 대상 VM 을
# 지우고 같은 원본을 다시 마이그레이션하면 `mig-source-2`·`-3` 로 계속 올라갔다 — 화면에
# 남는 이름이 실제 상태와 어긋났다.
#
# **「개수 + 1」이 아니라 「빈자리」인 이유.** 개수로 만들면 중간이 비는 순간 겹친다 —
# `mig-source` 와 `mig-source-2` 가 있다가 앞의 것을 지우면 개수는 1 이고 1+1 은 **이미
# 있는** `mig-source-2` 다. 빈자리를 찾으면 그 경우 `mig-source` 가 나와 겹치지 않는다.
#
# ## 무엇을 「살아 있다」로 보나
#
# 출처는 `vm_prov_run` 이다. 우리가 만든 모든 VM 의 사양이 남고, **그 표는 작업을 지워도
# 보존된다**(rest-api 삭제 라우트가 일부러 남긴다 — 응답의 `kept.vm_prov_run`).
#
# `create` 행 하나는 **같은 `(sRequestID, nSeq)` 에 성공한 `destroy` 가 있을 때만** 이름을
# 비운다. `destroy` 행에는 이름이 없으므로(`sSpecJSON` 이 NULL) 짝으로만 가릴 수 있다.
#
# **`sStatus` 나 `sVMID` 로 더 좁히지 않는다 — 일부러 보수적으로 둔다.** 실패한 `create`
# 가 OpenStack 에 VM 을 남겼는데 `sVMID` 를 못 적은 경우가 있을 수 있고, 그때 이름을
# 비워 주면 tofu apply 가 이름 충돌로 죽는다. 번호가 하나 더 붙는 쪽이 싸다.
#
# 이 표는 **우리가 만든 것만** 안다. OpenStack 에서 밖으로 지운 VM 은 여기 안 비친다.
#
# **DB 를 못 읽으면 아무것도 찍지 않는다**(종료 1). 이름 짓기가 작업을 막아서는 안 된다 —
# 부르는 쪽이 번호 없이 진행한다.
set -euo pipefail

base="${1:-}"
[[ -n "$base" ]] || { echo "쓰기: $0 <대상이름 앞부분>" >&2; exit 2; }

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ENV_FILE="$ROOT/env/root.env"
[[ -r "$ENV_FILE" ]] || exit 1

# 비밀번호는 컨테이너 안의 환경 변수로만 읽는다 — 명령줄에도 화면에도 올리지 않는다.
names=$(cd "$ROOT" && docker compose exec -T db \
          sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -B cloud_dr_manager' \
          <<'SQL' 2>/dev/null | grep -v 'password on the command line' || true
SELECT SUBSTRING_INDEX(SUBSTRING_INDEX(c.sSpecJSON, '"name":"', -1), '"', 1)
  FROM vm_prov_run c
 WHERE c.sOp = 'create' AND c.sSpecJSON LIKE '%"name":"%'
   AND NOT EXISTS (SELECT 1 FROM vm_prov_run d
                    WHERE d.sOp = 'destroy' AND d.sStatus = 'ok'
                      AND d.sRequestID = c.sRequestID AND d.nSeq = c.nSeq);
SQL
)
[[ -n "$names" ]] || { echo 1; exit 0; }

printf '%s\n' "$names" | python3 -I -c '
import sys
base = sys.argv[1]
live = {line.strip() for line in sys.stdin if line.strip()}
if base not in live:
    print(1)
else:
    n = 2
    while f"{base}-{n}" in live:
        n += 1
    print(n)
' "$base"
