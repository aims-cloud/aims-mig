-- root·rest-api — vm_prov_run 에 실행 주체 `sInitiatedBy` 추가: reaper발 destroy 와 사람 호출을 구분. 2026-12-07
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'vm_prov_run'
--     AND column_name = 'sInitiatedBy'
--
-- ---------------------------------------------------------------------------
-- 왜. `sOp='destroy'` 만으로는 자동 보상(reaper)발과 사람 호출(stop cleanup · DELETE
-- /migrations/:id)을 가를 수 없어, 자동 자원 회수가 실제로 돌았는지 **소급 집계가
-- 불가능**했다. 발행 주체를 행에 박아 **첫 건부터 기록이 완전**해지게 한다. 채우는
-- 쪽은 `api/src/migrate/provrecord.ts`(rest-api): reaper 경로 → 'reaper',
-- stop(cleanup) · DELETE · create → 'user'.
--
-- 기존 행은 전부 'user' 로 백필한다 — 이 변경 전 reaper 는 destroy 를 성공시킨 적이
-- 없으므로(`api/src/migrate/reaper.ts` 머리말 · `migration_target.bProvPending` 0건 실측)
-- 과거 destroy 는 모두 사람 호출이다.

ALTER TABLE vm_prov_run
  ADD COLUMN sInitiatedBy varchar(16) DEFAULT NULL
  COMMENT '이 실행을 띄운 주체 (user: stop(cleanup)·DELETE /migrations/:id, reaper: 고아 자원 보상)'
  AFTER sOp;

UPDATE vm_prov_run SET sInitiatedBy = 'user' WHERE sInitiatedBy IS NULL;
