import { Router, type Request, type Response, type NextFunction } from 'express';
import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { badRequest, parseAt, requireObject, requireString, unauthorized, unprocessable } from '../errors.js';
import { config } from '../config.js';
import { verify, type TokenRow } from '../tokens.js';
import * as commands from '../migrate/commands.js';
import * as service from '../migrate/service.js';
import * as dedup from './dedup.js';

/**
 * MQ 서버 → rest-api 명령 전달 보고.
 *
 * MQ 서버는 명령을 VM 에 **전달했는지**를 rest-api 에 알린다. 그 계약은 MQ 쪽에
 * 이미 구현돼 있었는데 **받는 쪽이 없었다.** 2026-09-29 실측:
 *
 * ```
 * POST /api/v1/mq/command-reports  →  404
 * ```
 *
 * 그리고 MQ 의 `core/report.py` 는 **4xx 를 `PermanentError` 로 취급**한다 —
 * 재시도하지 않고 `dead` 로 표시한다. 즉 지금까지 **모든 전달 보고가 한 번 시도되고
 * 영영 사라졌다.** 라우트가 없다는 것이 조용한 손실이었다.
 *
 * ## 응답 코드가 계약이다 — agent 쪽과 같다
 *
 * | 코드 | MQ 의 행동 (`report.py` 실측) |
 * |---|---|
 * | 2xx | 성공 — 큐에서 지운다 |
 * | **3xx** | `PermanentError` — 리다이렉트를 거부로 취급한다. **절대 주지 않는다** |
 * | **4xx** | `PermanentError` — **그 보고는 영영 사라진다** |
 * | 5xx · 네트워크 | `TransientError` — 백오프 재시도 |
 *
 * 그래서 **부수적인 실패로 4xx·5xx 를 내지 않는다.** 모르는 `command_id` 조차
 * 202 로 받고 로그만 남긴다 — agent 평면의 같은 자리와 같은 판단이다.
 *
 * ## 두 경로에 함께 단다
 *
 * MQ 는 지금 `/api/v1/mq/command-reports` 로 보낸다(`DEFAULT_REPORT_PATH`).
 * 제자리는 `/report/v1` 이다 — **응답 코드 계약이 그 면의 규칙**이고 MQ 의 재시도
 * 동작이 정확히 그 규칙이기 때문이다. `/api/v1` 은 그 규칙이 없는 면이라 나중에
 * 누가 검증을 더해 4xx 를 내면 보고가 조용히 사라진다.
 *
 * 그래서 **둘 다 연다.** 지금 손실을 멈추는 것이 먼저이고, MQ 가 설정
 * (`MIG_RESTAPI_REPORT_PATH`)을 옮긴 뒤 `/api/v1` 쪽을 걷는다.
 */

export const mqReportRoutes = Router();

// 라우트 파일마다 두는 관례를 따른다(`api/tokens.ts` 등과 같은 모양).
type Handler = (req: AuthedRequest, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req as AuthedRequest, res).catch(next);

interface AuthedRequest extends Request {
  token?: TokenRow;
}

/** MQ 가 보내는 사건. `mq_server/core/states.py` 의 값 그대로다. */
const EVENTS = ['delivered', 'dead'] as const;

/**
 * 인증. **`open`(기본)에서는 토큰이 없어도 받는다.**
 *
 * 이 스위치가 필요한 이유는 실측에서 나왔다 — MQ 의 `MIG_RESTAPI_TOKEN` 은
 * **설정돼 있으나 빈 값**이고(그래서 `report.py` 가 Authorization 헤더를 아예 붙이지
 * 않는다), 우리 `api_token` 에 `service` 종류 토큰은 **0개**였다. 이 상태에서 인증을
 * 바로 강제하면 401 이 나가고, **4xx 는 MQ 에게 영구 폐기라 지금보다 나빠진다.**
 *
 * 그래서 `/report/v1/register` 가 쓰는 것과 같은 방식을 따른다 — 열어 두고 시작해서
 * 준비가 되면 잠근다. 순서는 ① `service` 토큰 발급 → ② MQ 의 `MIG_RESTAPI_TOKEN` 에
 * 넣기 → ③ `MQ_REPORT_AUTH=token` 으로 전환.
 *
 * `open` 이어도 **토큰이 왔으면 검사한다.** 틀린 토큰을 조용히 통과시키지는 않는다.
 */
const mqAuth = (req: AuthedRequest, _res: Response, next: NextFunction) => {
  const header = req.header('authorization');
  const strict = config.report.mqReportAuth === 'token';

  if (!header) {
    if (strict) {
      // **401 이다 — 400 이 아니다** (2026-10-13 에 고쳤다).
      //
      // 같은 미들웨어 안에서 **두 실패가 다른 코드를 내고 있었다**: 헤더가 없으면 400,
      // 토큰이 틀리면 401(`tokens.verify` 가 `unauthorized()` 를 던진다). 같은 종류의
      // 실패(자격증명이 없거나 맞지 않는다)인데 코드가 갈렸다.
      //
      // 그래서 **잠근 전과 후의 상태 코드가 같았다.** `MQ_REPORT_AUTH=open` 에서 익명
      // 보고는 200 이고, `token` 으로 잠근 뒤에도 400 이라 — 전환을 확인하며
      // "400 → 401 로 바뀌는 것을 보겠다" 고 했다가 **바뀌지 않아서 자기 측정을
      // 의심했다**(2026-10-12). 본문 `reason` 으로만 갈렸다.
      //
      // **MQ 의 재시도 행위는 바뀌지 않는다** — 4xx 는 전부 영구 폐기다. 그래서 이
      // 변경은 동작이 아니라 **진단**을 고치는 것이다: 상태 코드만 보고도 "인증이 켜져
      // 있고 자격증명이 없다" 를 알 수 있다.
      next(unauthorized('MQ_REPORT_AUTH=token 인데 Authorization 이 없다'));
      return;
    }
    // 열린 모드에서 익명 보고를 받는다는 사실을 숨기지 않는다.
    log.warn(
      'mq',
      '인증 없는 전달 보고를 받았다 (MQ_REPORT_AUTH=open). ' +
        'service 토큰을 발급해 MIG_RESTAPI_TOKEN 에 넣고 token 모드로 옮겨라',
    );
    next();
    return;
  }

  const raw = header.replace(/^Bearer\s+/i, '').trim();
  verify(raw, ['service'])
    .then((token) => {
      req.token = token;
      next();
    })
    .catch(next);
};

/**
 * `POST /mq/command-reports`
 *
 * 본문(`mig.command.report.v1`, `mq_server/core/report.py` 의 `report_body`):
 * ```json
 * { "schema":"mig.command.report.v1", "event":"delivered"|"dead",
 *   "command_id":19, "request":"mig-…", "vm_id":"vm-…", "seq":1,
 *   "kind":"backup.start", "delivery_count":1, "at":"…", "reason":"…" }
 * ```
 */
mqReportRoutes.post(
  '/mq/command-reports',
  mqAuth,
  wrap(async (req: AuthedRequest, res) => {
    const body = requireObject(req.body, 'command-report 본문');

    const event = requireString(body, 'event', { max: 32 })!;
    if (!(EVENTS as readonly string[]).includes(event)) {
      // 모르는 사건은 재시도해도 달라지지 않는다 — 여기서만 영구 실패를 준다.
      throw unprocessable('unknown_event', `event 는 ${EVENTS.join(' | ')} 여야 한다`);
    }

    const commandId = asCommandId(body.command_id);
    const vmId = requireString(body, 'vm_id', { max: 128, optional: true }) ?? '';
    const reason = requireString(body, 'reason', { max: 512, optional: true }) ?? null;
    const deliveryCount =
      typeof body.delivery_count === 'number' && Number.isSafeInteger(body.delivery_count)
        ? body.delivery_count
        : null;
    const at = parseAt(body.at);

    // **멱등성.** MQ 는 5xx 를 받으면 같은 보고를 다시 보낸다. 같은 명령의 같은 사건은
    // 한 번만 처리한다. 새 표를 만들지 않고 `report_dedup` 를 쓴다 — 사건 이름에
    // `mq_` 를 붙여 VM 보고와 섞이지 않게 한다.
    const key = `mq:${commandId}:${event}`;
    const first = await dedup.claim(key, vmId || `cmd-${commandId}`, commandId, `mq_${event}`);
    if (!first) {
      res.status(202).json({ accepted: true, applied: false });
      return;
    }

    const where = await commands.findByCommandId(commandId);
    if (!where) {
      // **202 로 받는다.** 4xx 를 주면 MQ 가 영구 폐기하는데, 우리가 모르는 명령이라는
      // 사실 자체가 조사할 값이 있는 정보다. 버리지 말고 남긴다.
      log.warn(
        'mq',
        `모르는 command_id=${commandId} event=${event} vm=${vmId || '-'} ` +
          '— migration_command 에 없다',
        { commandId, vmId },
      );
      res.status(202).json({ accepted: true, applied: false });
      return;
    }

    if (event === 'delivered') {
      log.info(
        'mq',
        `전달 확인 command_id=${commandId} vm=${where.sVMID ?? vmId}` +
          (deliveryCount !== null ? ` (${deliveryCount}회째)` : ''),
        { commandId, migrationId: where.nMigrationID, targetId: where.nTargetID, vmId: where.sVMID },
      );
    } else {
      await markDead(where, commandId, reason, deliveryCount);
    }

    res.status(202).json({ accepted: true, applied: true });
  }),
);

/**
 * `dead` — **명령이 VM 에 영영 가지 않는다.**
 *
 * 이것을 흘리면 target 이 `recovering` 에 영원히 머문다. 아무도 실패를 알려 주지 않고,
 * 화면은 "진행 중" 으로 남으며, 운영자는 몇 시간 뒤에야 이상을 눈치챈다.
 *
 * `migration_command.sStatus` 는 **우리가 MQ 에 넣는 데 성공했나**를 뜻하므로
 * (`enqueuing | enqueued | failed`) 전달 실패를 거기에 덮어쓰지 않는다 — 한 칸이 두
 * 가지를 뜻하게 되면 나중에 어느 단계에서 실패했는지 가릴 수 없다. 대신 `sError` 에
 * 사람이 읽을 문장으로 남기고, target 이 있으면 그 target 을 실패로 내린다.
 */
async function markDead(
  where: { nID: number; nMigrationID: number; nTargetID: number | null; sVMID: string | null },
  commandId: number,
  reason: string | null,
  deliveryCount: number | null,
): Promise<void> {
  // **우리가 일부러 취소한 것과 MQ 가 전달에 실패한 것을 가른다.**
  //
  // `POST /commands/{id}/cancel` 은 `dead` 보고를 큐에 넣고 그 `reason` 이
  // `cancelled` 다(`core/states.py` 의 `DEAD_CANCELLED`). 그래서 `stop()` 이 취소를
  // 걸면 그 보고가 **여기로 돌아온다.**
  //
  // 가르지 않으면 `stop()` 이 방금 쓴 `'사용자가 정지시켰다'` 를
  // **"MQ 가 명령을 전달하지 못했다"** 로 덮는다 — 거짓이고, 나중에 그 기록을 읽는
  // 사람은 **있지도 않은 전달 실패를 쫓는다.**
  // **끝난 명령의 취소는 「정지」가 아니다 — 아무것도 적지 않는다** (2026-10-16).
  //
  // `cancelled` 를 내는 자리가 **둘**이 됐다. 하나는 `service.stop()`(사용자 정지)이고,
  // 다른 하나는 `report/routes.ts` 의 `finalizeInMq()` — **종결 보고를 받은 뒤 재배달을
  // 끊으려고** 거는 취소다.
  //
  // 가르지 않으면 **성공한 명령의 `sError` 에 「사용자가 정지시켰다」가 박힌다.** 아래
  // 주석이 경고한 것과 같은 부류의 거짓말이고, 방향만 반대다. `log.warn('전달 실패
  // 확정')` 도 함께 찍혀 **성공이 전달 실패로 보인다.**
  //
  // 가르는 값은 `sRunStatus` 다. `recordRun()`(`routes.ts:414`)이 **취소보다 먼저**
  // 종결을 찍으므로, 여기 도착했을 때 이미 `complete`·`fail`·`interrupt` 면 그 취소는
  // 우리 정리다. 사용자 정지는 프로그램이 돌고 있을 때 걸리므로 그 값이 종결일 수 없다.
  if (reason === 'cancelled') {
    const [rows] = await pool.query<(RowDataPacket & { sRunStatus: string | null })[]>(
      'SELECT sRunStatus FROM migration_command WHERE nID = ?',
      [where.nID],
    );
    const runStatus = rows[0]?.sRunStatus ?? null;
    if (runStatus === 'complete' || runStatus === 'fail' || runStatus === 'interrupt') {
      log.info(
        'mq',
        `명령 ${commandId} 의 dead 는 종결(${runStatus}) 뒤 재배달을 끊은 것이다 — 기록을 바꾸지 않는다`,
        { commandId, migrationId: where.nMigrationID, targetId: where.nTargetID, vmId: where.sVMID },
      );
      return;
    }
  }

  const deliberate = reason === 'cancelled';
  const detail = deliberate
    ? `사용자가 정지시켜 MQ 명령을 취소했다 (command_id=${commandId})`
    : `MQ 가 명령을 전달하지 못했다 (command_id=${commandId}` +
      (deliveryCount !== null ? `, ${deliveryCount}회 시도` : '') +
      `)${reason ? `: ${reason}` : ''}`;

  await pool.execute('UPDATE migration_command SET sError = ? WHERE nID = ?', [
    detail.slice(0, 512),
    where.nID,
  ]);

  // **의도된 취소는 target 의 사유를 덮지 않는다.** `stop()` 이 이미 더 정확한 것을
  // 적었고(`'사용자가 정지시켰다'`), 이미 `failed` 인 행을 다시 `failed` 로 쓸 이유도 없다.
  // 전달 실패일 때만 내린다 — 그때는 아무도 그 실패를 적어 주지 않았다.
  if (where.nTargetID !== null && !deliberate) {
    await pool.execute(
      `UPDATE migration_target SET sStatus = 'failed', sError = ? WHERE nID = ?`,
      [detail.slice(0, 512), where.nTargetID],
    );
  }

  log.warn('mq', `전달 실패 확정 — ${detail} (vm=${where.sVMID ?? '-'})`, {
    commandId,
    migrationId: where.nMigrationID,
    targetId: where.nTargetID,
    vmId: where.sVMID,
  });

  // 이 target 이 실패로 끝났으니 migration 도 닫힐 수 있다.
  await service.settleMigration(where.nMigrationID);
}

/** `command_id` 는 양의 정수여야 한다. 아니면 재시도해도 소용없으므로 영구 실패다. */
function asCommandId(raw: unknown): number {
  const n = typeof raw === 'number' ? raw : Number(raw);
  if (!Number.isSafeInteger(n) || n <= 0) {
    throw badRequest('invalid_field', 'command_id 는 양의 정수여야 한다');
  }
  return n;
}
