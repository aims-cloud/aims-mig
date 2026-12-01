-- rest-api — 마이그레이션 로그 파일 원본을 담는 표. 보관 무제한. 2026-10-06
--
-- 방침(2026-10-06): **한 마이그레이션의 모든 로그를 DB 에 남기고 보관은 무제한이다.**
-- 범위는 전부다 — 벤더 출력 전문(stdout·stderr) · agent 로그의 그 명령 구간 · tofu 로그 ·
-- rest-api·MQ 자기 로그의 그 마이그레이션 구간.
--
-- **왜 DB 인가 — 두 번째 사본이 필요하다.** 컨테이너 로그는 호스트 데몬이 회전시킨다
-- (json-file `max-size 10m` · `max-file 3`). 2026-10-06 에 실제로 잃었다: 02:07 의 api
-- 재생성으로 `migration 55` 의 api 로그가 7줄만 남았고, 그때 15초 타임아웃의 증거는 client VM
-- 안 파일에만 있었다. **컨테이너 로그를 그대로 두고 DB 사본을 더하는 것**이라 순환이 아니다 —
-- 둘이 서로를 메운다.
--
-- ---------------------------------------------------------------------------
-- 설계 근거 — 다섯. 실측으로 둘이 바뀌었다.
-- ---------------------------------------------------------------------------
--
-- ① **`nOriginalBytes` · `nStoredBytes` · `bComplete` 는 한 벌이다.**
--    `migration_progress_log` 의 조회 응답이 `sampled: true` 로 "빠졌다" 는 말하는데
--    **얼마나** 를 못 말한다. 그 불만이 이 세 칼럼의 이유다 — "45,312 중 앞 65,536" 처럼
--    읽혀야 한다. 셋 중 하나만 있으면 다시 "얼마나 모르는 기록" 이 된다.
--
-- ② **`sOriginalSha256` 은 보낸 쪽이 계산한 값이고 우리가 재계산하지 않는다.**
--    `tRaw` 에서 배운 것이다 — 받는 쪽을 통과하면(파서·절단) 바이트 동일성이 깨지므로
--    저장값으로 해시를 떠서 "원본과 같다" 고 말하면 틀린다. `tContent` 가 `LONGBLOB` 이라
--    **대조 자체는 가능해졌지만**(아래 ③) 자른 경우가 있어 같다고 단정하지 않는다.
--
-- ③ **`tContent` 가 `LONGBLOB` 인 것은 실측으로 정한 것이다 — `LONGTEXT` 로 바꾸지 마라.**
--    서버 기본이 utf8mb4 라 `LONGTEXT` 는 깨진 바이트를 거부한다(실측:
--    `INSERT 0xFF80` → `ERROR 1366 Incorrect string value`, `LONGBLOB` 에서는 2바이트 보존).
--    **stderr 는 아무 바이트나 올 수 있다**(로케일이 깨진 메시지, 바이너리 섞임).
--    그리고 rest-api 의 기록 함수는 **오류를 삼킨다**(기록 실패가 보고 처리를 뒤집지 않게 한
--    설계). 둘이 겹치면 **깨진 바이트가 섞인 stderr 행이 로그도 없이 사라진다** — 완전성이
--    존재 이유인 표에서 **하필 가장 보고 싶은 줄**이 빠진다. 읽을 때 `CONVERT(tContent USING
--    utf8mb4)` 를 쓰면 된다.
--
-- ④ **한 행 상한은 8MB 다.** 서버 `max_allowed_packet` 이 16MB(실측 16777216)이고 한
--    `INSERT` 가 그것을 넘으면 그 자리에서 깨진다. **`LONGBLOB` 의 4GB 는 저장 한계일 뿐
--    넣는 한계가 아니다.** 보내는 쪽이 8MB 에서 자르고 `bComplete = 0` 과 바이트 수로 말한다
--    **조각 분할(`nSeq`)이 지금 없는 것은 "필요 없다" 가 아니라 "그 상한 안에서는 필요 없다" 다**
--    — 상한을 올리려면 칼럼을 먼저 더해라.
--
-- ⑤ **보관 무제한은 정해진 방침이다 — 스위퍼가 없는 것이 누락이 아니다.**
--    증가율은 한 건 100KB 안쪽(실측: `stdout.log` 45KB + tofu 11KB + stderr 0), 1,000건이
--    100MB. 이 줄이 필요한 이유는 `log_event_*` 일곱이 **"쓰는 코드가 없다"** 로 몇 주 남아
--    있었던 것과 구별되게 적어 두는 것이다 — 그쪽은 누락이고 이쪽은 의도다.
--
-- ---------------------------------------------------------------------------
-- `migration_progress_log` 와 무엇이 다른가 — **보관 정책으로는 구분되지 않는다**
-- ---------------------------------------------------------------------------
--
-- 처음 설계에서는 그 표가 7일 뒤 사라지는 것이 **"이건 기록이 아니다" 를 말해 주는 신호**였다.
-- 그런데 같은 2026-10-06 결정으로 **그 표도 영구**가 됐다(`compose.yaml` 의
-- `REPORT_PROGRESS_LOG_RETENTION_DAYS=0`). 그래서 신호가 없어졌고, 구분은 이것뿐이다:
--
--   이 표                      `bComplete` · `nOriginalBytes` · `nStoredBytes` 로 완전성을 말한다
--   migration_progress_log     `sampled: true` 로 "표본이다" 만 말한다 — 줄을 잃는다(큐 상한에서
--                              오래된 것부터 버리고, 5초 간격 표본이고, 끊긴 배치는 메모리 큐라
--                              사라진다)
--
-- **그러니 `migration_progress_log` 를 "그 실행의 로그" 로 읽으면 안 된다.** 그 표의 조회에서
-- `sampled: true` 를 빼면 두 표를 구분할 방법이 없어진다.
--
-- 되돌리기: DROP TABLE `migration_log_file`;
-- ---------------------------------------------------------------------------

CREATE TABLE `migration_log_file` (
  `nID`             BIGINT       NOT NULL AUTO_INCREMENT,
  `nMigrationID`    BIGINT       NOT NULL
    COMMENT '어느 마이그레이션의 로그인가',
  `nCommandID`      BIGINT       DEFAULT NULL
    COMMENT 'agent 명령 로그면 채운다 — MQ 의 vm_command.nID(= migration_command.nCommandID)이고 nID 가 아니다. tofu·api·mq 로그는 NULL',
  `sVMID`           VARCHAR(128) DEFAULT NULL
    COMMENT '그 로그를 낸 VM. 백업은 원본, 복구는 대상이라 둘을 가려야 한다. 관리 VM 쪽 로그는 NULL',
  `sSource`         VARCHAR(32)  NOT NULL
    COMMENT '어디서 온 로그인가 — agent | tofu | api | mq',
  `sKind`           VARCHAR(64)  NOT NULL
    COMMENT '무슨 로그인가 — stdout | stderr | tofu-apply | tofu-destroy | api 등. sSource 와 짝으로 읽는다',
  `sName`           VARCHAR(255) DEFAULT NULL
    COMMENT '원본 파일명(예: stdout.log). 파일이 아니면 NULL',
  `nOriginalBytes`  BIGINT       DEFAULT NULL
    COMMENT '원본 크기. 모르면 NULL. nStoredBytes·bComplete 와 한 벌이다 — "45,312 중 앞 65,536" 처럼 읽혀야 한다',
  `nStoredBytes`    BIGINT       NOT NULL
    COMMENT '실제 저장한 바이트. tContent 의 길이다',
  `bComplete`       TINYINT(1)   NOT NULL
    COMMENT '원본 전부인가. 0 이면 잘렸고 얼마나 잘렸는지는 위 두 바이트 수가 말한다',
  `sOriginalSha256` CHAR(64)     DEFAULT NULL
    COMMENT '보낸 쪽이 계산한 원본 해시. **받는 쪽이 재계산하지 않는다** — 자른 경우가 있어 저장값 해시로 "원본과 같다"고 말할 수 없다',
  `tContent`        LONGBLOB     NOT NULL
    COMMENT '로그 원본 바이트. **LONGTEXT 로 바꾸지 마라** — utf8mb4 가 깨진 바이트를 ERROR 1366 으로 거부하고(실측), stderr 는 아무 바이트나 온다. 그러면 하필 에러 출력 행이 사라진다. 읽을 때 CONVERT(... USING utf8mb4)',
  `sIdempotencyKey` VARCHAR(255) NOT NULL
    COMMENT '보내는 쪽이 조각마다 싣는 키. 같은 파일이 두 번 들어가는 것을 막는다',
  `dtAt`            DATETIME(3)  DEFAULT NULL
    COMMENT '원본이 만들어진 시각. 보내는 쪽이 모르면 NULL',
  `dtReceivedAt`    DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3)
    COMMENT '서버가 받은 시각. 보관 판정에 쓸 때는 이쪽을 쓴다 — dtAt 은 VM 시계가 틀리면 어긋난다',
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uq_log_file_idem` (`sIdempotencyKey`),
  KEY `idx_log_file_mig` (`nMigrationID`, `nID`),
  KEY `idx_log_file_cmd` (`nCommandID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
  COMMENT='마이그레이션 로그 파일 원본. **보관 무제한 — 2026-10-06 사용자 결정이고 스위퍼가 없는 것은 누락이 아니다**(증가율 한 건 100KB 안쪽, 1,000건 100MB). migration_progress_log 와의 차이는 보관 정책이 아니라 보장이다 — 이 표는 bComplete·nOriginalBytes·nStoredBytes 로 완전성을 말하고, 그 표는 sampled:true 로 표본임을 말한다. 한 행 상한 8MB(서버 max_allowed_packet 16MB) — 넘기려면 조각 분할 칼럼을 먼저 더해라. 자세한 근거는 db/migrations/0016 머리말';
