-- rest-api — `migration_progress_log` 의 칼럼·표 COMMENT 를 지금 사실로 맞춘다. 2026-10-02
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'migration_progress_log'
--     AND column_name = 'sEvent' AND column_comment LIKE '%stderr%'
--
-- **DDL 만 고친다. 칼럼도 타입도 인덱스도 그대로다.** 이 파일이 하는 일은 COMMENT 넷을
-- 사실로 되돌리는 것뿐이다. 그런 파일을 따로 두는 이유는 이 저장소에서 **거짓 COMMENT 가
-- 실제로 사람을 헤매게 했기 때문**이다 — `0013` 자체가 `0012` 의 거짓 주석을 고치려고
-- 생긴 파일이고, `0011` 은 `dtReadyAt` COMMENT 의 의미 어긋남을 고친 파일이다. 세 번째다.
--
-- 방침(2026-10-02): **`sEvent` 를 네 값으로 유지하고 COMMENT 만 정정한다.**
-- 별도 `sStream`(`stdout|stderr`) 칼럼으로 쪼개는 길도 있었으나,
-- 지금 돌아가는 것을 멈출 이유가 없고 쪼개는 값어치가 아직 드러나지 않았다. 되돌릴 여지는
-- 남아 있다 — rest-api 쪽 작업은 파싱 한 줄·조회 필터 하나·응답 필드 하나로 작다고 했다.
--
-- 고치는 넷과 각각 무엇이 거짓이었나
--
-- ① 표 COMMENT — **두 군데가 틀렸다.**
--    `0014` 가 *"agent 가 원문을 그대로 싣고 모든 줄을 배치로 보내므로 덮어쓰기로 인한
--    유실은 없다"* 로 적었는데, **그 변경은 아직 agent 에 안 들어갔다**(agent 쪽 몫,
--    `Event` 에 `Raw` 추가 등 네 자리). 그리고 들어온 뒤에도 **유실은 남는다** —
--    진행률 큐를 **메모리에 상한을 두고** 내구 outbox 에 넣지 않기로 했으므로
--    넘치거나 네트워크가 끊긴 배치는 그대로 사라진다. 또 *"stderr 전문은 여기 없다"* 도
--    이제 거짓이다 — rest-api 가 stderr 줄을 이 표에 `sEvent = 'stderr'` 로 넣는다.
--
-- ② `sEvent` — `log | monit | summary` 세 값만 적고 있었다. **`stderr` 가 더 온다.**
--    그 값은 `tRaw` 의 `event` 가 아니라 **받는 쪽이 붙인다** — stderr 는 JSON 이 아니라
--    벤더 `event` 가 없다. 이 구분을 COMMENT 가 들고 있어야 한다.
--
-- ③ `sMessage` — `0013` 이 *"5초마다 찍히므로 그 사이 줄은 agent 안에서 덮어써져 안 온다"*
--    로 적었다. **이제 그 경로가 아니다.** rest-api 가 `tRaw` 를 파싱해 넣는다. 그리고
--    **`sMessage` 는 agent 가 보정한 사본이 아니다** — `Store.Set` 의 이어받기(빈 문장에
--    앞 줄 문장 채우기)·클램프를 받지 않은 원문 값이다. 그 보정은 `migration_command` 의
--    "지금 무엇을 하는 중인가" 한 칸에만 필요하고, 이력에 그 값을 적으면 같은 문장이
--    수십 행에 복제된다.
--
-- ④ `sPhase` — *"보고의 phase"* 였는데 이제 `tRaw` 에서 뽑는다. 키 우선순위가 있고
--    **그 순서를 agent 와 같게 맞춰야 한다**(`phase`→`stage`→`step`→`state`→
--    `process_name`→`backup_name`) — 두 쪽이 다른 키를 고르면 화면과 이력이 갈라진다.
--    ③과 같은 이유로 보정 전 값이다.
--
-- **행이 아예 안 생기는 조건도 적어 둔다** — `progresslog.ts:158` 의
-- `if (!stderr && !input.raw) return;` 때문에 **원문이 없으면 행을 남기지 않는다.**
-- 처음에는 `tRaw IS NULL` 행을 일부러 쌓게 해 뒀다가 되돌린 것이다(설계 결함이었다):
-- 화면(`scripts/migrate_watch.sh`)은 **이력 표에 행이 있으면
-- `migration_command` 폴백을 버리기 때문에**, 그 행들이 보정된 사본을 사실로 보이게 했다.
-- **채울 수 없으면 비워 두는 쪽이 맞다** — 폴백이 더 정확한 쪽이었는데 꺼지는 것이 더 나쁘다.
--
-- 되돌리기: 아래 COMMENT 문안을 `0013`·`0014` 의 것으로 되돌린다(칼럼 구조는 안 바뀐다).
-- ---------------------------------------------------------------------------

ALTER TABLE `migration_progress_log`
  MODIFY COLUMN `sEvent` VARCHAR(24) DEFAULT NULL
    COMMENT '줄의 종류 — log | monit | summary 는 tRaw 의 event 그대로, stderr 는 받는 쪽이 붙인다(stderr 는 JSON 이 아니라 벤더 event 가 없다)',
  MODIFY COLUMN `sPhase` VARCHAR(64) DEFAULT NULL
    COMMENT 'tRaw 에서 뽑은 단계. 키 순서는 agent 와 같게 — phase→stage→step→state→process_name→backup_name. agent 의 이어받기 보정을 받지 않은 값이다',
  MODIFY COLUMN `sMessage` VARCHAR(512) DEFAULT NULL
    COMMENT 'tRaw 에서 뽑은 문장. agent 의 이어받기(빈 문장에 앞 줄 채우기)·클램프를 받지 않은 원문 값이다 — 그 보정본은 migration_command 쪽에만 있다',
  COMMENT='진행률 보고 이력. **표본이다 — 빠진 줄은 결함이 아니다.** 진행률 경로는 outbox 를 쓰지 않고(계약 §5.2) agent 쪽 큐도 메모리 상한이라, 넘치거나 네트워크가 끊긴 배치는 재시도 없이 사라진다. 다섯 값(sEvent·sJobName·sPhase·nPercent·sMessage)은 전부 tRaw 를 파싱해 넣고, 원문이 없으면 행을 남기지 않는다(stderr 는 예외 — 평문이라 파싱할 것이 없다). stdout 전문은 여기 없다 — 그것은 미구현 업로드 경로다';
