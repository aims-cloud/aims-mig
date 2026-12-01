#!/bin/sh
# 가짜 포터블 프로그램 — E2E 에서 한 단계(stage)를 흉내 낸다.
#
# 실제 backup/recovery 프로그램은 아직 없다(결정 D-B 대기). 이 스크립트는
# 계약(계획서 §5.2)이 요구하는 것만 한다: $MIG_PROGRESS_FILE 에 진행률을
# 원자적으로 쓰고, 끝나면 $MIG_RESULT_FILE 을 남긴다.
#
#   e2e_program.sh <stage> [steps]
set -eu
stage=${1:-Unknown}
steps=${2:-4}

echo "stage=$stage command=$MIG_COMMAND_ID vm=$MIG_VM_ID request=$MIG_REQUEST"
i=1
while [ "$i" -le "$steps" ]; do
	pct=$((i * 100 / steps))
	printf '{"percent": %s, "phase": "%s", "message": "step %s/%s"}' "$pct" "$stage" "$i" "$steps" \
		> "$MIG_PROGRESS_FILE.tmp"
	mv "$MIG_PROGRESS_FILE.tmp" "$MIG_PROGRESS_FILE"
	sleep 1
	i=$((i + 1))
done
printf '{"status": "ok", "stage": "%s"}' "$stage" > "$MIG_RESULT_FILE"
echo "stage=$stage done"
