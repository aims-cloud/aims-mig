import type { RowDataPacket } from 'mysql2';
import { pool } from './db.js';
import { config } from './config.js';

/**
 * 이 서비스가 있어야 도는 표들.
 *
 * `SELECT 1` 만으로는 부족하다 — DB 가 붙어 있어도 마이그레이션이 적용되지 않았으면
 * 요청은 전부 500 이 된다. 실제로 그 상태가 한동안 눈에 안 띄었다: 엉뚱한 토큰으로
 * `/register` 를 던지면 **표를 건드리기 전에 401 로 끝나서**, 401 이 온다고 스키마가
 * 적용된 것이 아니다(client 담당이 그렇게 오판할 뻔했다).
 *
 * 그래서 표 존재를 여기서 본다. 없으면 503 이다 — 이 서비스는 그 상태로 일할 수 없다.
 */
const REQUIRED = [
  // 0001_rest_api_schema.sql
  'migration',
  'migration_target',
  'api_token',
  'report_dedup',
  // 0002_vm_identity.sql
  'vm_identity',
  'vm_identity_event',
  // 0003_vm_server_map.sql
  'vm_server',
  // 제품 스키마 (10-api-server-schema.sql) — 인벤토리를 쓸 자리
  'server_basic',
  'server_disk',
  'server_partition',
  'server_network',
] as const;

export interface Health {
  status: 'ok' | 'degraded';
  db: 'up' | 'down';
  missing: string[];
  detail?: string;
}

export async function check(): Promise<Health> {
  try {
    const [rows] = await pool.query<(RowDataPacket & { TABLE_NAME: string })[]>(
      `SELECT TABLE_NAME FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = ? AND TABLE_NAME IN (${REQUIRED.map(() => '?').join(',')})`,
      [config.db.database, ...REQUIRED],
    );
    const present = new Set(rows.map((r) => r.TABLE_NAME));
    const missing = REQUIRED.filter((t) => !present.has(t));
    return {
      status: missing.length === 0 ? 'ok' : 'degraded',
      db: 'up',
      missing,
      ...(missing.length > 0
        ? { detail: 'db/migrations 의 마이그레이션이 적용되지 않았다' }
        : {}),
    };
  } catch (err) {
    return { status: 'degraded', db: 'down', missing: [], detail: (err as Error).message };
  }
}
