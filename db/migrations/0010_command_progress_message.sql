-- rest-api — 진행률 보고의 phase·message 를 명령 행에 남긴다 (cloud_dr_manager). 2026-09-30
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'migration_command'
--     AND column_name = 'sProgressMessage'
--
-- (위 주석은 scripts/first_run.sh 의 migrate 단계가 읽는 판정식이다. 이 파일은 표를 만들지
--  않아 "첫 CREATE TABLE" 로는 적용 여부를 알 수 없으므로 자기 판정을 들고 있다.)
--
-- 왜 필요한가 — **agent 가 보내고 있는데 저장할 칸이 없어 버린다.**
--
-- 0009 가 `nPercent` 를 살려 "얼마나 됐나" 는 보이게 했다. 그런데 2026-09-30 에 사용자가
-- `scripts/migrate_watch.sh` 화면을 보고 짚은 것은 다른 것이다:
--
--   "백업, 리커버리시 실시간 정보가 안 보임. 이러면 실패해도 왜 실패했는지 알 수 없음"
--
-- 퍼센트만으로는 **정체와 진행을 구분할 수 없다.** 8분 30초짜리 백업이 도는 내내 무엇을
-- 읽고 쓰는지가 안 보인다. 그리고 그 구분을 못 해서 2026-09-30 에 한 시간을 썼다 — 멈춘
-- 백업이 `nPercent` 는 얼어붙은 채 keepalive 로 `dtProgressAt` 만 갱신해 **시각만으로는
-- 영원히 정상으로 보였다.**
--
-- agent 는 이미 보낸다. 진행률 보고 본문에 `phase` 와 `message` 가 실리고
-- `message` 에는 벤더 프로그램이
-- stdout 에 뱉은 문장이 그대로 온다. 실측으로 확인한 예:
--
--   [root] update progress 45% (777.8 MB / 1.69 GB)
--   Recovery image 1/1: /mnt/repository/source/test18/boot.ZLA
--   Archive extraction completed; finalizing recovery
--
-- 전송 주기 5초, 무변화 시 30초 keepalive 다. **받고 있는데 쓸 곳이 없어서 버린다** — 0009
-- 가 고친 것과 같은 부류이고, 값은 오는데 읽는 쪽이 없는 것이다.
--
-- **이력이 아니라 마지막 한 줄만 둔다.** 전문 로그는 VM 안에 있고
-- (`/opt/mig/agent/work/<id>/stdout.log`), 그것을 올리는 경로
-- `POST /report/v1/jobs/{command_id}/output` 은 계약에만 있고 미구현이다. 그것은 별개
-- 기능이므로 여기서 흉내내지 않는다 — 여기 목적은 **"지금 무엇을 하고 있는지"** 한 줄이다.
--
-- 이름을 `sPhase` 가 아니라 `sProgressPhase` 로 둔다. `migration_target.sPhase` 는 **우리가
-- 정하는 업무 단계**(imaging·converting…)이고 이쪽은 **프로그램이 말한 값**이다. 뜻이 달라서
-- 같은 이름을 쓰면 읽는 쪽이 둘을 섞는다 — 그리고 이 값은 우리가 짐작해서 덮으면 안 된다.
--
-- `dtProgressAt` 을 다시 만들지 않는다. 0009 의 그 칼럼이 이 두 값의 시각이기도 하다 —
-- 같은 보고에서 함께 오므로 시각이 둘일 이유가 없다.
--
-- 길이는 `sError` 에 쓰는 자르는 길이(512)와 맞춘다. 넘치면 쓰는 쪽에서 자른다 —
-- INSERT 가 터지는 것보다 잘리는 것이 낫다(2026-09-28 `ambiguous` 와 같은 판단: 탐지는
-- 됐는데 기록만 실패해서 정작 보려던 것을 못 보는 일을 만들지 않는다).
--
-- NULL 허용이다. **"아직 보고가 없다" 와 "빈 문자열을 보냈다" 가 구분돼야 한다** —
-- 0009 가 `nPercent` 를 NULL 로 둔 것과 같은 이유다.
--
-- 되돌리기:
--   ALTER TABLE `migration_command`
--     DROP COLUMN `sProgressPhase`, DROP COLUMN `sProgressMessage`;
-- ---------------------------------------------------------------------------

ALTER TABLE `migration_command`
  ADD COLUMN `sProgressPhase` VARCHAR(64) DEFAULT NULL
    COMMENT '진행률 보고의 phase — 프로그램이 말한 현재 단계. migration_target.sPhase 와 뜻이 다르다'
    AFTER `nPercent`,
  ADD COLUMN `sProgressMessage` VARCHAR(512) DEFAULT NULL
    COMMENT '진행률 보고의 message — 프로그램 stdout 마지막 줄. 이력이 아니라 마지막 하나'
    AFTER `sProgressPhase`;
