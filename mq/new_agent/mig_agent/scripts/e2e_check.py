#!/usr/bin/env python3
"""E2E(증분 V9) 검사 — 가짜 rest-api 가 받은 것이 계약대로인가.

    e2e_check.py <dump.json> <vm_id> <request> <stage>...

검사하는 것은 "명령이 돌았다" 가 아니라 **계약**이다: 누가 어떤 순서로 무엇을
보고했는가, 인증을 실었는가, 멱등키가 결정적인가, 4단계가 다 보이는가.
"""
import json
import sys


def main():
    dump_path, vm_id, request = sys.argv[1], sys.argv[2], sys.argv[3]
    stages = sys.argv[4:]
    with open(dump_path) as f:
        received = json.load(f)["received"]

    fails = []
    oks = []

    def check(cond, text):
        (oks if cond else fails).append(text)

    registers = [r for r in received if r["path"] == "/report/v1/register"]
    events = [r for r in received if r["path"].startswith("/report/v1/jobs/") and r["path"].endswith("/events")]
    progress = [r for r in received if r["path"] == "/report/v1/jobs/progress"]

    # --- 등록 -------------------------------------------------------------
    check(len(registers) >= 1, f"등록이 도착했다 ({len(registers)}건)")
    if registers:
        reg = registers[0]
        check(reg["auth"] == "Bearer e2e-enrol-token",
              f"등록이 1회용 토큰을 Bearer 로 실었다 ({reg['auth']})")
        check("token" not in reg["body"],
              "등록 본문에는 토큰이 없다 (헤더로만 간다)")
        body = reg["body"]
        check(body.get("reason") in ("startup", "no_vm_id"),
              f"등록 reason 이 계약의 값이다 ({body.get('reason')})")
        check(isinstance(body.get("mismatch"), list) and isinstance(body.get("skipped"), list),
              "mismatch·skipped 가 배열로 왔다")
        check(bool(body.get("machine_uuid") or body.get("hostname")),
              "이 VM 의 지문이 실려 있다")

    # --- 생애주기 ---------------------------------------------------------
    by_command = {}
    for r in events:
        b = r["body"]
        by_command.setdefault(b.get("command_id"), []).append(b)

    check(len(by_command) == len(stages),
          f"명령 {len(stages)}건이 전부 보고됐다 (보고된 명령 {len(by_command)}건)")

    for cid, evs in sorted(by_command.items()):
        kinds = [e.get("event") for e in evs]
        # 이름은 rest-api 의 어휘다(start · complete · fail · interrupt).
        check(kinds[:1] == ["start"], f"명령 {cid}: 첫 보고가 start 다 ({kinds})")
        check("complete" in kinds, f"명령 {cid}: complete 가 왔다 ({kinds})")
        check("fail" not in kinds, f"명령 {cid}: 실패 보고가 없다")
        for e in evs:
            check(e.get("vm_id") == vm_id, f"명령 {cid}: vm_id 가 {vm_id} 다")
            check(e.get("request") == request, f"명령 {cid}: request 가 {request} 다")
            want = f"{vm_id}:{cid}:{e.get('event')}"
            check(e.get("idempotency_key") == want,
                  f"명령 {cid}: {e.get('event')} 멱등키가 결정적이다 ({e.get('idempotency_key')})")

    # 인증: 등록 뒤의 보고는 발급받은 장기 토큰을 쓴다.
    after_register = [r for r in events + progress if r["auth"]]
    check(all(r["auth"] == "Bearer e2e-live-token" for r in after_register),
          "등록 뒤의 보고가 발급받은 장기 토큰을 쓴다")
    check(all(r["vm_header"] == vm_id for r in events),
          "보고에 X-MIG-VM-ID 헤더가 실린다")
    check(all(r["protocol"] == "1" for r in events),
          "보고에 X-MIG-Protocol 이 실린다")

    # --- 진행률 -----------------------------------------------------------
    phases = []
    for r in progress:
        for item in r["body"].get("items", []):
            check(item.get("vm_id") == vm_id, "진행률 항목에 vm_id 가 있다")
            check(isinstance(item.get("percent"), (int, float)), "진행률에 percent 가 있다")
            if item.get("phase") and item["phase"] not in phases:
                phases.append(item["phase"])
    check(len(progress) > 0, f"진행률이 배치로 도착했다 ({len(progress)}건)")
    for stage in stages:
        check(stage in phases, f"단계 {stage} 의 진행률이 보였다")

    # 진행률은 배열로 온다(단건이라도 items).
    check(all("items" in r["body"] for r in progress), "진행률이 items 배열로 온다")

    # --- 출력 -------------------------------------------------------------
    for text in oks:
        print(f"  ok   {text}")
    for text in fails:
        print(f"  FAIL {text}")
    print(f"\n결과: {len(oks)}/{len(oks) + len(fails)} 통과")
    print(f"단계 진행률: {' -> '.join(phases) if phases else '(없음)'}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
