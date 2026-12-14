-- rest-api schema (cloud_dr_manager) — 2026-09-21
--
-- 왜 필요한가: 기존 cloud_dr_manager 56 테이블에는 (1) 마이그레이션 실행을 묶는
-- 최상위 단위, (2) 해시로 저장되는 API 토큰, (3) VM 보고의 멱등 판정 자리가 없다.
-- 이 파일이 그 넷을 더한다. 기존 테이블은 건드리지 않는다.
--
-- 적용:
--   scripts/first_run.sh --only migrate        # db/migrations/*.sql 을 이름 순서로 적용
--
-- 손으로 하려면 (MARIADB_ROOT_PASSWORD 는 컨테이너 안에만 있는 이름이라 호스트 셸에서
-- 쓰면 빈 값으로 펼쳐져 인증이 실패한다 — 호스트에서는 env/root.env 의 DB_ROOT_PASSWORD 다):
--   set -a && . env/root.env && set +a
--   docker compose exec -T db sh -c "mariadb -u root -p'$DB_ROOT_PASSWORD' cloud_dr_manager" \
--     < db/migrations/0001_rest_api_schema.sql
--
-- 되돌리기: 파일 맨 아래 주석의 DROP 문 참고.
--
-- 규약 (mq/new_agent/mq_server/mig_mq_server/migrations/0001_mig_schema.sql 과 동일):
--   nID BIGINT PK, s=string, n=integer, b=TINYINT(1), dt=time, t=TEXT/JSON.
--   InnoDB, utf8mb4. dt* 는 전부 UTC (DATETIME(3), 커넥션 풀이 time_zone='+00:00').
--   식별자·해시·불투명 id 는 ascii_bin (대소문자 구분, 바이트 비교).
--   sVMID 는 mig_manager.vm_command.sVMID 와 같은 타입·charset·collation 이어야 한다
--   (두 DB 를 오가는 값이다 — VARCHAR(128) ascii_bin).
--
-- 기존 cloud_dr_manager 테이블(server_basic.nID 등)에는 외래 키를 걸지 않는다.
-- 그쪽은 int(11) / utf8mb3 라 타입이 다르고, 레거시 테이블의 생애주기를 이 테이블이
-- 붙잡으면 정리가 어려워진다. 참조는 id 값만 들고 주석으로 남긴다.
--
-- 네 테이블: migration, migration_target, api_token, report_dedup

-- ---------------------------------------------------------------------------
-- migration: 외부 요청 1건 = 이 표의 1행. 마이그레이션 실행 단위.
--
-- 그 안에서 backup ×1 + 프로비저닝 ×N + recovery ×N 으로 갈라지고, target 쪽은
-- migration_target 이 받는다. 작업 "정의" 를 저장하는 표가 아니다 — 예약/정기 백업을
-- 이번 범위에서 뺐으므로(결정 ①) 실행만 남는다.
--
-- sIdempotencyKey: POST /migrations 의 Idempotency-Key 헤더. 같은 키로 다시 부르면
-- 새 행을 만들지 않고 이 행의 결과를 그대로 돌려준다(결정 ⑤). 재개는 별도
-- POST /migrations/{id}/retry 다.
--
-- tRequest: 원 요청 전문. retry 가 원래 사양대로 다시 돌리려면 필요하고, 정책이
-- 바뀐 뒤에도 "무엇을 요청받았는지" 가 남아야 한다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `migration` (
  `nID`              BIGINT       NOT NULL AUTO_INCREMENT,
  `sRequestID`       VARCHAR(64)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL
                                  COMMENT 'MQ 의 POST /api/v1/commands 에 싣는 request 와 같은 값',
  `sIdempotencyKey`  VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sStatus`          VARCHAR(16)  NOT NULL DEFAULT 'preparing',
  `sPhase`           VARCHAR(16)  NOT NULL DEFAULT 'deploy'
                                  COMMENT '대표 단계 = target 중 가장 뒤처진 것',
  `nSourceServerID`  INT          DEFAULT NULL COMMENT 'server_basic.nID — FK 없음',
  `sSourceVMID`      VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin DEFAULT NULL,
  `nRepositoryID`    INT          DEFAULT NULL COMMENT 'center_repository.nID — FK 없음',
  `nBackupID`        INT          DEFAULT NULL COMMENT 'active_backup.nID — FK 없음',
  `sPlatform`        VARCHAR(64)  DEFAULT NULL COMMENT '대상 플랫폼 (GET /platforms 의 값)',
  `nCloudAuthID`     BIGINT       DEFAULT NULL COMMENT 'cloud_auth_openstack.nID — FK 없음',
  `nTargetCount`     INT          NOT NULL DEFAULT 0,
  `tRequest`         LONGTEXT     DEFAULT NULL COMMENT 'JSON. 원 요청 전문',
  `sError`           VARCHAR(512) DEFAULT NULL,
  `dtStartedAt`      DATETIME(3)  DEFAULT NULL,
  `dtEndedAt`        DATETIME(3)  DEFAULT NULL,
  `sCreatedBy`       VARCHAR(128) DEFAULT NULL COMMENT 'api_token.sName',
  `dtCreatedAt`      DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtUpdatedAt`      DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_migration_request`     (`sRequestID`),
  UNIQUE KEY `uk_migration_idempotency` (`sIdempotencyKey`),
  KEY `idx_migration_status`  (`sStatus`, `nID`),
  KEY `idx_migration_created` (`dtCreatedAt`),
  CONSTRAINT `chk_migration_status` CHECK (`sStatus` IN
    ('preparing','running','stopping','stopped','completed','failed')),
  CONSTRAINT `chk_migration_phase` CHECK (`sPhase` IN
    ('deploy','imaging','preparing_vm','converting','done')),
  CONSTRAINT `chk_migration_request` CHECK (`sRequestID` REGEXP '^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$')
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- migration_target: 만들어질(또는 만들어진) VM 한 대 = 1행.
--
-- nSeq 는 tofu-prov 컨테이너 이름 prov-<요청 id 앞 8자>-<순번 2자리> 의 순번이고,
-- sStateDir 은 그 컨테이너에 마운트한 /state 의 호스트 경로다. 이 둘이 있어야
-- 나중에 destroy 를 같은 state 로 다시 돌릴 수 있다.
--
-- bProvPending: tofu-prov 가 apply 전에 남기는 pending marker 를 rest-api 가 옮겨 적은
-- 것. 컨테이너가 apply 도중 죽어 result.json 이 없어도 이 값이 1이면 "VM 이 있을 수
-- 있다 → destroy 를 돌려라" 를 뜻한다. 보상 주체가 rest-api 밖에 없다(설계서 §6.1).
-- 이 컬럼을 보고 쓸어 주는 코드가 없으면 과금되는 VM 이 조용히 남는다.
--
-- sVMID 는 agent 가 /report/v1/register 로 등록을 마친 뒤에야 채워진다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `migration_target` (
  `nID`            BIGINT       NOT NULL AUTO_INCREMENT,
  `nMigrationID`   BIGINT       NOT NULL,
  `nSeq`           INT          NOT NULL COMMENT 'prov-<요청8>-<순번2> 의 순번',
  `sVMID`          VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin DEFAULT NULL
                                COMMENT '등록 후 확정. vm_command.sVMID 와 같은 타입',
  `sStatus`        VARCHAR(20)  NOT NULL DEFAULT 'pending',
  `sPhase`         VARCHAR(16)  NOT NULL DEFAULT 'preparing_vm',
  `nPercent`       INT          NOT NULL DEFAULT 0,
  `sStateDir`      VARCHAR(512) DEFAULT NULL COMMENT 'tofu-prov /state 의 호스트 경로',
  `bProvPending`   TINYINT(1)   NOT NULL DEFAULT 0 COMMENT '1 = destroy 보상 대상',
  `nProvExitCode`  INT          DEFAULT NULL COMMENT '재시도는 4·6 만',
  `sCloudVMID`     VARCHAR(128) DEFAULT NULL COMMENT '클라우드가 준 인스턴스 id',
  `sCloudIP`       VARCHAR(64)  DEFAULT NULL,
  `nRecoveryID`    INT          DEFAULT NULL COMMENT 'active_recovery.nID — FK 없음',
  `sError`         VARCHAR(512) DEFAULT NULL,
  `dtProvisionedAt` DATETIME(3) DEFAULT NULL,
  `dtRegisteredAt`  DATETIME(3) DEFAULT NULL,
  `dtReadyAt`       DATETIME(3) DEFAULT NULL COMMENT '/report/v1/ready 수신 시각',
  `dtCreatedAt`    DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtUpdatedAt`    DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_target_migration_seq` (`nMigrationID`, `nSeq`),
  UNIQUE KEY `uk_target_vmid`          (`sVMID`),
  KEY `idx_target_status`  (`sStatus`, `nID`),
  KEY `idx_target_pending` (`bProvPending`, `nID`),
  CONSTRAINT `fk_target_migration` FOREIGN KEY (`nMigrationID`) REFERENCES `migration` (`nID`)
    ON DELETE CASCADE ON UPDATE RESTRICT,
  CONSTRAINT `chk_target_status` CHECK (`sStatus` IN
    ('pending','provisioning','provisioned','registered','recovering','rebooting','completed','failed')),
  CONSTRAINT `chk_target_phase` CHECK (`sPhase` IN
    ('preparing_vm','converting','done')),
  CONSTRAINT `chk_target_percent` CHECK (`nPercent` BETWEEN 0 AND 100)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- api_token: 토큰 세 종류를 한 표에서 다룬다.
--
--   user    외부 제어면(/api/v1). 사람·운영 UI 가 쓴다. 권한은 readonly<operator<admin
--   vm      client VM 이 보고면(/report/v1)에 쓰는 것. 등록 응답으로 발급한다
--   enroll  프로비저닝 때 VM 에 심는 1회용 등록 토큰(TOFU_PROV 의 MIG_TOKEN)
--   service MQ 서버가 rest-api 로 전달 보고를 보낼 때 쓰는 것(MIG_RESTAPI_TOKEN)
--
-- 기존 user_token(nID·sToken·sMail·sIssue_Date·sLast_Use_Date)을 쓰지 않는 이유:
-- 토큰을 text 평문으로 들고 있고 권한·만료·폐기 자리가 없다. 그 표는 건드리지 않는다.
--
-- 원문은 저장하지 않는다. sha256 hex 만 두고, 사람이 구분할 수 있게 앞 몇 자만
-- sKeyHint 로 남긴다(MQ 서버 api_key 와 같은 방식).
--
-- bSingleUse: enroll 토큰은 한 번 쓰면 dtUsedAt 이 박히고 다시 쓰이지 않는다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `api_token` (
  `nID`           BIGINT       NOT NULL AUTO_INCREMENT,
  `sName`         VARCHAR(128) NOT NULL,
  `sKind`         VARCHAR(16)  NOT NULL,
  `sKeyHash`      CHAR(64)     CHARACTER SET ascii COLLATE ascii_bin NOT NULL COMMENT 'sha256 hex',
  `sKeyHint`      VARCHAR(16)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sRole`         VARCHAR(16)  DEFAULT NULL COMMENT "kind='user' 일 때만",
  `sVMID`         VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin DEFAULT NULL
                               COMMENT "kind='vm' 일 때 어느 VM 의 토큰인지",
  `nMigrationID`  BIGINT       DEFAULT NULL COMMENT "kind='enroll' 일 때 소속 migration",
  `bSingleUse`    TINYINT(1)   NOT NULL DEFAULT 0,
  `dtUsedAt`      DATETIME(3)  DEFAULT NULL COMMENT '1회용 토큰이 실제로 쓰인 시각',
  `dtExpiresAt`   DATETIME(3)  DEFAULT NULL,
  `dtRevokedAt`   DATETIME(3)  DEFAULT NULL,
  `dtLastUsedAt`  DATETIME(3)  DEFAULT NULL,
  `sCreatedBy`    VARCHAR(128) DEFAULT NULL,
  `dtCreatedAt`   DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtUpdatedAt`   DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_api_token_hash` (`sKeyHash`),
  KEY `idx_api_token_kind` (`sKind`, `dtRevokedAt`),
  KEY `idx_api_token_vm`   (`sVMID`),
  CONSTRAINT `fk_api_token_migration` FOREIGN KEY (`nMigrationID`) REFERENCES `migration` (`nID`)
    ON DELETE SET NULL ON UPDATE RESTRICT,
  CONSTRAINT `chk_api_token_kind` CHECK (`sKind` IN ('user','vm','enroll','service')),
  CONSTRAINT `chk_api_token_role` CHECK (`sRole` IS NULL OR `sRole` IN ('admin','operator','readonly'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- report_dedup: VM 보고의 멱등 판정.
--
-- agent 는 네트워크가 끊기면 outbox 에 쌓았다가 복구 후 재전송하고, 401 로 재등록한
-- 뒤에도 같은 멱등키로 다시 보낸다. 중복이 반드시 생긴다(설계서 §3.3).
--
-- 키는 agent 가 싣는 idempotency_key 를 그대로 쓴다. (vm_id, command_id, event) 로
-- 접으면 안 된다 — progress 는 명령 하나에 수백 번 오므로 첫 1건만 남고 전부 버려진다.
-- 생애주기 이벤트는 <vm_id>:<command_id>:<event> 결정값, 진행률은 거기에 시각을
-- 섞은 매번 다른 값이다. keepalive 도 새 키로 온다(같은 키면 접혀서 신호가 사라진다).
--
-- 계속 쌓이는 표다. 보관 기간을 정해 주기적으로 지운다(설계서 §9.2-10, 미정).
--   DELETE FROM report_dedup WHERE dtReceivedAt < UTC_TIMESTAMP(3) - INTERVAL 7 DAY;
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `report_dedup` (
  `sIdempotencyKey` VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sVMID`           VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `nCommandID`      BIGINT       DEFAULT NULL COMMENT 'vm_command.nID — 정수다. UUID 아님',
  `sEvent`          VARCHAR(32)  NOT NULL,
  `dtReceivedAt`    DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`sIdempotencyKey`),
  KEY `idx_report_dedup_received` (`dtReceivedAt`),
  KEY `idx_report_dedup_vm`       (`sVMID`, `nCommandID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- 되돌리기 (외래 키 때문에 순서가 있다):
--   DROP TABLE IF EXISTS `report_dedup`;
--   DROP TABLE IF EXISTS `api_token`;
--   DROP TABLE IF EXISTS `migration_target`;
--   DROP TABLE IF EXISTS `migration`;
--
-- 아직 이 파일에 없는 것 (tofu-prov 담당과 함께 정해야 한다):
--   cloud_auth_openstack   프로비저닝 자격증명 (§4.1)
--   vm_prov_run            tofu-prov 실행 기록 (§4.2)
--   vm_prov_resource       만들어진 자원 목록 (§4.2)
--   cloud_inventory_openstack  image/flavor UUID 캐시 — /policies/* 가 읽는다 (§4.4)
-- ---------------------------------------------------------------------------
