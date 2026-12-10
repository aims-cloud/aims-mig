-- rest-api — 진행률 이력에 `sEvent`·`sJobName` 을 (되)살린다. 2026-10-02
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'migration_progress_log'
--     AND column_name = 'sJobName'
--
-- 왜 — **방침이 바뀌었다. 파일 업로드가 아니라 agent 가 원문을 그대로 싣는 쪽이다.**
--
-- 0013 에서 `sEvent` 를 뺐다. 이유는 *"진행률 항목에 `event` 가 실리지 않아 영구히 NULL
-- 이다"* 였고, 그 시점에는 맞았다. 그런데 사용자가 **"agent 가 보낼 때 줄이지 말고 그대로
-- 보내면 안 되나"** 로 물었고, 코드를 보니 **그게 훨씬 작은 변경이고 이미 자리가 있다.**
--
--   internal/program/progress.go:22   Raw json.RawMessage `json:"-"`
--   internal/program/progress.go:92   p.Raw = append(json.RawMessage(nil), data...)
--   그 위 주석                        "keeps the raw document for whoever ends up forwarding it"
--
-- **벤더 줄 원문이 이미 줄마다 채워져 있고 전송에서만 제외돼 있다.** 그 주석이 "전달할
-- 사람을 위해 남겨 둔다" 고 용도까지 적어 두었다. 그래서 필요한 것은 `json:"-"` 를 떼고
-- 슬롯 덮어쓰기를 큐로 바꾸는 것뿐이다 —
--
--   본문 형식    `items[]` 배열이라 여러 건을 이미 실을 수 있다
--   받는 쪽      `for (const { item, at } of items)` 로 이미 전부 순회한다
--   배치 상한    REPORT_PROGRESS_BATCH_MAX = 500 (실측 한 실행 210줄이라 여유가 크다)
--
-- 앞서 검토한 파일 업로드(offset 추적·회전 탐지·크기 상한·새 엔드포인트)는
-- **과한 설계였다.** 그 경로는 보류하고(아래) 이쪽으로 간다.
--
-- 그래서 두 칼럼이 **채워질 근거가 생겼다**:
--
--   sEvent     벤더가 log · monit · summary 를 구분해 낸다. 뜻이 다르다 —
--              monit 은 퍼센트를 싣고 문장이 비고, summary 는 문장이 비었는데
--              source_size · backup_size · compression_ratio · elapsed_seconds 를 들고 온다
--   sJobName   벤더 줄의 job_name(`test24`). 사용자가 "구분은 작업 이름 + mq 식별토큰으로
--              하면 된다" 고 한 그 키의 앞쪽이다. 뒤쪽은 이미 있는 nCommandID 다
--
-- **둘 다 `tRaw` 를 서버에서 파싱해 채운다.** agent 에 필드를 하나씩 더하지 않는다 —
-- 원문이 오면 새 필드가 생겨도 DDL 이 필요 없고, 무엇이 왔는지 나중에 셀 수 있다.
--
-- **비어 있으면 진단이다, 함정이 아니다.** 0013 에서 뺀 이유가 "영구히 NULL" 이었으므로
-- 같은 모양을 다시 만들지 않으려고 적어 둔다 — 이 두 칼럼이 비어 있으면 **agent 가 아직
-- 원문(`Raw`)을 싣지 않는 것**이다. 그것이 유일한 원인이고, 확인하는 곳은
-- `internal/report/event.go` 의 진행률 항목이다.
--
-- 표 주석도 고친다. 0013 이 "5초 스냅샷이라 빠진 구간이 있다" 로 적었는데, 원문 전달이
-- 들어오면 **빠지는 원인이 하나로 줄어든다**:
--
--   0013 시점   ① agent 가 명령당 최신 하나만 들고 나머지를 덮어쓴다  ② 진행률은 outbox 미사용
--   원문 전달 뒤 ①이 없어진다. ②만 남는다 — 네트워크가 끊긴 배치는 재시도 없이 사라진다
--
-- ②를 없애려면 **줄과 퍼센트의 재시도 정책을 분리**해야 한다(퍼센트는 최신만 의미가 있어
-- outbox 에 맞지 않지만 줄은 이력이라 맞는다). 그것은 계약 변경이라 아직
-- 정하지 않았다. 파일 업로드(`POST /report/v1/jobs/{command_id}/output`, 미구현)도
-- 보류로 남는다 — `stderr.log` 전문과 agent 가 파싱하지 못한 줄이 필요해질 때의 경로다.
--
-- 되돌리기:
--   ALTER TABLE `migration_progress_log` DROP COLUMN `sEvent`, DROP COLUMN `sJobName`;
-- ---------------------------------------------------------------------------

ALTER TABLE `migration_progress_log`
  ADD COLUMN `sEvent` VARCHAR(24) DEFAULT NULL
    COMMENT 'tRaw 의 event — log | monit | summary. 비어 있으면 agent 가 원문을 아직 안 싣는 것이다'
    AFTER `dtAt`,
  ADD COLUMN `sJobName` VARCHAR(128) DEFAULT NULL
    COMMENT 'tRaw 의 job_name. nCommandID 와 함께 "작업 이름 + MQ 식별자" 로 구분한다'
    AFTER `sEvent`,
  MODIFY COLUMN `tRaw` LONGTEXT DEFAULT NULL
    COMMENT '벤더 줄 원문(JSON) 그대로. sEvent·sJobName·summary 숫자를 여기서 파싱한다',
  COMMENT='진행률 보고 이력. **빠질 수 있는 원인은 하나뿐이다 — 진행률 경로가 outbox 를 쓰지 않아 네트워크가 끊긴 배치가 사라진다**(계약 §5.2). agent 가 원문을 그대로 싣고 모든 줄을 배치로 보내므로 덮어쓰기로 인한 유실은 없다. stderr 전문은 여기 없다 — 그것은 미구현 업로드 경로다';
