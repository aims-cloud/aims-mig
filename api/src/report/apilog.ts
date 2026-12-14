import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { config } from '../config.js';
import { log, setSink, type Entry } from '../log.js';
import * as logfile from './logfile.js';

/**
 * rest-api 자기 로그를 **그 마이그레이션의 기록으로** 남긴다.
 *
 * `log.ts` 의 싱크 구현이다. 방침은 한 마이그레이션에 관여한 모든
 * 부분의 로그를 DB 에 모은다 — api 자기 로그까지.
 *
 * ## `docker logs` 를 긁지 않는 이유
 *
 * **2026-10-06 에 실제로 잃었다** — api 컨테이너를 재생성하자 `migration 55` 의 api
 * 로그가 7줄만 남았다. 호스트 데몬이 `max-size 10m` · `max-file 3` 으로 회전시키므로 긴
 * 작업의 앞부분이 사라지고, 재기동이 같은 줄을 두 번 넣고, 포맷을 바꾸면 긁는 쪽이 조용히
 * 깨진다. DB 사본은 **두 번째 사본**이고 컨테이너 로그와 서로를 메운다.
 *
 * ## 솔직히 적어 둘 것 — 이 줄들은 "파일" 이 아니다
 *
 * `migration_log_file` 은 **파일 통째**를 담도록 만든 표이고 `bComplete`·`nOriginalBytes`
 * 가 "원본 전부인가" 를 말한다. api 로그는 흐르는 줄이라 그 뜻이 그대로 맞지 않는다.
 * 그래서 이 소스에서는 뜻을 이렇게 **좁혀서** 쓴다:
 *
 * | 칼럼 | `sSource='api'` 에서의 뜻 |
 * |---|---|
 * | 한 행 | 한 번의 flush 에 모인 줄 묶음(**조각**) |
 * | `bComplete` | **그 조각이 온전한가** — 전체 api 로그가 완전한가가 아니다 |
 * | 전체 로그 | 같은 `nMigrationID` 의 `sSource='api'` 행을 `nID` 순으로 이어붙인 것 |
 *
 * **빠질 수 있는 자리가 둘이다**: ① flush 전에 프로세스가 죽으면 그 창의 줄은 없다.
 * ② DB 가 막혀 버퍼 상한을 넘기면 **가장 오래된 조각부터** 버린다(아래 `MAX_BUFFER`).
 * 둘 다 일어나면 행은 있는데 중간이 빈다 — **`nID` 가 연속이라고 줄이 연속인 것은 아니다.**
 * 그 사실을 아는 것이 이 표를 기록으로 쓰는 조건이다.
 *
 * ## 핫 패스에서 DB 를 기다리지 않는다
 *
 * 로그 한 줄마다 DB 왕복을 걸면 **진행률 핸들러에서 방금 없앤 지연을 다시 들여온다**
 * (항목당 5회 × 200줄 = 1,000회가 agent 의 15초 제한을 넘겼다). 그래서 `log.ts` 의
 * `emit` 은 이 싱크를 **부르기만 하고 기다리지 않으며**, 여기서는 메모리에 쌓고 주기적으로
 * 쓴다.
 */

interface Pending extends Entry {
  /** 아직 `migrationId` 를 모르면 flush 때 `targetId`·`commandId` 로 되짚는다. */
  migrationId?: number | null;
}

/**
 * 버퍼 상한(줄 수). 넘으면 **가장 오래된 것부터** 버린다.
 *
 * DB 가 막힌 동안 무한정 쌓으면 api 가 메모리로 죽는다 — 로그를 남기려다 서비스를 잃는
 * 것은 거래가 안 된다. **오래된 것부터** 버리는 쪽은 agent 의 진행률 큐와 같은 선택이고,
 * 같은 약점을 갖는다(실패 원인은 대개 초반에 있다). 그래서 버릴 때 **버렸다는 사실을
 * 콘솔에 남긴다** — 조용히 버리면 나중에 빈 구간의 이유를 알 수 없다.
 */
const MAX_BUFFER = 5000;

let buffer: Pending[] = [];
let dropped = 0;
let timer: NodeJS.Timeout | undefined;
let flushing = false;

function onEntry(e: Entry): void {
  if (buffer.length >= MAX_BUFFER) {
    buffer.shift();
    dropped++;
  }
  buffer.push(e);
}

/** `targetId`·`commandId` 만 아는 항목의 `migrationId` 를 한 번에 되짚는다. */
async function resolve(items: Pending[]): Promise<void> {
  const targetIds = [...new Set(items.filter((i) => i.migrationId == null && i.targetId != null).map((i) => i.targetId!))];
  const commandIds = [...new Set(items.filter((i) => i.migrationId == null && i.targetId == null && i.commandId != null).map((i) => i.commandId!))];

  if (targetIds.length > 0) {
    const [rows] = await pool.query<(RowDataPacket & { nID: number; nMigrationID: number })[]>(
      `SELECT nID, nMigrationID FROM migration_target WHERE nID IN (${targetIds.map(() => '?').join(',')})`,
      targetIds,
    );
    const by = new Map(rows.map((r) => [r.nID, r.nMigrationID]));
    for (const i of items) {
      if (i.migrationId == null && i.targetId != null) i.migrationId = by.get(i.targetId) ?? null;
    }
  }
  if (commandIds.length > 0) {
    const [rows] = await pool.query<(RowDataPacket & { nCommandID: number; nMigrationID: number })[]>(
      `SELECT nCommandID, nMigrationID FROM migration_command WHERE nCommandID IN (${commandIds.map(() => '?').join(',')})`,
      commandIds,
    );
    const by = new Map(rows.map((r) => [r.nCommandID, r.nMigrationID]));
    for (const i of items) {
      if (i.migrationId == null && i.commandId != null) i.migrationId = by.get(i.commandId) ?? null;
    }
  }
}

function render(e: Pending): string {
  const at = e.at.toISOString().replace('T', ' ').slice(0, 23);
  const lvl = e.level === 'info' ? 'INFO ' : e.level === 'warn' ? 'WARN ' : 'ERROR';
  return `${at} ${lvl} [${e.tag}] ${e.text}`;
}

/**
 * 모인 줄을 마이그레이션별로 한 행씩 쓴다. **던지지 않는다.**
 *
 * 쓰지 못한 줄은 **버퍼에 되돌린다** — DB 가 잠깐 막힌 것이 로그 손실이 되지 않게.
 * 되돌린 뒤 상한을 넘으면 그때 `MAX_BUFFER` 규칙이 적용된다.
 */
export async function flush(): Promise<void> {
  if (flushing || buffer.length === 0) return;
  flushing = true;
  const taken = buffer;
  buffer = [];
  try {
    await resolve(taken);
    const byMigration = new Map<number, Pending[]>();
    const orphans: Pending[] = [];
    for (const e of taken) {
      if (e.migrationId == null) {
        orphans.push(e);
        continue;
      }
      const list = byMigration.get(e.migrationId);
      if (list) list.push(e);
      else byMigration.set(e.migrationId, [e]);
    }
    // **되짚지 못한 것은 버린다.** 어느 마이그레이션의 것도 아닌 줄을 넣을 자리가 없고
    // (`nMigrationID` NOT NULL), 짐작해서 넣으면 남의 기록이 된다. 콘솔에는 이미 찍혔다.
    if (orphans.length > 0) {
      log.info('api-log', `${orphans.length}줄은 마이그레이션을 되짚지 못해 저장하지 않았다`);
    }

    for (const [migrationId, items] of byMigration) {
      const text = items.map(render).join('\n') + '\n';
      const first = items[0]!;
      await logfile.store({
        migrationId,
        commandId: first.commandId ?? null,
        targetId: first.targetId ?? null,
        vmId: first.vmId ?? null,
        source: 'api',
        kind: 'api',
        name: 'api.log',
        content: Buffer.from(text, 'utf8'),
        // **그 조각이 온전하다**는 뜻이다 — 전체 api 로그가 완전하다는 뜻이 아니다
        // (이 모듈 머리말의 표).
        complete: true,
        idempotencyKey: `api:${migrationId}:${first.at.getTime()}:${items.length}`,
        at: first.at,
      });
    }
    if (dropped > 0) {
      log.warn('api-log', `버퍼 상한(${MAX_BUFFER})을 넘겨 ${dropped}줄을 버렸다`);
      dropped = 0;
    }
  } catch (err) {
    // 쓰지 못했다 — 되돌려 다음 주기에 다시 시도한다.
    buffer = taken.concat(buffer);
    console.error(`[api-log] flush 실패 (${taken.length}줄 되돌림): ${(err as Error).message}`);
  } finally {
    flushing = false;
  }
}

/** 싱크를 켠다. `apiLogFlushSec` 이 `0` 이면 켜지 않는다. */
export function start(): void {
  if (config.report.apiLogFlushSec <= 0) return;
  setSink(onEntry);
  timer = setInterval(() => {
    flush().catch(() => undefined);
  }, config.report.apiLogFlushSec * 1000);
  timer.unref();
}

/** 종료할 때 남은 것을 쓴다. **여기서 기다리는 것이 맞다** — 안 쓰면 그 창이 빈다. */
export async function stop(): Promise<void> {
  setSink(null);
  if (timer) clearInterval(timer);
  await flush();
}
