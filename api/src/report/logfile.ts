import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { toSqlDateTime } from '../errors.js';

/**
 * 로그 **기록 층**. `migration_log_file` 에 파일을 통째로 남긴다.
 *
 * ## 진행률 이력과 보장이 다르다
 *
 * | | `migration_progress_log` | 이 표 |
 * |---|---|---|
 * | 단위 | 줄(표본) | 파일 통째 |
 * | 완전성 | **보장 없음** — `sampled: true` 로만 말한다 | `bComplete` · 원본/저장 바이트 수 |
 * | 경로 | 진행률 스트리밍(유실 허용) | 내구 큐 / 서버가 직접 읽기 |
 *
 * **둘 다 영구 보관이다**. 그래서 보관 정책으로는 구분되지
 * 않고, **구분은 `bComplete`·바이트 수가 있는 쪽 vs `sampled: true` 뿐인 쪽**이다.
 *
 * ## 왜 필요했나
 *
 * 진행률 스트리밍을 늘려서 "모두" 를 달성하려 하면 안 된다. 그 경로는 설계상 줄을
 * 잃는다 — agent 큐가 명령당 512줄에서 **오래된 것부터** 버리고, 5초 표본이라 그 사이가
 * 빠지고, 끊긴 배치는 메모리 큐라 사라진다(2026-10-06 실측: `context deadline exceeded`
 * 로 2줄). **표는 채워지는데 완전성은 보장되지 않는 상태가 가장 나쁘다.**
 *
 * 그리고 컨테이너 로그는 사본이 하나뿐이면 사라진다 — **2026-10-06 에 실제로 잃었다.**
 * api 컨테이너를 재생성하자 `migration 55` 의 api 로그가 7줄만 남았다. DB 사본은 **두
 * 번째 사본**이고 둘이 서로를 메운다.
 *
 * ## 바이트를 그대로 둔다
 *
 * `tContent` 가 `LONGBLOB` 인 이유가 여기 있다. utf8mb4 `LONGTEXT` 는 깨진 바이트를
 * `ERROR 1366` 으로 **거부**하는데(실측: `INSERT 0xFF80`), stderr 는 아무 바이트나 올 수
 * 있다(로케일이 깨진 메시지, 바이너리 섞임). 그러면 이 함수가 오류를 삼키므로 **하필
 * 에러 출력 행이 로그도 없이 사라진다** — 완전성이 존재 이유인 표에서 가장 보고 싶은
 * 줄이다. `db/migrations/0016` 의 `tContent` COMMENT 에 "LONGTEXT 로 바꾸지 마라" 가
 * 그 근거와 함께 있다.
 *
 * `sOriginalSha256` 은 **보낸 쪽이 계산한 값**이고 우리가 재계산하지 않는다. 자른 경우가
 * 있으므로 저장값으로 해시를 떠서 "원본과 같다" 고 말할 수 없다. `LONGBLOB` 이라 **대조는
 * 가능하지만**, 그 판단은 읽는 쪽이 `bComplete` 를 보고 한다.
 */

/**
 * 한 행에 담는 최대 바이트.
 *
 * 서버 `max_allowed_packet` 이 **16MB** 이고 한 `INSERT` 가 그것을 넘으면 그 자리에서
 * 깨진다. `LONGBLOB` 의 4GB 는 **저장 한계일 뿐 넣는 한계가 아니다.** 8MB 는 그 절반이고
 * 업로드 설계와 같은 값이다.
 *
 * **조각 분할(`nSeq`)이 없는 것은 "필요 없다" 가 아니라 "이 상한 안에서는 필요 없다" 다.**
 * 실측은 한 건 45KB(agent stdout) · 11KB(tofu)이다. 넘기려면 칼럼이 필요하다.
 */
export const MAX_BYTES = 8 * 1024 * 1024;

export type Source = 'agent' | 'tofu' | 'api' | 'mq';

export interface StoreInput {
  migrationId: number;
  commandId?: number | null;
  targetId?: number | null;
  vmId?: string | null;
  source: Source;
  /** `stdout` · `stderr` · `tofu-apply` · `tofu-destroy` · `api` 등. */
  kind: string;
  name?: string | null;
  /** 보낸 쪽이 아는 원본 크기. 모르면 `null`. */
  originalBytes?: number | null;
  /** 보낸 쪽이 계산한 원본 해시. **우리가 다시 계산하지 않는다.** */
  originalSha256?: string | null;
  content: Buffer;
  /** 원본 전부인가. `content` 가 잘렸으면 호출자가 `false` 로 준다. */
  complete: boolean;
  idempotencyKey: string;
  /** 원본이 만들어진 시각. */
  at?: Date | null;
}

export interface StoreResult {
  stored: boolean;
  bytes: number;
  /** 이 함수가 `MAX_BYTES` 에서 잘랐나. 호출자가 이미 자른 것과 별개다. */
  truncated: boolean;
  duplicate: boolean;
}

/**
 * 한 건을 남긴다. **던지지 않는다** — 로그를 못 남긴 것이 본래 작업을 뒤집으면 안 된다.
 *
 * 다만 **조용히 실패하지도 않는다.** 실패하면 `log.error` 로 남기고 `stored: false` 를
 * 돌려준다 — 2026-10-02 에 4xx 가 아무 흔적 없이 나가던 것이 추적을 한 바퀴 돌게 했다.
 */
export async function store(input: StoreInput): Promise<StoreResult> {
  const original = input.content;
  const truncated = original.length > MAX_BYTES;
  const content = truncated ? original.subarray(0, MAX_BYTES) : original;

  try {
    // **중복은 먼저 조회해서 가린다.** 이 연결에서는 `affectedRows` 로 가릴 수 없다.
    //
    // **서버의 성질이 아니라 연결의 성질이다** — 2026-10-06 에 양쪽에서 재었다:
    //
    // | 재는 곳 | `ON DUPLICATE KEY UPDATE nID = nID` | `INSERT IGNORE` |
    // |---|---|---|
    // | `mariadb` CLI(기본) | 1 → **0** | 1 → 0 |
    // | 이 드라이버(`CLIENT_FOUND_ROWS`) | 1 → **1** | 1 → 0 |
    //
    // `CLIENT_FOUND_ROWS` 가 켜지면 **변화 없는 UPDATE 도 1** 이 된다. 그래서 CLI 에서
    // 재어 보고 "0 이 나오는데?" 로 읽지 않도록 양쪽 수치를 함께 남긴다 — 조건 없는 참은
    // 다른 환경에서 거짓이 되고, 그때 그것을 믿은 쪽이 자기 측정을 의심한다.
    //
    // 그래서 저장 자체는 맞았는데(행은 하나였다) **돌려주는 `duplicate` 가 거짓**이었다.
    // 이 값은 엔드포인트가 agent 에게 그대로 내보내므로 거짓이면 보낸 쪽이 잘못 판단한다.
    // `dedup.claim` 은 `INSERT IGNORE` 라 양쪽에서 1 → 0 이므로 멀쩡하다.
    //
    // `INSERT IGNORE` 로 바꾸지 않는 이유는 그대로다 — 그것은 **절단·타입 오류까지 함께
    // 삼켜** 안 들어간 이유를 숨긴다. 한 번 더 조회하는 쪽이 싸다(파일당 한 번이다).
    const [seen] = await pool.query<(RowDataPacket & { nID: number })[]>(
      'SELECT nID FROM migration_log_file WHERE sIdempotencyKey = ?',
      [input.idempotencyKey.slice(0, 255)],
    );
    if (seen.length > 0) {
      return { stored: false, bytes: content.length, truncated, duplicate: true };
    }

    await pool.execute<ResultSetHeader>(
      `INSERT INTO migration_log_file
         (nMigrationID, nCommandID, sVMID, sSource, sKind, sName,
          nOriginalBytes, nStoredBytes, bComplete, sOriginalSha256,
          tContent, sIdempotencyKey, dtAt)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
       ON DUPLICATE KEY UPDATE nID = nID`,
      [
        input.migrationId,
        input.commandId ?? null,
        input.vmId ? input.vmId.slice(0, 128) : null,
        input.source,
        input.kind.slice(0, 64),
        input.name ? input.name.slice(0, 255) : null,
        // 호출자가 원본 크기를 모르면, **자르지 않았을 때만** 저장 크기가 원본 크기다.
        input.originalBytes ?? (truncated ? null : original.length),
        content.length,
        // 호출자가 이미 잘랐거나 여기서 잘랐으면 완전하지 않다.
        input.complete && !truncated ? 1 : 0,
        input.originalSha256 ? input.originalSha256.slice(0, 64) : null,
        content,
        input.idempotencyKey.slice(0, 255),
        input.at ? toSqlDateTime(input.at) : null,
      ],
    );
    if (truncated) {
      log.warn(
        'log-file',
        `${input.source}/${input.kind} 를 ${MAX_BYTES} 바이트에서 잘랐다 ` +
          `(원본 ${original.length}) — bComplete=0 으로 남겼다`,
        { migrationId: input.migrationId, commandId: input.commandId ?? null },
      );
    }
    return { stored: true, bytes: content.length, truncated, duplicate: false };
  } catch (err) {
    log.error(
      'log-file',
      `${input.source}/${input.kind} 저장 실패 (${content.length} 바이트): ` +
        (err as Error).message,
      { migrationId: input.migrationId, commandId: input.commandId ?? null },
    );
    return { stored: false, bytes: 0, truncated, duplicate: false };
  }
}

export interface FileRow extends RowDataPacket {
  nID: number;
  nCommandID: number | null;
  sVMID: string | null;
  sSource: string;
  sKind: string;
  sName: string | null;
  nOriginalBytes: number | null;
  nStoredBytes: number;
  bComplete: number;
  sOriginalSha256: string | null;
  dtAt: Date | null;
  dtReceivedAt: Date;
}

/**
 * 목록. **본문(`tContent`)은 돌려주지 않는다** — 한 건이 최대 8MB 라 목록에 실으면
 * 응답이 수십 MB 가 된다. 본문은 한 건씩 따로 읽는다.
 */
export async function list(migrationId: number): Promise<FileRow[]> {
  const [rows] = await pool.query<FileRow[]>(
    `SELECT nID, nCommandID, sVMID, sSource, sKind, sName,
            nOriginalBytes, nStoredBytes, bComplete, sOriginalSha256, dtAt, dtReceivedAt
       FROM migration_log_file WHERE nMigrationID = ? ORDER BY nID`,
    [migrationId],
  );
  return rows;
}

/** 본문 한 건. 없으면 `undefined`. */
export async function content(
  migrationId: number,
  id: number,
): Promise<{ row: FileRow; bytes: Buffer } | undefined> {
  const [rows] = await pool.query<(FileRow & { tContent: Buffer })[]>(
    `SELECT nID, nCommandID, sVMID, sSource, sKind, sName,
            nOriginalBytes, nStoredBytes, bComplete, sOriginalSha256, dtAt, dtReceivedAt, tContent
       FROM migration_log_file WHERE nMigrationID = ? AND nID = ?`,
    [migrationId, id],
  );
  const r = rows[0];
  if (!r) return undefined;
  return { row: r, bytes: r.tContent };
}
