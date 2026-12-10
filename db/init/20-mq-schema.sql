-- --------------------------------------------------------
-- MQ 서버 DB(`mig_manager`) 생성 — **DB(스키마 이름)만 만든다**
--
-- 테이블은 여기서 만들지 않는다. MQ 서버의 마이그레이션
--   python -m mig_mq_server.migrations.migrate
-- (mq/new_agent/mq_server/mig_mq_server/migrations/0001_mig_schema.sql) 이 만든다.
--
-- 왜 테이블을 만들지 않는가:
--   0001 스키마는 `CREATE TABLE` 에 `IF NOT EXISTS` 가 없다 ("Fresh install only:
--   ... fails loudly instead of silently keeping the v1 definitions", 파일 헤더 주석).
--   그래서 이 파일이 v1 테이블(server_basic, server_module_info, module_info,
--   job_info, job_detail)을 미리 만들어 두면 같은 이름 때문에 마이그레이션이 실패한다.
--
-- 새 설치의 스키마는 `migrate` 로만 만든다.
--   → 이 파일에 있던 v1 테이블 정의 5개를 삭제했다.
-- 2026-09-21 이름 전면 변경: `zconverter_mq_manager` → `mig_manager`
--   (RESTRUCTURE_PLAN_2026-09-21 §2.1·§3). 옛 이름 DB 가 남아 있는 볼륨은
--   그대로 두면 되고, 새 이름 DB 는 볼륨을 새로 만들 때 이 파일이 만든다.
--
-- 파일 이름은 그대로 둔다: docker-entrypoint-initdb.d 는 이름 알파벳 순으로
-- 실행되고, 이 DB 에 GRANT 하는 90-users.sh 가 그 뒤에 와야 한다.
-- --------------------------------------------------------

CREATE DATABASE IF NOT EXISTS `mig_manager`
  CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
