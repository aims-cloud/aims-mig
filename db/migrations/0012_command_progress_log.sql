-- rest-api — 진행률 보고를 **이력으로** 남긴다 (cloud_dr_manager). 2026-10-02
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.tables
--   WHERE table_schema = DATABASE() AND table_name = 'migration_progress_log'
--
-- 왜 필요한가 — **51건이 도착하는데 1건만 남는다.**
--
-- 0010 이 `migration_command.sProgressPhase`·`sProgressMessage` 를 만들 때 **"이력이 아니라
-- 마지막 한 줄만 둔다"** 로 정했다. 그 판단이 틀렸다. 2026-10-02 실측:
--
--   report_dedup 의 진행률 항목   command_id 74(백업) 51건 · 77(복구) 10건
--   migration_command 에 남은 것  각 1건
--
-- 그리고 **마지막 한 줄이 가장 쓸모없는 줄이다.** 벤더가 내는 백업 꼬리 부분이 이렇다:
--
--   [Backup-efi]Starting backup engine.
--   [Backup-efi]Compression requested: true (tar -czpf).
--   [Backup-efi]Finished backup engine.
--   [Backup-efi]Create backup header file.
--   [Backup-efi]End Backup job thread.
--   [Backup-efi]Disconnect network repository.
--   [Backup-efi]umount mount device. /mnt/repository -> 0     ← 마지막. 이것만 남았다
--
-- 순서가 곧 "무슨 일이 있었나" 인데 그 순서를 버리고 끝 한 줄을 남겼다.
--
-- **agent 를 고칠 필요가 없다.** `POST /report/v1/jobs/progress` 는 이미 `items[]` 배치로
-- 받고, 항목마다 `idempotency_key` 가 달라서 `report_dedup` 에 51행이 따로 남아 있다
-- (같은 초의 여러 줄도 구분된다 — 시각 기반 대체키는 계약상 예외 경로다). 받는 쪽이
-- 루프를 돌면서 같은 칼럼을 덮어쓴 것이 전부다. 그래서 **여기에 INSERT 를 더하면 된다.**
--
-- 설계
--
--   `nCommandID` 로 묶는다 — agent 가 보고하는 키이고 `migration_command.nCommandID`,
--   MQ 의 `vm_command.nID` 와 같은 값이다. `migration_command.nID` 가 아니다(그 둘은
--   2 만큼 어긋나 서로 다른 명령을 가리킨다 — 2026-09-30 에 실제로 헷갈린 자리다).
--
--   `sEvent` 를 남긴다. 벤더가 `log`·`monit`·`summary` 를 구분해 내고 뜻이 다르다 —
--   `monit` 은 퍼센트를 싣고 문장이 비어 있으며, `summary` 는 문장이 비어 있지만
--   압축률·소요 시간 같은 숫자를 들고 온다. 지금 그 숫자는 통째로 버려진다.
--
--   `tRaw` 에 항목 전체를 넣는다. `summary` 의 `source_size`·`backup_size`·
--   `compression_ratio`·`elapsed_seconds` 처럼 **지금 칼럼이 없는 값까지 보존**하려는
--   것이다. 새 필드가 생길 때마다 DDL 을 내지 않아도 되고, 무엇이 왔는지 나중에 셀 수
--   있다 — 2026-09-30 에 벤더 출력을 event 별로 센 작업이 그 방식이었다.
--
--   `nPercent` 를 CHECK 로 묶지 않는다. 범위를 벗어난 값이 INSERT 를 터뜨리면 배치
--   한 건 때문에 나머지를 잃는다(0009 와 같은 판단). 읽는 쪽에서 판단한다.
--
--   UNIQUE 를 `sIdempotencyKey` 에 건다. 받는 쪽이 `dedup.claim()` 으로 이미 걸러내지만,
--   그 표의 보관 기간이 짧아지거나 재처리가 생기면 **같은 줄이 두 번 들어간다.** 화면이
--   같은 문장을 두 번 찍으면 운영자가 "두 번 일어난 일" 로 읽는다 — 그쪽이 더 나쁘다.
--
-- 보관 — **이 표는 저절로 줄지 않는다.** 한 실행에 수백 행이 쌓인다(8GB 백업의 벤더
-- stdout 이 210줄이었다). 정리는 `scripts/test_reset.sh` 가 다른 표와 함께 비우고,
-- 운영 보관 정책은 아직 정하지 않았다.
-- client VM 쪽 `work_retention_days = 7` 과 맞추는 것이 후보다.
--
-- 전문 로그와 다르다 — `work/<command_id>/stdout.log`(파일당 64MB·2개 회전)가 벤더 출력
-- 전부이고, 이 표는 **agent 가 보고로 올린 것만** 담는다. 전문을 서버로 올리는 경로
-- `POST /report/v1/jobs/{command_id}/output` 은 계약에만 있고 미구현이다. 이 표는 그것을
-- 대신하지 않는다 — **"지금 무엇을 하는 중인가" 와 "끝난 뒤 뒤진다" 는 다른 일이다.**
--
-- 되돌리기:
--   DROP TABLE `migration_progress_log`;
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS `migration_progress_log` (
  `nID`              BIGINT       NOT NULL AUTO_INCREMENT,
  `nCommandID`       BIGINT       NOT NULL
    COMMENT 'MQ 의 vm_command.nID — migration_command.nCommandID 와 같은 값. nID 가 아니다',
  `nMigrationID`     BIGINT       DEFAULT NULL
    COMMENT '조회 편의. 명령에서 되짚을 수 있지만 화면이 migration 단위로 읽는다',
  `sVMID`            VARCHAR(128) DEFAULT NULL
    COMMENT '보고를 보낸 VM. 백업은 원본, 복구는 대상이라 둘을 가려야 한다',
  `sIdempotencyKey`  VARCHAR(255) NOT NULL
    COMMENT 'agent 가 항목마다 싣는 키. 같은 줄이 두 번 들어가는 것을 막는다',
  `dtAt`             DATETIME(3)  NOT NULL
    COMMENT '프로그램이 그 줄을 낸 시각(보고의 at). 받은 시각이 아니다',
  `sEvent`           VARCHAR(24)  DEFAULT NULL
    COMMENT 'log | monit | summary — 벤더가 구분해 내고 뜻이 다르다',
  `sPhase`           VARCHAR(64)  DEFAULT NULL
    COMMENT '보고의 phase. 벤더가 backup_name 을 거기 싣는다(root·boot·efi)',
  `nPercent`         INT          DEFAULT NULL
    COMMENT 'NULL = 그 줄에 퍼센트가 없다. 범위 CHECK 를 걸지 않는다 — 읽는 쪽이 본다',
  `sMessage`         VARCHAR(512) DEFAULT NULL
    COMMENT '프로그램이 낸 문장. monit·summary 는 비어 있는 것이 정상이다',
  `tRaw`             LONGTEXT     DEFAULT NULL
    COMMENT '보고 항목 전체(JSON). summary 의 압축률·소요 시간처럼 칼럼이 없는 값을 보존한다',
  `dtReceivedAt`     DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3)
    COMMENT '서버가 받은 시각. dtAt 과 벌어지면 배치가 밀린 것이다',
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uq_progress_log_idem` (`sIdempotencyKey`),
  KEY `idx_progress_log_cmd` (`nCommandID`, `dtAt`),
  KEY `idx_progress_log_mig` (`nMigrationID`, `dtAt`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  COMMENT='진행률 보고 이력 — migration_command 는 마지막 한 줄만 들고, 여기에 전부 남는다';
