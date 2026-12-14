-- rest-api — `migration_progress_log` 의 거짓 주석을 고치고 채울 수 없는 칼럼을 뺀다. 2026-10-02
--
-- migrate-applied-if: SELECT (SELECT COUNT(*) FROM information_schema.columns
--     WHERE table_schema = DATABASE() AND table_name = 'migration_progress_log'
--       AND column_name = 'sJobName')
--   + (SELECT COUNT(*) = 0 FROM information_schema.columns
--     WHERE table_schema = DATABASE() AND table_name = 'migration_progress_log'
--       AND column_name = 'sEvent')
--
-- **판정식이 거꾸로 적혀 있었다 — 2026-10-02 에 고쳤다.** 처음 적은 것은
-- `SELECT COUNT(*) … column_name = 'sEvent'` 에 *"0 이면 적용됐다"* 주석이었는데,
-- `scripts/first_run.sh` 의 규칙은 **0 이 아니면 적용된 것으로 보고 건너뛴다** 다
-- (`fr_step_migrate`). 그래서 이 파일이 이미 적용된 DB 에서 판정식이 0 을 돌려주고
-- 스크립트는 "아직 아니다" 로 읽어 **매번 다시 적용하다 `DROP COLUMN sEvent` 로 실패**했다.
-- 0014 가 뒤에 있으므로 이 실패가 **0014 적용까지 막았다**(실측 2026-10-02).
--
-- 그래서 두 항을 더한다 — 둘 중 하나라도 서면 적용된 것이다:
--   sJobName 이 있다        0014 가 이 파일을 덮어썼다(sEvent 를 되살린 쪽)
--   sEvent 가 없다          이 파일이 돌았고 0014 는 아직 안 돌았다
-- 앞항이 필요한 이유는 **0014 가 sEvent 를 다시 넣기 때문**이다. "sEvent 가 없으면
-- 적용됨" 만 두면 0014 뒤에 이 파일이 다시 돌아 sEvent 를 또 떨어뜨린다(진동한다).
--
-- **0012 를 적용한 뒤에야 전제가 틀린 것을 알았다.** 표를 만들기 전에 agent 계약을 읽었어야
-- 했다. 코드로 확인한 것 셋:
--
-- ① **`event` 는 전선을 건너오지 않는다.** `AGENT_HTTP_CONTRACT.md` §5.1.2.2:
--    *"진행률 항목에 없는 것: `event` · `seq` · `kind` · `schema`. 진행률은 봉투를 쓰지 않는다"*
--    진행률 항목이 싣는 것은 `idempotency_key`·`vm_id`·`command_id`·`percent`·`at`·`request`·
--    `phase`·`message` 뿐이다(`internal/report/event.go:69-71`). 그래서 `sEvent` 는
--    **영구히 NULL** 이다 — 영원히 비는 칼럼은 다음 사람이 채워진다고 가정하는 함정이다.
--
-- ② **벤더의 `summary` 숫자는 agent 가 안 싣는다.** 0012 주석이 `tRaw` 가
--    `source_size`·`backup_size`·`compression_ratio`·`elapsed_seconds` 를 보존한다고 적었는데
--    **거짓이다.** 그 숫자는 벤더 stdout 줄에 있고 agent 가 거기서 `percent`·`phase`·`message`
--    만 뽑아 보낸다. 버려지는 자리가 rest-api 가 아니라 agent 다.
--
-- ③ **이 표는 "프로그램이 낸 전부" 가 아니라 5초마다 찍은 스냅샷이다.** 이것이 가장 중요하다.
--    `internal/report/reporter.go:25` — *"Progress offers the latest progress of one command.
--    It is best effort: superseded or undeliverable progress is dropped, never queued."*
--    agent 가 명령당 **마지막 것 하나만** 슬롯에 들고 5초(`DefaultProgressInterval`)마다 보낸다.
--    실측: 백업 257초에 51건 = 정확히 5.0초/건. 그래서 같은 초에 벤더가 낸 여러 줄은
--    **agent 안에서 덮어써지고 전선을 건너오지 않는다.**
--
--    그리고 **진행률은 outbox 에 넣지 않는다**(계약 §5.2) — 재시도가 없어 네트워크가 끊기면
--    그 배치는 사라진다. 계약이 이 경우를 미리 경고해 두었다:
--    *"단계 이력을 저장에 쓰려면 놓친 구간이 생긴다는 전제로 써야 한다."*
--
-- **그래서 이 표로 "무슨 일이 있었나" 에 답하면 안 된다.** 빠진 줄을 결함으로 읽게 된다.
-- 빠짐 없는 기록은 `work/<command_id>/stdout.log` 전문뿐이고, 그것을 서버로 올리는 경로
-- `POST /report/v1/jobs/{command_id}/output` 은 계약에만 있고 미구현이다.
--
-- 이 표가 맞게 답하는 질문은 하나다 — **"지금 무엇을 하는 중인가."** 사람이 보는 화면에
-- 5초 granularity 는 충분하고, 벤더가 전송 중에는 문장을 아예 내지 않으므로(09-30 실측:
-- 4분 5초 동안 `log` 줄 없음) 그 구간에서 놓칠 것이 없다.
--
-- `tRaw` 는 남긴다. 담는 것은 **전선을 건너온 일곱 필드**이고 그것만으로도 값이 있다 —
-- `request` 를 보존하고, 나중에 계약에 필드가 늘면 DDL 없이 받는다.
--
-- 되돌리기:
--   ALTER TABLE `migration_progress_log`
--     ADD COLUMN `sEvent` VARCHAR(24) DEFAULT NULL AFTER `dtAt`;
-- ---------------------------------------------------------------------------

ALTER TABLE `migration_progress_log`
  DROP COLUMN `sEvent`,
  MODIFY COLUMN `tRaw` LONGTEXT DEFAULT NULL
    COMMENT '보고 항목 전체(JSON) — 전선을 건너온 일곱 필드뿐이다. 벤더의 summary 숫자는 안 온다',
  MODIFY COLUMN `sMessage` VARCHAR(512) DEFAULT NULL
    COMMENT '프로그램이 낸 문장. 5초마다 찍히므로 그 사이 줄은 agent 안에서 덮어써져 안 온다',
  COMMENT='진행률 보고 이력 — **5초 스냅샷이고 빠진 구간이 있을 수 있다**(agent 가 최신만 보내고 outbox 를 쓰지 않는다). "지금 무엇을 하는 중인가" 에만 쓴다. 빠짐 없는 기록은 work/<command_id>/stdout.log 전문이고 업로드 경로는 미구현이다';
