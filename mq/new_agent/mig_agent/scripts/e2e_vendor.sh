# run_vendor - 실제 벤더 프로그램(ZConLinuxCloudAgent)을 agent 가 돌리는 경로.
#
# 확인하는 것은 **배선**이다: 명령 payload 가 파일로 전달되는가, 진행률 줄
# 선택이 먹는가, 결과가 제대로 보고되는가. 작은 디렉토리 하나(/srcdata)를
# 실제로 백업한다 - 파일시스템 전체가 아니라 파일 두 개짜리라 몇 초면 끝나고,
# **진행률이 실제로 흐르는 경로**를 보려면 성공하는 실행이 필요하다.
#
# centos:7 을 쓴다. 이 바이너리는 GLIBC 2.14 를 요구해 **CentOS 6 에서 실행되지
# 않는다**(PORTABLE_BACKUP_FACTS.md §0).

run_vendor() {
	# 기본은 v2(사용자가 2026-09-22 에 올린 build 5005). MIG_E2E_VENDOR_BIN 으로
	# v1(module_repository/backup/v1.0/)을 가리키면 옛 빌드도 같은 시험을 돌린다.
	binary=${MIG_E2E_VENDOR_BIN:-$here/../ZConLinuxCloudAgent}
	[ -f "$binary" ] || fail "벤더 바이너리가 없습니다: $binary"
	say "벤더 프로그램 시험 (centos:7)"

	docker_ rm -f "$VM_CONT" >/dev/null 2>&1
	docker_ run -d --name "$VM_CONT" --network "$NET_NAME" \
		-v "$bundle":/bundle:ro -v "$binary":/seed/ZConLinuxCloudAgent:ro \
		centos:7 sleep 900 >/dev/null || fail "VM 컨테이너 기동 실패"

	docker_ exec -e REPORT_URL="$REPORT_URL" "$VM_CONT" sh -c '
		set -e
		sh /bundle/install.sh install --init none --no-start \
			--server http://mig-mq-api:8000 --report-url "$REPORT_URL" >/dev/null 2>&1
		mkdir -p /opt/mig/agent/bin/portable/zcon /repo /srcdata
		echo "hello" > /srcdata/one.txt
		echo "world" > /srcdata/two.txt
		cp /seed/ZConLinuxCloudAgent /opt/mig/agent/bin/portable/zcon/ZConLinuxCloudAgent
		chmod 755 /opt/mig/agent/bin/portable/zcon/ZConLinuxCloudAgent
		( cd /opt/mig/agent/bin && sha256sum portable/zcon/ZConLinuxCloudAgent > MANIFEST.sha256 )
		printf "backup.start = zcon/ZConLinuxCloudAgent backup {payload_file}\n" > /opt/mig/agent/programs.conf
		chmod 640 /opt/mig/agent/programs.conf
		printf "progress_mode = stdout\nprogress_event_key = event\nprogress_event_values = monit,summary\n" >> /opt/mig/agent/agent.conf
		# 이 프로그램은 실패해도 종료코드 0 으로 끝난다. 그래서 스스로 말한
		# 실패를 읽어야 한다(PORTABLE_BACKUP_FACTS.md §3).
		printf "program_failure_when = type=failed, status=ERROR\n" >> /opt/mig/agent/agent.conf
	' || fail "벤더 프로그램 설치 실패"

	docker_ exec -d "$VM_CONT" sh -c "/opt/mig/agent/bin/mig-agent run >/tmp/agent.out 2>&1"
	i=0
	issued=""
	while [ "$i" -lt 30 ]; do
		issued=$(docker_ exec "$VM_CONT" sh -c 'cat /opt/mig/agent/state/vm.json 2>/dev/null' \
			| sed -n 's/.*"vm_id"[ ]*:[ ]*"\([^"]*\)".*/\1/p')
		[ -n "$issued" ] && break
		i=$((i + 1)); sleep 1
	done
	[ -n "$issued" ] || { docker_ exec "$VM_CONT" sh -c 'tail -20 /opt/mig/agent/logs/agent.log'; fail "등록 실패"; }
	VM_ID=$issued
	say "    등록 완료: $VM_ID"

	# 실측으로 고정된 형식이다(PORTABLE_BACKUP_FACTS.md §1): 평면형,
	# exclude_dir 는 문자열, repository_id 는 양쪽에 필수.
	cat > /tmp/mig-e2e-vendor-body.json <<JSONBODY
{"request":"$REQUEST","vm":{"id":"$VM_ID"},"kind":"backup.start",
 "payload":{"spec":{"version":2,"operation":"backup",
   "info":[{"job_name":"e2e_backup","system_name":"e2e"}],
   "repository":[{"repository_type":"local","repository_path":"/repo",
                  "system_directory":true,"job_directory":true}],
   "backup":[{"backup_name":"e2e_backup","mount_point":"/srcdata",
              "backup_type":"full","rotation_count":2,"compression":true,"exclude_dir":[]}]}}}
JSONBODY
	out=$(docker_ run --rm -i --network "$NET_NAME" \
		-v /tmp/mig-e2e-vendor-body.json:/body.json:ro \
		python:3.12-alpine python - "$OPKEY" <<'VPY'
import json, sys, urllib.request, urllib.error
key = sys.argv[1]
body = open("/body.json", "rb").read()
req = urllib.request.Request("http://mig-mq-rest-api:54000/api/v1/commands",
    data=body, headers={"Content-Type": "application/json", "X-API-Key": key})
try:
    with urllib.request.urlopen(req, timeout=10) as r:
        print(r.status, r.read().decode())
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode()); sys.exit(1)
VPY
	) || { echo "$out"; fail "명령 등록 실패"; }
	say "    명령 넣음: $out"

	i=0
	while [ "$i" -lt 60 ]; do
		hit=$(docker_ exec "$VM_CONT" sh -c \
			'grep -c "finished in" /opt/mig/agent/logs/agent.log 2>/dev/null || true' | head -1)
		[ "${hit:-0}" -ge 1 ] && break
		i=$((i + 1)); sleep 2
	done

	vfails=0
	doc=$(docker_ exec "$VM_CONT" sh -c 'cat /opt/mig/agent/work/*/payload.json 2>/dev/null' || true)
	case "$doc" in
		*e2e_backup*) echo "  ok   payload 가 파일로 전달됐다" ;;
		*)            echo "  FAIL payload.json 이 없다"; vfails=1 ;;
	esac

	if docker_ exec "$VM_CONT" sh -c 'grep -q "backup command completed" /opt/mig/agent/work/*/stdout.log 2>/dev/null'; then
		echo "  ok   벤더 프로그램이 백업을 끝냈다"
	else
		echo "  FAIL 백업이 완료되지 않았다"
		docker_ exec "$VM_CONT" sh -c 'tail -3 /opt/mig/agent/work/*/stdout.log 2>/dev/null' | sed 's/^/    /'
		vfails=1
	fi
	# 산출물이 실제로 생겼는가 (.ZLA = tar 아카이브, .ZIA = 메타)
	if docker_ exec "$VM_CONT" sh -c 'ls /repo 2>/dev/null | head -1 | grep -q .'; then
		echo "  ok   저장소에 산출물이 생겼다: $(docker_ exec "$VM_CONT" sh -c 'find /repo -name "*.ZLA" -o -name "*.ZIA" | head -2 | tr "\n" " "')"
	else
		echo "  FAIL 저장소가 비어 있다"; vfails=1
	fi

	# log 줄에도 percent 가 붙어 온다. 선택기가 없으면 그 값이 마지막 진행률이
	# 되어 42% 가 1% 로 떨어진다.
	if docker_ exec "$VM_CONT" sh -c 'grep -q "\"event\":\"log\"" /opt/mig/agent/work/*/stdout.log 2>/dev/null'; then
		echo "  ok   프로그램이 log 줄(percent 포함)을 냈다 - 선택기가 실제로 시험된다"
	else
		echo "  경고 log 줄이 없어 선택기가 시험되지 않았다"
	fi
	# 선택기가 실제로 걸렀는가. 프로그램이 낸 진행률 후보 줄과 agent 가 실제로
	# 받아들인 건수를 비교한다 - 거르지 않으면 log 줄까지 전부 진행률이 된다.
	emitted=$(docker_ exec "$VM_CONT" sh -c \
		'grep -c "\"percent\"" /opt/mig/agent/work/*/stdout.log 2>/dev/null || true' | head -1)
	kept=$(docker_ exec "$VM_CONT" sh -c \
		'grep -oE "\(([0-9]+) progress update" /opt/mig/agent/logs/agent.log | grep -oE "[0-9]+" | tail -1' || true)
	echo "    프로그램이 낸 percent 줄 ${emitted:-?}개 중 agent 가 받아들인 것 ${kept:-?}개"
	if [ -n "$kept" ] && [ -n "$emitted" ] && [ "$kept" -lt "$emitted" ]; then
		echo "  ok   선택기가 log 줄을 걸러냈다"
	else
		echo "  FAIL 선택기가 걸러내지 못했다 (log 줄의 percent 가 진행률로 들어간다)"; vfails=1
	fi
	# 프로그램은 거의 모든 줄에 percent 를 붙이고 대부분이 0 이다 - 마지막
	# "completed" 줄마저 0 이라, 거르지 않으면 100% 로 끝난 작업이 0% 로 보고된다.
	if docker_ exec "$VM_CONT" sh -c 'grep "last progress" /opt/mig/agent/logs/agent.log | tail -1 | grep -q "\"percent\": *100"'; then
		echo "  ok   마지막 진행률이 100% 다 (0% 줄에 덮이지 않았다)"
	else
		echo "  FAIL 마지막 진행률이 100% 가 아니다"
		docker_ exec "$VM_CONT" sh -c 'grep "last progress" /opt/mig/agent/logs/agent.log | tail -1' | sed 's/^/    /'
		vfails=1
	fi

	if docker_ exec "$VM_CONT" sh -c 'grep -q "finished in .*: done" /opt/mig/agent/logs/agent.log'; then
		echo "  ok   성공이 성공으로 보고됐다"
	else
		echo "  FAIL 성공이 성공으로 보고되지 않았다"; vfails=1
	fi
	docker_ exec "$VM_CONT" sh -c 'grep -E "command [0-9]+" /opt/mig/agent/logs/agent.log | tail -4' | sed 's/^/    /'
	[ "$vfails" = 0 ] || fail "벤더 프로그램 시험에서 어긋난 것이 있다"
	say "통과"
}
