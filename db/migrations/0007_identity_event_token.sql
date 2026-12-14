-- rest-api — 등록 이력에 토큰 식별자 (cloud_dr_manager). 2026-09-28
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'vm_identity_event'
--     AND column_name = 'nTokenID'
--
-- (위 주석은 scripts/first_run.sh 의 migrate 단계가 읽는 판정식이다. 이 파일은 표를 만들지
--  않아 "첫 CREATE TABLE" 로는 적용 여부를 알 수 없으므로 자기 판정을 들고 있다.)
--
-- 왜 필요한가 — enroll 토큰 사전 배포를 없애고 설치 성공 시
-- 자동으로 VM별 토큰을 발급한 뒤, **관리자가 토큰별 로그로 사후 확인**한다. 관문이 사라진
-- 자리를 조회가 대신하므로 이력이 어느 토큰의 것인지 가려져야 한다.
--
-- 지금은 `sTokenKind` 뿐이다 — 'vm'·'enroll' 같은 **종류 문자열**이고 토큰 식별자가 아니다.
-- 그래서 "어떤 종류가 등록했나" 는 답하지만 "이 토큰이 무슨 일을 했나" 는 답하지 못한다.
--
-- `sVMID` 로 이어 붙이면 되지 않는가 — 안 된다. `issueVmToken()` 이 등록 성공마다 그 VM 의
-- 유효 vm 토큰을 전부 폐기하고 새로 낸다("한 VM 에 유효 토큰 하나"). 그래서 한 VM 에 폐기된
-- 토큰이 여러 개 쌓이고, sVMID 조인은 그것들을 한 덩어리로 만든다.
--
-- **얼마나 쌓이는가 — 부팅마다가 아니다.** agent 는 state/vm.json 에 유효한 vm_id 가 있으면
-- 등록을 건너뛴다(mig_agent/internal/identity/manager.go `acquire()` ①). 재등록은 셋뿐이다:
-- vm.json 이 없다(첫 설치 또는 복원본 방어로 state 격리 직후) · identity_mismatch ·
-- token_rejected. 그래서 한 VM 에 토큰이 여러 개 보이면 그것은 정상이 아니라 **재등록이
-- 반복되고 있다는 신호**이고, 조회 화면에서 그렇게 읽혀야 한다.
--
-- FK 를 걸지 않는다: 토큰 행은 지우지 않고 `dtRevokedAt` 만 박는 설계라 참조가 끊길 일이
-- 없지만, 이력은 **토큰이 어떤 이유로 사라져도 남아야** 하는 기록이다. 감사 기록이 참조
-- 무결성 때문에 막히면 안 된다.
--
-- NULL 을 허용한다: 이 칼럼이 생기기 전의 기존 행과, **무인증 등록**(토큰 없이 들어오는
-- 첫 등록 — 위 방침의 핵심)이 둘 다 토큰 없는 이력이다. NULL 은 "토큰이 없었다" 다.
--
-- 되돌리기:
--   ALTER TABLE `vm_identity_event` DROP KEY `idx_vm_identity_event_token`,
--     DROP COLUMN `nTokenID`;
-- ---------------------------------------------------------------------------

ALTER TABLE `vm_identity_event`
  ADD COLUMN `nTokenID` BIGINT DEFAULT NULL
    COMMENT 'api_token.nID. NULL = 토큰 없이 들어온 등록(무인증 첫 등록 또는 칼럼 신설 이전 행)'
    AFTER `sTokenKind`,
  ADD KEY `idx_vm_identity_event_token` (`nTokenID`, `nID`);
