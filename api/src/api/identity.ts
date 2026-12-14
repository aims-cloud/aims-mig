import { Router, type Request, type Response, type NextFunction } from 'express';
import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest } from '../errors.js';
import { requireRole } from './auth.js';

/**
 * 등록 이력 조회 — `vm_identity_event` 를 읽는다.
 *
 * **왜 필요한가.** 이 표는 2026-09-28 까지 **쓰기만 하고 읽는 경로가 없었다**
 * (`report/identity.ts` 의 INSERT 와 `health.ts` 의 표 존재 확인이 전부였다).
 * 등록을 거절하면 agent 에게는 401 만 가고 **이유는 이 표에만 남는데**, 그것을 볼
 * 방법이 없으면 "왜 저 VM 이 못 붙는가" 를 아무도 알 수 없다.
 *
 * 거절된 등록도 기록된다(`bAccepted=0`). 그래서 이 조회는 **감사 기록**이기도 하다 —
 * 같은 신원으로 반복해서 거절당하는 흐름이 보이면 복원본이거나 누가 남의 vm_id 를
 * 노리는 것이다.
 *
 * ## 판정 값
 *
 * | 판정 | 뜻 | 받아들이나 |
 * |---|---|---|
 * | `first_seen` | 그 vm_id 로 처음 본 신원 | ○ |
 * | `same` | 1등급이 일치 — 같은 기계 | ○ |
 * | `restored` | `instance_uuid` 만 바뀜 — 복원본으로 보인다 | ✕ |
 * | `disk_clone` | `machine_uuid` 만 바뀜 — 디스크를 복제한 것으로 보인다 | ✕ |
 * | `token_reuse` | 1등급이 전부 다름 — 남의 토큰을 든 다른 기계 | ✕ |
 * | `weak_conflict` | 1등급을 하나도 못 내는데 2등급이 어긋남 | ✕ |
 * | `inconclusive` | 비교할 값이 없었다 | ○ |
 *
 * `restored` · `disk_clone` · `token_reuse` 의 처리 방향은 **아직 정해지지 않았다.**
 * 판정 자체는 손대지 않는다 — 이 파일은 읽기만 한다.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

export const identityRoutes = Router();

const MAX_LIMIT = 500;
const DEFAULT_LIMIT = 100;
const VM_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const VERDICT_RE = /^[a-z_]{1,24}$/;

interface EventRow extends RowDataPacket {
  nID: number;
  sVMID: string;
  sVerdict: string;
  bAccepted: number;
  sReason: string | null;
  sTokenKind: string | null;
  nTokenID: number | null;
  sTokenName: string | null;
  sPreviousVMID: string | null;
  tDiff: string | null;
  tMismatch: string | null;
  tSkipped: string | null;
  sHostname: string | null;
  dtAt: Date;
}

/**
 * `longtext` 에 JSON 을 넣어 둔 칼럼을 되읽는다.
 *
 * **못 읽으면 던지지 않고 원문을 돌려준다.** 옛 행이나 손으로 넣은 행 때문에 조회
 * 전체가 500 이 되면, 정작 보려던 사고 기록을 못 본다.
 */
function parseJson(raw: string | null): unknown {
  if (raw === null || raw === '') return null;
  try {
    return JSON.parse(raw);
  } catch {
    return { unparsed: raw };
  }
}

function shape(r: EventRow) {
  return {
    id: r.nID,
    vm_id: r.sVMID,
    verdict: r.sVerdict,
    accepted: r.bAccepted === 1,
    reason: r.sReason,
    token_kind: r.sTokenKind,
    // 한 VM 에 토큰이 여러 개 생긴다(401 재등록 + 복원본 재등록). 종류만으로는
    // "그때 그 토큰" 을 짚을 수 없어 id 와 이름을 함께 준다. null = 토큰이 없었다.
    token_id: r.nTokenID,
    // 토큰 행이 지워졌으면 id 만 남고 이름은 null 이다 — FK 가 없어 이력은 그대로 산다.
    token_name: r.sTokenName,
    // 판정에는 쓰지 않는다(agent 가 버린 vm_id 를 스스로 담아 보내는 값이라 복원본은
    // 그 값도 원본 것이다). 화면에서 흐름을 잇는 데만 쓴다.
    previous_vm_id: r.sPreviousVMID,
    diff: parseJson(r.tDiff),
    mismatch: parseJson(r.tMismatch),
    skipped: parseJson(r.tSkipped),
    hostname: r.sHostname,
    at: r.dtAt,
  };
}

/**
 * 등록 이력 목록.
 *
 * 필터: `vm_id` · `verdict` · `accepted`(`true`/`false`) · `limit`(기본 100, 최대 500).
 * 최신순이다 — 사고를 볼 때 맨 앞이 방금 일어난 일이어야 한다.
 */
identityRoutes.get(
  '/vm-identity-events',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const where: string[] = [];
    const args: (string | number)[] = [];

    const vmId = req.query.vm_id;
    if (typeof vmId === 'string' && vmId !== '') {
      if (!VM_ID_RE.test(vmId)) throw badRequest('invalid_field', 'vm_id');
      where.push('e.sVMID = ?');
      args.push(vmId);
    }

    const verdict = req.query.verdict;
    if (typeof verdict === 'string' && verdict !== '') {
      if (!VERDICT_RE.test(verdict)) throw badRequest('invalid_field', 'verdict');
      where.push('e.sVerdict = ?');
      args.push(verdict);
    }

    const accepted = req.query.accepted;
    if (typeof accepted === 'string' && accepted !== '') {
      if (accepted !== 'true' && accepted !== 'false') {
        throw badRequest('invalid_field', 'accepted 는 true 또는 false 여야 한다');
      }
      where.push('e.bAccepted = ?');
      args.push(accepted === 'true' ? 1 : 0);
    }

    const rawLimit = req.query.limit;
    let limit = DEFAULT_LIMIT;
    if (typeof rawLimit === 'string' && rawLimit !== '') {
      const n = Number(rawLimit);
      if (!Number.isSafeInteger(n) || n <= 0) throw badRequest('invalid_field', 'limit');
      limit = Math.min(n, MAX_LIMIT);
    }

    const clause = where.length > 0 ? `WHERE ${where.join(' AND ')}` : '';
    const [rows] = await pool.query<EventRow[]>(
      `SELECT e.nID, e.sVMID, e.sVerdict, e.bAccepted, e.sReason, e.sTokenKind,
              e.nTokenID, t.sName AS sTokenName, e.sPreviousVMID,
              e.tDiff, e.tMismatch, e.tSkipped, e.sHostname, e.dtAt
         FROM vm_identity_event e
         LEFT JOIN api_token t ON t.nID = e.nTokenID
         ${clause}
        ORDER BY e.nID DESC LIMIT ?`,
      [...args, limit],
    );
    const [counted] = await pool.query<(RowDataPacket & { n: number })[]>(
      `SELECT COUNT(*) AS n FROM vm_identity_event e ${clause}`,
      args,
    );

    res.json({
      items: rows.map(shape),
      // 돌려준 개수가 아니라 **조건에 맞는 전체 개수**다. limit 에 걸렸는지 알 수 있어야
      // "이게 전부인가" 를 판단할 수 있다.
      total: counted[0]?.n ?? 0,
      limit,
    });
  }),
);

/**
 * 한 VM 의 등록 이력 — 현재 저장된 신원과 함께 준다.
 *
 * 이력만 보면 "지금 무엇으로 저장돼 있나" 를 알 수 없어, 거절 사유를 읽어도 무엇과
 * 비교해 어긋났는지 알 수 없다. 둘을 한 번에 준다.
 */
identityRoutes.get(
  '/servers/:vmId/identity',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const vmId = req.params.vmId;
    if (typeof vmId !== 'string' || !VM_ID_RE.test(vmId)) {
      throw badRequest('invalid_field', 'vmId');
    }
    const [stored] = await pool.query<RowDataPacket[]>(
      // 칼럼 이름은 **실제 스키마에서 확인한 것**이다(2026-09-28). `dtUpdatedAt` 을
      // 짐작으로 썼다가 `Unknown column` 으로 500 이 났다 — 이 저장소에서 같은 실수가
      // `server_network` 에서도 났었다(CLAUDE.md §9).
      `SELECT sInstanceUUID, sMachineUUID, sProductUUID, sHostname,
              sMigRequest, nMigSeq, nRegisterCount, dtFirstSeenAt, dtLastSeenAt
         FROM vm_identity WHERE sVMID = ?`,
      [vmId],
    );
    const [rows] = await pool.query<EventRow[]>(
      `SELECT e.nID, e.sVMID, e.sVerdict, e.bAccepted, e.sReason, e.sTokenKind,
              e.nTokenID, t.sName AS sTokenName, e.sPreviousVMID,
              e.tDiff, e.tMismatch, e.tSkipped, e.sHostname, e.dtAt
         FROM vm_identity_event e
         LEFT JOIN api_token t ON t.nID = e.nTokenID
        WHERE e.sVMID = ? ORDER BY e.nID DESC LIMIT ?`,
      [vmId, MAX_LIMIT],
    );

    const row = stored[0];
    res.json({
      vm_id: vmId,
      // 없을 수 있다 — 한 번도 등록에 성공하지 못한 vm_id 는 이력만 있고 신원이 없다.
      // 404 로 만들지 않는다. 거절만 쌓인 vm_id 야말로 들여다볼 값어치가 있다.
      identity: row
        ? {
            instance_uuid: row.sInstanceUUID,
            machine_uuid: row.sMachineUUID,
            product_uuid: row.sProductUUID,
            hostname: row.sHostname,
            // 프로비저닝으로 만든 VM 이면 어느 요청의 몇 번째였는지가 들어 있다.
            mig_request: row.sMigRequest,
            mig_seq: row.nMigSeq,
            // 몇 번 등록했나. 이 수가 계속 오르면 agent 가 상태를 못 남기고 있다는 뜻이다.
            register_count: row.nRegisterCount,
            first_seen_at: row.dtFirstSeenAt,
            last_seen_at: row.dtLastSeenAt,
          }
        : null,
      events: rows.map(shape),
    });
  }),
);
