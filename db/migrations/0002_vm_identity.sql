-- rest-api — 등록 VM 의 신원 저장 (cloud_dr_manager). 2026-09-22
--
-- 왜 필요한가 — 2026-09-21 실연결 시험에서 드러났다.
-- 서로 다른 컨테이너 둘이 같은 enroll 토큰으로 등록해 **같은 vm_id 를 받았다.**
-- rest-api 가 등록 때 받는 신원을 어디에도 저장하지 않아 비교할 것이 없었기 때문이다.
--
-- 이것은 중복 등록으로 끝나지 않는다. agent 는 남의 vm_id 로 온 명령을 실행도 ack 도
-- 하지 않지만, **두 VM 이 정말로 같은 vm_id 를 받으면 그 방어가 작동하지 않는다.**
-- 둘 다 자기 명령이라고 믿고, 먼저 long-poll 한 쪽이 가져가 ack 한다. 원 주인은 그
-- 명령을 영영 못 받고 rest-api 화면에는 정상 완료로 보인다. MQ 는 "전달됨" 까지만 알고
-- 누가 받았는지 대조하지 않는다.
--
-- 그리고 이 표는 **복원본을 rest-api 가 독립적으로 잡아내는 유일한 자리**다.
-- agent 쪽 3중 방어는 1·2·3차가 전부 agent 안에 있다. 복원본의 agent 는 자기가
-- 복원본인 줄 모를 수 있다 — 1차 방어(부팅 시 state/ 삭제)가 걸리지 않았으면 저장된
-- 신원을 그대로 들고 와 reason=startup 으로 신고한다. 그 경우를 잡는 것은 여기뿐이다.
--
-- 적용 (사용자가 직접):
--   set -a && . env/root.env && set +a
--   docker compose exec -T db sh -c "mariadb -u root -p'$DB_ROOT_PASSWORD' cloud_dr_manager" \
--     < db/migrations/0002_vm_identity.sql
--
-- 되돌리기: 파일 맨 아래 주석 참고.
--
-- 규약은 0001_rest_api_schema.sql 과 같다 (nID BIGINT PK, s/n/b/dt/t 접두어,
-- InnoDB · utf8mb4, dt* 는 UTC DATETIME(3), 식별자는 ascii_bin).

-- ---------------------------------------------------------------------------
-- vm_identity: vm_id 하나 = 1행. **지금 알고 있는** 신원.
--
-- 갱신 규칙이 핵심이다 — **덮어쓰기가 아니라 "알게 된 값만 갱신"** 이다.
-- skipped 는 같은 VM 이라도 부팅마다 달라진다(메타데이터 서비스가 늦게 뜨면 그 부팅에서만
-- instance_uuid 가 skipped 로 온다). 그때 저장된 값을 지우면 다음 등록에서 비교할 근거가
-- 사라진다. 그러므로 (1) 이번에 skipped 인 항목은 비교에서 빼고, (2) 저장된 값은 지우지
-- 않고, (3) 알게 된 값만 갱신한다. agent 의 identity.json 도 같은 규칙으로 쓴다.
--
-- 그래서 모든 신원 컬럼이 NULL 을 허용한다. NULL 은 "틀렸다" 가 아니라 "아직 모른다" 다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `vm_identity` (
  `sVMID`          VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sInstanceUUID`  VARCHAR(255) DEFAULT NULL COMMENT '클라우드 메타데이터. 복원본은 이것이 새 값이다',
  `sMachineUUID`   VARCHAR(255) DEFAULT NULL COMMENT '/etc/machine-id. 복원본은 source 와 같다',
  `sProductUUID`   VARCHAR(255) DEFAULT NULL COMMENT 'DMI',
  `sHostname`      VARCHAR(255) DEFAULT NULL COMMENT '강한 식별자가 없을 때만 쓰는 약한 단서',
  `sMigRequest`    VARCHAR(64)  CHARACTER SET ascii COLLATE ascii_bin DEFAULT NULL,
  `nMigSeq`        INT          DEFAULT NULL,
  `nRegisterCount` INT          NOT NULL DEFAULT 0,
  `dtFirstSeenAt`  DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtLastSeenAt`   DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`sVMID`),
  KEY `idx_vm_identity_machine`  (`sMachineUUID`),
  KEY `idx_vm_identity_instance` (`sInstanceUUID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- vm_identity_event: 등록 시도 1건 = 1행. 덧붙이기만 한다.
--
-- sVerdict 는 **rest-api 가 스스로 낸 판정**이고, sReason 은 agent 가 보내 온 값이다.
-- 둘을 같은 컬럼에 섞지 않는다 — agent 의 reason 은 참고값일 뿐이고, 복원본의 agent 는
-- 자기 상태를 모를 수 있다. 어긋나는 조합(예: reason=startup 인데 verdict=restored)이
-- 바로 1차 방어가 뚫렸다는 신호다.
--
-- tDiff 는 rest-api 가 계산한 차이, tMismatch 는 agent 가 보낸 차이다. 역시 따로 둔다.
--
-- 판정을 거절(rejected)로 내려도 이 행은 남는다. 남기지 않으면 "왜 그 VM 이 못 붙는가"
-- 를 아무도 알 수 없다.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `vm_identity_event` (
  `nID`            BIGINT       NOT NULL AUTO_INCREMENT,
  `sVMID`          VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sVerdict`       VARCHAR(24)  NOT NULL COMMENT 'rest-api 의 독립 판정',
  `bAccepted`      TINYINT(1)   NOT NULL,
  `sReason`        VARCHAR(32)  DEFAULT NULL COMMENT 'agent 가 보낸 reason (참고값)',
  `sTokenKind`     VARCHAR(16)  DEFAULT NULL,
  `sPreviousVMID`  VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin DEFAULT NULL,
  `tDiff`          LONGTEXT     DEFAULT NULL COMMENT 'JSON. rest-api 가 계산한 차이',
  `tMismatch`      LONGTEXT     DEFAULT NULL COMMENT 'JSON. agent 가 보낸 mismatch',
  `tSkipped`       LONGTEXT     DEFAULT NULL COMMENT 'JSON. 이번에 비교에서 뺀 항목',
  `sHostname`      VARCHAR(255) DEFAULT NULL,
  `dtAt`           DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`nID`),
  KEY `idx_vm_identity_event_vm`      (`sVMID`, `nID`),
  KEY `idx_vm_identity_event_verdict` (`sVerdict`, `dtAt`),
  CONSTRAINT `chk_vm_identity_event_verdict` CHECK (`sVerdict` IN
    ('first_seen','same','restored','disk_clone','token_reuse','weak_conflict','inconclusive'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- 되돌리기:
--   DROP TABLE IF EXISTS `vm_identity_event`;
--   DROP TABLE IF EXISTS `vm_identity`;
--
-- 운영 메모 — 어떤 VM 이 신원 충돌로 못 붙게 됐고 그것이 오판이라고 확인됐으면,
-- 그 vm_id 의 vm_identity 행을 지우면 다음 등록이 "처음 본 VM" 으로 통과한다.
-- vm_identity_event 는 남겨 두는 편이 낫다(왜 막혔는지의 기록이다).
-- ---------------------------------------------------------------------------
