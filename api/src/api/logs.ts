import { Router, type Request, type Response, type NextFunction } from 'express';
import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, notFound } from '../errors.js';
import { requireRole } from './auth.js';

/**
 * 로그 조회 — 제품 스키마의 `log_event_*` 를 읽는다.
 *
 * **왜 필요한가.** 설계서 §4.3 이 실행 목록을 남기는 근거로 든 것이 "실패 원인 추적"
 * 인데 정작 **읽는 경로가 없었다.** `GET /migrations/{id}/events` 는 SSE 실시간
 * 스트림이라 지나간 것을 못 본다 — 실패는 언제나 지나간 뒤에 들여다본다.
 *
 * 표가 작업 종류별로 나뉘어 있어(backup · recovery · system · vm) 한 번에 읽어 시간순으로
 * 합친다. 호출자가 네 번 부르고 직접 정렬하게 만들 이유가 없다.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

/** `nEventType` 숫자 코드 → 이름. 제품 스키마의 값이다(`VALID_EVENT_TYPE_VALUES`). */
const EVENT_TYPES: Record<number, string> = { 1: 'info', 2: 'warning', 3: 'ok', 4: 'error' };

const SOURCES = ['backup', 'recovery', 'system', 'vm'] as const;
type Source = (typeof SOURCES)[number];

/**
 * **네 표의 칼럼이 서로 다르다.** 같다고 가정하고 짰다가 `log_event_vm` 에서
 * `Unknown column 'nEventType'` 로 터졌다(2026-09-22).
 *
 * | 표 | 등급 칼럼 | 작업 이름 |
 * |---|---|---|
 * | `log_event_backup` · `log_event_recovery` | `nEventType` | `sJobName` |
 * | `log_event_system` | `nEventType` | 없음 |
 * | `log_event_vm` | **`nLogLevel`** | **`sJobType`** |
 *
 * 그래서 표마다 SELECT 를 따로 두고 별칭으로 모양을 맞춘다.
 *
 * **`nLogLevel` 을 `nEventType` 과 같은 척도로 취급하지 않는다.** 이름이 다르면 값의
 * 뜻도 다를 수 있고, 확인할 근거가 없다. `vm` 출처만 `type` 을 비우고 `level_code` 를
 * 그대로 내보낸다 — 모르는 것을 아는 척해서 `error` 를 `ok` 로 보여 주는 것보다 낫다.
 */
const SELECT: Record<Source, string> = {
  backup: `SELECT nID, nEventType AS nLevel, 1 AS bKnownScale, sJobName, sEventTime,
                  sSystemName, sDescription FROM log_event_backup`,
  recovery: `SELECT nID, nEventType AS nLevel, 1 AS bKnownScale, sJobName, sEventTime,
                    sSystemName, sDescription FROM log_event_recovery`,
  system: `SELECT nID, nEventType AS nLevel, 1 AS bKnownScale, NULL AS sJobName, sEventTime,
                  sSystemName, sDescription FROM log_event_system`,
  vm: `SELECT nID, nLogLevel AS nLevel, 0 AS bKnownScale, sJobType AS sJobName, sEventTime,
              sSystemName, sDescription FROM log_event_vm`,
};

interface LogRow extends RowDataPacket {
  nID: number;
  nLevel: number | null;
  bKnownScale: number;
  sJobName: string | null;
  sEventTime: Date | null;
  sSystemName: string | null;
  sDescription: string | null;
}

export const logRoutes = Router();

/**
 * 서버 하나의 기록. `:id` 는 숫자 서버 id 또는 `vm-…` 이다.
 *
 * `log_event_*` 가 `sSystemName` 으로만 묶여 있어 그 값으로 찾는다. 우리가 만든 행은
 * `sSystemName` 에 vm_id 가 들어 있고(§9.4), 레거시 행은 hostname 이 들어 있다 —
 * **둘 다 찾아본다.** 한쪽만 보면 옛 기록이 통째로 안 보인다.
 */
logRoutes.get(
  '/servers/:id/logs',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const names = await namesOf(req);
    res.json(await collect(names, req));
  }),
);

/** migration 하나의 기록 — source VM 과 target VM 들의 것을 합친다. */
logRoutes.get(
  '/migrations/:id/logs',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const n = Number(req.params.id);
    if (!Number.isSafeInteger(n) || n <= 0) throw badRequest('invalid_field', 'id');
    const [rows] = await pool.query<(RowDataPacket & { sSourceVMID: string | null })[]>(
      'SELECT sSourceVMID FROM migration WHERE nID = ?',
      [n],
    );
    if (rows.length === 0) throw notFound('migration_not_found');
    const [targets] = await pool.query<(RowDataPacket & { sVMID: string | null })[]>(
      'SELECT sVMID FROM migration_target WHERE nMigrationID = ? AND sVMID IS NOT NULL',
      [n],
    );
    const names = [rows[0]!.sSourceVMID, ...targets.map((t) => t.sVMID)].filter(
      (v): v is string => typeof v === 'string' && v.length > 0,
    );
    if (names.length === 0) {
      // target 이 아직 등록 전이면 이름이 없다. 빈 목록이 맞다 — 404 가 아니다.
      res.json({ items: [], total: 0, names: [] });
      return;
    }
    res.json(await collect(names, req));
  }),
);

// --- 도우미 ------------------------------------------------------------------

/** 그 서버를 가리키는 이름들 — vm_id 와 hostname 둘 다. */
async function namesOf(req: Request): Promise<string[]> {
  const p = req.params.id;
  const raw = typeof p === 'string' ? p : '';
  const [rows] = /^\d+$/.test(raw)
    ? await pool.query<RowDataPacket[]>(
        `SELECT b.sSystemName, b.sHostName, v.sVMID FROM server_basic b
           LEFT JOIN vm_server v ON v.nServerID = b.nID WHERE b.nID = ?`,
        [Number(raw)],
      )
    : await pool.query<RowDataPacket[]>(
        `SELECT b.sSystemName, b.sHostName, v.sVMID FROM vm_server v
           JOIN server_basic b ON b.nID = v.nServerID WHERE v.sVMID = ?`,
        [raw],
      );
  const r = rows[0];
  if (!r) throw notFound('server_not_found');
  const names = [r.sSystemName, r.sHostName, r.sVMID].filter(
    (v): v is string => typeof v === 'string' && v.length > 0,
  );
  return [...new Set(names)];
}

async function collect(names: string[], req: Request) {
  const limit = Math.min(Number(req.query.limit) || 200, 1000);
  const wanted = pickSources(req.query.source);
  const holes = names.map(() => '?').join(',');

  const all: (LogRow & { source: Source })[] = [];
  for (const src of wanted) {
    const [rows] = await pool.query<LogRow[]>(
      `${SELECT[src]}
        WHERE sSystemName IN (${holes})
        ORDER BY sEventTime DESC, nID DESC
        LIMIT ?`,
      [...names, limit],
    );
    all.push(...rows.map((r) => ({ ...r, source: src })));
  }

  // 표마다 따로 읽었으니 여기서 시간순으로 합친다. 시각이 없는 행은 뒤로 보낸다 —
  // 위로 올리면 최신처럼 보인다.
  all.sort((a, b) => {
    const ta = a.sEventTime ? new Date(a.sEventTime).getTime() : -Infinity;
    const tb = b.sEventTime ? new Date(b.sEventTime).getTime() : -Infinity;
    return tb - ta;
  });

  return {
    names,
    total: all.length,
    items: all.slice(0, limit).map((r) => ({
      source: r.source,
      id: r.nID,
      // 척도를 아는 출처만 이름을 붙인다(위 SELECT 주석 참고).
      type: r.bKnownScale === 1 && r.nLevel !== null ? (EVENT_TYPES[r.nLevel] ?? null) : null,
      level_code: r.nLevel,
      job: r.sJobName,
      at: r.sEventTime,
      system_name: r.sSystemName,
      message: r.sDescription,
    })),
  };
}

function pickSources(raw: unknown): Source[] {
  if (typeof raw !== 'string' || raw === '') return [...SOURCES];
  const picked = raw.split(',').map((s) => s.trim());
  for (const s of picked) {
    if (!(SOURCES as readonly string[]).includes(s)) {
      throw badRequest('invalid_query', `source 는 ${SOURCES.join(' · ')} 중에서 고른다`);
    }
  }
  return picked as Source[];
}
