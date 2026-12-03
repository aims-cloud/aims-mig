import { Router, type Request, type Response, type NextFunction } from 'express';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { config } from '../config.js';
import { pool } from '../db.js';
import { log } from '../log.js';
import {
  badRequest,
  notFound,
  unauthorized,
  parseAt,
  requireObject,
  requireString,
  toSqlDateTime,
  unprocessable,
} from '../errors.js';
import {
  bearerFrom,
  bindEnrollToken,
  issueVmToken,
  verify,
  verifyForRegister,
  type TokenRow,
} from '../tokens.js';
import * as dedup from './dedup.js';
import * as progresslog from './progresslog.js';
import * as logfile from './logfile.js';
import * as identity from './identity.js';
import * as inventory from './inventory.js';
import * as commands from '../migrate/commands.js';
import * as recovery from '../migrate/recovery.js';
import * as service from '../migrate/service.js';
import { allocate } from './vmid.js';

/**
 * VM 보고면 /report/v1 — client VM 이 rest-api 로 직접 보내는 것.
 *
 * 이 면에 사용자 토큰이 통해서는 안 된다. VM 은 자기 진행률만 보고하면 되고
 * repository 를 지울 이유가 없다.
 */

const VM_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const REQUEST_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$/;
const REASONS = ['startup', 'identity_mismatch', 'vm_id_mismatch', 'no_vm_id', 'token_rejected'];
/**
 * 생애주기 이벤트의 **정본 어휘**. 이 넷뿐이다.
 *
 * 별칭(started·completed·done·failed·cancel…)을 받지 않는다. 받아 주면 양쪽 어휘가
 * 갈라져도 202 가 나가서 아무도 모른 채 지나간다. 2026-09-21 실연결 시험에서
 * 실제로 agent 가 `started` 를 보내 **422 로 버려졌고**(422 는 영구 실패라
 * 재시도되지 않는다) 4단계가 전부 정상 완료됐는데 화면에서 "시작" 만 통째로
 * 비었다. 원인은 어느 문서에도 **문자열이 박혀 있지 않았던 것**이다.
 *
 * 이 배열을 늘리려면 agent HTTP 계약의 생애주기 표를 함께 고쳐야 한다.
 */
const LIFECYCLE = ['start', 'complete', 'fail', 'interrupt'] as const;

/**
 * `migration_target.sPhase` 가 받는 값 전부. **DB 의 `chk_target_phase` 와 같아야 한다.**
 *
 * 이 집합은 **우리가 정하는 업무 단계**이고, 프로그램이 보고에 싣고 오는 단계 이름과
 * 아무 관계가 없다. 벤더가 주는 값은 아카이브 이름이다 — 실측된 값이
 * `root` / `boot` / `efi` / `recovery` 이고, 그것이 `backup_name` 키로 온다
 * (`progresslog.ts` 의 `PHASE_KEYS` 마지막 항목이며, 벤더가 `phase`·`stage`·`step`·
 * `state` 를 하나도 보내지 않으므로 **항상 이 키가 이긴다**).
 *
 * 늘리려면 `db/` 의 `chk_target_phase` 를 함께 고쳐야 한다.
 */
const TARGET_PHASES = new Set(['provisioning', 'converting', 'done']);

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

interface AuthedRequest extends Request {
  token?: TokenRow;
}

/**
 * 등록 외의 모든 보고는 VM 토큰만 받는다.
 *
 * wrap() 을 쓰지 않는다 — 그쪽은 응답을 보내고 끝나는 핸들러용이라 next() 를
 * 부르지 않는다. 미들웨어가 그걸 쓰면 인증에 성공한 요청이 그대로 멈춘다.
 */
const vmAuth = (req: AuthedRequest, _res: Response, next: NextFunction) => {
  verify(bearerFrom(req.header('authorization')), ['vm'])
    .then((token) => {
      req.token = token;
      next();
    })
    .catch(next);
};

/** 토큰이 가리키는 VM 과 본문이 말하는 VM 이 같은지. 남의 VM 을 대신 보고할 수 없다. */
function ownVm(token: TokenRow, claimed: string | undefined): string {
  const vmId = token.sVMID;
  if (!vmId) throw unprocessable('token_without_vm');
  if (claimed !== undefined && claimed !== vmId) {
    throw unprocessable('vm_id_mismatch', '토큰의 VM 과 본문의 vm_id 가 다르다');
  }
  return vmId;
}

/**
 * 진행률 배치의 한 항목을 읽은 결과.
 *
 * **읽기와 쓰기를 분리한 이유**: 전에는 항목마다 읽고 바로 DB 에 썼다. 그러면 한 항목이
 * 나쁠 때 앞선 항목은 이미 저장됐는데 응답은 실패가 되고, 배치가 커진 뒤로는 그 한 줄이
 * 최대 199줄을 영구 폐기시켰다. 먼저 전부 읽어 두면 **나쁜 항목만 빼고** 나머지를 한
 * 문장으로 쓸 수 있다.
 */
interface ProgressRow {
  at: Date;
  commandId: number | null;
  key: string;
  /** `null` 은 "퍼센트를 안 보냈다" — `0` 과 다르다. */
  percent: number | null;
  phase: string | null;
  message: string | null;
  /** 벤더 줄 원문. 이력의 값은 **여기서** 뽑는다. */
  raw: string | null;
  stream: 'stdout' | 'stderr';
  /** 30초 무변화 반복. **값을 믿지 않고 시계만 올린다.** */
  keepalive: boolean;
  /**
   * 원본에서 읽은 **누적** 바이트. `null` 은 "안 보냈다" — `0` 과 다르다.
   *
   * agent 가 프로세스 그룹 멤버마다 `/proc/<pid>/io` 의 `rchar` 를 읽어 합산하고 떠난
   * 멤버의 마지막 값을 적립한 값이다(`internal/program/sourceread.go`). **`read_bytes`
   * 가 아니라 `rchar` 다** — `read()` 가 옮긴 양이라 **캐시 히트를 포함하고 압축과
   * 무관하다.** 실측 2026-10-16: 같은 `tar` 실행에서 `rchar` 234,294,168(원본의
   * 1.000배)인데 `read_bytes` 는 **0**(전부 페이지 캐시). `read_bytes` 로 바꾸면
   * 0 이 나오고, 그 0 을 "작업이 안 돈다" 로 읽게 된다.
   */
  sourceReadBytes: number | null;
}

export const reportRoutes = Router();

// ---------------------------------------------------------------------------
// POST /report/v1/register
//
// deploy 등록과 프로비저닝 완료 콜을 겸한다. 새 VM 이 떠서 자기를 신고하는 것이
// 곧 "프로비저닝이 끝났다" 이므로 엔드포인트를 둘로 나누지 않는다.
//
// 인증은 1회용 enroll 토큰 또는 그 VM 의 현재 vm 토큰이다. 후자를 받는 이유는
// 재등록(reason=token_rejected 이 아닌 경우) 때문이다.
// ---------------------------------------------------------------------------
reportRoutes.post(
  '/register',
  wrap(async (req, res) => {
    // verify() 가 아니라 verifyForRegister() 다 — 폐기·만료된 VM 토큰도 유예 기간
    // 안이면 받는다. 그러지 않으면 reason=token_rejected 로 돌아온 VM 이 영영
    // 복구할 수 없다(등록에 성공한 순간 agent 의 state/token 이 덮여 enroll
    // 토큰은 이미 사라졌다).
    // 헤더가 없을 수 있다 — `registration=open` 이면 토큰 없는 첫 등록을 받는다.
    // agent 는 토큰이 없으면 Authorization 을 **아예 붙이지 않는다**.
    const header = req.header('authorization');
    const open = config.report.registration === 'open';
    if (!header && !open) {
      // 옛 동작. 헤더가 없으면 여기서 401 이다.
      bearerFrom(header);
    }
    //
    // **모르는 토큰은 헤더가 없는 것과 같게 본다 — `open` 일 때만.**
    //
    // `open` 에서는 헤더를 아예 안 붙이면 등록이 되는데, 모르는 토큰을 붙이면 401 이
    // 나서 **더 나쁜 상태**가 된다. 공격자는 헤더를 빼면 그만이므로 막아서 얻는 것이
    // 없고, 정작 막히는 쪽은 토큰 행이 사라진 정상 VM 이다. 실제로 그렇게 됐다 —
    // 2026-09-28 에 내가 시험 데이터를 치우며 살아 있는 VM 토큰 행을 지웠고, 그 VM 은
    // 401 → 재등록 → **재등록도 401** 로 갇혔다. 유예 기간(`verifyForRegister`)은
    // **폐기된** 토큰을 받아 주지만 **삭제된** 행은 그냥 모르는 토큰이다.
    //
    // `token` 모드에서는 그대로 401 이다. 거기서는 토큰이 진짜 관문이다.
    let auth: { row: TokenRow; stale: boolean } | undefined;
    if (header) {
      try {
        auth = await verifyForRegister(bearerFrom(header), config.report.reregisterGraceSec);
      } catch (err) {
        if (!open) throw err;
        log.warn('report', '모르는 토큰으로 등록 — open 이라 무인증과 같게 처리한다');
        auth = undefined;
      }
    }
    const token = auth?.row;
    const stale = auth?.stale ?? false;
    const body = requireObject(req.body, 'register 본문');

    const reason = requireString(body, 'reason', { max: 32, optional: true }) ?? 'startup';
    if (!REASONS.includes(reason)) {
      throw unprocessable('unknown_reason', `reason=${reason}`);
    }
    const request = requireString(body, 'request', { pattern: REQUEST_RE, optional: true });
    const hostname = requireString(body, 'hostname', { max: 255, optional: true });

    // mismatch·skipped 는 agent 가 **항상 배열로** 보낸다(없으면 []).
    // "불일치 없음" 과 "비교 안 함" 이 구분돼야 해서다 — null 이나 필드 누락이 아니다.
    const mismatch = asArray(body.mismatch, 'mismatch');
    const skipped = asArray(body.skipped, 'skipped');

    // ---- 신원 교차 검증 (§9.3) -------------------------------------------
    // 토큰만 보고 통과시키면 안 된다. 같은 토큰을 든 다른 VM 이 같은 vm_id 를 받으면
    // 먼저 long-poll 한 쪽이 남의 명령을 가져가고 화면에는 정상으로 보인다.
    const claim: identity.Claim = {
      instanceUuid: requireString(body, 'instance_uuid', { max: 255, optional: true }),
      machineUuid: requireString(body, 'machine_uuid', { max: 255, optional: true }),
      productUuid: requireString(body, 'product_uuid', { max: 255, optional: true }),
      hostname,
      migRequest: request,
      migSeq: typeof body.seq === 'number' ? body.seq : undefined,
      skipped: skipped.filter((v): v is string => typeof v === 'string'),
    };

    // ---- 이 요청이 어느 vm_id 인가 -----------------------------------------
    //
    // 토큰이 있으면 토큰이 곧 답이다(재등록 · enroll 토큰이 이미 묶인 경우 포함).
    // 토큰이 없으면 **지문으로 거꾸로 찾는다** — 안 그러면 같은 VM 이 부팅할 때마다
    // 새 vm_id 를 받아 유령 VM 이 쌓인다.
    let vmId: string;
    if (token?.sVMID) {
      vmId = token.sVMID;
    } else if (token) {
      vmId = await allocate(); // 아직 아무 VM 에도 안 묶인 enroll 토큰
    } else {
      const found = await identity.findByIdentity(claim);
      if (found && 'ambiguous' in found) {
        // **고르지 않는다.** 같은 지문을 가진 VM 이 여럿이라는 뜻이고(골든 이미지에서
        // /etc/machine-id 를 안 비운 경우가 대표적이다), 하나를 찍으면 A 에게 갈 명령을
        // B 가 가져가 ack 한다 — 화면에는 정상 완료로 보인다.
        log.warn(
          'report',
          `등록 거절 판정=ambiguous by=${found.by} ` +
            `후보=${JSON.stringify(found.ambiguous)} hostname=${hostname ?? '(없음)'}`,
        );
        // 기록이 실패해도 **판정은 뒤집지 않는다.** 여기서 던지면 500 이 나가고,
        // 5xx 는 agent 에게 "잠시 뒤 다시" 라는 뜻이라 거절이 거절로 전달되지 않는다.
        // 후보 목록은 바로 위 `log.warn` 에 이미 남았으므로 근거는 잃지 않는다.
        await identity
          .recordAmbiguous(found, { reason, mismatch, claim })
          .catch((err) =>
            log.error('report', `ambiguous 기록 실패 (판정은 유지): ${(err as Error).message}`),
          );
        throw unauthorized();
      }
      vmId = found?.vmId ?? (await allocate());
    }

    const previousVmId = requireString(body, 'previous_vm_id', { max: 128, optional: true });

    // **복구 맥락을 함께 넘긴다** — 지문만으로는 복원본을 못 알아보는 경우가 있다
    // (`identity.RestoreHint` 주석: 원본과 대상이 같은 골든 이미지에서 나오면
    // `machine_uuid` 가 안 바뀐다). `awaiting`·`sourceVmId` 는 우리 표에서 읽고,
    // agent 가 보낸 `previous_vm_id` 는 **그 둘과 대조하는 데만** 쓴다.
    const hint = {
      ...(await identity.restoreContext(vmId, config.cmdApi.recoveryKind)),
      previousVmId,
    };
    const verdict = identity.evaluate(await identity.load(vmId), claim, hint);

    // 거절한 경우에도 기록한다 — 없으면 "왜 그 VM 이 못 붙는가" 를 알 수 없다.
    await identity.record(vmId, verdict, {
      reason,
      // 토큰 없이 온 등록은 종류가 없다. `sTokenKind='none'` 이 "관문 없이 들어왔다" 다 —
      // 나중에 이력만 보고도 그 등록이 어떤 시대의 것인지 알 수 있어야 한다.
      tokenKind: token?.sKind ?? 'none',
      tokenId: token?.nID ?? null,
      previousVmId,
      mismatch,
      claim,
    });

    if (!verdict.accepted) {
      log.warn(
        'report',
        `등록 거절 vm=${vmId} 판정=${verdict.verdict} reason=${reason} ` +
          `차이=${JSON.stringify(verdict.diff)}`,
      );
      // 401 이다 — agent 가 재등록을 시도하게 만드는 유일한 코드다. 4xx 중 다른 것을
      // 주면 agent 가 영구 실패로 버리고 다시 오지 않는다.
      throw unauthorized();
    }

    // agent 는 startup 이라는데 우리가 보기엔 신원이 달라진 경우가 있을 수 있다.
    // 그것이 곧 agent 쪽 1차 방어가 걸리지 않았다는 신호다(지금은 위에서 거절되므로
    // 여기 오지 않지만, 판정 규칙이 느슨해지면 다시 의미를 갖는다).
    if (reason === 'identity_mismatch' || verdict.verdict !== 'same') {
      log.info('report', `등록 vm=${vmId} 판정=${verdict.verdict} reason=${reason}`);
    }
    if (stale) {
      log.warn('report', `죽은 토큰으로 재등록 vm=${vmId} reason=${reason}`);
    }

    if (token?.sKind === 'enroll') await bindEnrollToken(token.nID, vmId);
    await identity.remember(vmId, claim);

    const { raw, expiresAt } = await issueVmToken(vmId, config.report.vmTokenTtlSec);

    // 프로비저닝으로 만든 VM 이면 target 행에 등록 사실을 남긴다.
    // 매칭은 enroll 토큰이 들고 있는 migration 으로 한다.
    //
    // **토큰 없이 온 등록은 여기 걸리지 않는다** — 그래도 맞다. 프로비저닝된 VM 은
    // rest-api 가 메타데이터에 enroll 토큰을 심어 두므로 언제나 토큰을 들고 온다.
    // 관문 없이 들어오는 것은 사람이 직접 깐 source VM 이고, 그쪽은 애초에
    // migration_target 행이 없다.
    if (token && token.nMigrationID !== null) {
      // **상태를 뒤로 돌리지 않는다. 최초 등록 시각도 덮지 않는다.**
      //
      // 등록은 한 번만 오는 것이 아니다. 복구를 마친 VM 이 재부팅한 뒤 **다시 등록**한다
      // (원본 디스크를 얻어 신원이 바뀌므로 `restored` 판정으로 들어온다). 그때
      // `sStatus = 'registered'` 를 무조건 쓰면 진행된 상태가 뒤로 간다 — 실측
      // (2026-09-30): `migration 40` 의 target 43 이
      // `recovering` → `registered` 로 돌아가면서 `sPhase = converting` ·
      // `nPercent = 100` 과 어긋났고, `dtRegisteredAt` 이 재등록 시각으로 덮였다.
      //
      // **위험한 조합은 복구가 실패한 채 복구본이 재등록하는 경우다.** 그러면 실패
      // 상태가 `registered` 로 덮여 **운영자 화면에서 실패가 사라진다** — 오늘 여섯 번
      // 쫓은 "실패가 기록되지 않는" 부류와 같은 모양이다.
      //
      // `dtRegisteredAt` 을 지키는 이유는 따로 있다 — `recovery.ts` 가 그 값으로
      // 인벤토리 대기 시간(`nWaitedSec`)을 센다. 덮이면 대기가 처음부터 다시 시작된다.
      //
      // `sVMID` 는 계속 쓴다. 같은 값이라 무해하고, 첫 등록에서 비어 있던 것을 채운다.
      await pool.execute<ResultSetHeader>(
        `UPDATE migration_target
            SET sVMID = ?,
                sStatus = CASE
                  WHEN sStatus IN ('pending', 'provisioning', 'provisioned') THEN 'registered'
                  ELSE sStatus END,
                dtRegisteredAt = COALESCE(dtRegisteredAt, UTC_TIMESTAMP(3))
          WHERE nMigrationID = ? AND (sVMID IS NULL OR sVMID = ?)
          ORDER BY nSeq LIMIT 1`,
        [vmId, token.nMigrationID, vmId],
      );
    }

    // **복원본이 돌아왔으면 여기서 닫힌다.**
    //
    // 완료 신호는 `/ready` 가 아니라 `recovery.start complete` + 이 `restored` 등록이다
    // (`service.tryCloseRecovered` 주석). 두 신호는 순서가 정해져 있지 않으므로 양쪽
    // 도착 지점에서 모두 부른다 — 여기가 그 하나다.
    //
    // `restored` 일 때만 본다. `same`·`first_seen` 은 복구와 무관한 평범한 재등록이다.
    if (verdict.verdict === 'restored' && verdict.accepted) {
      const [owners] = await pool.query<(RowDataPacket & { nID: number })[]>(
        'SELECT nID FROM migration_target WHERE sVMID = ?',
        [vmId],
      );
      for (const o of owners) await service.tryCloseRecovered(o.nID);
    }

    res.status(200).json({
      vm_id: vmId,
      token: raw,
      token_expires_at: expiresAt.toISOString(),
    });
    nudgeRecovery(); // 조건 2(등록)가 방금 찼을 수 있다
  }),
);

// ---------------------------------------------------------------------------
// POST /report/v1/jobs/:commandId/events — 시작·완료·실패
//
// 배치하지 않고 발생 즉시 개별로 온다(지연이 의미를 바꾸는 이벤트다).
// ---------------------------------------------------------------------------
reportRoutes.post(
  '/jobs/:commandId/events',
  vmAuth,
  wrap(async (req: AuthedRequest, res) => {
    const commandId = asCommandId(req.params.commandId);
    const body = requireObject(req.body, 'events 본문');
    const vmId = ownVm(req.token!, requireString(body, 'vm_id', { optional: true }));

    const event = requireString(body, 'event', { max: 32 })!;
    if (!(LIFECYCLE as readonly string[]).includes(event)) {
      throw unprocessable('unknown_event', event);
    }
    const at = parseAt(body.at);
    const key = idempotencyKey(body, `${vmId}:${commandId}:${event}`);

    if (await dedup.claim(key, vmId, commandId, event)) {
      const where = await route(commandId);
      // **agent 는 실패 이유를 `message` 가 아니라 `reason`·`detail` 로 보낸다.**
      //
      // 2026-09-30 에 이것으로 실제 실패 하나의 원인을 잃었다. `migration 39` 의
      // recovery 가 거부됐는데 `migration_target.sError` 도 로그도 비어서, rest-api
      // 쪽에서는 왜 실패했는지 알 수 없었다. agent 는 보내고 있었다 —
      // `report/event.go:141` 의 `Failed()` 가 `Reason`·`Detail` 을 채우고
      // `sender.go:290-295` 가 `reason`·`detail`·`exit_code` 로 싣는데, 여기서
      // `message` 만 읽어 **전부 버렸다.**
      //
      // `message` 를 먼저 보는 이유: 진행률(`Progress()`)은 그 키를 채운다. 그래서
      // 있으면 그것을 쓰고, 없으면 `reason: detail` 로 조합한다.
      //
      // **오늘 세 번째로 같은 계열이다** — `MIG_SERVER`/`MIG_REPORT` 가 한 값을 두 키에
      // 심던 것, MQ 전달 보고가 404 로 폐기되던 것, 그리고 이것. 셋 다 양쪽이 구현돼
      // 있는데 **이름이 달라서 조용히 버려진** 경우다. agent HTTP 계약에
      // events 본문의 필드 표가 없는 것이 공통 원인이다.
      const detail = failureDetail(body);
      // **재부팅이 예정된 완료는 아직 끝이 아니다.**
      //
      // agent 는 `reboot_expected: true` 를 실어 보낸다(`report/sender.go`).
      //
      // **이 값으로 target 을 `rebooting` 으로 두지 않는다 — 2026-09-30 되돌렸다.**
      //
      // 같은 날 오전에 "재부팅을 기다리는 완료는 아직 끝이 아니다" 로 `rebooting` 분기를
      // 넣었다. 전제는 **재부팅 뒤 `/ready` 가 온다**는 것이었는데, 실측으로 그 전제가
      // 깨졌다 — 준비 2단계를 거치는 복구에서 **`/ready` 는 구조적으로 올 수 없다.**
      // `/ready` 를 촉발할 작업 기록이 복제본 디스크(`/dev/vdb`)에 있고, 재부팅해서
      // 올라오는 것은 **그 명령을 모르는 복원된 루트**(`/dev/vda1`)다. 보고 43건 어디에도
      // `ready` 가 없는 것을 확인했다.
      //
      // 그래서 그 분기를 두면 성공한 복구가 `rebooting` 에 머물다 `MIG_REBOOT_WAIT_SEC`
      // (600초) 만료로 **`failed` 로 내려간다.** 조기 마감을 막으려다 **거짓 실패**를
      // 만드는 것이고, 그쪽이 더 나쁘다 — 열려 있으면 사람이 보고 조치하지만 `failed` 는
      // 아무도 다시 보지 않는다.
      //
      // 올바른 완료 신호는 `/ready` 가 아니라 **`recovery.start` 의 `complete` + 복원본의
      // `restored` 판정 `/register`** 다. 그 구현이 들어오면 이 자리도
      // 함께 바뀐다. 그때까지는 **열린 채 남기는 쪽**을 택한다.
      //
      // 값은 계속 읽어 로그에 남긴다 — 어느 명령이 재부팅을 예고했는지는 진단에 쓰인다.
      const rebootExpected = body.reboot_expected === true;

      // 남의 명령에 보고하지 못하게 한다 — 진행률과 같은 구멍이었다(`ownCommand` 주석).
      // 여기는 더 나쁘다: `complete` 하나면 recovery 발행 조건이 채워져 **남의
      // 마이그레이션이 다음 단계로 넘어간다.**
      if (where) ownCommand(where, vmId, commandId);

      // 발행 상태(sStatus)와 별개로 **실행 결과**를 남긴다. recovery 발행 조건의
      // 첫 항목("backup 이 끝났는가")이 여기서만 확인된다.
      // `detail` 을 함께 넘긴다 — 실패한 명령이 이유 없이 `fail` 로만 남지 않게.
      if (where) await commands.recordRun(commandId, event, at, detail);

      if (!where) {
        // 우리가 발행한 적 없는 명령이다. 버리지 않고 남긴다 — 조용히 0행을
        // 갱신하고 202 를 주면 "보고가 갔는데 아무 일도 안 일어나는" 상태가 된다.
        log.warn(
          'report',
          `모르는 command_id=${commandId} vm=${vmId} event=${event} ` +
            `— migration_command 에 없다`,
          { commandId, vmId },
        );
      } else if (where.targetId !== null) {
        // target 단위 명령(복구 · 복구 준비 2단계)
        //
        // **target 을 끝내는 `complete` 는 복구 명령 하나뿐이다.**
        //
        // 2026-09-30 까지 여기는 kind 를 보지 않고 `complete` 하나로 target 을
        // `completed` 로 올렸다. `recovery.start` 가 유일한 target 명령이던 때는 맞는
        // 코드였는데, 준비 2단계(`recoveryready.start`·`setupbootdisk.start`)를 target 에
        // 달아 발행하면서 **준비가 끝나도 target 이 완료로 올라갔다.** 바로 아래
        // `settleMigration` 이 1/1 완료로 보고 migration 을 닫는다. 실측(migration 43):
        //
        // | 사건 | 시각 |
        // |---|---|
        // | `cmd 51 recoveryready.start` complete | 08:39:36.000 |
        // | **migration 43 completed** | 08:39:36.152 |
        // | `cmd 53 recovery.start` 아직 실행 중 | — |
        //
        // 복구가 성공하면 `tryCloseRecovered` 가 target 을 교정해 결과가 우연히 맞는다.
        // **복구가 실패하면** target 은 `failed` 가 되는데 `settleMigration` 의 UPDATE 에
        // `WHERE sStatus IN ('preparing','running')` 이 있어 migration 은 `completed`
        // 에서 내려오지 못한다 — 실패를 받을 자리가 이미 닫혀 있다.
        //
        // `fail` 은 kind 와 무관하게 target 실패다. 준비가 실패하면 복구는 성립하지 않는다.
        //
        // **목표 상태를 TS 에서 정하고 SQL 은 그 값을 쓰기만 한다.** 전에는 UPDATE 두
        // 문장이 사슬로 묶여 있었다 — 첫 문장이 `completed` 로 올리고 둘째 문장이
        // `WHERE sStatus = 'completed'` 를 조건으로 `rebooting` 을 걸었다. 거기에 kind
        // 조건을 끼우면 **준비 명령의 `reboot_expected` 가 둘째 문장의 조건을 못 맞춰**
        // `rebooting` 전이가 사라지고, 재부팅에 실패해도 `settleStuckReboots` 의 상한이
        // 걸리지 않는다. 사슬을 없애면 그 부류가 다시 나지 않는다.
        //
        // `nPercent` 를 100 으로 올리는 것도 **복구 완료일 때뿐이다.** 준비가 끝났다고
        // target 을 100% 로 올리면 화면이 거짓말을 한다.
        //
        // **SQL 안에 백틱과 `--` 주석을 쓰지 않는다.** 백틱은 템플릿 문자열을 끊고(실제로
        // 한 번 끊었다), `--` 는 질의가 한 줄로 합쳐지는 경로에서 뒤를 모두 삼킨다.
        const isRecoveryKind = where.kind === config.cmdApi.recoveryKind;
        const finishes = event === 'complete' && isRecoveryKind;

        let nextStatus: string | null = null;
        if (event === 'fail') {
          nextStatus = 'failed';
        } else if (event === 'complete') {
          if (rebootExpected) nextStatus = 'rebooting';
          else if (isRecoveryKind) nextStatus = 'completed';
        }

        // ## **이미 완료된 target 은 늦은 `fail` 로 덮지 않는다** (2026-10-14)
        //
        // `completed` 는 복구가 끝나고 **복원본이 restored 로 돌아온 것까지 확인한**
        // 상태다(`tryCloseRecovered`). 그 뒤에 오는 `fail` 은 새 사실이 아니라 **낡은
        // 명령이 복원본에서 다시 실행된 결과**다.
        //
        // migration 71 에서 그것이 실제로 일어났다 — target 76 이 07:31:37 에 완료로
        // 닫혔는데 0.9초 뒤 중복 발행된 명령이 복원본에 재배달돼
        // `overlaps mounted filesystem` 으로 실패하자 `failed` 로 뒤집혔고,
        // **복구가 셋 다 성공했는데 migration 이 `failed (3건 중 실패 2)` 로 끝났다.**
        //
        // 중복 발행 자체는 `recovery.dispatch()`·`commands.enqueue` 에서 막았다. 이 가드는
        // **그래도 중복이 생겼을 때 결과를 지키는 두 번째 방어**다. 하나만 있으면
        // 재배달은 agent·MQ 쪽 사정으로도 생길 수 있어 결과가 또 뒤집힌다.
        //
        // `sError` 도 같이 막는다 — 상태를 안 바꾸면서 실패 문구만 남기면 완료된 target 에
        // 거짓 사유가 붙는다.
        const keepDone = event === 'fail' ? " AND sStatus <> 'completed'" : '';
        const [applied] = await pool.execute<ResultSetHeader>(
          `UPDATE migration_target
              SET sStatus  = COALESCE(?, sStatus),
                  nPercent = COALESCE(?, nPercent),
                  sError   = ?
            WHERE nID = ?${keepDone}`,
          [nextStatus, finishes ? 100 : null, detail, where.targetId],
        );
        if (keepDone && applied.affectedRows === 0) {
          log.warn(
            'report',
            `target ${where.targetId} 는 이미 완료다 — 늦게 온 ${where.kind} 실패를 ` +
              `반영하지 않는다: ${detail ?? '사유 없음'}`,
            { targetId: where.targetId, migrationId: where.migrationId, commandId, vmId },
          );
        }

        if (nextStatus === 'rebooting') {
          // **재부팅을 예고한 완료는 아직 끝이 아니다 — 복원본이 돌아와야 한다.**
          // `/ready` 를 기다리는 것이 아니다(그건 이 흐름에서 오지 않는다). 기다리는
          // 것은 복원본의 `restored` 등록이고, 상한은 `settleStuckReboots` 가 건다.
          log.info(
            'report',
            `target ${where.targetId} 재부팅 예고 — 복원본의 restored 등록을 기다린다`,
            { targetId: where.targetId, migrationId: where.migrationId, vmId },
          );
        }
        // 두 신호는 순서가 정해져 있지 않다. 여기서도 닫힐 수 있는지 본다.
        await service.tryCloseRecovered(where.targetId);
        // **target 단위 명령도 로그에 남긴다.** 2026-09-29 까지 backup(아래 `else`)만
        // 찍혀서, recovery 가 정상 동작하는데도 로그에는 "백업까지만 하고 멈춘 작업"
        // 으로 보였다. 발행은 `recovery.ts` 가 찍고 있었고 **보고 쪽만 비어 있었다.**
        //
        // kind 를 그대로 찍는다 — 전에는 준비 명령의 보고도 `recovery` 로 찍혀서
        // 로그만 보면 복구가 세 번 끝난 것처럼 보였다.
        log.info(
          'report',
          `target ${where.targetId} ${where.kind} ${event}` + (detail ? ` — ${detail}` : ''),
          { targetId: where.targetId, migrationId: where.migrationId, commandId, vmId },
        );
        // 이 target 이 끝났으면 migration 도 닫힐 수 있다.
        await service.settleMigration(where.migrationId);
      } else {
        // target 이 없는 명령 = source VM 의 backup. migration 자체에 적는다.
        if (event === 'fail') {
          // **상태 가드가 없는 것은 의도다.**
          //
          // 이 UPDATE 는 조건 없이 `failed` 를 박으므로 이미 `completed`·`stopped` 로
          // 끝난 작업도 덮는다. 2026-10-13 에 같은 날 고친 셋(`stop()` 이 `completed` 를
          // 덮던 것, `haltCommands` 가 프로그램을 안 죽이던 것, `provisionTargets` 가
          // 멈춘 작업을 되살리던 것)과 **겉모양이 똑같아서** 네 번째 사례로 보이지만,
          // 여기서는 **늦게 온 `backup fail` 이 맞는 답**이다. 실제로 migration 67 이
          // `stopped`(08:13:24) → `failed`(08:13:35) 로 갔고, 그 `exit 2` 는 취소가 만든
          // 실패였다. 그래도 **백업이 실패로 끝난 것은 사실이므로 그렇게 적는다.**
          //
          // 가드를 붙이고 싶어지면 먼저 사용자에게 물어라 — 이 결정을 뒤집는 것이다.
          await pool.execute(
            `UPDATE migration
                SET sStatus = 'failed', sError = ?, dtEndedAt = UTC_TIMESTAMP(3)
              WHERE nID = ?`,
            [`backup 실패: ${detail ?? ''}`.slice(0, 512), where.migrationId],
          );
        } else if (event === 'start') {
          await pool.execute("UPDATE migration SET sPhase = 'imaging' WHERE nID = ?", [
            where.migrationId,
          ]);
        }
        log.info(
          'report',
          `migration ${where.migrationId} backup ${event}` + (detail ? ` — ${detail}` : ''),
          { migrationId: where.migrationId, commandId, vmId },
        );
      }

      // ── ⑦ 끝난 명령은 MQ 큐에서 치운다 — **재배달을 막는다.**
      //
      // agent 는 **프로그램이 끝나야** ack 한다. 그 사이 리스(60초)가 지나면 MQ 가 같은
      // `command_id` 를 **다시 내려보내고 agent 는 프로그램을 처음부터 다시 돌린다.**
      // 중단된 작업을 이어가는 길이라 그 자체는 의도된 것이다(agent 가 일부러 저널에
      // 남기지 않고 커서도 올리지 않는다).
      //
      // **그러나 `complete`·`fail` 이 이미 온 명령에는 이어갈 일이 없다.** 그런데도
      // 재배달되면 두 번째 실행이 **두 번째 종결 보고**를 내고, 그것이 끝난 작업을 덮는다.
      // migration 70 에서 성공한 복구가 거짓 실패로 뒤집힌 것이 그 경로다.
      //
      // **`interrupt` 에는 걸지 않는다 — 거기서는 재배달이 정답이다.** 종결은 둘뿐이다.
      //
      // **지금 이것을 막고 있는 것은 멱등 장치이고, 그것은 곧 걷힌다.** 생애주기 멱등키가
      // `<vm>:<command>:<event>` 결정값이라 두 번째 실행의 `complete`·`fail` 이 같은 키로
      // 와서 접힌다. client 가 그 키에 실행 세대 성분을 넣으면(승인·구현 완료, 이 변경을
      // 기다리는 중) **그 보고들이 전부 여기까지 도착한다.** 그래서 이 자리가 먼저다.
      //
      // `migration_target` 쪽은 선착순 가드가 막지만(위 `keepDone`), `migration` 수준의
      // `sStatus='failed'` 쓰기는 **무가드**다. 거기에는 우회로가 없으므로
      // **재배달 자체를 끊는 것이 유일한 길**이다.
      //
      // **기다리지 않는다.** MQ 호출은 15초 타임아웃이고 agent 의 보고 예산도 15초다 —
      // 여기서 기다리면 보고가 통째로 버려지고 같은 배치가 다시 온다(2026-10-02 에 그
      // 경로로 역순 적용이 났다). 재배달까지는 리스 60초가 있어 시간이 넉넉하다.
      if (event === 'complete' || event === 'fail') {
        void finalizeInMq(commandId, event, vmId, where?.migrationId ?? null);
      }
    }
    res.status(202).json({ accepted: true });
    nudgeRecovery(); // 조건 1(backup complete)이 방금 찼을 수 있다
  }),
);

// ---------------------------------------------------------------------------
// POST /report/v1/jobs/progress — 진행률(배치)
//
// 경로에 command_id 가 없다. 배열이 여러 명령을 담을 수 있어야 해서 각 item 안에 있다.
// 수집 1초 / 전송 5초, 무변화 시 생략 + 30초 keepalive 가 agent 쪽 기본값이다.
// ---------------------------------------------------------------------------
reportRoutes.post(
  '/jobs/progress',
  vmAuth,
  wrap(async (req: AuthedRequest, res) => {
    const body = requireObject(req.body, 'progress 본문');
    if (!Array.isArray(body.items)) throw badRequest('invalid_field', 'items 는 배열이어야 한다');
    if (body.items.length > config.report.progressBatchMax) {
      throw unprocessable('batch_too_large', `items 가 ${config.report.progressBatchMax}건을 넘는다`);
    }

    const vmId = ownVm(req.token!, undefined);
    const startedAt = Date.now();

    // ── ① 항목을 읽는다. **나쁜 항목은 그 항목만 건너뛴다.**
    //
    // 2026-10-02 까지 이 루프는 항목마다 즉시 커밋하면서 N번째에서 던지면 4xx 를 냈다.
    // **1..N-1 은 저장됐는데 응답은 실패**이고, agent 는 4xx 를 영구 폐기로 읽어 재시도
    // 하지 않는다. b11 부터 한 배치에 최대 200줄이 실리므로 **한 줄이 나쁘면 199줄이
    // 영영 사라진다** — 배치를 키운 변경과 이 결함이 만난 자리다.
    //
    // 진행률은 유실 허용이고 재시도도 없으므로 **되돌리지 않고 건너뛰고 알려 준다.**
    // 트랜잭션으로 되돌리면 멀쩡한 199줄을 버린다. 건너뛴 수를 응답과 로그에 남기는
    // 것이 전제다 — 조용히 버리면 "되돌리지도 않고 알려 주지도 않는" 지금이 된다.
    const rows: ProgressRow[] = [];
    const skips: string[] = [];
    body.items.forEach((raw, i) => {
      try {
        const item = requireObject(raw, `items[${i}]`);
        ownVm(req.token!, requireString(item, 'vm_id', { optional: true }));
        const at = parseAt(item.at, `items[${i}].at`);
        const commandId = item.command_id === undefined ? null : asCommandId(item.command_id);
        const hasPercent = item.percent !== undefined && item.percent !== null;
        rows.push({
          at,
          commandId,
          key: idempotencyKey(item, `${vmId}:${commandId ?? '-'}:progress:${at.getTime()}`),
          // `asPercent(undefined)` 는 0 을 주므로 "안 왔다" 와 "0% 라고 보고받았다" 를
          // 가른다. `stderr` 줄은 퍼센트가 없다.
          percent: hasPercent ? asPercent(item.percent) : null,
          phase: str(item.phase, 32),
          message: str(item.message, 512),
          // 이력의 값은 **원문**에서 뽑는다. 항목의 `phase`·`message` 는 agent 가 이어받기
          // 보정을 적용한 사본이라 이력에 적으면 같은 문장이 수십 행에 복제된다.
          raw: rawOf(item.raw, 64 * 1024),
          stream: item.stream === 'stderr' ? 'stderr' : 'stdout',
          keepalive: item.keepalive === true,
          // **항목의 최상위 칸이다. `raw` 안이 아니다.** `raw` 는 벤더 줄 원문이고
          // 이 값은 agent 가 잰 것이라 거기에 넣으면 벤더가 말하지 않은 것을 벤더
          // 자리에 적는 것이 된다(그리고 `parseRaw` 가 모르는 키를 버려 조용히 사라진다).
          sourceReadBytes: asSourceReadBytes(item.source_read_bytes),
        });
      } catch (err) {
        skips.push(`items[${i}] ${(err as Error).message}`);
      }
    });
    // 같은 초에 여러 줄이 온다(`at` 은 RFC3339 초 단위). `Array.prototype.sort` 는 명세상
    // 안정 정렬이라 같은 `at` 끼리는 배열 순서 = 프로그램이 찍은 순서가 보존된다.
    rows.sort((a, b) => a.at.getTime() - b.at.getTime());

    // ── ② 멱등. 배치 전체를 **두 번 왕복**으로 선점한다.
    const claimed = await dedup.claimMany(
      rows.map((r) => ({ key: r.key, vmId, commandId: r.commandId, event: 'progress' })),
    );
    const fresh = rows.filter((r) => claimed.has(r.key));

    // ── ③ 명령을 **명령당 한 번만** 되짚는다. 배치는 보통 한 명령이다.
    const routes = new Map<number, Awaited<ReturnType<typeof route>>>();
    for (const id of new Set(
      fresh.map((r) => r.commandId).filter((v): v is number => v !== null),
    )) {
      routes.set(id, await route(id));
    }

    // 남의 명령에 보고하지 못하게 한다. 걸리면 **그 명령의 항목만** 버린다.
    const denied = new Set<number>();
    for (const [id, where] of routes) {
      if (!where) {
        // 우리가 발행한 적 없는 명령이다. 버리지 않고 남긴다.
        log.warn('report', `모르는 command_id=${id} vm=${vmId} — migration_command 에 없다`, {
          commandId: id,
          vmId,
        });
        continue;
      }
      try {
        ownCommand(where, vmId, id);
      } catch (err) {
        denied.add(id);
        skips.push(`command_id=${id} ${(err as Error).message}`);
      }
    }
    const usable = fresh.filter((r) => r.commandId === null || !denied.has(r.commandId));

    // ── ④ 이력. 여러 행을 **한 문장으로** 넣는다. keepalive 는 남기지 않는다.
    await progresslog.recordMany(
      usable
        .filter((r) => r.commandId !== null && !r.keepalive)
        .map((r) => ({
          commandId: r.commandId!,
          migrationId: routes.get(r.commandId!)?.migrationId ?? null,
          vmId,
          idempotencyKey: r.key,
          at: r.at,
          raw: r.raw,
          stream: r.stream,
          fallback: { percent: r.percent, phase: r.phase, message: r.message },
        })),
    );

    // ── ⑤ 현재값. **명령별로 마지막 하나만 쓴다.**
    //
    // 전에는 항목마다 UPDATE 를 걸고 마지막이 이기기를 기대했다 — 200줄이면 200번이다.
    // 쓸 값은 어차피 가장 새 항목 하나이므로 그것만 쓰면 왕복이 1/200 이 되고,
    // **배치 안의 순서 문제가 구조적으로 없어진다.**
    const byCommand = new Map<number, ProgressRow[]>();
    for (const r of usable) {
      if (r.commandId === null) continue;
      const list = byCommand.get(r.commandId);
      if (list) list.push(r);
      else byCommand.set(r.commandId, [r]);
    }

    for (const [id, list] of byCommand) {
      const where = routes.get(id);
      // 값을 싣고 오는 것은 **stdout 의 실제 보고뿐**이다. `stderr` 는 이력만 남기고,
      // `keepalive` 는 값을 들고 와도 믿지 않는다(아래 시계만 올린다).
      const value = [...list].reverse().find((r) => r.stream === 'stdout' && !r.keepalive);
      // **`source_read_bytes` 는 벤더 줄과 따로 온다** — agent 가 벤더가 조용한 동안
      // 자기 주기로 이 칸만 실은 항목을 보낸다. 그래서 마지막 한 줄만 보는 `value` 로는
      // **같은 배치에 벤더 줄이 뒤에 오면 놓친다.** 이 칸만 따로 집는다.
      const sourceReadBytes =
        [...list].reverse().find((r) => r.stream === 'stdout' && !r.keepalive && r.sourceReadBytes != null)
          ?.sourceReadBytes ?? null;
      const clockAt = list[list.length - 1]!.at;

      if (value) {
        // **`COALESCE` 로 마지막 값을 지킨다.** 값이 없는 칸은 있던 값을 지우지 않는다.
        //
        // `sProgressPhase` 는 **`migration_target.sPhase` 와 뜻이 다르다** — 이쪽은
        // 프로그램이 말한 단계이고 그쪽은 우리가 정하는 업무 단계다.
        //
        // `dtProgressAt <= ?` 는 **늦게 도착한 옛 요청이 새 값을 덮지 않게** 한다. 요청
        // 사이에는 순서가 없고, 2026-10-02 에 실제로 역순 적용이 났다(agent 가 15초
        // 제한을 넘긴 배치를 버리고 다시 보냈고 서버는 둘 다 처리했다).
        // `<=` 인 이유: 같은 초의 뒤 줄을 버리지 않기 위해서다.
        await pool.execute(
          `UPDATE migration_command
              SET nPercent = COALESCE(?, nPercent), dtProgressAt = ?,
                  sProgressPhase   = COALESCE(?, sProgressPhase),
                  sProgressMessage = COALESCE(?, sProgressMessage),
                  nSourceReadBytes = COALESCE(?, nSourceReadBytes)
            WHERE nCommandID = ?
              AND (dtProgressAt IS NULL OR dtProgressAt <= ?)`,
          [
            value.percent,
            toSqlDateTime(value.at),
            value.phase,
            value.message,
            // **단조 상한(`GREATEST`)을 걸지 않는다 — 순서 제약 때문이다.**
            //
            // 중단된 명령은 **같은 행으로 재배달되고 프로그램이 처음부터 다시 돌아**
            // 이 값이 진짜로 0 부터 시작한다(client 확인). 지금 상한을 걸면 옛 봉우리가
            // 남아 **분자가 멈추고 막대가 60% 에 얼어붙는다** — 실제로는 돌고 있는데.
            // **뒷걸음질은 눈에 보이는 고장이고, 얼어붙은 값은 고장처럼 보이지 않는
            // 고장이다.** 지금은 뒷걸음질이 "재실행했다" 는 맞는 표시다.
            //
            // 상한은 생애주기 멱등키에 **실행 세대 성분**이 들어온 뒤에 건다(client 몫,
            // 승인·구현 완료). 그때 `start` 에서 이 칸을 비우고 세대 안에서만 상한을
            // 건다. 순서는 ① 종결 재배달 금지(완료) → ② run 성분 → ③ 비우기+상한.
            sourceReadBytes,
            id,
            toSqlDateTime(value.at),
          ],
        );
      }

      // **keepalive 는 값을 믿지 않고 시계만 올린다.** 30초 무변화 보고의 목적은
      // "멈춘 작업" 과 "죽은 VM" 을 가르는 것이고 값을 갱신하는 것이 아니다. 2026-10-02 에
      // keepalive 가 한 배치 낡은 값을 실어 와 현재값이 99% → 0% 로 뒷걸음질쳤다.
      // 시계를 멈추면 안 되는 이유: `dtProgressAt` 은 "마지막 소식이 언제" 를 답하고
      // `migration_target.dtUpdatedAt` 은 `settleStuckReboots` 의 유휴 시계다.
      if (!value || clockAt.getTime() > value.at.getTime()) {
        await pool.execute(
          `UPDATE migration_command SET dtProgressAt = ?
            WHERE nCommandID = ? AND (dtProgressAt IS NULL OR dtProgressAt <= ?)`,
          [toSqlDateTime(clockAt), id, toSqlDateTime(clockAt)],
        );
      }

      if (where?.targetId != null) {
        // **프로그램이 말한 단계를 이 칼럼에 그대로 넣으면 안 된다.** 바로 위
        // `sProgressPhase` 주석이 "뜻이 다르다" 고 적어 둔 그 구분이 여기서 지켜져야
        // 한다 — 이쪽은 `chk_target_phase` 가 걸린 업무 단계 셋뿐이다.
        //
        // 지키지 않으면 **보고가 통째로 죽는다.** 2026-10-13 08:22 에 벤더의
        // `backup_name`(`root`·`boot`·`efi`·`recovery`)이 그대로 들어가 제약 위반으로
        // UPDATE 가 깨졌고, 같은 요청의 `nPercent` 까지 함께 잃고 500 이 나갔다. 3분 동안
        // **10건**이 그렇게 죽었다(08:21:59 다음 성공이 08:22:38).
        //
        // **값은 넷이다** — 위 `TARGET_PHASES` 머리말과 같은 목록이어야 한다. 전에 여기만
        // 셋으로 적혀 있었다(2026-10-16 에 맞춤). 같은 사실의 사본이 둘인데 하나가 밀린
        // 것이고, **맞는 쪽을 먼저 열어 본 사람은 틀림을 못 본다.**
        //
        // 명령별 실측(2026-10-16): 2026-10-13 의 migration 68 과 2026-10-16 의 77 둘 다
        // **대상을 든 명령 중 `recovery.start` 하나만** 이 값을 싣는다
        // (`root` 4 · `boot` 4 · `efi` 4 · `recovery` 1 = 13건). 68 은 그 13건 중 10건이
        // 죽었고, 이 화이트리스트가 들어간 뒤의 77 은 **0건**이다.
        //
        // 그래서 **모르는 값은 버리고 퍼센트는 살린다.** 단계는 우리가 박는 것이므로
        // (`service.ts` 가 `provisioning`, `recovery.ts` 가 `converting`) 벤더 값을
        // 버려서 잃는 것이 없다. 프로그램이 말한 단계는 `migration_command.sProgressPhase`
        // 와 `migration_progress_log.sPhase` 에 제약 없이 그대로 남으므로 기록도 멀쩡하다.
        //
        // **오류 이름에 속지 마라**: mysql2 의 errno→이름 표가
        // MySQL 기준이라 MariaDB 의 `errno 4025`(CHECK 위반)를
        // `ER_INNODB_AUTOEXTEND_SIZE_OUT_OF_RANGE` 로 부른다. 읽을 것은 `code` 가
        // 아니라 `sqlMessage` 다.
        const phase = value?.phase != null && TARGET_PHASES.has(value.phase) ? value.phase : null;
        await pool.execute(
          `UPDATE migration_target
              SET nPercent = COALESCE(?, nPercent),
                  sPhase = COALESCE(?, sPhase), dtUpdatedAt = ?
            WHERE nID = ?`,
          [value?.percent ?? null, phase, toSqlDateTime(clockAt), where.targetId],
        );
      }
      // 전에는 여기에 "source VM 의 backup 진행률이 처음 오면 `deploy` → `imaging` 으로
      // 올린다" 가 있었다. **2026-10-15 에 걷어냈다** — `service.ts` 의 INSERT 가 처음부터
      // `imaging` 을 넣으므로 그 `WHERE sPhase = 'deploy'` 는 영영 맞지 않는다. 남겨 두면
      // 다음 사람이 **일어날 수 없는 전이**를 읽고 그것을 전제로 추론한다.
    }

    // ── ⑥ 무엇을 했는지 남긴다.
    //
    // **소요 시간이 여기 있어야 하는 이유**: agent 의 `report_timeout_sec`(기본 15초)를
    // 넘기면 배치가 버려지고 다시 와서 역순 적용이 난다. 2026-10-02 에 그 일이 났는데
    // **양쪽 다 처리 시간을 몰라서** 적정 제한값을 정할 근거가 없었다.
    //
    // **정상 경로는 기본으로 찍지 않는다.** 한 실행에 56줄이 나오고 그중 54줄이 "정상"
    // 이라고 말하는 줄이라, 운영 화면에서 벤더 문장을 덮는다(2026-10-06 실측).
    // 느린 요청과 건너뛴 항목만 남으면 신호 대 잡음이 뒤집힌다. `REPORT_PROGRESS_LOG=all`
    // 로 다시 전부 켠다.
    const tookMs = Date.now() - startedAt;
    const mode = config.report.progressVerbosity;
    const notable = skips.length > 0 || tookMs >= config.report.progressSlowMs;
    if (mode !== 'off' && (notable || mode === 'all')) {
      // **`명령=` 에 번호를 함께 적는다.**
      //
      // 전에는 개수만 적었다(`명령=1`). 그래서 **로그로 줄을 가리는 도구가 이 줄을 어느
      // 마이그레이션에 붙일지 정하지 못했다** — `scripts/migrate_watch.sh` ·
      // `scripts/migrate_tui.sh` 는 번호가 있는 줄은 명령 번호로 교차검증하고 없는 줄은
      // **시간창으로만** 좁히는데, 이 줄이 후자였다. 실제로 섞였다: migration 62 를
      // 열었는데 63·64 의 줄이 떴다. 같은 원본 VM 으로 여러 마이그레이션을
      // 돌리면 `vm=` 만으로는 갈라지지 않는다.
      //
      // 개수는 그대로 둔다 — 한 배치가 여러 명령에 걸칠 수 있다는 사실이 그 값이고,
      // 번호는 **그중 어느 것들인가**를 말한다. 둘이 다른 질문에 답한다.
      //
      // 많을 때 줄이 길어지지 않도록 **셋까지만** 적고 나머지는 `+N` 으로 센다. 실측은
      // 한 배치에 명령 하나(`명령=1`)가 거의 전부다.
      const ids = [...byCommand.keys()];
      const idList =
        ids.length === 0
          ? ''
          : `(${ids.slice(0, 3).join(',')}${ids.length > 3 ? `+${ids.length - 3}` : ''})`;
      const text =
        `진행률 vm=${vmId} 항목=${body.items.length} 반영=${usable.length}` +
        ` 중복=${rows.length - fresh.length} 건너뜀=${skips.length}` +
        ` 명령=${byCommand.size}${idList} ${tookMs}ms`;
      // **문맥을 싣지 않는다.** 한 배치가 여러 명령에 걸칠 수 있고, 이 줄은 기록이 아니라
      // **계측**이다 — 어느 마이그레이션의 사건도 아니다.
      if (notable) {
        log.warn('report', text + (skips.length > 0 ? ` — ${skips.slice(0, 5).join(' / ')}` : ''));
      } else {
        log.info('report', text);
      }
    }

    res.status(202).json({
      accepted: body.items.length,
      applied: usable.length,
      duplicate: rows.length - fresh.length,
      skipped: skips.length,
    });
  }),
);

// ---------------------------------------------------------------------------
// POST /report/v1/jobs/{command_id}/output — 로그 파일 통째 업로드 (기록 층)
//
// **진행률 스트리밍과 다른 층이다.** 그쪽은 유실을 허용하고(`sampled: true`) 화면용이고,
// 이쪽은 명령이 끝날 때 파일을 통째로 받아 **완전성을 표시해 보관**한다. 진행률을 늘려서
// "모두" 를 달성하려 하면 안 된다 — 표는 채워지는데 완전성은 보장되지 않는 상태가 가장
// 나쁘다(`report/logfile.ts` 머리말).
//
// 본문(`mig.agent.logfile.v1`):
// ```json
// { "idempotency_key":"…", "vm_id":"vm-…", "kind":"stdout"|"stderr",
//   "name":"stdout.log", "original_bytes":45312, "sha256":"…",
//   "complete":true, "at":"…", "content_base64":"…" }
// ```
//
// `content_base64` 로 받는 이유: agent 의 **내구 큐가 이미 JSON 본문을 싣는다**(인벤토리가
// 그 길로 간다). 전송 경로를 새로 만들지 않는 쪽이 싸다. 대신 본문 한도를 이 경로만
// 12MB 로 올렸다(`index.ts`) — base64 가 33% 를 더한다.
//
// **`sha256` 은 받아서 그대로 보관하고 재계산하지 않는다.** 우리를 통과하면 바이트
// 동일성이 깨질 수 있고(자른 경우), 저장값으로 해시를 떠서 "원본과 같다" 고 말하면
// 거짓이 된다 — `tRaw` 에서 배운 것이다.
//
// 응답 코드 계약은 이 면의 규칙 그대로다: **202 로 받고**(중복 포함), 모르는 명령도 202 다.
// 4xx 는 agent 에게 영구 폐기라 모양이 잘못된 경우에만 준다.
// ---------------------------------------------------------------------------
reportRoutes.post(
  '/jobs/:commandId/output',
  vmAuth,
  wrap(async (req: AuthedRequest, res) => {
    const commandId = asCommandId(req.params.commandId);
    const body = requireObject(req.body, 'output 본문');
    const vmId = ownVm(req.token!, requireString(body, 'vm_id', { optional: true }));

    const kind = requireString(body, 'kind', { max: 64 })!;
    const b64 = requireString(body, 'content_base64', { max: 16 * 1024 * 1024 })!;
    let content: Buffer;
    try {
      content = Buffer.from(b64, 'base64');
    } catch {
      throw badRequest('invalid_field', 'content_base64 를 디코드할 수 없다');
    }
    if (content.length > logfile.MAX_BYTES) {
      // **여기서 거절한다.** `store()` 가 잘라서 받을 수도 있지만, 보낸 쪽이 상한을 모르고
      // 보냈다는 사실 자체를 알려 주는 쪽이 낫다 — 자르고 202 를 주면 보낸 쪽은 전부
      // 저장됐다고 믿는다. 422 는 재시도해도 같으므로 영구 실패가 맞다.
      throw unprocessable(
        'too_large',
        `content 가 ${logfile.MAX_BYTES} 바이트를 넘는다 (${content.length}) — ` +
          '보내는 쪽에서 자르고 complete=false 로 표시해라',
      );
    }

    const where = await route(commandId);
    if (!where) {
      // 모르는 명령이다. **202 로 받는다** — 4xx 는 영구 폐기라 그 파일이 영영 사라진다.
      log.warn('log-file', `모르는 command_id=${commandId} vm=${vmId} — 저장하지 않았다`, {
        commandId,
        vmId,
      });
      res.status(202).json({ accepted: true, stored: false, reason: 'unknown_command' });
      return;
    }
    ownCommand(where, vmId, commandId);

    const key =
      requireString(body, 'idempotency_key', { max: 255, optional: true }) ??
      `${vmId}:${commandId}:output:${kind}`;
    const r = await logfile.store({
      migrationId: where.migrationId,
      commandId,
      targetId: where.targetId,
      vmId,
      source: 'agent',
      kind,
      name: requireString(body, 'name', { max: 255, optional: true }),
      originalBytes: typeof body.original_bytes === 'number' ? body.original_bytes : null,
      originalSha256: requireString(body, 'sha256', { max: 64, optional: true }),
      content,
      complete: body.complete !== false,
      idempotencyKey: key,
      at: body.at === undefined ? null : parseAt(body.at),
    });

    log.info(
      'log-file',
      `${kind} ${r.bytes} 바이트 ${r.duplicate ? '중복(무시)' : '저장'}` +
        (r.truncated ? ' — 잘렸다' : ''),
      { migrationId: where.migrationId, commandId, targetId: where.targetId, vmId },
    );
    res.status(202).json({
      accepted: true,
      stored: r.stored,
      bytes: r.bytes,
      truncated: r.truncated,
      duplicate: r.duplicate,
    });
  }),
);

// ---------------------------------------------------------------------------
// POST /report/v1/ready — recovery 후 재부팅 완료 콜
//
// 이미 등록된 VM 이 "복구본으로 다시 떴다" 를 알린다. 복원 직후 첫 부팅이면
// 그 앞에 /register 가 먼저 온다(agent 가 순서를 보장한다).
// ---------------------------------------------------------------------------
reportRoutes.post(
  '/ready',
  vmAuth,
  wrap(async (req: AuthedRequest, res) => {
    const body = requireObject(req.body ?? {}, 'ready 본문');
    const vmId = ownVm(req.token!, requireString(body, 'vm_id', { optional: true }));
    const at = parseAt(body.at);
    const key = idempotencyKey(body, `${vmId}:ready:${at.getTime()}`);

    if (await dedup.claim(key, vmId, null, 'ready')) {
      // **끝난 target 을 되살리지 않는다.**
      //
      // 이 네 칸(`sStatus`·`sPhase`·`nPercent`·`dtReadyAt`)을 한 문장으로 무조건 쓰고
      // 있었다. 그래서 **실패한 복구인데 `done`·100%·`dtReadyAt` 을 갖는 행**이 생겼다 —
      // 실측(2026-09-30, migration 39 / target 42): 실패한 명령이 `reboot_expected: true`
      // 로 남아 있었고 사람이 기계를 재부팅하자 agent 가 `ready` 를 보냈다. agent 쪽은
      // 고쳤으나(실패한 명령은 ready 를 보내지 않는다) **받는 쪽이 무조건
      // 쓰면 다른 경로로 같은 일이 난다.** 등록 처리에 넣은 가드와 같은 이유다.
      //
      // 되살리지 않는 상태: `failed`(복구가 실패했다) · `completed`(이미 끝났다).
      // 정지된 migration 의 target 도 `failed` 로 내려가 있어 함께 지켜진다.
      const [res1] = await pool.execute<ResultSetHeader>(
        `UPDATE migration_target
            SET sStatus = 'completed', sPhase = 'done', nPercent = 100,
                dtReadyAt = COALESCE(dtReadyAt, ?)
          WHERE sVMID = ? AND sStatus NOT IN ('failed', 'completed')`,
        [toSqlDateTime(at), vmId],
      );
      // 0행이면 두 경우다 — 등록된 적 없는 VM(영구 실패) 또는 이미 끝난 target.
      // **후자는 오류가 아니다.** 늦게 도착한 `ready` 를 4xx 로 돌려주면 agent 가 그
      // 보고를 버리는데, 버릴 이유가 없다(이미 반영된 사실이다).
      if (res1.affectedRows === 0) {
        const [known] = await pool.query<(RowDataPacket & { n: number })[]>(
          'SELECT COUNT(*) AS n FROM migration_target WHERE sVMID = ?',
          [vmId],
        );
        if ((known[0]?.n ?? 0) === 0) throw notFound('unknown_vm');
        log.info('report', `ready vm=${vmId} — 이미 끝난 target 이라 상태를 바꾸지 않았다`);
      }

      // `WHERE sVMID = ?` 로 갱신했으므로 migration 을 되짚어 찾는다.
      const [owner] = await pool.query<(RowDataPacket & { nMigrationID: number })[]>(
        'SELECT nMigrationID FROM migration_target WHERE sVMID = ?',
        [vmId],
      );
      for (const o of owner) await service.settleMigration(o.nMigrationID);
    }
    res.status(202).json({ accepted: true });
  }),
);

// ---------------------------------------------------------------------------
// POST /report/v1/resources — 서버 인벤토리
//
// agent 는 설치 후 첫 기동에 한 번, 그 뒤로는 **내용 지문이 바뀔 때만**, vm_id 가
// 바뀌면 다시, 변화가 없어도 24시간마다 한 번 보낸다. outbox 를 타므로 이쪽이 죽어
// 있어도 유실되지 않는다.
//
// 계약: agent 인벤토리 보고 (mig.agent.inventory.v1)
// ---------------------------------------------------------------------------
reportRoutes.post(
  '/resources',
  vmAuth,
  wrap(async (req: AuthedRequest, res) => {
    const body = requireObject(req.body, 'resources 본문');
    const vmId = ownVm(req.token!, requireString(body, 'vm_id', { optional: true }));
    const at = parseAt(body.at);
    const inv = inventory.parse(body);
    const key = idempotencyKey(body, `${vmId}:resources:${at.getTime()}`);

    if (!(await dedup.claim(key, vmId, null, 'resources'))) {
      res.status(202).json({ accepted: true, applied: false });
      return;
    }

    // 공인 IP 는 agent 가 모른다(NAT 뒤에 있을 수 있다). 요청 출발지로 채운다.
    const result = await inventory.store(vmId, inv, sourceIp(req));

    // notes 는 파싱하지 않고 로그로만 남긴다 — 반쯤 빈 인벤토리의 이유가 여기 있다
    // (예: "disk vda: partition table not readable (needs root)").
    if (inv.notes.length > 0) {
      log.info('report', `인벤토리 note vm=${vmId}: ${inv.notes.join(' | ')}`);
    }
    log.info(
      'report',
      `인벤토리 vm=${vmId} server=${result.serverId}${result.created ? ' (신규)' : ''} ` +
        `디스크=${inv.disks.length} 파티션=${inv.partitions.length} 네트워크=${inv.networks.length}`,
    );
    res.status(202).json({ accepted: true, applied: true, server_id: result.serverId });
    nudgeRecovery(); // 조건 3(인벤토리)이 방금 찼을 수 있다
  }),
);

/**
 * 보고가 **무엇에 대한 것인지** 찾는다.
 *
 * **`sVMID` 로 `migration_target` 을 찾으면 안 된다.** backup 은 **source VM** 에서 도는데
 * source VM 의 vm_id 는 어느 target 행에도 없다(target 은 새로 만들 VM 들이다). 그래서
 * `WHERE sVMID = ?` 는 0행을 갱신하고 **backup 의 start · complete · fail 이 전부
 * 조용히 사라진다.** 오류도 안 나고 202 가 나가서 agent 는 잘 전달했다고 믿는다.
 *
 * 답은 `command_id` 다 — 우리가 발행할 때 `migration_command` 에 무엇을 누구에게
 * 시켰는지 적어 두었다. `nTargetID` 가 있으면 그 target 의 일이고, 없으면(backup)
 * migration 자체의 일이다.
 */
async function route(commandId: number): Promise<
  { migrationId: number; targetId: number | null; vmId: string | null; kind: string } | undefined
> {
  const row = await commands.findByCommandId(commandId);
  if (!row) return undefined;
  // `kind` 를 함께 돌려준다 — 어느 명령의 완료인지에 따라 target 을 끝낼지가 갈린다.
  return {
    migrationId: row.nMigrationID,
    targetId: row.nTargetID,
    vmId: row.sVMID,
    kind: row.sKind,
  };
}

/**
 * **이 토큰이 그 명령의 주인인가.**
 *
 * `ownVm()` 은 토큰의 VM 과 **본문의 `vm_id`** 를 대조하는데, 본문에 `vm_id` 가 없으면
 * 아무것도 검사하지 않는다. 그래서 `command_id` 만 실어 보내면 **남의 명령에 보고할 수
 * 있었다** — 2026-09-28 진행률 배선을 검증하다 발견했다. 실제로 VM 하나가 다른 VM 의
 * 백업 진행률을 100% 로 덮어썼고, 아무 오류도 나지 않았다.
 *
 * 등록 관문이 없어진 뒤로는 **누구나 유효한 토큰을 받을 수 있으므로** 이 검사가 유일한
 * 방어다. 남의 진행률을 덮어쓰면 화면에는 그럴듯한 숫자가 뜨고 원인은 어디에도 안 남는다.
 *
 * 422 다 — 재시도해도 달라지지 않는 영구 오류이고, 401(재등록 유도)이 아니다.
 * 토큰 자체는 멀쩡하다.
 */
/**
 * 보고 본문에서 **사람이 읽을 실패 설명**을 뽑는다.
 *
 * agent 가 싣는 키(`report/sender.go`): `message` · `reason` · `detail` ·
 * `exit_code` · `signal` · `duration_ms`. 생명주기 이벤트는 `reason`·`detail` 을,
 * 진행률은 `message` 를 쓴다 — **한 키만 읽으면 나머지가 조용히 사라진다.**
 */
function failureDetail(body: Record<string, unknown>): string | null {
  const message = str(body.message, 512);
  if (message) return message;

  const reason = str(body.reason, 64);
  const why = str(body.detail, 400);
  const code =
    typeof body.exit_code === 'number' && Number.isSafeInteger(body.exit_code)
      ? `종료 ${body.exit_code}`
      : null;

  const parts = [reason, why].filter((v): v is string => !!v);
  const head = parts.join(': ');
  if (head && code) return `${head} (${code})`.slice(0, 512);
  if (head) return head.slice(0, 512);
  return code;
}

function ownCommand(where: { vmId: string | null }, vmId: string, commandId: number): void {
  if (where.vmId !== null && where.vmId !== vmId) {
    throw unprocessable(
      'command_not_yours',
      `command_id=${commandId} 는 이 VM 의 명령이 아니다`,
    );
  }
}

/**
 * recovery 발행 조건이 방금 채워졌을 수 있다. **응답을 붙잡지 않는다** — agent 는
 * 보고가 접수되면 끝이고, 발행이 늦어도 60초 주기 타이머가 다시 본다.
 */
function nudgeRecovery(): void {
  recovery.dispatch().catch((err) => log.error('recovery', `발행 실패: ${(err as Error).message}`));
}

// --- 작은 도우미들 -----------------------------------------------------------

/**
 * 요청 출발지 IP. `sIPAddress`(공인 IP)에 쓴다 — agent 는 NAT 뒤에 있을 수 있어
 * 자기 공인 IP 를 모른다.
 *
 * 프록시를 앞에 두면 `X-Forwarded-For` 를 봐야 하는데, **지금은 보지 않는다.**
 * 신뢰할 수 없는 헤더이고(아무나 넣을 수 있다) 앞단 프록시는 아직 도입 전이다
 * (추후 고려 항목). 도입할 때 express 의 trust proxy 와 함께 켠다.
 */
function sourceIp(req: Request): string | undefined {
  const raw = req.socket.remoteAddress ?? undefined;
  if (!raw) return undefined;
  // ::ffff:10.0.0.1 → 10.0.0.1
  return raw.startsWith('::ffff:') ? raw.slice(7) : raw;
}

function asArray(raw: unknown, field: string): unknown[] {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) throw badRequest('invalid_field', `${field} 는 배열이어야 한다`);
  return raw;
}

/** command_id 는 vm_command.nID 정수다. 문자열 UUID 가 아니다. */
function asCommandId(raw: unknown): number {
  const n = typeof raw === 'string' ? Number(raw) : raw;
  if (typeof n !== 'number' || !Number.isSafeInteger(n) || n <= 0) {
    throw badRequest('invalid_field', 'command_id 는 양의 정수여야 한다');
  }
  return n;
}

function asPercent(raw: unknown): number {
  if (raw === undefined || raw === null) return 0;
  const n = typeof raw === 'string' ? Number(raw) : raw;
  if (typeof n !== 'number' || !Number.isFinite(n)) {
    throw badRequest('invalid_field', 'percent 는 숫자여야 한다');
  }
  return Math.min(100, Math.max(0, Math.round(n)));
}

/**
 * 진행률 항목의 `raw` 를 문자열로 만든다.
 *
 * **문자열로 오지 않는다.** agent 의 `Event.Raw` 는 `json.RawMessage` 이고
 * (`internal/report/sender.go:91`) Go 는 그것을 **바이트 그대로 내보내므로** 본문에는
 * 중첩된 JSON 값이 실린다:
 *
 * ```json
 * { "command_id": 61, "percent": 99, "raw": { "event": "monit", "percent": 99 } }
 * ```
 *
 * `str()` 로 받으면 `typeof !== 'string'` 이라 `null` 이 되고, 그러면
 * `progresslog.record()` 의 "원문 없으면 남기지 않는다" 가 **모든 줄을 걸러낸다** —
 * 2026-10-02 `migration 50` 에서 실측으로 드러났다. `migration_command` 의 현재값은
 * 정상 갱신되는데 이력 표만 0행이었다.
 *
 * `stderr` 는 평문 한 줄이라 문자열로 온다. 그래서 **두 모양을 다 받는다.**
 *
 * 객체로 온 것은 다시 직렬화한다. 이 시점에 **원래 바이트는 이미 없다** — Express 의
 * 본문 파서가 요청 전체를 파싱한 뒤이므로 "byte for byte" 는 여기까지 오지 않는다.
 * 키 순서와 값은 보존되므로 파싱에 필요한 것은 잃지 않는다.
 */
function rawOf(raw: unknown, max: number): string | null {
  if (typeof raw === 'string') return raw.length > 0 ? raw.slice(0, max) : null;
  if (raw === null || raw === undefined || typeof raw !== 'object') return null;
  try {
    return JSON.stringify(raw).slice(0, max);
  } catch {
    // 순환 참조 같은 것은 JSON 본문에서 올 수 없지만, 여기서 터지면 배치 전체가 5xx 가
    // 되고 agent 가 같은 배치를 영원히 다시 보낸다. 한 줄을 잃는 쪽이 낫다.
    return null;
  }
}

function str(raw: unknown, max: number): string | null {
  if (typeof raw !== 'string' || raw.length === 0) return null;
  return raw.slice(0, max);
}

/**
 * agent 가 idempotency_key 를 실으면 그것을 쓴다. 없으면 규칙대로 만든다.
 * 만들어 쓰는 쪽은 계약상 예외 경로이므로 진행률에는 반드시 시각이 섞여야 한다.
 */
/**
 * 종결된 명령을 MQ 큐에서 치운다. **던지지 않고 기다리지 않는다.**
 *
 * `cancel()` 은 `dtAckedAt IS NULL AND dtDeadAt IS NULL` 인 행만 죽인다
 * (`mq_server/core/commands.py` 의 `mark_dead`). 그래서 **이미 전달된 명령도 ack 전이면
 * 막힌다** — 우리가 노리는 것이 정확히 그 상태다(agent 는 프로그램이 끝나야 ack 한다).
 *
 * 네 결과 중 **어느 것도 오류가 아니다**:
 *
 * | 결과 | 뜻 |
 * |---|---|
 * | `cancelled` | 우리가 막았다 — 재배달이 사라졌다 |
 * | `already_dead` | 이미 죽은 편지였다 |
 * | `acked` | agent 가 이미 ack 했다 — 재배달이 애초에 없다 |
 * | `not_found` | MQ 가 이미 치웠다 |
 *
 * 실패는 **경고로 남긴다.** 조용히 넘기면 거짓 실패가 다시 나타났을 때 이 자리를 의심할
 * 근거가 없다 — 실패해도 보고 자체는 정상 처리된 뒤이므로 응답을 바꾸지 않는다.
 */
async function finalizeInMq(
  commandId: number,
  event: string,
  vmId: string,
  migrationId: number | null,
): Promise<void> {
  const ctx = { commandId, vmId, ...(migrationId != null ? { migrationId } : {}) };
  try {
    const outcome = await commands.cancel(commandId);
    if (outcome === 'cancelled') {
      log.info('report', `명령 ${commandId} 는 ${event} 로 끝났다 — MQ 큐에서 치워 재배달을 막았다`, ctx);
    }
  } catch (err) {
    log.warn(
      'report',
      `명령 ${commandId} 를 MQ 에서 치우지 못했다 — ${event} 뒤에도 재배달될 수 있다: ${(err as Error).message}`,
      ctx,
    );
  }
}

/**
 * `source_read_bytes` 를 읽는다. **못 믿을 값은 `null` 로 버리고 나머지는 살린다.**
 *
 * 2026-10-13 의 교훈이 그대로 적용된다 — 새 칸이 이상해도 **같은 요청의 `nPercent` 까지
 * 잃으면 안 된다.** 그래서 던지지 않는다. 칼럼이 `BIGINT UNSIGNED` 이므로 음수는 쓰기가
 * 실패하고, 그 실패는 UPDATE 전체를 깨뜨린다.
 *
 * 상한을 `Number.MAX_SAFE_INTEGER` 로 두는 이유: JS 수가 그 위로는 정수를 못 센다.
 * 넘는 값을 받아 적으면 **조용히 틀린 수**가 저장된다.
 */
function asSourceReadBytes(raw: unknown): number | null {
  if (raw === undefined || raw === null) return null;
  const n = typeof raw === 'number' ? raw : Number(raw);
  if (!Number.isSafeInteger(n) || n < 0) return null;
  return n;
}

function idempotencyKey(body: Record<string, unknown>, fallback: string): string {
  const given = requireString(body, 'idempotency_key', { max: 255, optional: true });
  return given ?? fallback;
}
