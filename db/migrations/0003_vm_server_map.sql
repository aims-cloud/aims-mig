-- rest-api — vm_id ↔ server_basic 연결 (cloud_dr_manager). 2026-09-22
--
-- 왜 이 표가 있는가 — agent 가 보내는 인벤토리(`/report/v1/resources`)를
-- server_basic · server_disk · server_partition · server_network 에 써야 하는데,
-- **그 표들에는 vm_id 를 담을 칼럼이 없다.**
--
-- 왜 server_basic 에 칼럼을 더하지 않는가
--   1. `db/init/10-api-server-schema.sql` 은 **운영 호스트에서 뜬 mysqldump** 다.
--      제품 쪽에서 다시 덤프하면 거기에 끼워 넣은 칼럼은 전부 사라진다
--      (같은 이유로 프로비저닝 테이블도 15-prov-schema.sql 로 분리돼 있다).
--   2. 기존 `sAgentID` 를 재사용하면 레거시 값과 섞인다(client 담당 지적).
--
-- 그래서 연결만 담는 표를 따로 둔다. 제품 표는 건드리지 않는다.
--
-- 적용 (사용자가 직접):
--   set -a && . env/root.env && set +a
--   docker compose exec -T db sh -c "mariadb -u root -p'$DB_ROOT_PASSWORD' cloud_dr_manager" \
--     < db/migrations/0003_vm_server_map.sql
--
-- 되돌리기: DROP TABLE IF EXISTS `vm_server`;

-- ---------------------------------------------------------------------------
-- vm_server: vm_id 하나 = server_basic 행 하나.
--
-- nServerID 에 외래 키를 걸지 않는다 — server_basic 은 int(11)/utf8mb3 인 제품 표이고,
-- 그쪽 생애주기를 이 표가 붙잡으면 제품 쪽 정리가 막힌다(0001 파일과 같은 판단).
-- 대신 고아 행은 인벤토리 수신 때 확인한다.
--
-- dtLastInventoryAt 은 **마지막으로 인벤토리를 받아 적은 시각**이다. agent 는 내용
-- 지문이 바뀔 때만 보내고 변화가 없으면 24시간마다 한 번 보내므로, 이 값이 하루보다
-- 오래 묵어 있으면 그 VM 의 보고가 끊긴 것이다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `vm_server` (
  `sVMID`             VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `nServerID`         INT          NOT NULL COMMENT 'server_basic.nID — FK 없음',
  `sSystemName`       VARCHAR(256) NOT NULL COMMENT 'server_* 자식 표가 함께 쓰는 키',
  `dtLastInventoryAt` DATETIME(3)  DEFAULT NULL,
  `dtCreatedAt`       DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`sVMID`),
  UNIQUE KEY `uk_vm_server_server` (`nServerID`),
  KEY `idx_vm_server_name` (`sSystemName`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
