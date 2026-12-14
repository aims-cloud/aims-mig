import { Router, type Request, type Response, type NextFunction } from 'express';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, notFound, requireObject, requireString } from '../errors.js';
import { generate } from '../tokens.js';
import { ROLES, requireRole, type AuthedRequest, type Role } from './auth.js';

/**
 * 토큰 관리 (`/api/v1/tokens`).
 *
 * 다중 사용자 모델이 아니다 — **API 키 한 벌**이다. MQ 서버의
 * `api_key` 설계를 그대로 따른다(`MQ_COMMAND_API.md` §2): sha256 만 저장하고
 * **원문은 발급 응답에 한 번만** 보여 주며, 목록에는 앞 몇 자 힌트만 준다.
 *
 * enroll(등록) 토큰도 여기서 낸다 — 지금까지는 DB 에 손으로 넣어야 했다.
 * VM 토큰은 여기서 내지 않는다(`/report/v1/register` 가 발급한다).
 *
 * **첫 키는 이 API 로 만들 수 없다.** 만들려면 이미 admin 키가 있어야 한다.
 * 부트스트랩은 SQL 로 한다 — README 참고.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

/** 이 API 로 낼 수 있는 종류. vm 은 등록이 내므로 제외한다. */
const ISSUABLE = ['user', 'enroll', 'service'] as const;
const NAME_RE = /^[A-Za-z0-9][A-Za-z0-9 ._:-]{0,127}$/;
const MAX_TTL_SEC = 365 * 24 * 3600;

export const tokenRoutes = Router();

interface TokenListRow extends RowDataPacket {
  nID: number;
  sName: string;
  sKind: string;
  sKeyHint: string;
  sRole: string | null;
  sVMID: string | null;
  nMigrationID: number | null;
  bSingleUse: number;
  dtUsedAt: Date | null;
  dtExpiresAt: Date | null;
  dtRevokedAt: Date | null;
  dtLastUsedAt: Date | null;
  dtCreatedAt: Date;
}

/** 발급. **원문은 이 응답에만 있다** — 다시 볼 방법이 없다. */
tokenRoutes.post(
  '/tokens',
  requireRole('admin'),
  wrap(async (req: AuthedRequest, res) => {
    const body = requireObject(req.body, 'tokens 본문');
    const name = requireString(body, 'name', { max: 128, pattern: NAME_RE })!;
    const kind = (requireString(body, 'kind', { max: 16 }) ?? 'user') as (typeof ISSUABLE)[number];
    if (!(ISSUABLE as readonly string[]).includes(kind)) {
      throw badRequest('invalid_field', `kind 는 ${ISSUABLE.join(' · ')} 중 하나여야 한다`);
    }

    // 권한은 user 토큰에만 의미가 있다. enroll·service 에 role 을 붙이면
    // "이 등록 토큰은 admin 이다" 같은 해석의 여지가 생긴다.
    let role: Role | null = null;
    if (kind === 'user') {
      role = (requireString(body, 'role', { max: 16, optional: true }) ?? 'readonly') as Role;
      if (!(ROLES as readonly string[]).includes(role)) {
        throw badRequest('invalid_field', `role 은 ${ROLES.join(' < ')} 중 하나여야 한다`);
      }
    } else if (body.role !== undefined) {
      throw badRequest('invalid_field', `kind=${kind} 에는 role 을 줄 수 없다`);
    }

    const ttl = body.expires_in_sec;
    let expiresAt: Date | null = null;
    if (ttl !== undefined && ttl !== null) {
      if (typeof ttl !== 'number' || !Number.isSafeInteger(ttl) || ttl < 60 || ttl > MAX_TTL_SEC) {
        throw badRequest('invalid_field', `expires_in_sec 는 60 ~ ${MAX_TTL_SEC} 정수여야 한다`);
      }
      expiresAt = new Date(Date.now() + ttl * 1000);
    }

    // enroll 토큰은 1회용이다 — 한 VM 에 묶이고 그 VM 의 재등록에만 통한다(§3.3).
    const singleUse = kind === 'enroll' ? 1 : 0;
    const migrationId = kind === 'enroll' && typeof body.migration_id === 'number'
      ? body.migration_id
      : null;

    const { raw, hash, hint } = generate(kind);
    const [ins] = await pool.execute<ResultSetHeader>(
      `INSERT INTO api_token
         (sName, sKind, sKeyHash, sKeyHint, sRole, nMigrationID, bSingleUse, dtExpiresAt, sCreatedBy)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [name, kind, hash, hint, role, migrationId, singleUse, expiresAt, req.user?.sName ?? null],
    );

    res.status(201).json({
      id: ins.insertId,
      name,
      kind,
      role,
      token: raw, // 여기서만 보인다
      key_hint: hint,
      expires_at: expiresAt,
    });
  }),
);

/** 목록. 원문도 해시도 주지 않는다 — 힌트로만 구분한다. */
tokenRoutes.get(
  '/tokens',
  requireRole('admin'),
  wrap(async (req, res) => {
    const kind = typeof req.query.kind === 'string' ? req.query.kind : undefined;
    const [rows] = await pool.query<TokenListRow[]>(
      `SELECT nID, sName, sKind, sKeyHint, sRole, sVMID, nMigrationID, bSingleUse,
              dtUsedAt, dtExpiresAt, dtRevokedAt, dtLastUsedAt, dtCreatedAt
         FROM api_token
        ${kind ? 'WHERE sKind = ?' : ''}
        ORDER BY nID DESC
        LIMIT 500`,
      kind ? [kind] : [],
    );
    res.json({
      items: rows.map((r) => ({
        id: r.nID,
        name: r.sName,
        kind: r.sKind,
        role: r.sRole,
        key_hint: r.sKeyHint,
        vm_id: r.sVMID,
        migration_id: r.nMigrationID,
        single_use: r.bSingleUse === 1,
        used_at: r.dtUsedAt,
        expires_at: r.dtExpiresAt,
        revoked_at: r.dtRevokedAt,
        last_used_at: r.dtLastUsedAt,
        created_at: r.dtCreatedAt,
        // 살아 있는지를 호출자가 직접 계산하지 않게 한다.
        active:
          r.dtRevokedAt === null &&
          (r.dtExpiresAt === null || r.dtExpiresAt.getTime() > Date.now()),
      })),
    });
  }),
);

/**
 * 폐기. 행을 지우지 않고 `dtRevokedAt` 을 박는다 — 지우면 "그 토큰이 있었다" 는 사실이
 * 사라져서 나중에 감사할 수 없다. 이미 폐기된 것을 다시 폐기해도 200 이다(멱등).
 */
tokenRoutes.delete(
  '/tokens/:id',
  requireRole('admin'),
  wrap(async (req, res) => {
    const id = Number(req.params.id);
    if (!Number.isSafeInteger(id) || id <= 0) throw badRequest('invalid_field', 'id');

    const [rows] = await pool.query<TokenListRow[]>(
      'SELECT nID, dtRevokedAt FROM api_token WHERE nID = ?',
      [id],
    );
    if (rows.length === 0) throw notFound('token_not_found');

    await pool.execute(
      'UPDATE api_token SET dtRevokedAt = UTC_TIMESTAMP(3) WHERE nID = ? AND dtRevokedAt IS NULL',
      [id],
    );
    const [after] = await pool.query<TokenListRow[]>(
      'SELECT dtRevokedAt FROM api_token WHERE nID = ?',
      [id],
    );
    res.json({ id, revoked_at: after[0]?.dtRevokedAt ?? null });
  }),
);
