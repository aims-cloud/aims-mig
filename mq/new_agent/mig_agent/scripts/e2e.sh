#!/bin/sh
# e2e.sh - increment V9: the whole path, with the real MQ server.
#
#   실제 mig-mq-server + MariaDB   (mq_server/scripts/dev_up.sh)
#   가짜 rest-api                  (scripts/e2e_restapi.py)
#   CentOS 6 컨테이너 안의 agent   (dist 번들을 install.sh 로 설치)
#
# 흐름은 설계 그대로다:
#   agent ──register──▶ 가짜 rest-api            (vm_id·토큰 발급)
#   rest-api ─POST /api/v1/commands─▶ MQ         (4단계 명령)
#   agent ──long-poll──▶ MQ ──명령──▶ 포터블 프로그램 실행
#   agent ──started/progress/done──▶ 가짜 rest-api
#
#   scripts/e2e.sh            전부 띄우고 검사하고 정리한다
#   scripts/e2e.sh --keep     끝나도 컨테이너를 남긴다(디버깅)
#   scripts/e2e.sh --real     가짜 rest-api 대신 **실제 rest-api** 에 붙는다
#   scripts/e2e.sh --token-reuse
#                             같은 enroll 토큰을 **다른 VM** 이 들고 오면 거부되는가만
#                             확인한다(--real 전제). rest-api 가 등록 지문을 저장하기
#                             시작한 뒤에 통과해야 하는 시험이다
#   scripts/e2e.sh --vendor
#                             실제 벤더 프로그램(ZConLinuxCloudAgent)을 agent 가
#                             돌리는 경로를 확인한다. payload 를 파일로 써서 넘기는지,
#                             진행률 줄 선택이 먹는지. centos:7 을 쓴다 - 그 바이너리는
#                             CentOS 6 에서 실행되지 않는다(GLIBC 2.14).
#   scripts/e2e.sh --identity
#                             rest-api 가 가르는 세 지문(weak_conflict · disk_clone ·
#                             restored)을 전부 돌린다. 시나리오마다 새 enroll 토큰이
#                             필요하다 - MIG_E2E_ENROLL_TOKEN="t1,t2,t3"
#
# --real 은 이미 띄워 둔 rest-api 를 그대로 쓴다. 필요한 것 두 개는
# 환경변수로 받는다 - 토큰을 인자로 받으면 ps 에 남기 때문이다:
#
#   MIG_E2E_ENROLL_TOKEN   rest-api 가 발급한 1회용 등록 토큰 (필수)
#   MIG_E2E_REPORT_URL     기본 http://api:3000
#   MIG_E2E_REPORT_NET     기본 project_default (VM 컨테이너를 여기에도 붙인다)
#
# 종료코드: 0 통과, 1 실패, 2 환경 문제.
set -u

here=$(cd "$(dirname "$0")/.." && pwd)
server_root=$(cd "$here/../mq_server" && pwd)
keep=0
real=0
token_reuse=0
identity=0
vendor=0
for arg in "$@"; do
	case "$arg" in
		--keep) keep=1 ;;
		--real) real=1 ;;
		--token-reuse) real=1; token_reuse=1 ;;
		--identity) real=1; identity=1 ;;
		--vendor) vendor=1 ;;
		*) echo "알 수 없는 인자: $arg (--keep|--real)" >&2; exit 2 ;;
	esac
done

REAL_REPORT_URL=${MIG_E2E_REPORT_URL:-http://api:3000}
REAL_REPORT_NET=${MIG_E2E_REPORT_NET:-project_default}
if [ "$real" = 1 ] && [ -z "${MIG_E2E_ENROLL_TOKEN:-}" ]; then
	echo "--real 에는 MIG_E2E_ENROLL_TOKEN 이 필요합니다 (rest-api 담당이 발급)" >&2
	exit 2
fi

VM_ID=vm-e2e-01
REQUEST=req-e2e01
NET_NAME=""
API_CONT=mig-e2e-restapi
VM_CONT=mig-e2e-vm
STAGES="Deploy Imaging Preparing_VM Converting"

say()  { echo "[e2e] $*"; }
fail() { echo "[e2e] 실패: $*" >&2; exit 1; }

docker_() {
	if docker info >/dev/null 2>&1; then docker "$@"; else sg docker -c "docker $*"; fi
}

cleanup() {
	[ "$keep" = 1 ] && { say "--keep: 컨테이너를 남깁니다 ($VM_CONT, $API_CONT, dev 스택)"; return; }
	say "정리"
	docker_ rm -f "$VM_CONT" "$API_CONT" >/dev/null 2>&1
	( cd "$server_root" && ./scripts/dev_up.sh down --volumes >/dev/null 2>&1 )
}
trap cleanup EXIT

# 벤더 프로그램 시험은 따옴표가 많아 별도 파일로 뒀다.
# shellcheck source=e2e_vendor.sh
. "$here/scripts/e2e_vendor.sh"

# rest_api_ready refuses to start a real run against a half-migrated rest-api.
# Without this the agent gets a 500 from /register and the failure reads like
# an agent bug; the real cause is a migration nobody applied. rest-api's
# /health lists exactly which tables are missing (2026-09-22).
#
# An invalid token still gets a 401 from /register even when the tables are
# missing - the token lookup returns before it touches them - so **401 is not
# a readiness signal.** /health is.
rest_api_ready() {
	out=$(docker_ run --rm -i --network "$REAL_REPORT_NET" python:3.12-alpine python - "$REAL_REPORT_URL" <<'HEALTHPY'
import json, sys, urllib.request, urllib.error
url = sys.argv[1].rstrip("/") + "/health"
try:
    with urllib.request.urlopen(url, timeout=10) as r:
        doc = json.load(r)
        code = r.status
except urllib.error.HTTPError as e:
    body = e.read().decode()
    try:
        doc = json.loads(body)
    except ValueError:
        print("unreadable", e.code, body[:120]); sys.exit(1)
    code = e.code
except Exception as e:
    print("unreachable", e); sys.exit(1)
missing = doc.get("missing") or []
if missing:
    print("missing " + ",".join(missing)); sys.exit(1)
if code != 200 or doc.get("status") != "ok":
    print("degraded " + json.dumps(doc, ensure_ascii=False)); sys.exit(1)
print("ok")
HEALTHPY
	) || {
		case "$out" in
			missing\ *)
				say "rest-api 가 아직 준비되지 않았습니다 - 없는 표: ${out#missing }"
				say "  db/migrations 의 마이그레이션을 적용해야 합니다(사용자 작업)."
				say "  지금 돌리면 /register 가 500 을 내고 실패 원인이 agent 처럼 보입니다." ;;
			unreachable*) say "rest-api 에 닿지 못했습니다($REAL_REPORT_URL): ${out#unreachable }" ;;
			*)            say "rest-api 상태가 정상이 아닙니다: $out" ;;
		esac
		return 1
	}
	return 0
}

# register_probe boots one throw-away VM with a given fingerprint and says
# what rest-api made of it. It prints either the vm id it was given or the
# HTTP status it was refused with.
#
#   register_probe <container> <token> <machine-id|-> <instance-uuid|->
#
# The fingerprint is planted as files, which is exactly how a real VM carries
# it: /etc/machine-id is the disk's identity and the config drive's
# meta_data.json is the cloud's. That is what lets a container stand in for a
# restored VM at all.
register_probe() {
	name=$1; token=$2; machine_id=$3; instance_uuid=$4
	docker_ rm -f "$name" >/dev/null 2>&1
	docker_ run -d --name "$name" --network "$REAL_REPORT_NET" \
		-v "$bundle":/bundle:ro centos:6 sleep 600 >/dev/null || fail "$name 기동 실패"
	printf '%s\n' "$token" | docker_ exec -i \
		-e REPORT_URL="$REAL_REPORT_URL" -e MACHINE_ID="$machine_id" -e INSTANCE_UUID="$instance_uuid" \
		"$name" sh -c '
		set -e
		token=$(cat)
		sh /bundle/install.sh install --init none --no-start \
			--server http://127.0.0.1:8000 --report-url "$REPORT_URL" >/dev/null 2>&1
		printf "%s\n" "$token" > /opt/mig/agent/state/token
		chmod 600 /opt/mig/agent/state/token
		[ "$MACHINE_ID" = "-" ] || printf "%s\n" "$MACHINE_ID" > /etc/machine-id
		drive=""
		if [ "$INSTANCE_UUID" != "-" ]; then
			mkdir -p /fake-config-drive
			drive=/fake-config-drive/meta_data.json
			printf "{\"uuid\": \"%s\", \"hostname\": \"%s\", \"meta\": {}}\n" \
				"$INSTANCE_UUID" "$(hostname)" > "$drive"
		fi
		MIG_METADATA_URL= MIG_CONFIG_DRIVE_PATHS="$drive" \
			timeout 25 /opt/mig/agent/bin/mig-agent run -foreground 2>&1 \
			| grep -E "registered as vm id|register .*HTTP" | head -2
	' 2>&1
	docker_ rm -f "$name" >/dev/null 2>&1
}

vm_id_of() { printf '%s' "$1" | sed -n 's/.*registered as vm id \([A-Za-z0-9._-]*\).*/\1/p' | head -1; }

# run_identity_pair boots two VMs with the same enrolment token and different
# fingerprints. The second one must be refused: two VMs that end up with one
# vm_id do not merely collide - **one of them takes the other's commands**,
# acks them, and the owner never hears about the job while rest-api shows it
# finished (MQ only knows it delivered, not to whom).
run_identity_pair() {
	label=$1; token=$2
	first_mid=$3; first_uuid=$4; second_mid=$5; second_uuid=$6; expect=$7

	say "신원 시나리오: $label (rest-api 기대 판정 $expect)"
	out_a=$(register_probe "mig-e2e-vm-a" "$token" "$first_mid" "$first_uuid")
	out_b=$(register_probe "mig-e2e-vm-b" "$token" "$second_mid" "$second_uuid")
	echo "    1번 VM: $out_a"
	echo "    2번 VM: $out_b"
	id_a=$(vm_id_of "$out_a")
	id_b=$(vm_id_of "$out_b")

	if [ -z "$id_a" ]; then
		echo "  FAIL 1번 VM 이 등록되지 못했다 - 시나리오가 성립하지 않는다"
		return 1
	fi
	if [ -z "$id_b" ]; then
		echo "  ok   2번 VM 은 거부됐다 ($label)"
		case "$out_b" in
			*401*) : ;;
			*) echo "  경고 거부는 됐지만 401 이 아니다 - agent 는 401 에서만 재등록한다: $out_b" ;;
		esac
		return 0
	fi
	if [ "$id_a" = "$id_b" ]; then
		echo "  FAIL 두 VM 이 같은 신원을 받았다 ($id_a) - 한 VM 의 명령을 다른 VM 이 가져갈 수 있다"
	else
		echo "  FAIL 2번 VM 도 등록됐다 ($id_a vs $id_b)"
	fi
	return 1
}

# run_identity covers the three fingerprints rest-api tells apart. The weak
# one is what two bare containers produce; the other two are planted, because
# a container has neither a machine-id nor a cloud metadata service and
# without them the strong paths are never exercised at all.
run_identity() {
	tokens=$MIG_E2E_ENROLL_TOKEN
	set -- $(printf '%s' "$tokens" | tr ',' ' ')
	t1=${1:-}; t2=${2:-$t1}; t3=${3:-$t1}
	if [ "$t1" = "$t2" ]; then
		say "경고: enroll 토큰이 하나뿐입니다. 시나리오마다 새 토큰이 필요합니다"
		say "      (첫 시나리오에서 그 토큰이 한 VM 에 묶이면 다음 시나리오의 1번 VM 도 거부됩니다)"
		say "      MIG_E2E_ENROLL_TOKEN=\"토큰1,토큰2,토큰3\" 로 주십시오"
	fi
	rc=0
	# 강한 식별자를 하나도 못 읽는 경우. 컨테이너 두 대의 맨 모습이고,
	# rest-api 는 hostname 으로만 가른다(docker 가 컨테이너 id 를 넣어 서로 다르다).
	run_identity_pair "weak_conflict (machine-id·메타데이터 없음)" "$t1" "-" "-" "-" "-" weak_conflict || rc=1
	# 디스크 복제·재설치: machine-id 가 바뀐다.
	run_identity_pair "disk_clone (machine-id 가 다름)" "$t2" \
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "-" "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" "-" disk_clone || rc=1
	# 복원본의 실제 지문: 디스크(machine-id)는 원본 그대로인데 클라우드가 준
	# instance uuid 만 새 값이다. 이것이 제일 중요한 경로다.
	run_identity_pair "restored (machine-id 같고 instance uuid 만 다름)" "$t3" \
		"cccccccccccccccccccccccccccccccc" "inst-original" \
		"cccccccccccccccccccccccccccccccc" "inst-restored" restored || rc=1
	[ "$rc" = 0 ] || fail "신원 판정 시험에서 어긋난 것이 있다"
	say "통과"
}

# ---------------------------------------------------------------------------
say "1/7 번들 준비 (항상 새로 빌드)"
version=$(tr -d ' \n\r' < "$here/VERSION"); build=$(tr -d ' \n\r' < "$here/BUILD")
bundle="$here/dist/mig-agent-$version+b$build-linux-amd64"
# 버전 문자열이 같으면 번들 디렉토리 이름도 같다. 있으면 건너뛰게 두었더니
# **V11 이전에 만든 번들로 시험이 돌았고**, 새로 넣은 기능이 없는 바이너리를
# 시험하면서 통과 도장을 찍을 뻔했다(인벤토리 검사가 잡았다). 빌드는 몇 초다.
"$here/scripts/build.sh" --bundle >/dev/null || fail "번들 빌드 실패"
[ -d "$bundle" ] || fail "번들이 없습니다: $bundle"

if [ "$token_reuse" = 1 ] || [ "$identity" = 1 ]; then
	docker_ network inspect "$REAL_REPORT_NET" >/dev/null 2>&1 \
		|| fail "네트워크 $REAL_REPORT_NET 이 없습니다"
	version=$(tr -d ' \n\r' < "$here/VERSION"); build=$(tr -d ' \n\r' < "$here/BUILD")
	bundle="$here/dist/mig-agent-$version+b$build-linux-amd64"
	"$here/scripts/build.sh" --bundle >/dev/null || fail "번들 빌드 실패"
	rest_api_ready || fail "rest-api 준비 대기"
	if [ "$identity" = 1 ]; then
		run_identity
	else
		# --token-reuse 는 세 시나리오 중 약한 것 하나만 돌리는 별칭이다.
		run_identity_pair "weak_conflict (machine-id·메타데이터 없음)" \
			"$MIG_E2E_ENROLL_TOKEN" "-" "-" "-" "-" weak_conflict \
			|| fail "enroll 토큰이 VM 에 묶이지 않았다"
		say "통과"
	fi
	exit 0
fi

# ---------------------------------------------------------------------------
say "2/7 MQ 서버 기동 (db + mig-mq-api + mig-mq-rest-api + sweeper)"
MIG_DEV_TAG=${MIG_DEV_TAG:-2.0.0-b0}
export MIG_DEV_TAG
( cd "$server_root" && ./scripts/dev_up.sh up --no-build >/tmp/e2e-devup.log 2>&1 ) \
	|| { tail -30 /tmp/e2e-devup.log; fail "MQ 스택 기동 실패"; }
NET_NAME=$(docker_ network ls --format '{{.Name}}' | grep -E '^mig-mq-dev_default$' | head -1)
[ -n "$NET_NAME" ] || fail "compose 네트워크를 찾지 못했습니다"
say "    네트워크 $NET_NAME"

say "    operator API 키 발급"
# 이름이 겹치면 CLI 가 발급을 거부하고 **힌트**(mgt_ 로 시작하는 짧은 문자열)만
# 찍는다. 그걸 키로 착각하면 401 이 난다 - 이름을 매번 다르게 하고, 길이로 거른다.
key_name=e2e-$(date +%s)-$$
key_out=$( cd "$server_root" && ./scripts/dev_up.sh compose --profile tools run --rm -T \
	mig-mq-cli create-api-key --role operator --name "$key_name" 2>&1 )
OPKEY=$(printf '%s' "$key_out" | grep -oE 'mgt_[A-Za-z0-9_-]{30,}' | head -1)
[ -n "$OPKEY" ] || { echo "$key_out"; fail "operator 키를 얻지 못했습니다"; }

# ---------------------------------------------------------------------------
if [ "$real" = 1 ]; then
	say "3/7 실제 rest-api 사용: $REAL_REPORT_URL (네트워크 $REAL_REPORT_NET)"
	REPORT_URL=$REAL_REPORT_URL
	docker_ network inspect "$REAL_REPORT_NET" >/dev/null 2>&1 \
		|| fail "네트워크 $REAL_REPORT_NET 이 없습니다 (rest-api 스택이 떠 있는지 확인)"
	rest_api_ready || fail "rest-api 준비 대기"
else
say "3/7 가짜 rest-api 기동"
REPORT_URL=http://mig-e2e-restapi:8931
docker_ rm -f "$API_CONT" >/dev/null 2>&1
docker_ run -d --name "$API_CONT" --network "$NET_NAME" \
	-v "$here/scripts/e2e_restapi.py":/app/e2e_restapi.py:ro \
	-e MIG_E2E_VM_ID="$VM_ID" -p 127.0.0.1:18931:8931 \
	python:3.12-alpine python /app/e2e_restapi.py >/dev/null || fail "가짜 rest-api 기동 실패"
i=0
while [ "$i" -lt 30 ]; do
	curl -fsS http://127.0.0.1:18931/health >/dev/null 2>&1 && break
	i=$((i + 1)); sleep 1
done
[ "$i" -lt 30 ] || fail "가짜 rest-api 가 응답하지 않습니다"
fi

# ---------------------------------------------------------------------------
say "4/7 CentOS 6 VM 컨테이너에 agent 설치"
docker_ rm -f "$VM_CONT" >/dev/null 2>&1
docker_ run -d --name "$VM_CONT" --network "$NET_NAME" \
	-v "$bundle":/bundle:ro \
	-v "$here/scripts/e2e_program.sh":/seed/e2e_program.sh:ro \
	centos:6 sleep 3600 >/dev/null || fail "VM 컨테이너 기동 실패"
if [ "$real" = 1 ]; then
	docker_ network connect "$REAL_REPORT_NET" "$VM_CONT" \
		|| fail "VM 컨테이너를 $REAL_REPORT_NET 에 붙이지 못했습니다"
fi

# 토큰은 인자가 아니라 표준입력으로 넣는다(ps 노출 금지, install.sh 와 같은 규칙).
printf '%s\n' "${MIG_E2E_ENROLL_TOKEN:-e2e-enrol-token}" \
	| docker_ exec -i -e REPORT_URL="$REPORT_URL" "$VM_CONT" sh -c '
	set -e
	token=$(cat)
	sh /bundle/install.sh install --init none --no-start \
		--server http://mig-mq-api:8000 --report-url "$REPORT_URL" >/tmp/install.log 2>&1
	# 수동 설치 VM 의 경로: 운영자가 넣어 두는 1회용 등록 토큰.
	printf "%s\n" "$token" > /opt/mig/agent/state/token
	chmod 600 /opt/mig/agent/state/token
	cp /seed/e2e_program.sh /opt/mig/agent/bin/portable/stage
	chmod 755 /opt/mig/agent/bin/portable/stage
	sum=$(sha256sum /opt/mig/agent/bin/portable/stage | cut -d" " -f1)
	echo "$sum  portable/stage" > /opt/mig/agent/bin/MANIFEST.sha256
	cat > /opt/mig/agent/programs.conf <<CONF
deploy.start        = stage Deploy
migrate.imaging     = stage Imaging
migrate.preparing   = stage Preparing_VM
migrate.converting  = stage Converting
CONF
	chmod 640 /opt/mig/agent/programs.conf
' || { docker_ exec "$VM_CONT" cat /tmp/install.log; fail "설치 실패"; }

say "    agent 기동 (등록 -> vm_id 발급)"
docker_ exec -d "$VM_CONT" sh -c '/opt/mig/agent/bin/mig-agent run >/tmp/agent.out 2>&1'
i=0
issued=""
while [ "$i" -lt 30 ]; do
	got=$(docker_ exec "$VM_CONT" sh -c 'cat /opt/mig/agent/state/vm.json 2>/dev/null' || true)
	issued=$(printf '%s' "$got" | sed -n 's/.*"vm_id"[ ]*:[ ]*"\([^"]*\)".*/\1/p')
	[ -n "$issued" ] && break
	i=$((i + 1)); sleep 1
done
if [ -z "$issued" ]; then
	docker_ exec "$VM_CONT" sh -c 'tail -30 /opt/mig/agent/logs/agent.log /tmp/agent.out 2>/dev/null'
	fail "agent 가 등록하지 못했습니다"
fi
# 실제 rest-api 는 vm-<12자리 hex> 를 발급한다. 가짜는 VM_ID 를 그대로 준다.
VM_ID=$issued
say "    등록 완료: vm_id=$VM_ID (rest-api 가 발급)"

# ---------------------------------------------------------------------------
if [ "$vendor" = 1 ]; then
	run_vendor
	exit 0
fi

say "5/7 4단계 명령 넣기 (rest-api 역할)"
seq_no=0
for stage in $STAGES; do
	case "$stage" in
		Deploy)       kind=deploy.start ;;
		Imaging)      kind=migrate.imaging ;;
		Preparing_VM) kind=migrate.preparing ;;
		Converting)   kind=migrate.converting ;;
	esac
	# 고정 인자(programs.conf)는 단계 이름, payload 인자는 단계 수다 - 둘 다
	# 프로그램에 닿는지 한 번에 확인한다.
	body=$(printf '{"request":"%s","vm":{"id":"%s"},"kind":"%s","payload":{"args":["%s"]}}' \
		"$REQUEST" "$VM_ID" "$kind" "3")
	out=$(docker_ run --rm -i --network "$NET_NAME" python:3.12-alpine python - "$OPKEY" "$body" <<'PY'
import json, sys, urllib.request
key, body = sys.argv[1], sys.argv[2]
req = urllib.request.Request(
    "http://mig-mq-rest-api:54000/api/v1/commands",
    data=body.encode(),
    # MQ 의 운영자 API 는 X-API-Key 다(api/operator/deps.py). rest-api 보고면의
    # Bearer 와 다른 체계이고, 섞으면 401 이 온다.
    headers={"Content-Type": "application/json", "X-API-Key": key},
)
try:
    with urllib.request.urlopen(req, timeout=10) as r:
        print(r.status, r.read().decode())
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode())
    sys.exit(1)
PY
	) || { echo "$out"; fail "$kind 명령 등록 실패"; }
	seq_no=$((seq_no + 1))
	say "    $seq_no. $kind -> $out"
done

# ---------------------------------------------------------------------------
say "6/7 agent 가 4단계를 처리하기를 기다립니다"
deadline=$(( $(date +%s) + 180 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
	if [ "$real" = 1 ]; then
		# 실제 rest-api 에는 덤프 엔드포인트가 없다. agent 가 명령을 끝냈는지로 본다.
		done_count=$(docker_ exec "$VM_CONT" sh -c \
			'grep -c "finished in .*: done" /opt/mig/agent/logs/agent.log 2>/dev/null || true' | head -1)
	else
		done_count=$(curl -fsS http://127.0.0.1:18931/_dump 2>/dev/null \
			| python3 -c 'import json,sys; d=json.load(sys.stdin)["received"]; print(sum(1 for r in d if r["body"].get("event")=="done"))' 2>/dev/null || echo 0)
	fi
	[ "${done_count:-0}" -ge 4 ] && break
	sleep 2
done

# ---------------------------------------------------------------------------
say "7/7 검사"
if [ "$real" = 1 ]; then
	# 받는 쪽 기록은 rest-api 담당이 본다. 여기서 확인하는 것은 **agent 쪽 사실**이다:
	# 보고가 전부 나갔는가(outbox 가 비었는가), 영구 실패로 버린 보고가 있는가.
	status_out=$(docker_ exec "$VM_CONT" sh -c '/opt/mig/agent/bin/mig-agent status' 2>/dev/null)
	echo "$status_out" | sed 's/^/    /'
	outbox_left=$(printf '%s' "$status_out" | sed -n 's/^outbox *//p' | tr -d ' ')
	refused=$(docker_ exec "$VM_CONT" sh -c \
		'grep -c "refused the .* report" /opt/mig/agent/logs/agent.log 2>/dev/null || true' | head -1)
	fails=0
	[ "${outbox_left:-1}" = 0 ] && echo "  ok   보고가 전부 나갔다 (outbox 0건)" || { echo "  FAIL outbox 에 ${outbox_left} 건 남았다"; fails=1; }
	[ "${refused:-0}" = 0 ] && echo "  ok   4xx 로 버려진 보고가 없다" || { echo "  FAIL rest-api 가 거부한 보고 ${refused} 건 (4xx)"; fails=1; }
	[ "${done_count:-0}" -ge 4 ] && echo "  ok   4단계가 전부 끝났다" || { echo "  FAIL 끝난 명령 ${done_count}건"; fails=1; }
	# V11: 설치 직후 서버 정보가 나갔는가. 이것이 안 나가면 DB 의 server_basic /
	# server_disk / server_partition / server_network 가 영영 비어 있다.
	inv=$(docker_ exec "$VM_CONT" sh -c \
		'grep -c "inventory: reported" /opt/mig/agent/logs/agent.log 2>/dev/null || true' | head -1)
	[ "${inv:-0}" -ge 1 ] && echo "  ok   서버 정보(인벤토리)를 보냈다" \
		|| { echo "  FAIL 인벤토리가 나가지 않았다"; fails=1; }
	docker_ exec "$VM_CONT" sh -c \
		'grep -E "inventory:" /opt/mig/agent/logs/agent.log | head -3' 2>/dev/null | sed "s/^/    /"
	say "보고 관련 로그(받는 쪽과 대조용):"
	docker_ exec "$VM_CONT" sh -c \
		'grep -E "report|register|token|progress" /opt/mig/agent/logs/agent.log' 2>/dev/null | sed 's/^/    /'
	[ "$fails" = 0 ] || fail "검사에서 어긋난 것이 있습니다"
else
	curl -fsS http://127.0.0.1:18931/_dump > /tmp/e2e-dump.json 2>/dev/null \
		|| fail "가짜 rest-api 기록을 읽지 못했습니다"
	if ! python3 "$here/scripts/e2e_check.py" /tmp/e2e-dump.json "$VM_ID" "$REQUEST" $STAGES; then
		say "agent 로그:"
		docker_ exec "$VM_CONT" sh -c 'tail -40 /opt/mig/agent/logs/agent.log' 2>/dev/null
		fail "검사에서 어긋난 것이 있습니다"
	fi
fi
say "    MQ 쪽 상태 확인"
mq_out=$(docker_ run --rm -i --network "$NET_NAME" python:3.12-alpine python - "$OPKEY" "$REQUEST" <<'MQPY'
import json, sys, urllib.request
key, request = sys.argv[1], sys.argv[2]
req = urllib.request.Request(
    "http://mig-mq-rest-api:54000/api/v1/commands?request=" + request,
    headers={"X-API-Key": key},
)
with urllib.request.urlopen(req, timeout=10) as r:
    items = json.load(r)["items"]
for i in items:
    print("   ", i.get("command_id"), i.get("kind"), i.get("status"))
bad = [i for i in items if i.get("status") != "acked"]
print("    MQ 기준", len(items), "건,", "전부 acked" if not bad else "미확인 있음")
sys.exit(1 if bad or len(items) != 4 else 0)
MQPY
) || { echo "$mq_out"; fail "MQ 쪽에서 명령이 전부 ack 되지 않았습니다"; }
echo "$mq_out"

# ---------------------------------------------------------------------------
# 재부팅 복구: recovery 명령은 재부팅이 정상 종료다. agent 가 다시 떴을 때
# 그 명령을 done 으로 마감하고 /report/v1/ready 를 보내야 한다(계획서 §5,
# REST_API_ENDPOINTS.md §3.3 "재부팅 완료 콜").
say "8/8 재부팅 복구와 /ready"
# centos:6 의 기본 이미지에는 pkill 이 없다. /proc 만으로 끝낸다.
docker_ exec -e REQ="$REQUEST" "$VM_CONT" sh -c '
	# 첫 인자(실행 파일)만 본다. cmdline 전체를 grep 하면 이 스크립트 자신의
	# 명령줄에도 "mig-agent" 가 들어 있어 스스로를 죽인다(실제로 그랬다).
	for p in $(ls /proc 2>/dev/null); do
		case "$p" in *[!0-9]*) continue ;; esac
		[ "$p" = "$$" ] && continue
		# 읽는 사이에 끝난 프로세스는 조용히 넘긴다(경합, 흔하다).
		exe=$( (tr "\000" "\n" < /proc/$p/cmdline) 2>/dev/null | head -1)
		case "$exe" in */mig-agent) kill "$p" 2>/dev/null ;; esac
	done
	sleep 2
	printf "{\"command_id\":900,\"seq\":900,\"kind\":\"recovery.finish\",\"request\":\"%s\",\"status\":\"running\",\"reboot_expected\":true,\"started_at\":\"2026-09-21T09:00:00Z\"}\n" "$REQ" \
		> /opt/mig/agent/state/jobs/900.json
' || fail "재부팅 상황을 만들지 못했습니다"
docker_ exec -d "$VM_CONT" sh -c '/opt/mig/agent/bin/mig-agent run >>/tmp/agent.out 2>&1'

if [ "$real" = 1 ]; then
	i=0
	while [ "$i" -lt 30 ]; do
		hit=$(docker_ exec "$VM_CONT" sh -c \
			'grep -c "reboot was expected" /opt/mig/agent/logs/agent.log 2>/dev/null || true' | head -1)
		[ "${hit:-0}" -ge 1 ] && break
		i=$((i + 1)); sleep 1
	done
	left=$(docker_ exec "$VM_CONT" sh -c '/opt/mig/agent/bin/mig-agent status' 2>/dev/null \
		| sed -n 's/^outbox *//p' | tr -d ' ')
	[ "${left:-1}" = 0 ] && echo "  ok   재부팅 복구 보고가 나갔다 (outbox 0건)" \
		|| { echo "  FAIL 재부팅 복구 보고가 outbox 에 ${left}건 남았다"; fail "복구 보고 실패"; }
else
	i=0
	while [ "$i" -lt 30 ]; do
		ready=$(curl -fsS http://127.0.0.1:18931/_dump 2>/dev/null \
			| python3 -c 'import json,sys; d=json.load(sys.stdin)["received"]; print(sum(1 for r in d if r["path"]=="/report/v1/ready"))' 2>/dev/null || echo 0)
		[ "${ready:-0}" -ge 1 ] && break
		i=$((i + 1)); sleep 1
	done
	[ "${ready:-0}" -ge 1 ] && echo "  ok   /report/v1/ready 가 도착했다" \
		|| { echo "  FAIL /report/v1/ready 가 오지 않았다"; fail "재부팅 복구 보고 실패"; }
	complete900=$(curl -fsS http://127.0.0.1:18931/_dump 2>/dev/null \
		| python3 -c 'import json,sys; d=json.load(sys.stdin)["received"]; print(sum(1 for r in d if r["body"].get("command_id")==900 and r["body"].get("event")=="complete"))' 2>/dev/null || echo 0)
	[ "${complete900:-0}" -ge 1 ] && echo "  ok   재부팅이 정상인 명령이 complete 로 마감됐다" \
		|| { echo "  FAIL 명령 900 이 complete 로 마감되지 않았다"; fail "재부팅 복구 판정 실패"; }
fi

say "통과"
