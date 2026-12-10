import type { PoolConnection } from 'mysql2/promise';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, requireObject, requireString } from '../errors.js';

/**
 * agent 인벤토리 수신 (`/report/v1/resources`).
 *
 * 계약: agent 인벤토리 보고 (`mig.agent.inventory.v1`).
 * 대상 표는 제품 쪽 `server_basic` · `server_disk` · `server_partition` ·
 * `server_network` 이고, vm_id 와의 연결은 우리 표 `vm_server` 가 들고 있다
 * (제품 표에 칼럼을 더하지 않는 이유는 0003 마이그레이션 머리말에 있다).
 *
 * 합의된 것 셋:
 *   - **디스크 · 파티션 · 네트워크는 매번 통째로 교체한다.** agent 는 델타를 보내지
 *     않는다 — 전체를 보내거나 아무것도 안 보내거나 둘 중 하나다. 통째 교체가
 *     유일하게 일관된 해석이다
 *   - `sIPAddress`(공인 IP)는 **요청 출발지**로 rest-api 가 채운다
 *   - `notes` 는 사람이 읽는 값이라 파싱하지 않고 로그로만 남긴다. 반쯤 빈 인벤토리의
 *     이유가 거기 적혀 있다(예: "partition table not readable (needs root)")
 *
 * 빈 값 규칙은 등록과 같다 — **모르는 필드는 아예 빠져서 온다**(`""` 가 아니다).
 */

interface Inventory {
  basic: Record<string, unknown>;
  disks: Record<string, unknown>[];
  partitions: Record<string, unknown>[];
  networks: Record<string, unknown>[];
  notes: string[];
}

const MAX_ROWS = 512;

export function parse(body: Record<string, unknown>): Inventory {
  return {
    basic: requireObject(body.basic ?? {}, 'basic'),
    disks: rows(body.disks, 'disks'),
    partitions: rows(body.partitions, 'partitions'),
    networks: rows(body.networks, 'networks'),
    notes: Array.isArray(body.notes)
      ? body.notes.filter((n): n is string => typeof n === 'string').slice(0, 64)
      : [],
  };
}

function rows(raw: unknown, field: string): Record<string, unknown>[] {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) throw badRequest('invalid_field', `${field} 는 배열이어야 한다`);
  if (raw.length > MAX_ROWS) throw badRequest('invalid_field', `${field} 가 ${MAX_ROWS}건을 넘는다`);
  return raw.map((r, i) => requireObject(r, `${field}[${i}]`));
}

/**
 * 인벤토리를 적는다. 전부 한 트랜잭션이다 — 자식 표를 지우고 새로 넣는 사이에
 * 실패하면 그 VM 의 디스크 목록이 빈 상태로 남는다.
 */
export async function store(
  vmId: string,
  inv: Inventory,
  sourceIp: string | undefined,
): Promise<{ serverId: number; created: boolean }> {
  const conn = await pool.getConnection();
  try {
    await conn.beginTransaction();

    const [mapRows] = await conn.query<(RowDataPacket & { nServerID: number; sSystemName: string })[]>(
      'SELECT nServerID, sSystemName FROM vm_server WHERE sVMID = ? FOR UPDATE',
      [vmId],
    );
    let serverId = mapRows[0]?.nServerID;
    let created = false;

    // sSystemName 은 제품 표에서 자식 행까지 함께 쓰는 키다. hostname 은 바뀔 수
    // 있으므로 **vm_id 를 그 자리에 쓴다**(안정적이고 유일하다). 사람이 보는 이름은
    // sHostName · sSystemNameDisplay 가 들고 있다.
    const systemName = mapRows[0]?.sSystemName ?? vmId;
    const b = inv.basic;

    const cols = {
      sSystemName: systemName,
      sSystemNameDisplay: str(b.hostname, 128),
      sHostName: str(b.hostname, 128),
      sAgentVersion: str(b.agent_version, 64),
      sOSVersion: joinOs(b.os_name, b.os_version),
      sKernelVersion: str(b.kernel_version, 64),
      sIPAddress: str(sourceIp, 64),
      sPrivateIPAddress: str(b.private_ips, 128),
      sModel: str(b.model, 64),
      sManufacturer: str(b.manufacturer, 64),
      sSystemType: str(b.system_type, 64),
      sCPUName: str(b.cpu_model, 64),
      sNumberOfProcessors: num(b.cpu_count),
      sTotalPhysicalMemory: num(b.memory_bytes),
      sProductID: str(b.product_uuid, 128),
      sLastUpdateTime: nowStamp(),
    };

    if (serverId === undefined) {
      const keys = Object.keys(cols);
      const [res] = await conn.execute<ResultSetHeader>(
        `INSERT INTO server_basic (${keys.map((k) => `\`${k}\``).join(', ')})
         VALUES (${keys.map(() => '?').join(', ')})`,
        Object.values(cols),
      );
      serverId = res.insertId;
      created = true;
      await conn.execute(
        `INSERT INTO vm_server (sVMID, nServerID, sSystemName, dtLastInventoryAt)
         VALUES (?, ?, ?, UTC_TIMESTAMP(3))`,
        [vmId, serverId, systemName],
      );
    } else {
      const keys = Object.keys(cols).filter((k) => k !== 'sSystemName');
      await conn.execute(
        `UPDATE server_basic SET ${keys.map((k) => `\`${k}\` = ?`).join(', ')} WHERE nID = ?`,
        [...keys.map((k) => cols[k as keyof typeof cols]), serverId],
      );
      await conn.execute(
        'UPDATE vm_server SET dtLastInventoryAt = UTC_TIMESTAMP(3) WHERE sVMID = ?',
        [vmId],
      );
    }

    // ---- 자식 표는 통째로 교체한다 ----
    for (const table of ['server_disk', 'server_partition', 'server_network']) {
      await conn.execute(`DELETE FROM ${table} WHERE nServerID = ?`, [serverId]);
    }

    for (const d of inv.disks) {
      await conn.execute(
        `INSERT INTO server_disk
           (sSystemName, nServerID, nDiskNum, sDiskSize, sDevice, sVender, sDiskCaption, sLastUpdateTime)
         VALUES (?, ?, ?, ?, ?, ?, ?, UTC_TIMESTAMP())`,
        [systemName, serverId, int(d.number), num(d.size_bytes), str(d.device, 128),
         str(d.vendor, 128), str(d.label, 128)],
      );
    }
    for (const p of inv.partitions) {
      await conn.execute(
        `INSERT INTO server_partition
           (sSystemName, nServerID, nDiskNum, nPartitionNum, nPartSize, nPartUsed, nPartFree,
            sDevice, sFileSystem, sLetter, sLastUpdateTime)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [systemName, serverId, int(p.disk_number), int(p.number), int(p.size_bytes),
         int(p.used_bytes), int(p.free_bytes), str(p.device, 64), str(p.filesystem, 64),
         str(p.mount_point, 64), nowStamp()],
      );
    }
    // 칼럼 이름은 제품 스키마 그대로다 — sNetworkName · sSubnet · sGateway ·
    // sMacaddress 이고 sDevice 는 **없다**. 길이도 varchar(32) 다.
    for (const n of inv.networks) {
      await conn.execute(
        `INSERT INTO server_network
           (sSystemName, nServerID, sNetworkName, sMacaddress, sIPAddress, sSubnet, sGateway, sLastUpdateTime)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
        [systemName, serverId, str(n.name, 128), str(n.mac, 32), str(n.ip, 32),
         str(n.netmask, 32), str(n.gateway, 32), nowStamp()],
      );
    }

    await conn.commit();
    return { serverId: serverId!, created };
  } catch (err) {
    await conn.rollback();
    throw err;
  } finally {
    conn.release();
  }
}

const nowStamp = () => new Date().toISOString().slice(0, 19).replace('T', ' ');

function str(v: unknown, max: number): string | null {
  if (typeof v !== 'string' || v.length === 0) return null;
  return v.slice(0, max);
}
/** 제품 표가 크기·개수를 varchar 로 들고 있어 문자열로 넣는다(레거시 스키마). */
function num(v: unknown): string | null {
  if (typeof v === 'number' && Number.isFinite(v)) return String(v);
  if (typeof v === 'string' && v.length > 0) return v;
  return null;
}
function int(v: unknown): number | null {
  if (typeof v === 'number' && Number.isFinite(v)) return Math.trunc(v);
  if (typeof v === 'string' && v !== '' && Number.isFinite(Number(v))) return Math.trunc(Number(v));
  return null;
}
function joinOs(name: unknown, version: unknown): string | null {
  const parts = [name, version].filter((p): p is string => typeof p === 'string' && p.length > 0);
  return parts.length ? parts.join(' ').slice(0, 128) : null;
}
