import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';

/**
 * 보고 멱등.
 *
 * agent 는 네트워크가 끊기면 outbox 에 쌓았다가 복구 후 재전송하고, 401 로 재등록한
 * 뒤에도 **같은 멱등키로 다시** 보낸다. 중복은 반드시 생긴다.
 *
 * 키는 agent 가 싣는 idempotency_key 를 **그대로** 쓴다.
 * (vm_id, command_id, event) 로 접으면 안 된다 — progress 는 명령 하나에 수백 번
 * 오므로 첫 1건만 남고 전부 버려진다. 생애주기 이벤트는
 * <vm_id>:<command_id>:<event> 결정값, 진행률은 거기에 시각을 섞은 매번 다른 값이다.
 * keepalive 도 새 키로 온다(같은 키면 접혀서 "살아 있다" 신호가 사라진다).
 *
 * 돌려주는 값이 false 면 **이미 처리한 보고**다. 호출자는 아무것도 하지 않고 202 로
 * 답해야 한다 — 409 를 주면 agent 가 버릴지 재시도할지 애매해지고 결과도 같다.
 */
export async function claim(
  key: string,
  vmId: string,
  commandId: number | null,
  event: string,
): Promise<boolean> {
  const [res] = await pool.execute<ResultSetHeader>(
    `INSERT IGNORE INTO report_dedup (sIdempotencyKey, sVMID, nCommandID, sEvent, dtReceivedAt)
     VALUES (?, ?, ?, ?, UTC_TIMESTAMP(3))`,
    [key, vmId, commandId, event],
  );
  return res.affectedRows > 0;
}

export interface ClaimInput {
  key: string;
  vmId: string;
  commandId: number | null;
  event: string;
}

/**
 * 여러 건을 **두 번 왕복으로** 선점한다. 돌려주는 것은 **처음 본 키**의 집합이다.
 *
 * 건당 `claim()` 을 부르면 왕복이 건수만큼 난다. 진행률 배치가 최대 200건이라
 * 그것만으로 200회이고, 2026-10-02 에 **agent 의 15초 제한을 넘겨** 배치가 버려지고
 * 재전송돼 같은 보고가 두 번 처리됐다(역순 INSERT·현재값 뒷걸음질의 뿌리).
 *
 * **경합 한 가지를 받아들인다.** "조회 → 없는 것만 삽입" 사이에 같은 키의 다른 요청이
 * 끼면 **둘 다 처음 본 것으로 판정**될 수 있다. 유일 키가 중복 저장은 막지만 중복
 * **적용**은 막지 못한다. 진행률은 같은 값을 두 번 써도 결과가 같아서 괜찮다 —
 * **중복 적용이 위험한 면(`/register` 등)에는 이것을 쓰지 않는다.** 거기는 건당
 * `claim()` 이 맞다.
 */
export async function claimMany(inputs: ClaimInput[]): Promise<Set<string>> {
  if (inputs.length === 0) return new Set();
  // 같은 배치에 같은 키가 두 번 들어 있을 수 있다 — 먼저 접는다.
  const uniq = new Map<string, ClaimInput>();
  for (const i of inputs) if (!uniq.has(i.key)) uniq.set(i.key, i);
  const list = [...uniq.values()];

  const holes = list.map(() => '?').join(',');
  const [seen] = await pool.query<(RowDataPacket & { sIdempotencyKey: string })[]>(
    `SELECT sIdempotencyKey FROM report_dedup WHERE sIdempotencyKey IN (${holes})`,
    list.map((i) => i.key),
  );
  const already = new Set(seen.map((r) => r.sIdempotencyKey));
  const fresh = list.filter((i) => !already.has(i.key));
  if (fresh.length > 0) {
    await pool.query(
      `INSERT IGNORE INTO report_dedup
         (sIdempotencyKey, sVMID, nCommandID, sEvent, dtReceivedAt)
       VALUES ` + fresh.map(() => '(?, ?, ?, ?, UTC_TIMESTAMP(3))').join(', '),
      fresh.flatMap((i) => [i.key, i.vmId, i.commandId, i.event]),
    );
  }
  return new Set(fresh.map((i) => i.key));
}

/**
 * 보관 기간이 지난 행을 지운다(설계서 §9.2-10).
 *
 * 이 표는 보고가 올 때마다 자란다 — 진행률만 해도 VM 1대가 5초에 한 번씩 넣는다.
 * 지우는 코드가 없으면 조용히 무한정 커진다.
 */
export async function sweep(retentionDays: number): Promise<number> {
  const [res] = await pool.query<ResultSetHeader>(
    `DELETE FROM report_dedup
      WHERE dtReceivedAt < UTC_TIMESTAMP(3) - INTERVAL ? DAY
      LIMIT 10000`,
    [retentionDays],
  );
  return res.affectedRows;
}
