-- rest-api / 프로비저닝 — OpenStack 비밀번호 인증 칼럼 (cloud_dr_manager). 2026-09-22
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
--   WHERE table_schema = DATABASE() AND table_name = 'cloud_auth_openstack'
--     AND column_name = 'sOS_Password'
--
-- (위 주석은 scripts/first_run.sh 의 migrate 단계가 읽는 판정식이다. 이 파일은 표를 만들지
--  않아 "첫 CREATE TABLE" 로는 적용 여부를 알 수 없으므로 자기 판정을 들고 있다.)
--
-- 왜 필요한가 — 2026-09-22 현장 자격증명을 실물로 확인한 결과다.
--
-- `/root/aims-migration-openrc.sh` 가 주는 것은 **사용자 이름과 비밀번호**다:
--   OS_AUTH_URL · OS_USERNAME · OS_PASSWORD · OS_USER_DOMAIN_NAME
--   OS_PROJECT_ID · OS_PROJECT_NAME · OS_PROJECT_DOMAIN_ID · OS_REGION_NAME · OS_INTERFACE
-- application credential 은 **없다**. 그런데 `cloud_auth_openstack` 에는
-- `sOS_AppCredentialID`/`sOS_AppCredentialSecret` 밖에 없어서 현장 자격증명을 넣을 자리가
-- 아예 없었다. 15-prov-schema.sql 의 주석이 미리 적어 둔 그대로다 —
-- "현장 Keystone 이 발급하지 못하는 것으로 밝혀지면 sOS_AuthType 을 바꾸고 비밀번호 칼럼을
--  추가하게 된다".
--
-- 무엇을 포기하는가(분명히): 비밀번호는 **만료되지 않고**, 그 사용자가 프로젝트에서 가진
-- 모든 역할을 그대로 가진다. application credential 처럼 역할을 좁혀 둘 수 없다. 그래서
-- `sOS_AuthType` 이 기본값 `v3applicationcredential` 그대로이고, 비밀번호를 쓰려면
-- **명시적으로** `v3password` 로 바꿔야 한다. 컨테이너 쪽(`prov/cloud.py`)도 같은 규칙이라,
-- 사고로 비밀번호 인증이 되는 일은 없다.
--
-- 되돌리기:
--   ALTER TABLE `cloud_auth_openstack`
--     DROP COLUMN `sOS_Username`, DROP COLUMN `sOS_Password`,
--     DROP COLUMN `sOS_ProjectID`, DROP COLUMN `sOS_ProjectName`,
--     DROP COLUMN `sOS_UserDomainName`, DROP COLUMN `sOS_ProjectDomainName`,
--     DROP COLUMN `sOS_ProjectDomainID`;

ALTER TABLE `cloud_auth_openstack`
  ADD COLUMN IF NOT EXISTS `sOS_Username` varchar(256) DEFAULT NULL
    COMMENT 'OS_USERNAME. sOS_AuthType=v3password 일 때만 쓴다'
    AFTER `sOS_AppCredentialSecret`,
  ADD COLUMN IF NOT EXISTS `sOS_Password` text DEFAULT NULL
    COMMENT 'OS_PASSWORD, 암호화 상태로 저장(api/src/openstack/secret.ts 통로). 만료가 없다'
    AFTER `sOS_Username`,
  ADD COLUMN IF NOT EXISTS `sOS_ProjectID` varchar(256) DEFAULT NULL
    COMMENT 'OS_PROJECT_ID. 이름보다 모호하지 않아 이쪽을 먼저 쓴다'
    AFTER `sOS_Password`,
  ADD COLUMN IF NOT EXISTS `sOS_ProjectName` varchar(256) DEFAULT NULL
    COMMENT 'OS_PROJECT_NAME. 이름은 도메인 안에서만 유일하므로 ProjectDomain 과 함께 쓴다'
    AFTER `sOS_ProjectID`,
  ADD COLUMN IF NOT EXISTS `sOS_UserDomainName` varchar(256) DEFAULT NULL
    COMMENT 'OS_USER_DOMAIN_NAME. 도메인이 틀리면 같은 이름의 다른 사용자로 인증된다'
    AFTER `sOS_ProjectName`,
  ADD COLUMN IF NOT EXISTS `sOS_ProjectDomainName` varchar(256) DEFAULT NULL
    COMMENT 'OS_PROJECT_DOMAIN_NAME'
    AFTER `sOS_UserDomainName`,
  ADD COLUMN IF NOT EXISTS `sOS_ProjectDomainID` varchar(256) DEFAULT NULL
    COMMENT 'OS_PROJECT_DOMAIN_ID. 현장 openrc 는 이쪽(default)을 준다'
    AFTER `sOS_ProjectDomainName`;
