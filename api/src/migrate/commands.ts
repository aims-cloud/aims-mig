import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { config, requireCmdApiKey } from '../config.js';
import { log } from '../log.js';

/**
 * VM 에 실행 명령을 보낸다 (backup · recovery 등).
 *
 * 명령은 **MQ 서버 제어면**(`POST /api/v1/commands`)으로 넣는다. `mig_manager.vm_command` 에
 * 직접 INSERT 하지 않는다 — MQ 가 지키는 불변식(VM 단위 연속 번호를 행 잠금으로 증가,
 * payload 바이트 원형 보존, lease · 재전달 · dead-letter · TTL)을 여기서 베끼면 두 구현이
 * 갈라지고, 갈라진 증상은 "명령이 순서대로 안 간다" 처럼 원인에서 먼 곳에 나타난다.
 *
 * **`kind` 와 `payload` 는 이 모듈이 정하지 않는다.** 호출자가 넘기는 값을 그대로 싣는다.
 * 어떤 프로그램을 어떤 인자로 돌릴지는 VM 의 `programs.conf` 와 짝을 맞춰 나중에 정해질
 * 값이라, 여기에 박아 두면 그때 코드를 고쳐야 한다. 기본 `kind` 는 설정으로 뺐다.
 */

/** 명령 하나의 발행 결과. */
export interface Enqueued {
  commandId: number;
  seq: number | null;
  /** 이미 보낸 명령이라 다시 보내지 않았다는 뜻. 재시도·중복 호출에서 true 가 된다. */
  reused: boolean;
}

export interface EnqueueInput {
  migrationId: number;
  /** recovery 처럼 target 단위인 명령만. backup 은 원본 VM 단위라 비워 둔다. */
  targetId?: number | null;
  /** `migration.sRequestID`. MQ 의 `request` 와 같은 값이다. */
  requestId: string;
  vmId: string;
  kind: string;
  payload: Record<string, unknown>;
  /** MQ 의 `vm` 객체. `id` 는 이 모듈이 채운다. */
  vm?: Record<string, unknown>;
  ttlSec?: number;
}

/**
 * 호출자가 4xx(우리 잘못, 재시도 무의미)와 5xx·네트워크(일시 장애, 재시도 가치 있음)를
 * 구분할 수 있어야 한다. 같은 예외로 뭉뚱그리면 재시도 정책을 세울 수 없다.
 */
export class CommandEnqueueError extends Error {
  constructor(
    readonly reason: string,
    readonly retryable: boolean,
    readonly status?: number,
  ) {
    super(reason);
    this.name = 'CommandEnqueueError';
  }
}

interface ClaimRow extends RowDataPacket {
  nID: number;
  nCommandID: number | null;
  nSeq: number | null;
  sStatus: string;
  /**
   * 이 자리를 잡은 뒤 지난 시간(ms). **SQL 에서 계산한다** — `dtCreatedAt` 을 받아
   * `Date.now()` 와 비교하면 세션 시간대 해석에 따라 통째로 어긋난다(그 칼럼은
   * `UTC_TIMESTAMP(3)` 로 쓴다). 서버에서 빼면 그 문제가 없다.
   */
  nAgeMs: number | null;
  /**
   * 아래 둘은 `findByCommandId` 가 돌려주는 라우팅 정보다. **선언해 두어야 한다** —
   * `RowDataPacket` 에 인덱스 시그니처가 있어서 선언하지 않으면 `any` 로 통과하고,
   * 컬럼 이름을 잘못 적어도 조용히 `undefined` 가 된다(보고가 아무 데도 안 닿는다).
   */
  nMigrationID: number;
  nTargetID: number | null;
  /** 이 명령을 받은 VM. **남의 명령에 보고하는 것을 막는 근거다**(`report/routes.ts`). */
  sVMID: string | null;
  /**
   * 명령 종류. **보고를 반영할 때 kind 로 갈라야 한다** — target 에 달린 명령이
   * 복구 하나뿐이던 때는 안 봐도 됐지만, 준비 2단계가 생긴 뒤로는 어느 명령의
   * 완료인지에 따라 target 을 끝낼지가 갈린다(2026-09-30, `report/routes.ts`).
   */
  sKind: string;
}

interface CommandItem {
  command_id?: number;
  seq?: number;
  kind?: string;
}

const REQUEST_TIMEOUT_MS = 15_000;

/**
 * 명령 1건.
 *
 * **행을 먼저 만들고 그다음 POST 한다.** 반대 순서면 그 사이에서 죽었을 때 MQ 에는 명령이
 * 있고 우리 기록은 없어, 그 VM 이 무엇을 하는지 아무도 모르는 상태가 된다. 회복할 방법도
 * 없다. 이 순서면 최악이 "행은 있는데 보냈는지 모르는" 상태이고, 그건 MQ 에 물어 맞출 수
 * 있다(`reconcile`).
 *
 * 멱등은 `migration_command` 의 UNIQUE `(sRequestID, sVMID, sKind)` 가 보장한다. MQ 는
 * 중복을 거르지 않으므로(같은 내용을 두 번 POST 하면 명령이 두 개 생긴다) 거르는 것은
 * 이쪽 책임이다.
 */
export async function enqueue(input: EnqueueInput): Promise<Enqueued> {
  const ttlSec = input.ttlSec ?? config.cmdApi.defaultTtlSec;
  const payloadJson = JSON.stringify(input.payload ?? {});

  // 1) 자리 잡기. 이미 있으면 그 행의 상태를 보고 결정한다.
  const claimed = await claim(input, payloadJson);
  if (claimed.sStatus === 'enqueued' && claimed.nCommandID !== null) {
    return { commandId: claimed.nCommandID, seq: claimed.nSeq, reused: true };
  }
  if (claimed.sStatus === 'enqueuing' && claimed.nCommandID === null) {
    // **방금 잡힌 자리는 "죽었다" 가 아니라 "지금 날아가는 중" 이다 — 기다린다**
    // (2026-10-14).
    //
    // 아래 `reconcile` 은 **앞선 시도가 POST 중간에 죽은 경우**를 위한 것인데,
    // `enqueuing` 은 그 경우와 **"다른 호출이 지금 POST 하고 있는 중"** 을 구분하지
    // 못한다. 그래서 동시에 들어온 둘이 **둘 다** "MQ 에 없다" 는 답을 받고 **둘 다
    // POST** 했다 — migration 71 에서 `recovery.start` 가 161·162 로 두 개 생겼고 두
    // 발행 시각의 차이가 **15마이크로초**였다. 그 중복이 복원본에 재배달돼 성공한
    // 복구를 `failed` 로 뒤집었다.
    //
    // 이긴 쪽의 POST 는 보통 수십~수백 ms 다. 그래서 **짧게 기다려 보고** 상대가
    // `nCommandID` 를 적으면 그것을 쓴다. 끝까지 안 나오면 아래 `reconcile` 로 내려가
    // 예전 그대로 동작한다 — **기다림은 경합을 없애는 것이 아니라 창을 좁히는 것**이고,
    // 창을 아예 없애는 것은 `recovery.dispatch()` 의 겹침 방지 쪽이 맡는다.
    const inflight = await waitForInflight(claimed);
    if (inflight) return { ...inflight, reused: true };

    const found = await reconcile(input);
    if (found) {
      await markEnqueued(claimed.nID, found.commandId, found.seq);
      return { ...found, reused: true };
    }
  }

  // 2) 보내기.
  let result: { commandId: number; seq: number | null };
  try {
    result = await post(input, ttlSec);
  } catch (err) {
    const e = err as CommandEnqueueError;
    // 4xx 는 우리 요청이 잘못된 것이라 그대로 다시 보내도 같은 답이다. 행에 남겨 두면
    // 무엇이 왜 실패했는지 보이고, 고쳐서 다시 부르면 이 행을 재사용한다.
    await markFailed(claimed.nID, e.retryable ? 'enqueuing' : 'failed', e.reason);
    throw err;
  }

  // 3) 기록.
  await markEnqueued(claimed.nID, result.commandId, result.seq);
  return { ...result, reused: false };
}

/** backup 실행 콜. `kind` 기본값은 설정에서 온다 — 실제 문자열이 정해지면 env 만 바꾸면 된다. */
export async function enqueueBackup(
  input: Omit<EnqueueInput, 'kind'> & { kind?: string },
): Promise<Enqueued> {
  return enqueue({ ...input, kind: input.kind ?? config.cmdApi.backupKind });
}

/** recovery 실행 콜. */
export async function enqueueRecovery(
  input: Omit<EnqueueInput, 'kind'> & { kind?: string },
): Promise<Enqueued> {
  return enqueue({ ...input, kind: input.kind ?? config.cmdApi.recoveryKind });
}

/**
 * 프로그램 실행 결과를 적는다.
 *
 * `sStatus`(발행 상태)와 **다른 칼럼**이다. MQ 의 "전달됨" 이 "일을 끝냈다" 가 아니듯,
 * 우리의 `enqueued` 도 "보냈다" 일 뿐이다. recovery 를 언제 걸지는 backup 이
 * **끝났는가**에 달려 있어서 이 값이 필요하다(0006 마이그레이션 머리말).
 */
/**
 * 실행 결과를 남긴다. **`complete` 면 진행률을 100 으로 올린다.**
 *
 * 방침은 *"복구까지 끝나고 완료콜 받으면 100으로 올리자"* 다. 그 전에는
 * 마지막 진행률 배치 값이 그대로 남아 조회 화면이 **"완료 (54%)"** 로 읽혔다(테스트 2
 * 실측). agent 가 100 을 따로 보내 준다는 보장이 없다 — 마지막
 * 배치를 보낸 뒤 바로 `complete` 를 보내면 그 사이 값이 마지막이 된다.
 *
 * **`fail` · `interrupt` 에서는 올리지 않는다.** 거기서는 마지막 값이 "어디까지 갔는지" 를
 * 말해 주는 정보라 덮으면 진단이 어려워진다.
 */
export async function recordRun(
  commandId: number,
  event: string,
  at: Date,
  detail: string | null = null,
): Promise<void> {
  const ended = event === 'complete' || event === 'fail' || event === 'interrupt';
  // **실패한 명령은 자기가 왜 실패했는지 알아야 한다.**
  //
  // 2026-09-30 까지 이 함수는 `detail` 을 받지도 않았다. 부르는 쪽
  // (`report/routes.ts`)은 그 문장을 이미 손에 들고 있었고 `migration_target.sError`
  // 에는 쓰고 있었는데, **명령 행에만 안 썼다.** 그래서 실패한 명령은 `fail` 로만
  // 남고 이유가 없었다(실측 migration 44: `cmd 57 recovery.start fail` /
  // `sError = NULL`, 같은 문장이 `migration_target 47` 에는 들어 있었다).
  //
  // 이것이 보이는 자리는 조회 화면이다 — 단계 표의 "복구  실패" 뒤가 비어서
  // **무엇이 실패했는지는 보이는데 왜인지는 안 보였다**(`scripts/migrate_watch.sh`).
  //
  // **덮어쓰지 않는다.** 끝나지 않은 사건(`start`·`progress`)이나 `complete` 는
  // 기존 값을 건드리지 않는다 — `mqreports.ts` 의 `markDead()` 가 남긴 전달 실패
  // 문장을 뒤늦은 보고가 지우면 안 된다(R8: 보고를 반영할 때 현재 상태를 조건에 넣는다).
  // ## **먼저 온 종결이 이긴다** (2026-10-14)
  //
  // `complete`·`fail`·`interrupt` 가 한 번 찍히면 **다시 쓰지 않는다.** 전에는 조건이
  // `nCommandID` 하나여서 나중에 온 종결이 먼저 온 종결을 덮었다.
  //
  // 그래서 **성공한 복구가 실패로 뒤집혔다.** migration 71 의 target 76 은 07:31:11 에
  // `recovery.start complete` 를 보내고 07:31:37 에 "복원본의 restored 등록까지 모두
  // 도착" 으로 끝났는데, 0.9초 뒤 **중복 발행된 같은 종류의 명령**이 복원본에 재배달돼
  // `overlaps mounted filesystem` 으로 실패하자 그 `fail` 이 덮었다. migration 71 이
  // `failed (3건 중 실패 2)` 로 끝난 것이 그 결과다 — **복구는 셋 다 성공했다.**
  //
  // **사용자가 2026-10-13 에 정한 「늦은 `backup fail` 은 `failed` 가 맞다」와 충돌하지
  // 않는다.** 그 결정은 `migration.sStatus`(`report/routes.ts`) 이야기이고 이 칼럼이
  // 아니다. 그리고 그 사례(migration 67)에서는 백업이 **`complete` 를 보낸 적이 없다** —
  // 취소로 `exit 2` 가 났을 뿐이라 선착순 규칙에 걸릴 것이 없다.
  const failed = event === 'fail' || event === 'interrupt';
  await pool.execute(
    `UPDATE migration_command
        SET sRunStatus = ?,
            dtRunStartedAt = CASE WHEN ? = 'start' THEN ? ELSE dtRunStartedAt END,
            dtRunEndedAt   = CASE WHEN ?           THEN ? ELSE dtRunEndedAt   END,
            nPercent       = CASE WHEN ? = 'complete' THEN 100 ELSE nPercent END,
            sError         = CASE WHEN ?           THEN ? ELSE sError         END
      WHERE nCommandID = ?
        AND (sRunStatus IS NULL OR sRunStatus NOT IN ('complete','fail','interrupt'))`,
    [
      event,
      event, at,
      ended ? 1 : 0, at,
      event,
      failed && detail ? 1 : 0, detail ? detail.slice(0, 512) : null,
      commandId,
    ],
  );
}

/** 이 migration 이 보낸 명령들. 상태 화면과 재개 판단에 쓴다. */
export async function listForMigration(migrationId: number): Promise<ClaimRow[]> {
  const [rows] = await pool.query<ClaimRow[]>(
    `SELECT nID, nCommandID, nSeq, sStatus, sKind, sVMID, sError, dtCreatedAt, dtEnqueuedAt
       FROM migration_command WHERE nMigrationID = ? ORDER BY nID`,
    [migrationId],
  );
  return rows;
}

/** `cancel()` 의 결과. 호출자가 네 경우를 갈라 다뤄야 한다. */
export type CancelOutcome = 'cancelled' | 'already_dead' | 'acked' | 'not_found';

/**
 * **MQ 큐에 남은 명령을 취소한다.** 아직 VM 에 전달되지 않은 것을 막는 길이다.
 *
 * `POST /api/v1/commands/{command_id}/cancel` (operator 면). `{command_id}` 는
 * **`migration_command.nCommandID` 그대로**다 — MQ 의 `vm_command.nID` 와 같은 값이고
 * (2026-10-12 실측: 양쪽 표에서 115·114 가 일치), 그 경로가 `WHERE nID = %s` 로 찾는다.
 * **별도의 id 를 보관할 필요가 없다.**
 *
 * 인증은 발행과 **같은 키**(`X-API-Key`, `require(OPERATOR)`)다. 다른 키가 아니다 —
 * 처음 본 404 는 **포트를 틀린 것**이었다(operator 면 54000, agent 면 8000).
 *
 * 네 경우를 돌려준다:
 *
 * | 결과 | 뜻 | 호출자가 할 일 |
 * |---|---|---|
 * | `cancelled` | 큐에서 빠졌다 | 끝 |
 * | `already_dead` | 이미 죽은 편지였다(멱등) | 끝 |
 * | `acked` (409) | **VM 이 이미 집어가 돌고 있다** | `backup.cancel` 로 프로그램을 멈춰야 한다 |
 * | `not_found` (404) | MQ 가 이미 치웠다 | 끝 |
 *
 * **`acked` 를 오류로 올리지 않는다.** 그 상태의 `stop` 은 target 을 `failed` 로 내리지만
 * **프로그램은 계속 돈다** — 그 사실이 로그에 없으면 나중에 "왜 VM 이 아직 바쁘지" 를
 * 추적할 근거가 없다(2026-09-30 실측: 정지 뒤에도 백업이 돌고 `nPercent` 가 얼어붙은 채
 * keepalive 가 `dtProgressAt` 만 갱신해 **시각만 보면 영원히 정상처럼 보였다**).
 */
export async function cancel(commandId: number): Promise<CancelOutcome> {
  try {
    const r = await call(
      `${base()}/api/v1/commands/${commandId}/cancel`,
      { method: 'POST' },
      `명령 ${commandId} 취소`,
    );
    // 성공·멱등 둘 다 `status: "dead"` 를 준다. `dead_reason` 으로 갈린다.
    return (r as { dead_reason?: string }).dead_reason === 'cancelled' ? 'cancelled' : 'already_dead';
  } catch (err) {
    const e = err as CommandEnqueueError;
    if (e.status === 409) return 'acked';
    if (e.status === 404) return 'not_found';
    throw err;
  }
}

/** `command_id` 로 어느 migration·target 의 명령인지 되짚는다. 완료 보고를 붙일 때 쓴다. */
export async function findByCommandId(commandId: number): Promise<ClaimRow | undefined> {
  const [rows] = await pool.query<ClaimRow[]>(
    `SELECT nID, nMigrationID, nTargetID, nCommandID, nSeq, sStatus, sKind, sVMID
       FROM migration_command WHERE nCommandID = ?`,
    [commandId],
  );
  return rows[0];
}

// -- 내부 -------------------------------------------------------------------

/**
 * 자리를 **방금** 잡은 다른 호출이 POST 를 끝내기를 짧게 기다린다.
 *
 * 돌려주는 값이 있으면 "그 명령을 쓰면 된다", `null` 이면 "기다릴 일이 아니다(오래된
 * 자리이거나 상대가 끝내지 못했다)" 다. 호출자는 `null` 이면 예전 경로(`reconcile`)로
 * 내려간다.
 *
 * **오래된 `enqueuing` 은 기다리지 않는다** — 그것이 바로 "POST 중간에 죽은 자리" 이고
 * `reconcile` 이 처리해야 하는 경우다. 기다리면 그 자리가 영원히 안 풀린다.
 */
const INFLIGHT_FRESH_MS = 30_000;
const INFLIGHT_POLL_MS = 150;
const INFLIGHT_TRIES = 10;

async function waitForInflight(
  claimed: ClaimRow,
): Promise<{ commandId: number; seq: number | null } | null> {
  const age = claimed.nAgeMs;
  if (age === null || !(age >= 0) || age >= INFLIGHT_FRESH_MS) return null;
  for (let i = 0; i < INFLIGHT_TRIES; i++) {
    await new Promise((resolve) => setTimeout(resolve, INFLIGHT_POLL_MS));
    const [rows] = await pool.query<ClaimRow[]>(
      'SELECT nCommandID, nSeq FROM migration_command WHERE nID = ?',
      [claimed.nID],
    );
    const row = rows[0];
    if (row && row.nCommandID !== null) {
      log.info(
        'command',
        `자리 ${claimed.nID} 는 다른 호출이 보냈다 — 그것을 쓴다 ` +
          `(${(i + 1) * INFLIGHT_POLL_MS}ms 기다림)`,
        { commandId: row.nCommandID },
      );
      return { commandId: row.nCommandID, seq: row.nSeq };
    }
  }
  return null;
}

async function claim(input: EnqueueInput, payloadJson: string): Promise<ClaimRow> {
  // INSERT 가 UNIQUE 에 걸리면 기존 행을 읽어 돌려준다. `ON DUPLICATE KEY UPDATE` 로
  // 한 번에 하지 않는 이유: 기존 행의 상태를 **그대로** 봐야 하기 때문이다(덮어쓰면
  // enqueued 인지 enqueuing 인지 구분이 사라진다).
  try {
    const [res] = await pool.execute<ResultSetHeader>(
      `INSERT INTO migration_command
         (nMigrationID, nTargetID, sRequestID, sVMID, sKind, sStatus, tPayload, dtCreatedAt)
       VALUES (?, ?, ?, ?, ?, 'enqueuing', ?, UTC_TIMESTAMP(3))`,
      [input.migrationId, input.targetId ?? null, input.requestId, input.vmId, input.kind, payloadJson],
    );
    return { nID: res.insertId, nCommandID: null, nSeq: null, sStatus: 'enqueuing', nAgeMs: 0 } as ClaimRow;
  } catch (err) {
    const e = err as { code?: string; errno?: number };
    // 형식이 틀린 kind·request·vm 은 표의 CHECK 가 먼저 막는다. 그대로 두면 원시 드라이버
    // 오류가 호출자에게 가서 "다시 보내도 되는가" 를 판단할 수 없다 — 우리 잘못이므로
    // 재시도 대상이 아니라고 분명히 말해 준다. (MariaDB 4025 / MySQL 3819)
    if (e.errno === 4025 || e.errno === 3819 || e.code === 'ER_CONSTRAINT_FAILED') {
      throw new CommandEnqueueError(
        `명령 형식이 계약에 맞지 않는다 — kind 는 ^[a-z][a-z0-9_.-]{0,31}$, ` +
          `request 는 ^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$, vm 은 ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ` +
          `(받은 값: kind=${JSON.stringify(input.kind)} vm=${JSON.stringify(input.vmId)})`,
        false,
      );
    }
    if (e.code !== 'ER_DUP_ENTRY') throw err;
  }

  const [rows] = await pool.query<ClaimRow[]>(
    `SELECT nID, nCommandID, nSeq, sStatus,
            TIMESTAMPDIFF(MICROSECOND, dtCreatedAt, UTC_TIMESTAMP(3)) / 1000 AS nAgeMs
       FROM migration_command
      WHERE sRequestID = ? AND sVMID = ? AND sKind = ?`,
    [input.requestId, input.vmId, input.kind],
  );
  const row = rows[0];
  if (!row) throw new CommandEnqueueError('claim_lost', true);
  if (row.sStatus === 'failed') {
    // 앞서 4xx 로 거절된 행이다. 호출자가 고쳐서 다시 불렀다는 뜻이므로 재시도를 연다.
    await pool.execute(
      `UPDATE migration_command SET sStatus = 'enqueuing', sError = NULL, tPayload = ?
        WHERE nID = ?`,
      [payloadJson, row.nID],
    );
    row.sStatus = 'enqueuing';
  }
  return row;
}

async function markEnqueued(id: number, commandId: number, seq: number | null): Promise<void> {
  await pool.execute(
    `UPDATE migration_command
        SET nCommandID = ?, nSeq = ?, sStatus = 'enqueued', sError = NULL,
            dtEnqueuedAt = UTC_TIMESTAMP(3)
      WHERE nID = ?`,
    [commandId, seq, id],
  );
}

async function markFailed(id: number, status: string, reason: string): Promise<void> {
  await pool.execute('UPDATE migration_command SET sStatus = ?, sError = ? WHERE nID = ?', [
    status,
    reason.slice(0, 512),
    id,
  ]);
}

/**
 * 보냈는지 모르는 행을 MQ 에 물어 맞춘다.
 * MQ 가 중복을 거르지 않으므로, 이 대조 없이 재시도하면 같은 명령이 두 개 생긴다.
 */
async function reconcile(input: EnqueueInput): Promise<{ commandId: number; seq: number | null } | null> {
  const url = `${base()}/api/v1/commands?request=${encodeURIComponent(input.requestId)}&vm=${encodeURIComponent(input.vmId)}&limit=100`;
  const body = await call(url, { method: 'GET' }, '명령 조회');
  const items = (body as { items?: CommandItem[] }).items ?? [];
  const hit = items.find((i) => i.kind === input.kind && typeof i.command_id === 'number');
  return hit ? { commandId: hit.command_id as number, seq: hit.seq ?? null } : null;
}

async function post(input: EnqueueInput, ttlSec: number): Promise<{ commandId: number; seq: number | null }> {
  const body = {
    request: input.requestId,
    vm: { ...(input.vm ?? {}), id: input.vmId },
    kind: input.kind,
    payload: input.payload ?? {},
    ttl_sec: ttlSec,
  };
  const parsed = await call(
    `${base()}/api/v1/commands`,
    { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) },
    '명령 발행',
  );
  const commandId = (parsed as { command_id?: number }).command_id;
  if (typeof commandId !== 'number') {
    throw new CommandEnqueueError('MQ 가 command_id 를 돌려주지 않았다', false);
  }
  return { commandId, seq: (parsed as { seq?: number }).seq ?? null };
}

function base(): string {
  return config.cmdApi.url.replace(/\/+$/, '');
}

async function call(url: string, init: RequestInit, what: string): Promise<unknown> {
  const key = requireCmdApiKey();
  let res: Response;
  try {
    res = await fetch(url, {
      ...init,
      headers: { ...(init.headers ?? {}), 'X-API-Key': key },
      signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    });
  } catch (err) {
    // 주소·DNS·타임아웃. MQ 가 잠깐 없는 것일 수 있으니 재시도 가치가 있다.
    throw new CommandEnqueueError(`${what} 실패 — MQ 서버에 닿지 못했다: ${(err as Error).message}`, true);
  }

  const text = await res.text();
  if (!res.ok) {
    // 4xx 는 우리 요청이 잘못된 것이라 그대로 다시 보내도 같은 답이다.
    throw new CommandEnqueueError(
      `${what} 실패 — MQ 가 HTTP ${res.status}: ${text.slice(0, 200)}`,
      res.status >= 500,
      res.status,
    );
  }
  if (!text) return {};
  try {
    return JSON.parse(text);
  } catch {
    throw new CommandEnqueueError(`${what} 실패 — 응답이 JSON 이 아니다`, false);
  }
}
