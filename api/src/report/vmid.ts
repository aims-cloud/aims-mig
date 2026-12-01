import { randomBytes } from 'node:crypto';
import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';

/**
 * vm_id 발급 (설계서 §9.2-12 — rest-api 가 정하기로 한 운영 파라미터).
 *
 * 형식: vm-<12자리 소문자 hex>. agent 쪽 검증식
 * ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ 안에 들어간다.
 *
 * 왜 순번이 아닌가 — 순번은 지금까지 만든 VM 수가 값에 드러나고, 두 요청이 동시에
 * 들어오면 같은 번호를 집으려고 잠금이 필요해진다. 왜 hostname 기반이 아닌가 —
 * **복원본은 source 의 hostname 을 그대로 들고 뜬다.** 그걸 id 로 쓰면 원본과
 * 복원본이 같은 id 를 갖게 되어 §3.3 의 신원 구분이 처음부터 불가능해진다.
 */
const MAX_TRIES = 5;

export async function allocate(): Promise<string> {
  for (let i = 0; i < MAX_TRIES; i++) {
    const candidate = `vm-${randomBytes(6).toString('hex')}`;
    const [rows] = await pool.query<RowDataPacket[]>(
      `SELECT 1 FROM migration_target WHERE sVMID = ?
       UNION ALL
       SELECT 1 FROM api_token WHERE sKind = 'vm' AND sVMID = ?
       LIMIT 1`,
      [candidate, candidate],
    );
    if (rows.length === 0) return candidate;
  }
  // 48비트에서 5번 연속 충돌은 난수원이 고장났다는 뜻이다. 조용히 넘어가지 않는다.
  throw new Error('vm_id 발급 실패: 연속 충돌');
}
