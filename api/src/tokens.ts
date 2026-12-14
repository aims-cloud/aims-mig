import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import type { RowDataPacket, ResultSetHeader } from 'mysql2';
import { pool } from './db.js';
import { log } from './log.js';
import { unauthorized } from './errors.js';

/**
 * 토큰 — 원문은 저장하지 않는다.
 *
 * MQ 서버의 api_key 설계를 그대로 따른다 (MQ_COMMAND_API.md §2):
 * sha256 hex 만 두고, 사람이 구분할 수 있게 앞 몇 자만 힌트로 남기며,
 * 없음·모름·폐기됨·만료됨은 **전부 같은 401** 로 답한다(어느 쪽인지 알려주지 않는다).
 *
 * 종류별 접두어 — 로그에서 눈으로 구분하기 위한 것이지 보안 장치가 아니다.
 */
export const PREFIX = {
  user: 'mus_',
  vm: 'mvm_',
  enroll: 'men_',
  service: 'msv_',
} as const;

export type TokenKind = keyof typeof PREFIX;

export interface TokenRow {
  nID: number;
  sName: string;
  sKind: TokenKind;
  sRole: string | null;
  sVMID: string | null;
  nMigrationID: number | null;
  bSingleUse: number;
  dtUsedAt: Date | null;
}

const sha256 = (raw: string) => createHash('sha256').update(raw, 'utf8').digest('hex');

export function generate(kind: TokenKind): { raw: string; hash: string; hint: string } {
  const raw = PREFIX[kind] + randomBytes(32).toString('base64url');
  return { raw, hash: sha256(raw), hint: raw.slice(0, 8) };
}

/**
 * Authorization: Bearer <토큰> 에서 원문을 꺼낸다.
 * 헤더가 없거나 형식이 아니면 401 — 본문의 token 필드는 보지 않는다(계약상 헤더뿐이다).
 */
export function bearerFrom(header: string | undefined): string {
  if (!header) throw unauthorized();
  const m = /^Bearer\s+(\S+)$/i.exec(header);
  if (!m) throw unauthorized();
  return m[1]!;
}

/**
 * 토큰을 확인하고 행을 돌려준다. 실패는 전부 같은 401 이다.
 *
 * 해시 컬럼이 UNIQUE 라 조회 자체는 상수 시간이 아니지만, 비교는
 * timingSafeEqual 로 한다(같은 길이의 hex 라 길이 노출이 없다).
 */
export async function verify(raw: string, kinds: TokenKind[]): Promise<TokenRow> {
  const hash = sha256(raw);
  const [rows] = await pool.query<(TokenRow & RowDataPacket)[]>(
    `SELECT nID, sName, sKind, sRole, sVMID, nMigrationID, bSingleUse, dtUsedAt, sKeyHash
       FROM api_token
      WHERE sKeyHash = ?
        AND dtRevokedAt IS NULL
        AND (dtExpiresAt IS NULL OR dtExpiresAt > UTC_TIMESTAMP(3))`,
    [hash],
  );
  const row = rows[0] as (TokenRow & { sKeyHash: string }) | undefined;
  if (!row) throw unauthorized();

  const a = Buffer.from(row.sKeyHash, 'hex');
  const b = Buffer.from(hash, 'hex');
  if (a.length !== b.length || !timingSafeEqual(a, b)) throw unauthorized();
  if (!kinds.includes(row.sKind)) throw unauthorized();

  // 마지막 사용 시각은 흔적일 뿐이라 실패해도 요청을 막지 않는다.
  pool
    .execute('UPDATE api_token SET dtLastUsedAt = UTC_TIMESTAMP(3) WHERE nID = ?', [row.nID])
    .catch((err) => log.error('token', `dtLastUsedAt 갱신 실패: ${(err as Error).message}`));

  return row;
}

/**
 * **재등록 전용** 검증 — 폐기·만료된 VM 토큰도 유예 기간 안이면 받는다.
 *
 * verify() 와 달리 죽은 토큰을 통과시키므로, 이 함수는 `/register` 에서만 쓴다.
 * 통과해도 주는 것은 **그 토큰이 이미 묶여 있던 vm_id 하나뿐**이고, 보고면의
 * 다른 엔드포인트는 여전히 살아 있는 토큰만 받는다.
 *
 * 유예를 두는 이유와 한계는 config.report.reregisterGraceSec 주석에 있다.
 */
export async function verifyForRegister(
  raw: string,
  graceSec: number,
): Promise<{ row: TokenRow; stale: boolean }> {
  const hash = sha256(raw);
  const [rows] = await pool.query<(TokenRow & RowDataPacket)[]>(
    `SELECT nID, sName, sKind, sRole, sVMID, nMigrationID, bSingleUse, dtUsedAt, sKeyHash,
            (dtRevokedAt IS NOT NULL
             OR (dtExpiresAt IS NOT NULL AND dtExpiresAt <= UTC_TIMESTAMP(3))) AS bStale,
            -- 토큰이 **죽은 시점**. 폐기됐으면 폐기 시각이고, 폐기되지 않은 채
            -- 만료된 것이면 만료 시각이다. GREATEST 를 쓰면 안 된다 — 폐기된
            -- 토큰의 만료일은 대개 미래라 그쪽이 뽑혀 유예 검사가 무력해진다.
            COALESCE(dtRevokedAt, dtExpiresAt) AS dtDeadAt
       FROM api_token
      WHERE sKeyHash = ?`,
    [hash],
  );
  const row = rows[0] as
    | (TokenRow & { sKeyHash: string; bStale: number; dtDeadAt: Date })
    | undefined;
  if (!row) throw unauthorized();

  const a = Buffer.from(row.sKeyHash, 'hex');
  const b = Buffer.from(hash, 'hex');
  if (a.length !== b.length || !timingSafeEqual(a, b)) throw unauthorized();

  const stale = row.bStale === 1;
  if (stale) {
    // 죽은 토큰은 VM 토큰만, 그것도 자기 vm_id 가 있을 때만 재등록 자격이 된다.
    // enroll 토큰이 폐기됐다면 그것은 운영자가 의도적으로 막은 것이므로 받지 않는다.
    if (row.sKind !== 'vm' || !row.sVMID) throw unauthorized();
    const deadFor = (Date.now() - new Date(row.dtDeadAt).getTime()) / 1000;
    if (deadFor > graceSec) throw unauthorized();
  } else if (row.sKind !== 'vm' && row.sKind !== 'enroll') {
    throw unauthorized();
  }

  pool
    .execute('UPDATE api_token SET dtLastUsedAt = UTC_TIMESTAMP(3) WHERE nID = ?', [row.nID])
    .catch((err) => log.error('token', `dtLastUsedAt 갱신 실패: ${(err as Error).message}`));

  return { row, stale };
}

/** VM 전용 장기 토큰 발급. 같은 VM 의 옛 토큰은 폐기한다(한 VM 에 유효 토큰 하나). */
export async function issueVmToken(
  vmId: string,
  ttlSec: number,
): Promise<{ raw: string; expiresAt: Date }> {
  const { raw, hash, hint } = generate('vm');
  const expiresAt = new Date(Date.now() + ttlSec * 1000);

  const conn = await pool.getConnection();
  try {
    await conn.beginTransaction();
    await conn.execute(
      `UPDATE api_token SET dtRevokedAt = UTC_TIMESTAMP(3)
        WHERE sKind = 'vm' AND sVMID = ? AND dtRevokedAt IS NULL`,
      [vmId],
    );
    await conn.execute<ResultSetHeader>(
      `INSERT INTO api_token (sName, sKind, sKeyHash, sKeyHint, sVMID, dtExpiresAt, sCreatedBy)
       VALUES (?, 'vm', ?, ?, ?, ?, 'report/register')`,
      [`vm:${vmId}`, hash, hint, vmId, expiresAt],
    );
    await conn.commit();
  } catch (err) {
    await conn.rollback();
    throw err;
  } finally {
    conn.release();
  }
  return { raw, expiresAt };
}

/**
 * enroll(등록) 토큰을 이 VM 에 묶는다.
 *
 * "1회용" 의 뜻: **한 VM 에만 쓸 수 있다.** 처음 쓸 때 sVMID 가 박히고,
 * 그 뒤로는 같은 VM 의 재등록에만 통한다(다른 VM 이 같은 토큰을 들고 오면 401).
 *
 * 왜 완전 소각이 아닌가 — agent 는 보고가 401 을 받으면 재등록으로 떨어진다
 * (reason=token_rejected). 그때 쓸 자격이 enroll 토큰뿐인데 첫 사용에 태워 버리면
 * VM 이 영영 복구할 수 없다. 만료(dtExpiresAt)로 수명을 제한한다.
 */
export async function bindEnrollToken(tokenId: number, vmId: string): Promise<void> {
  await pool.execute(
    `UPDATE api_token
        SET sVMID = COALESCE(sVMID, ?), dtUsedAt = COALESCE(dtUsedAt, UTC_TIMESTAMP(3))
      WHERE nID = ?`,
    [vmId, tokenId],
  );
}
