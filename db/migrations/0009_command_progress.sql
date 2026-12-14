-- rest-api — 명령 행에 진행률 (cloud_dr_manager). 2026-09-28
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'migration_command'
--     AND column_name = 'nPercent'
--
-- (위 주석은 scripts/first_run.sh 의 migrate 단계가 읽는 판정식이다. 이 파일은 표를 만들지
--  않아 "첫 CREATE TABLE" 로는 적용 여부를 알 수 없으므로 자기 판정을 들고 있다.)
--
-- 왜 필요한가 — **지금 백업 진행률은 버려진다.** 2026-09-28 실측(실제 VM
-- 10.77.0.53): agent 가 벤더 진행률을 55건 수집해 12건을 배치로 보냈고 rest-api 가 요청을
-- 받았는데, 저장된 값이 없었다.
--
-- 경로가 이렇다. `POST /report/v1/jobs/progress` 가 하는 일은
--   UPDATE migration_target SET nPercent = ?, dtUpdatedAt = ? WHERE nID = ?
-- 하나뿐이다. 그런데 **소스 백업 명령은 `nTargetID` 가 NULL** 이다 — 백업은 source VM
-- 하나에 한 번이라 target 행이 없다. 실제 행으로 확인했다: backup.start 6건 전부 NULL,
-- recovery.start 만 nTargetID 를 가진다. 그래서 그 UPDATE 는 아무 행도 건드리지 못한다.
-- `report_dedup` 에 12건이 남지만 그것은 멱등 키일 뿐 진행률 값이 아니다.
--
-- 결과: **백업이 도는 동안 진행 상황을 볼 방법이 DB 어디에도 없다.**
--
-- `nPercent` 를 NULL 허용으로 둔다 — `migration_target.nPercent`(NOT NULL DEFAULT 0) 와
-- 일부러 다르다. "아직 진행률 보고가 없다" 와 "0% 다" 가 구분돼야 한다. 같은 날 겪은
-- 실제 증상이 그것이다 — 백업은 성공하는데 진행률만 0건이라 화면에 **"멈춘
-- 작업"** 으로 보였다. 0 으로 채우면 그 두 상태가 같아 보여 원인을 못 가린다.
--
-- `dtProgressAt` 에 `ON UPDATE CURRENT_TIMESTAMP` 를 걸지 않는다. 이 값은 **진행률이 실제로
-- 도착했을 때만** 움직여야 한다. 다른 칼럼(sStatus·sRunStatus 등)을 고칠 때 같이 갱신되면
-- "언제부터 소식이 없는가" 를 못 세게 되고, 그것이 멈춘 작업 판정의 근거다.
--
-- 범위 CHECK(0~100)를 걸지 않는다. 벤더 프로그램이 범위를 벗어난 값을 낼 때 INSERT 가 터지면
-- 2026-09-28 의 `ambiguous` 와 같은 모양이 된다 — 탐지는 됐는데 기록만 실패해서 정작 보려던
-- 것을 못 본다. 범위는 읽는 쪽에서 판단한다.
--
-- 되돌리기:
--   ALTER TABLE `migration_command`
--     DROP COLUMN `nPercent`, DROP COLUMN `dtProgressAt`;
-- ---------------------------------------------------------------------------

ALTER TABLE `migration_command`
  ADD COLUMN `nPercent` INT DEFAULT NULL
    COMMENT '진행률. NULL = 아직 보고 없음(0% 와 구분한다)'
    AFTER `sRunStatus`,
  ADD COLUMN `dtProgressAt` DATETIME(3) DEFAULT NULL
    COMMENT '진행률이 마지막으로 도착한 시각. ON UPDATE 없음 — 진행률만 이 값을 움직인다'
    AFTER `nPercent`;
