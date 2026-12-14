-- rest-api — 명령의 **실행 결과** 칼럼 (cloud_dr_manager). 2026-09-22
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'migration_command'
--     AND column_name = 'sRunStatus'
--
-- (위 주석은 scripts/first_run.sh 의 migrate 단계가 읽는 판정식이다. 이 파일은 표를 만들지
--  않아 "첫 CREATE TABLE" 로는 적용 여부를 알 수 없으므로 자기 판정을 들고 있다.)
--
-- 왜 필요한가 — `migration_command.sStatus` 는 **발행 상태**(enqueuing · enqueued · failed)
-- 이지 실행 결과가 아니다. MQ 가 "전달됨" 까지만 알듯이, 우리도 "보냈다" 까지만 알고 있다.
--
-- 그런데 recovery 를 언제 걸지는 **backup 이 끝났는가**에 달려 있다. 지금은 agent 가 보낸
-- backup complete 가 로그로만 남고 사라져서, 그 조건을 영영 확인할 수 없다.
--
-- recovery 발행 조건 셋:
--   1. backup 이 complete       ← 이 파일이 만드는 자리
--   2. 그 target 이 /report/v1/register 를 마쳤다      (migration_target.dtRegisteredAt)
--   3. 그 target 의 인벤토리를 받았다                  (vm_server.dtLastInventoryAt)
--      — recovery[].recovery_device 가 명시 필드인데 등록만으로는 블록 장치 이름을 모른다
--
-- 3번이 안 차면 recovery 를 걸 수 없고, 그 VM 이 인벤토리 전에 죽으면 **조건이 영영
-- 차지 않는다.** 그래서 대기 상한(`MIG_RECOVERY_WAIT_SEC`)을 두고 넘으면 target 을
-- failed 로 내린다 — 영원히 기다리는 것보다 낫다.

ALTER TABLE `migration_command`
  ADD COLUMN `sRunStatus` VARCHAR(16) DEFAULT NULL
    COMMENT '프로그램 실행 결과: start | complete | fail | interrupt. NULL 이면 아직 보고 없음',
  ADD COLUMN `dtRunStartedAt` DATETIME(3) DEFAULT NULL COMMENT 'agent 가 start 를 보낸 시각',
  ADD COLUMN `dtRunEndedAt`   DATETIME(3) DEFAULT NULL COMMENT 'complete · fail · interrupt 시각',
  ADD KEY `idx_mcmd_run` (`nMigrationID`, `sKind`, `sRunStatus`);

-- 되돌리기:
--   ALTER TABLE `migration_command`
--     DROP KEY `idx_mcmd_run`,
--     DROP COLUMN `dtRunEndedAt`, DROP COLUMN `dtRunStartedAt`, DROP COLUMN `sRunStatus`;
