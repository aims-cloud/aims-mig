-- rest-api — 발행한 명령의 기록 (cloud_dr_manager). 2026-09-22
--
-- 왜 이 표가 필요한가 — 두 가지 다 이것 없이는 불가능하다.
--
--   1. **멱등.** MQ 는 중복을 거르지 않는다. 같은 내용을 두 번 POST 하면 명령이 두 개
--      생긴다(MQ_COMMAND_API.md §3: "rest-api 가 (request, vm, kind) 로 중복을 거르는 것이
--      계약이다"). 그런데 `mig_manager.vm_command` 의 UNIQUE 는 `(sVMID,nSeq)` 와
--      `sMessageID` 뿐이고 둘 다 **MQ 가 정하는 값**이라 발행자가 멱등 키로 쓸 수 없다.
--      그래서 rest-api 가 자기 DB 에 `(request, vm, kind)` UNIQUE 를 들고 있어야 한다.
--
--   2. **command_id → target 역매핑.** agent 의 완료 보고는
--      `POST /report/v1/jobs/{command_id}/events` 로 온다. 지금 수신부는 `command_id` 를
--      버리고 `WHERE sVMID = ?` 로 target 을 찾는데, **한 VM 에 backup 과 recovery 두 명령이
--      오가면 어느 쪽 완료인지 구분할 수 없다.** 이 표가 있으면 `WHERE nCommandID = ?` 로
--      정확히 집을 수 있다. MQ 의 delivered/dead 보고를 붙일 자리도 같다.
--
-- 적용 (사용자가 직접 하지 않아도 된다):
--   scripts/first_run.sh --only migrate
-- 손으로 하려면:
--   set -a && . env/root.env && set +a
--   docker compose exec -T db sh -c "mariadb -u root -p'$DB_ROOT_PASSWORD' cloud_dr_manager" \
--     < db/migrations/0004_migration_command.sql
--
-- 되돌리기: DROP TABLE IF EXISTS `migration_command`;
--
-- 규약은 0001_rest_api_schema.sql 과 같다 (nID BIGINT PK, n/s/b/dt/t 접두어, InnoDB,
-- utf8mb4, dt* 는 전부 UTC DATETIME(3), 식별자·해시는 ascii_bin).
-- `sVMID`·`sRequestID`·`sKind` 의 타입·charset·collation 은 `mig_manager.vm_command` 와
-- 같아야 한다 — 두 DB 를 오가는 값이다.

-- ---------------------------------------------------------------------------
-- migration_command: rest-api 가 MQ 에 넣은 명령 1건 = 이 표 1행.
--
-- **행을 먼저 만들고 그다음 POST 한다(claim-then-send).** 순서가 중요하다.
-- 반대로 하면(POST 먼저) 사이에서 죽었을 때 MQ 에는 명령이 있고 우리 기록은 없어,
-- 그 VM 이 무엇을 하는지 아무도 모르는 상태가 된다. 회복할 방법도 없다.
--
-- 그래서 상태가 셋이다.
--   enqueuing : 행은 만들었고 POST 결과를 모른다. **죽으면 여기 남는다.**
--   enqueued  : POST 201 을 받아 nCommandID·nSeq 를 채웠다. 정상 종착점.
--   failed    : POST 가 4xx 로 거절됐다(우리 잘못이라 그대로 재시도할 것이 아니다).
--
-- `enqueuing` 으로 남은 행은 **MQ 에 물어 맞춘다** — `GET /api/v1/commands?request=&vm=`
-- 로 같은 kind 의 명령이 이미 있는지 보고, 있으면 그 command_id 를 채워 `enqueued` 로,
-- 없으면 다시 POST 한다. MQ 가 중복을 거르지 않으므로 이 대조 없이 재시도하면 명령이
-- 두 개 생긴다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `migration_command` (
  `nID`           BIGINT       NOT NULL AUTO_INCREMENT,
  `nMigrationID`  BIGINT       NOT NULL COMMENT 'migration.nID',
  `nTargetID`     BIGINT       DEFAULT NULL COMMENT 'migration_target.nID. recovery 는 target 단위, backup 은 NULL(원본 VM 단위)',
  `sRequestID`    VARCHAR(64)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL COMMENT 'migration.sRequestID = MQ 의 request',
  `sVMID`         VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL COMMENT '명령 대상 VM. backup 은 원본, recovery 는 새로 만든 VM',
  `sKind`         VARCHAR(32)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL COMMENT 'MQ 의 kind. 허용 목록은 rest-api 정책이고 VM 의 programs.conf 와 바이트 단위로 같아야 한다',
  `nCommandID`    BIGINT       DEFAULT NULL COMMENT 'vm_command.nID. 정수다(UUID 아님). POST 201 후 채운다',
  `nSeq`          BIGINT       DEFAULT NULL COMMENT 'vm_command.nSeq. MQ 가 VM 단위로 할당한다',
  `sStatus`       VARCHAR(16)  NOT NULL COMMENT 'enqueuing | enqueued | failed',
  `sError`        VARCHAR(512) DEFAULT NULL COMMENT '마스킹된 실패 사유',
  `tPayload`      LONGTEXT     DEFAULT NULL COMMENT '보낸 payload 사본(JSON). 무엇을 시켰는지 나중에 대조하려면 필요하다',
  `dtCreatedAt`   DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtEnqueuedAt`  DATETIME(3)  DEFAULT NULL COMMENT 'POST 201 을 받은 시각',
  PRIMARY KEY (`nID`),
  -- 멱등 키. 계약이 정한 조합 그대로다(MQ_COMMAND_API.md §3).
  UNIQUE KEY `uk_mcmd_request_vm_kind` (`sRequestID`, `sVMID`, `sKind`),
  -- 역매핑. NULL 은 UNIQUE 에서 중복으로 보지 않으므로 enqueuing 행이 여러 개여도 된다.
  UNIQUE KEY `uk_mcmd_command` (`nCommandID`),
  KEY `idx_mcmd_migration` (`nMigrationID`),
  KEY `idx_mcmd_target` (`nTargetID`),
  -- enqueuing 으로 남은 것을 찾아 맞추는 용도
  KEY `idx_mcmd_status` (`sStatus`, `dtCreatedAt`),
  CONSTRAINT `chk_mcmd_status`  CHECK (`sStatus` IN ('enqueuing','enqueued','failed')),
  -- MQ 의 CHECK 와 같은 형식이다. 여기서 먼저 걸러야 MQ 가 400 을 주기 전에 알 수 있다.
  CONSTRAINT `chk_mcmd_kind`    CHECK (`sKind`      REGEXP '^[a-z][a-z0-9_.-]{0,31}$'),
  CONSTRAINT `chk_mcmd_request` CHECK (`sRequestID` REGEXP '^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$'),
  CONSTRAINT `chk_mcmd_vm`      CHECK (`sVMID`      REGEXP '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- 기존 표에 외래 키를 걸지 않는다 — 0001 파일과 같은 판단이다. migration 이 지워질 때
-- 이 행이 붙잡으면 정리가 막히고, 명령 기록은 migration 보다 오래 남아도 해롭지 않다.
