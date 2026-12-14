import { Router, type Request, type Response, type NextFunction } from 'express';
import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { config } from '../config.js';
import { badRequest, notFound, requireObject, requireString } from '../errors.js';
import { requireRole } from './auth.js';

/**
 * server — VM 인벤토리 (`server_basic` + 자식 표).
 *
 * **생성 엔드포인트가 없다.** source VM 은 agent 가 깔리면서 `/report/v1/register` 로
 * 스스로 등록하고, 인벤토리는 `/report/v1/resources` 로 들어온다. 손으로 만드는 경로를
 * 같이 열면 같은 VM 이 두 행으로 생기고 어느 쪽이 참인지 알 수 없다(설계서 §4.2).
 * 참고로 **ZDM-API-V2 의 `server.routes.ts` 에도 `POST`·`PUT` 이 없다** — 기존 제품도
 * 같은 판단을 했다.
 *
 * 수정은 `PATCH` 로 좁힌다. 표시 이름 같은 **사람이 정하는 메타**는 고칠 수 있어야
 * 하지만, OS · IP · 디스크처럼 **VM 이 보고하는 사실**은 사람이 고칠 것이 아니다.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

interface ServerRow extends RowDataPacket {
  nID: number;
  sSystemName: string | null;
  sSystemNameDisplay: string | null;
  sHostName: string | null;
  sOSVersion: string | null;
  sKernelVersion: string | null;
  sIPAddress: string | null;
  sPrivateIPAddress: string | null;
  sCPUName: string | null;
  sNumberOfProcessors: string | null;
  sTotalPhysicalMemory: string | null;
  sSystemType: string | null;
  sAgentVersion: string | null;
  sStatus: string | null;
  sLastUpdateTime: string | null;
  sVMID: string | null;
  dtLastInventoryAt: Date | null;
}

/**
 * `vm_server` 를 LEFT JOIN 한다 — 레거시 제품이 만든 행에는 vm_id 가 없다.
 * INNER JOIN 으로 묶으면 그 행들이 목록에서 통째로 사라진다.
 */
const BASE = `
  SELECT b.nID, b.sSystemName, b.sSystemNameDisplay, b.sHostName, b.sOSVersion,
         b.sKernelVersion, b.sIPAddress, b.sPrivateIPAddress, b.sCPUName,
         b.sNumberOfProcessors, b.sTotalPhysicalMemory, b.sSystemType,
         b.sAgentVersion, b.sStatus, b.sLastUpdateTime,
         v.sVMID, v.dtLastInventoryAt
    FROM server_basic b
    LEFT JOIN vm_server v ON v.nServerID = b.nID`;

/** 연락 상태. `unknown` 은 "아직 한 번도 보고하지 않았다" 이고 오류가 아니다. */
const CONNECTIONS = ['online', 'stale', 'offline', 'unknown'] as const;
type Connection = (typeof CONNECTIONS)[number];

/**
 * **`sStatus` 를 읽지 않고 마지막 보고 시각에서 계산한다.**
 *
 * `server_basic.sStatus`(제품 주석: "서버 연결상태")에는 **쓰는 코드가 없었다** —
 * 2026-09-29 실측으로 8행 전부 NULL 이었고, agent 가 그 필드를 보내지 않으므로
 * 앞으로도 비어 있다. 그래서 화면의 "상태" 칸이 늘 비었다.
 *
 * **저장하지 않고 계산하는 이유**: "지금 연결돼 있나" 는 시간이 지나면 저절로 바뀌는
 * 값이다. 저장하면 반드시 낡는다 — 저장된 `online` 이 30분 전 것이면 그것은 거짓이고,
 * 그 거짓을 지우려면 주기적으로 도는 또 다른 쓰기 주체가 필요해진다. 진실의 원천
 * (`dtLastInventoryAt`)이 이미 있으므로 읽을 때 계산하는 편이 항상 정확하다.
 *
 * `sStatus` 는 응답에 `status` 로 **그대로 남겨 둔다** — 레거시(`ZDM-API-V2`)가 그
 * 칼럼을 읽으므로 뜻을 바꾸지 않는다. 새 값은 `connection` 이다.
 */
function connectionOf(last: Date | null): Connection {
  if (!last) return 'unknown';
  const idleSec = (Date.now() - last.getTime()) / 1000;
  if (idleSec > config.report.offlineAfterSec) return 'offline';
  if (idleSec > config.report.staleAfterSec) return 'stale';
  return 'online';
}

const view = (r: ServerRow) => ({
  id: r.nID,
  vm_id: r.sVMID,
  system_name: r.sSystemName,
  display_name: r.sSystemNameDisplay,
  hostname: r.sHostName,
  os: r.sOSVersion,
  kernel: r.sKernelVersion,
  ip: r.sIPAddress,
  private_ips: r.sPrivateIPAddress,
  cpu: r.sCPUName,
  cpu_count: r.sNumberOfProcessors,
  memory_bytes: r.sTotalPhysicalMemory,
  system_type: r.sSystemType,
  agent_version: r.sAgentVersion,
  // 제품 칼럼 그대로. **지금은 항상 null 이다** — 위 connectionOf 주석 참고.
  status: r.sStatus,
  /** 마지막 보고 시각에서 계산한 연락 상태 — 생사 판단은 이것으로 한다. */
  connection: connectionOf(r.dtLastInventoryAt),
  last_update: r.sLastUpdateTime,
  // 인벤토리는 agent 가 내용이 바뀔 때만 보내고 변화가 없어도 24시간마다 한 번 보낸다.
  // 이 값이 하루보다 오래 묵었으면 그 VM 의 보고가 끊긴 것이다.
  last_inventory_at: r.dtLastInventoryAt,
});

export const serverRoutes = Router();

serverRoutes.get(
  '/servers',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const limit = Math.min(Number(req.query.limit) || 100, 500);
    const offset = Math.max(Number(req.query.offset) || 0, 0);

    // **거르기는 SQL 에서 한다.** 가져온 뒤에 걸러 내면 `total` 이 필터와 어긋나
    // 화면이 없는 페이지를 만든다(§2.2 의 "total 은 필터를 적용한 개수" 규칙).
    const conn = req.query.connection;
    let where = '';
    const args: unknown[] = [];
    if (typeof conn === 'string' && conn !== '') {
      if (!(CONNECTIONS as readonly string[]).includes(conn)) {
        throw badRequest('invalid_query', `connection 은 ${CONNECTIONS.join(' · ')} 중 하나다`);
      }
      const idle = 'TIMESTAMPDIFF(SECOND, v.dtLastInventoryAt, UTC_TIMESTAMP(3))';
      if (conn === 'unknown') where = 'WHERE v.dtLastInventoryAt IS NULL';
      else if (conn === 'offline') where = `WHERE ${idle} > ?`, args.push(config.report.offlineAfterSec);
      else if (conn === 'stale')
        (where = `WHERE ${idle} > ? AND ${idle} <= ?`),
          args.push(config.report.staleAfterSec, config.report.offlineAfterSec);
      else (where = `WHERE ${idle} <= ?`), args.push(config.report.staleAfterSec);
    }

    const [rows] = await pool.query<ServerRow[]>(
      `${BASE} ${where} ORDER BY b.nID DESC LIMIT ? OFFSET ?`,
      [...args, limit, offset],
    );
    const [cnt] = await pool.query<(RowDataPacket & { total: number })[]>(
      `SELECT COUNT(*) AS total FROM server_basic b
         LEFT JOIN vm_server v ON v.nServerID = b.nID ${where}`,
      args,
    );
    res.json({ items: rows.map(view), total: cnt[0]?.total ?? 0, limit, offset });
  }),
);

serverRoutes.get(
  '/servers/:id',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const r = await load(req);
    const [disks] = await pool.query<RowDataPacket[]>(
      'SELECT nDiskNum, sDevice, sDiskSize, sVender, sDiskCaption FROM server_disk WHERE nServerID = ? ORDER BY nDiskNum',
      [r.nID],
    );
    const [parts] = await pool.query<RowDataPacket[]>(
      `SELECT nDiskNum, nPartitionNum, sDevice, nPartSize, nPartUsed, nPartFree, sFileSystem, sLetter
         FROM server_partition WHERE nServerID = ? ORDER BY nDiskNum, nPartitionNum`,
      [r.nID],
    );
    const [nets] = await pool.query<RowDataPacket[]>(
      'SELECT sNetworkName, sMacaddress, sIPAddress, sSubnet, sGateway FROM server_network WHERE nServerID = ?',
      [r.nID],
    );
    res.json({ ...view(r), disks, partitions: parts, networks: nets });
  }),
);

/** 사람이 정하는 메타만 고친다. VM 이 보고하는 사실은 여기서 못 바꾼다. */
serverRoutes.patch(
  '/servers/:id',
  requireRole('operator'),
  wrap(async (req, res) => {
    const r = await load(req);
    const b = requireObject(req.body, 'server 본문');
    const display = requireString(b, 'display_name', { max: 128, optional: true });
    if (display === undefined) throw badRequest('nothing_to_update', '고칠 필드가 없다');
    await pool.execute('UPDATE server_basic SET sSystemNameDisplay = ? WHERE nID = ?', [
      display,
      r.nID,
    ]);
    res.json(view(await byId(r.nID)));
  }),
);

/**
 * 삭제. 자식 표와 `vm_server` 연결까지 함께 지운다 — 제품 표에 외래 키가 없어
 * 자동으로 지워지지 않고, 남으면 다음에 같은 `nServerID` 가 재사용될 때 **남의
 * 디스크 목록이 붙는다.**
 */
serverRoutes.delete(
  '/servers/:id',
  requireRole('operator'),
  wrap(async (req, res) => {
    const r = await load(req);
    const conn = await pool.getConnection();
    try {
      await conn.beginTransaction();
      for (const t of ['server_disk', 'server_partition', 'server_network']) {
        await conn.execute(`DELETE FROM ${t} WHERE nServerID = ?`, [r.nID]);
      }
      await conn.execute('DELETE FROM vm_server WHERE nServerID = ?', [r.nID]);
      await conn.execute('DELETE FROM server_basic WHERE nID = ?', [r.nID]);
      await conn.commit();
    } catch (err) {
      await conn.rollback();
      throw err;
    } finally {
      conn.release();
    }
    res.json({ id: r.nID, vm_id: r.sVMID, deleted: true });
  }),
);

// --- 도우미 ------------------------------------------------------------------

/** `:id` 는 숫자 서버 id 또는 `vm-…` 형태의 vm_id 를 받는다. */
async function load(req: Request): Promise<ServerRow> {
  // Express 5 의 params 타입은 배열도 허용한다(와일드카드 경로 때문). 여기는
  // 단일 값만 오지만 타입을 좁혀 둔다.
  const p = req.params.id;
  const raw = typeof p === 'string' ? p : '';
  const [rows] = /^\d+$/.test(raw)
    ? await pool.query<ServerRow[]>(`${BASE} WHERE b.nID = ?`, [Number(raw)])
    : await pool.query<ServerRow[]>(`${BASE} WHERE v.sVMID = ?`, [raw]);
  const r = rows[0];
  if (!r) throw notFound('server_not_found');
  return r;
}

async function byId(n: number): Promise<ServerRow> {
  const [rows] = await pool.query<ServerRow[]>(`${BASE} WHERE b.nID = ?`, [n]);
  return rows[0]!;
}
