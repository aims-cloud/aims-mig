import { promises as fs } from 'node:fs';
import path from 'node:path';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { config } from '../config.js';
import { log } from '../log.js';
import { toSqlDateTime } from '../errors.js';
import type { LaunchResult } from './provisioner.js';
import * as logfile from '../report/logfile.js';

/**
 * 프로비저닝 컨테이너가 남긴 것을 **DB 에 옮겨 적는다.**
 *
 * 2026-09-29 까지 이 코드가 없었다. `provisioner.launch()` 가 `result.json` ·
 * `resources.json` 을 읽어 올리기는 했는데 **아무도 받아 적지 않아서**, 테스트 3 이
 * 실제 VM 을 만든 뒤에도 DB 는 그 인스턴스 UUID 도 IP 도 몰랐다(`sCloudVMID` ·
 * `sCloudIP` 에 쓰는 코드가 `api/src` 전체에 0건이었다). 복구 단계가 대상 VM 을
 * DB 에서 찾지 못하는 상태였다.
 *
 * ## 세 곳에 쓴다
 *
 * | 표 | 담는 것 |
 * |---|---|
 * | `vm_prov_run` | 컨테이너 실행 1건 — 종료 코드 · 오류 · 시각 |
 * | `vm_prov_resource` | `resources.json` 의 원소마다 1행 |
 * | `migration_target` | `sCloudVMID` · `sCloudIP` |
 *
 * ## 언제 쓰나 — **종료 코드와 무관하게**
 *
 * `launched === true` 이면 실패했어도 적는다. 0 이 아닌 종료는 자원이 **일부만**
 * 만들어졌을 수 있고, 그때가 바로 "무엇이 남았나" 를 알아야 하는 때다. 성공만
 * 적으면 고아 자원이 기록 밖에 남는다.
 */

/** `resources.json` 의 원소. `run.py` 가 쓰는 모양 그대로다. */
interface ResourceRow {
  provider?: unknown;
  resource_type?: unknown;
  resource_id?: unknown;
  address?: unknown;
  status?: unknown;
  attributes?: unknown;
}

/** OpenStack 인스턴스의 리소스 타입. `sCloudVMID` 를 여기서 뽑는다. */
const INSTANCE_TYPE = 'openstack_compute_instance_v2';

/**
 * 이 실행을 띄운 주체. `sOp='destroy'` 만으로는 **자동 보상(reaper)발과 사람 호출이
 * 갈리지 않는다** — 그래서 주체를 행에 박는다(`vm_prov_run.sInitiatedBy`, 0023).
 *
 * **선택 필드로 두지 않는다.** 빠뜨리면 NULL 이 들어가 그 행만 영구히 분류 불가가
 * 되는데, 그 분류 불가를 지우려고 만든 칼럼이다. 새 호출자가 컴파일 단계에서 정하게 한다.
 */
export type Initiator = 'user' | 'reaper';

export interface RecordInput {
  requestId: string;
  seq: number;
  op: 'create' | 'destroy' | 'update';
  initiatedBy: Initiator;
  /** 결과를 되짚어 적을 target. 없으면 `migration_target` 갱신을 건너뛴다 */
  targetId: number | null;
  cloudAuthId?: number;
  stateDir: string;
  /** 컨테이너에 넘긴 사양. 나중에 "무엇을 시켰나" 를 대조할 때 쓴다 */
  spec?: Record<string, unknown>;
  result: LaunchResult;
  startedAt: Date;
  finishedAt: Date;
  /**
   * `beginRun()` 이 돌려준 행. 있으면 **그 행을 갱신하고**, 없으면 새로 넣는다.
   *
   * `null` 이 섞여도 되는 것이 중요하다 — 선행 기록이 실패하면(DB 가 잠깐 막혔다면)
   * 호출자는 `null` 을 들고 여기까지 오고, 그때는 **2026-10-12 이전과 똑같이** 끝에서
   * 한 번에 쓴다. 새 경로가 고장 나도 기록이 사라지지는 않는다.
   */
  runId?: number | null;
}

/**
 * 기록한다. **던지지 않는다.**
 *
 * 기록 실패가 프로비저닝 결과를 뒤집으면 안 된다. 2026-09-28 에 신원 감사 기록이
 * 실패해 **거절(401)이 500 으로 바뀌었고**, agent 는 5xx 를 "나중에 재시도" 로 읽어
 * 거절이 거절로 전달되지 않았다. 같은 실수를 반복하지 않는다 — 여기서는 VM 이 이미
 * 만들어졌는데 기록을 못 했다고 호출자에게 예외를 던지면, 호출자가 그것을
 * 프로비저닝 실패로 처리해 **멀쩡한 VM 이 보상 대상이 된다.**
 */
export async function record(input: RecordInput): Promise<void> {
  try {
    const runId =
      typeof input.runId === 'number' ? await finishRun(input.runId, input) : await insertRun(input);
    const rows = resourcesOf(input.result.resources);

    if (rows.length > 0) {
      await upsertResources(runId, input.stateDir, rows);
    }

    if (input.op === 'destroy' && input.result.exitCode === 0) {
      // **지우지 않고 표시만 바꾼다.** 행을 지우면 "무엇을 지웠는지" 가 사라져
      // 나중에 삭제가 의도된 것인지 사고인지 가릴 수 없다.
      await pool.execute(
        `UPDATE vm_prov_resource SET sStatus = 'destroyed', sUpdatedAt = ? WHERE sStateDir = ?`,
        [toSqlDateTime(input.finishedAt), input.stateDir],
      );
      return;
    }

    if (input.op === 'create' && input.targetId !== null) {
      // 두 기록은 **서로 독립이다.** 인스턴스 행이 모호해 `sCloudVMID` 를 비워 두더라도
      // "프로비저닝이 끝난 시각" 은 여전히 아는 사실이므로 따로 남긴다.
      if (input.result.exitCode === 0) {
        await markProvisioned(input.targetId, input.finishedAt);
      }
      await fillTarget(input.targetId, rows, input.requestId);
    }

    // **tofu 로그를 기록 층에 넣는다.** 성공·실패 양쪽에서 한다 — 실패한 apply 의
    // 로그가 가장 보고 싶은 것이다.
    await collectTofuLogs(input);
  } catch (err) {
    log.error(
      'prov',
      `기록 실패 (${input.requestId}/${input.seq}) — 프로비저닝 결과는 그대로 둔다: ` +
        (err as Error).message,
      { targetId: input.targetId },
    );
  }
}

/** `destroy` 가 지웠다고 보고한 자원 하나. `result.json` 의 `destroyed[]` 원소 모양이다. */
export interface DestroyedRef {
  resource_id: string;
  resource_type: string;
}

export interface DestroyVerdict {
  /** `bProvPending` 을 내려도 되는가. **false 면 그대로 둔다.** */
  reclaimed: boolean;
  /** 이 실행이 지운 것. `note` 가 있으면 항상 빈 배열이다. */
  destroyed: DestroyedRef[];
  /** `run.py` 가 "지울 것이 없었다" 를 말할 때 붙이는 문구. 없으면 `null`. */
  note: string | null;
  /** `reclaimed: false` 의 사유. 호출자가 `sError` 에 적는다. */
  why: string | null;
}

/**
 * **`destroy` 가 실제로 무엇을 했는지 가린다** — 종료 코드만으로는 갈리지 않는다.
 *
 * ## 왜 필요한가
 *
 * `reaper` 와 `stop(cleanup)` 둘 다 **종료 코드 0 이면 `bProvPending` 을 내렸다.** 그런데
 * `run.py` 의 `destroy` 는 **반환 경로가 둘**이고 **양쪽 다 0** 이다
 * (`api/tofu-prov/prov/run.py` b16 에서 확정, 2026-10-13):
 *
 * | | 반환 | tofu |
 * |---|---|---|
 * | **A** 상태 파일이 없다 | `destroyed: []` + `note: "no resources in this state directory"`, `state_kept` **없음** | **돌리지 않는다** |
 * | **B** tofu destroy 종료 0 | `destroyed: [...]` + `state_kept: true`(**조건 없이**) | 돌았다 |
 *
 * 경로 A 를 "지웠다" 로 세면 ① 마커가 내려가고 ② 그 target 이 `/orphans` 에서 빠지고
 * ③ `needs_cleanup` 이 `false` 가 된다. **즉 "남은 게 없다" 의 증거가 거짓이 된다** —
 * 우연히가 아니라 **남은 게 있을 때 거짓이 되는 방향으로** 그렇게 된다.
 *
 * ## 실측 (`vm_prov_run` 의 `destroy` 38건, 2026-10-13)
 *
 * 세 값이 같은 말을 하고, 기전 하나(경로 A 는 tofu 를 호출하지 않는다)가 셋을 설명한다.
 * 서로 다른 셋이 독립으로 재어 **run 번호까지 같은 집합**을 얻었다.
 *
 * | | 경로 A (8건: run 59·63·65·69·70·71·72·81) | 경로 B (30건) |
 * |---|---|---|
 * | `note` | `"no resources in this state directory"` | 없음 |
 * | `destroyed` 길이 | 0 | 2 |
 * | 실행 시간 | 867 ~ 1,168 ms | 24,355 ~ 86,347 ms |
 *
 * ## 판정은 **"이 실행이 지웠느냐"** 로 한다 — 경로 이름이 아니다
 *
 * **`destroyed` 가 비었다는 것은 음성 증거다** — "0개 지웠다"(경로 B 도 가능하다, 그때도
 * `state_kept: true` 가 붙는다)와 "지울 것이 없었다" 를 구별하지 못한다. `note` 는 후자를
 * **지목**한다. 그리고 `note` 는 **그 실행의 응답에 담겨** 오므로 섞이지 않는다 —
 * `tofu-destroy.log` 는 state 디렉토리에 **누적**되어 실행을 구분하지 못한다 —
 * 그것으로 ✓ 를 찍었다가 전 실행의 로그를 읽은 것을 2026-10-13 에 확인했다.
 *
 * **실행 시간은 방증이고 기준이 아니다.** 느린 네트워크나 더운 캐시로 경계가 흔들린다.
 *
 * **`state_kept` 도 쓰지 않는다.** 뜻이 *"추적용으로 상태 파일을 남긴다"* 이고 "지웠다" 가
 * 아니다 — 경로 B 에 **조건 없이** 붙으므로 0개를 지워도 `true` 다. 38/38 상관은 우연이
 * 아니라 경로 차이였지만, 상관은 계약이 아니다.
 *
 * **`destroyed` 의 길이를 개수로 쓰지 않는다.** 그 배열은 `{resource_id, resource_type}`
 * 객체 목록이고 **우리가 추적하는 자원만** 담는다 — 같은 실행의 tofu 로그는 볼륨 연결까지
 * 세서 하나 더 말한다(run 76: 배열 2 vs 로그 `"Resources: 3 destroyed"`).
 * 그래서 어디에도 "N개 지웠다" 로 내보내지 않는다. 보여 줄 때는 **목록**으로 보여 준다.
 *
 * ## 경로 A 를 다시 둘로 가른다
 *
 * `note` 가 가리키는 "상태 파일이 없다" 는 두 가지를 **같은 반환**으로 낸다:
 *
 *   ⓐ 이미 지워져서 상태가 비었다 — **마커를 내려도 된다**
 *   ⓑ 상태 파일이 비었는데 **VM 은 살아 있을 수 있다**(진행 중인 `create` 를 SIGKILL 한
 *      뒤 등) — **마커를 남겨야 한다**
 *
 * `vm_prov_resource` 가 그 둘을 가른다. 경로 A 도 `ctx.write_resources([… status="destroyed"])`
 * 를 하지만 **읽은 자원이 0행이면 기록도 0행**이다(루트 확인). 그리고 그 표는
 * `(sStateDir, sResourceType, sResourceID)` UNIQUE 로 **누적**되므로 한 번이라도 추적된
 * 자원은 행이 남는다. 그래서:
 *
 *   행이 있고 전부 `destroyed`  → ⓐ. 내린다
 *   행이 0                      → ⓑ **또는** 애초에 아무것도 안 만든 경우. **남긴다**
 *
 * 뒤쪽을 남기는 것이 거짓 양성을 만들 수 있다(아무것도 안 만든 state). 그래도 그쪽을
 * 고른 이유는 **두 실패의 값이 다르기 때문**이다 — 거짓 양성은 `/orphans` 에 한 줄이
 * 남는 것이고, 거짓 음성은 **과금되는 VM 이 기록에서 사라지는** 것이다. 사유를 함께
 * 적으므로 보는 사람이 구별할 수 있다.
 */
export async function classifyDestroy(
  result: { exitCode?: number; result?: unknown },
  stateDir: string,
): Promise<DestroyVerdict> {
  const payload = (result.result ?? null) as { result?: unknown } | null;
  const inner = (payload?.result ?? null) as
    | { destroyed?: unknown; note?: unknown }
    | null;

  const destroyed: DestroyedRef[] = Array.isArray(inner?.destroyed)
    ? (inner!.destroyed as unknown[]).flatMap((x) => {
        if (!x || typeof x !== 'object') return [];
        const r = x as { resource_id?: unknown; resource_type?: unknown };
        return typeof r.resource_id === 'string' && typeof r.resource_type === 'string'
          ? [{ resource_id: r.resource_id, resource_type: r.resource_type }]
          : [];
      })
    : [];
  const note = typeof inner?.note === 'string' ? inner.note : null;

  // 종료 코드가 0 이 아니면 여기까지 오지 않는 것이 정상이지만, 방어적으로 막는다.
  if (result.exitCode !== 0) {
    return { reclaimed: false, destroyed, note, why: `종료 ${result.exitCode ?? '?'} — 보상 실패` };
  }

  // **이 실행이 무엇이든 지웠으면 거기서 끝난다.** 지운 것이 있다는 것은 그 자원이
  // 있었고 없어졌다는 직접 증거다.
  if (destroyed.length > 0) return { reclaimed: true, destroyed, note, why: null };

  // **아무것도 지우지 않았으면 경로 A·B 를 구별하지 않고 기록을 본다** (2026-10-13 실측으로
  // 고쳤다).
  //
  // 처음에는 `note` 의 유무로 갈라서 **경로 B 는 무조건 통과**시켰다. 그 자리에 구멍이
  // 있었다 — `vm_prov_run 84` 가 실물로 보여 줬다:
  //
  //     exit=0 · destroyed: [] · state_kept 있음 · note **없음** (= 경로 B)
  //     상태 파일이 있고 tofu 가 돌았는데 지운 것이 0건이다
  //
  // 그 건은 결과적으로 안전했다(`vm_prov_resource` 1행이 전부 `destroyed`). 그러나
  // **상태 파일이 잘렸는데 VM 이 살아 있는 경우도 똑같이 경로 B 로 보인다** — tofu 는
  // 빈 상태를 보고 "지울 것 없음" 으로 끝내고 `state_kept: true` 를 붙인다. `note` 로
  // 갈라서는 그 위험한 경우를 그냥 통과시킨다.
  //
  // 그래서 축을 바꿨다 — **"어느 경로냐" 가 아니라 "이 실행이 지웠느냐"** 다. 지운 것이
  // 0건이면 경로와 무관하게 기록에 물어본다. `note` 는 **사유 문구**로만 남는다(왜 0건인지
  // 설명해 준다: tofu 를 돌리지도 않았다 vs 돌렸는데 없었다).
  try {
    const [rows] = await pool.query<(RowDataPacket & { n: number; alive: number })[]>(
      `SELECT COUNT(*) AS n, SUM(sStatus <> 'destroyed') AS alive
         FROM vm_prov_resource WHERE sStateDir = ?`,
      [stateDir],
    );
    const n = Number(rows[0]?.n ?? 0);
    const alive = Number(rows[0]?.alive ?? 0);
    if (n > 0 && alive === 0) {
      return { reclaimed: true, destroyed, note, why: null };
    }
    return {
      reclaimed: false,
      destroyed,
      note,
      why:
        (note === null
          ? 'destroy 가 돌았지만 지운 자원이 0건이고'
          : `destroy 가 tofu 를 돌리지 않았고(${note})`) +
        (n === 0
          ? ' 이 state 로 추적된 자원 기록도 없다 — 이미 없어진 것인지, ' +
            '상태 파일이 비었는데 VM 이 살아 있는 것인지 가릴 수 없다'
          : ` 아직 destroyed 가 아닌 자원 기록이 ${alive}건 남아 있다`),
    };
  } catch (err) {
    // **못 가렸으면 남긴다.** 조회 실패를 "지웠다" 로 읽으면 과금되는 VM 이 사라진다.
    log.error('prov', `destroy 판정용 자원 조회 실패 (${stateDir}): ${(err as Error).message}`);
    return { reclaimed: false, destroyed, note, why: '자원 기록을 조회하지 못해 판정하지 못했다' };
  }
}

export interface BeginInput {
  requestId: string;
  seq: number;
  op: 'create' | 'destroy' | 'update';
  initiatedBy: Initiator;
  cloudAuthId?: number;
  stateDir: string;
  spec?: Record<string, unknown>;
  containerName: string;
  /** 컨테이너가 실제로 시작된 순간(`provisioner` 의 `onLaunched`). */
  startedAt: Date;
}

/**
 * **컨테이너를 띄울 때 실행 행을 먼저 남긴다**.
 *
 * 그전에는 `insertRun()` 하나였고 **끝날 때 한 번에** 썼다. `sStartedAt` 에 들어가는 값은
 * 처음부터 참값이었는데 **행 자체가 늦게 생겨서**, 화면은 그 사이 백업 줄만 흘리다가
 * 작업이 끝난 뒤에 *"1분 전에 시작했다"* 는 행을 받았다 — **도착 순서로 붙이면 과거가
 * 나중에 끼어든다.**
 *
 * ```
 * vm_prov_run 66  (migration 61, nSeq 1)   — 고치기 전 실측
 *   sStartedAt   05:41:54.233   ← 컨테이너를 띄운 순간. 참값
 *   sFinishedAt  05:42:58.944
 *   sRegistTime  05:42:58.945   ← 행이 DB 에 생긴 시각 = 끝난 뒤 1.0ms
 *   시작 → 행 도착 = 64초
 * ```
 *
 * 끝에서 한 번에 쓸 수밖에 없었던 이유는 그 `INSERT` 가 `nExitCode`·`sFinishedAt`·
 * `sResultJSON` 을 **함께** 넣기 때문이다. 그 값들은 컨테이너가 끝나야 안다. 그래서
 * 아는 것만 먼저 넣고(`sStatus='running'`), 끝에서 `finishRun()` 이 나머지를 채운다.
 *
 * **스키마를 바꿀 필요가 없었다.** `sStatus` 의 COMMENT 가 이미
 * `queued|running|ok|error|orphan` 을 열거한다 — 표를 만든 쪽이 이 상태를 미리 뒀고,
 * 끝에서 채우는 칼럼들(`nExitCode`·`sFinishedAt`·`sResultJSON`·`sVMID`·`sAccessIP`·
 * `sFloatingIP`)은 전부 NULL 허용이다. `idx_status` 도 이미 있다.
 *
 * **던지지 않는다.** 실패하면 `null` 을 돌려주고, 호출자는 그것을 `record()` 에 그대로
 * 넘겨 **예전 경로(끝에서 한 번에 쓰기)로 떨어진다.** 시작을 못 적었다고 프로비저닝을
 * 멈추거나 기록을 통째로 잃는 쪽이 훨씬 나쁘다.
 */
export async function beginRun(input: BeginInput): Promise<number | null> {
  try {
    const [res] = await pool.execute<ResultSetHeader>(
      `INSERT INTO vm_prov_run
         (sRequestID, nSeq, sOp, sInitiatedBy, sTarget, sContainer, sStateDir, sSpecJSON, sStatus,
          nCloudAuthID, sStartedAt, sRegistTime)
       VALUES (?, ?, ?, ?, 'openstack', ?, ?, ?, 'running', ?, ?, UTC_TIMESTAMP(3))`,
      [
        input.requestId,
        input.seq,
        input.op,
        input.initiatedBy,
        input.containerName,
        input.stateDir,
        input.spec ? JSON.stringify(input.spec) : null,
        input.cloudAuthId ?? null,
        toSqlDateTime(input.startedAt),
      ],
    );
    return res.insertId;
  } catch (err) {
    log.error(
      'prov',
      `시작 행을 남기지 못했다 (${input.requestId}/${input.seq}) — ` +
        `끝에서 한 번에 적는다: ${(err as Error).message}`,
    );
    return null;
  }
}

/**
 * `beginRun()` 이 만든 행을 끝낸다. 되돌려 주는 것은 그 행의 id 다(호출자는 자원 기록에 쓴다).
 *
 * **`sStartedAt` 을 덮지 않는다.** 그 값은 시작할 때 넣은 참값이고, 여기서 다시 쓰면
 * 호출자가 들고 있는 더 이른(또는 더 늦은) 시각으로 바뀐다. 끝의 일은 **끝의 값만**
 * 채우는 것이다.
 *
 * **`sStatus` 는 `running` 인 행만 고친다.** 조건을 빼면 아래 `settleStaleRuns()` 가
 * `orphan` 으로 내린 행을 뒤늦은 종료가 `ok` 로 되살린다 — 그러면 "결과를 모른다" 는
 * 사실이 지워진다(R8: 보고를 반영할 때 현재 상태를 조건에 넣는다).
 */
async function finishRun(runId: number, input: RecordInput): Promise<number> {
  const r = input.result;
  const errorCode = errorCodeOf(r.result);
  const vm = vmOf(r.result);
  await pool.execute(
    `UPDATE vm_prov_run
        SET sStatus = ?, nExitCode = ?, sErrorCode = ?, sErrorDetail = ?, nRetryable = ?,
            sResultJSON = ?, sVMID = ?, sAccessIP = ?, sFloatingIP = ?,
            sContainer = COALESCE(sContainer, ?), sFinishedAt = ?
      WHERE nID = ? AND sStatus = 'running'`,
    [
      r.exitCode === 0 ? 'ok' : 'error',
      r.exitCode ?? null,
      errorCode,
      r.detail.slice(0, 4000),
      retryableOf(r.result),
      r.result ? JSON.stringify(r.result).slice(0, 60000) : null,
      vm.id,
      vm.accessIp,
      vm.floatingIp,
      r.containerName,
      toSqlDateTime(input.finishedAt),
      runId,
    ],
  );
  return runId;
}

/**
 * **끝난 흔적 없이 `running` 으로 남은 행을 내린다.**
 *
 * 선행 `INSERT` 가 만든 유일한 새 위험이 이것이다 — `finishRun()` 이 **못 도는 경로가
 * 둘** 있다:
 *
 *   1. `docker.wait` 가 `runTimeoutSec`(기본 1800초)에서 포기한다. 그때 컨테이너는
 *      **계속 돌고 있을 수 있다** — 그래서 `bProvPending` 이 남고 reaper 가 뒤처리한다.
 *   2. api 프로세스 자체가 그 사이에 죽는다. 재기동하면 그 행을 끝낼 주체가 없다.
 *
 * 그대로 두면 그 행이 **영원히 "지금 프로비저닝 중"** 으로 읽힌다. 내가 고치려던 증상
 * (끝난 일이 진행 중으로 보이지 않게 하기)과 **같은 모양의 다른 증상**을 새로 만드는 것이라
 * 함께 막는다.
 *
 * **`error` 가 아니라 `orphan` 으로 내린다.** `error` 는 "돌았고 실패했다" 를 뜻하고 종료
 * 코드가 있다. 여기는 **결과를 모른다** — 성공했는지 실패했는지도 모르고, 클라우드에 VM 이
 * 있을 수 있다. 스키마 COMMENT 의 `orphan` 이 정확히 그 칸이다. 섞으면 "실패 목록" 이
 * 거짓이 된다.
 *
 * 기준 시간은 `runTimeoutSec` 의 **2배**다. 1배로 잡으면 `docker.wait` 가 막 포기하고
 * `record()` 를 쓰려는 순간과 겹쳐 **살아 있는 실행을 고아로 내린다.**
 */
export async function settleStaleRuns(): Promise<number> {
  const graceSec = config.provision.runTimeoutSec * 2;
  try {
    const [res] = await pool.execute<ResultSetHeader>(
      `UPDATE vm_prov_run
          SET sStatus = 'orphan',
              sErrorDetail = CONCAT('결과를 모른다 — 시작만 기록된 채 ', ?, '초가 지났다. ',
                                    'docker.wait 가 포기했거나 rest-api 가 그 사이 죽었다. ',
                                    '클라우드에 자원이 남아 있을 수 있다'),
              sFinishedAt = COALESCE(sFinishedAt, UTC_TIMESTAMP(3))
        WHERE sStatus = 'running'
          AND sStartedAt IS NOT NULL
          AND sStartedAt < UTC_TIMESTAMP(3) - INTERVAL ? SECOND`,
      [graceSec, graceSec],
    );
    if (res.affectedRows > 0) {
      log.warn(
        'prov',
        `시작만 기록된 실행 ${res.affectedRows}건을 orphan 으로 내렸다 ` +
          `(${graceSec}초 초과) — 클라우드에 자원이 남아 있을 수 있다`,
      );
    }
    return res.affectedRows;
  } catch (err) {
    log.error('prov', `오래된 running 행 정리 실패: ${(err as Error).message}`);
    return 0;
  }
}

/** 실행 1건. `sStatus` 는 종료 코드로 정한다 — 0 이면 `ok`, 아니면 `error`. */
async function insertRun(input: RecordInput): Promise<number> {
  const r = input.result;
  const errorCode = errorCodeOf(r.result);
  const vm = vmOf(r.result);
  const [res] = await pool.execute<ResultSetHeader>(
    `INSERT INTO vm_prov_run
       (sRequestID, nSeq, sOp, sInitiatedBy, sTarget, sContainer, sStateDir, sSpecJSON, sStatus,
        nExitCode, sErrorCode, sErrorDetail, nRetryable, sResultJSON,
        nCloudAuthID, sVMID, sAccessIP, sFloatingIP, sStartedAt, sFinishedAt, sRegistTime)
     VALUES (?, ?, ?, ?, 'openstack', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, UTC_TIMESTAMP(3))`,
    [
      input.requestId,
      input.seq,
      input.op,
      input.initiatedBy,
      r.containerName,
      input.stateDir,
      input.spec ? JSON.stringify(input.spec) : null,
      r.exitCode === 0 ? 'ok' : 'error',
      r.exitCode ?? null,
      errorCode,
      r.detail.slice(0, 4000),
      retryableOf(r.result),
      r.result ? JSON.stringify(r.result).slice(0, 60000) : null,
      input.cloudAuthId ?? null,
      vm.id,
      vm.accessIp,
      vm.floatingIp,
      toSqlDateTime(input.startedAt),
      toSqlDateTime(input.finishedAt),
    ],
  );
  return res.insertId;
}

/**
 * 자원을 적는다. **`(sStateDir, sResourceType, sResourceID)` 로 덮어쓴다.**
 *
 * 스키마에 그 이름의 UNIQUE 키(`uk_state_resource`)가 이미 있다 — 스키마를 만든 쪽이
 * 우리가 맞춘 판정 키와 같은 결론에 있었던 것이다. 그래서 `ON DUPLICATE KEY UPDATE`
 * 하나로 끝나고 DDL 을 새로 받을 일이 없다.
 *
 * **키가 `nRunID` 가 아니라 `sStateDir` 인 것이 중요하다.** state 디렉토리는 VM 당
 * 하나이고 `create → destroy → 재create` 가 같은 디렉토리를 쓴다. 그래서 같은 자원
 * 신원은 실행이 여러 번이어도 **한 행**이고, `nRunID` 는 "마지막으로 이 자원을 건드린
 * 실행" 을 가리킨다.
 *
 * **`sAddress` 는 저장만 하고 판정에 쓰지 않는다.** tofu 내부 주소라 템플릿을
 * 리팩터링하면 같은 자원의 주소가 바뀐다. 실측 근거도 있다 — `tofu_state` 행은
 * `address` 가 빈 문자열이고, `local` 타겟은 OpenStack 표기를 내보낸다. 사람이
 * `tofu state list` 와 대조할 값으로만 남긴다.
 */
async function upsertResources(
  runId: number,
  stateDir: string,
  rows: { type: string; id: string; provider: string; address: string | null; status: string; attrs: unknown }[],
): Promise<void> {
  const now = toSqlDateTime(new Date());
  for (const row of rows) {
    await pool.execute(
      `INSERT INTO vm_prov_resource
         (nRunID, sStateDir, sProvider, sResourceType, sAddress, sResourceID, sStatus, sAttributes, sUpdatedAt)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
       ON DUPLICATE KEY UPDATE
         nRunID = VALUES(nRunID), sProvider = VALUES(sProvider), sAddress = VALUES(sAddress),
         sStatus = VALUES(sStatus), sAttributes = VALUES(sAttributes), sUpdatedAt = VALUES(sUpdatedAt)`,
      [
        runId,
        stateDir,
        row.provider,
        row.type,
        row.address,
        row.id,
        row.status,
        row.attrs === undefined ? null : JSON.stringify(row.attrs),
        now,
      ],
    );
  }
}

/**
 * `<stateDir>/logs/*.log` 를 읽어 `migration_log_file` 에 넣는다. **던지지 않는다.**
 *
 * **agent 를 거치지 않는다** — tofu-prov 컨테이너가 rest-api 와 같은 호스트에 쓰므로
 * 서버가 직접 읽는다. 그래서 이 경로는 내구 큐도 네트워크도 타지 않고, 여기서 읽히면
 * 그것이 곧 완전한 사본이다(`bComplete = true`).
 *
 * ## `EACCES` 는 결함이 아니라 **옛 디렉토리**일 수 있다
 *
 * `logs/` 는 uid 10001(컨테이너 사용자)이 만들고, 2026-10-06 이전 이미지(b15 이하)는
 * **`drwx--S---` · 파일 `0600`** 으로 만들었다 — api 는 uid 1000 이라 못 읽는다(실측).
 * b16 부터 `prov/run.py` 가 `0750`/`0640` 으로 만들어 그룹(10001)이 읽는다. **api 는 이미
 * 그 보조 그룹을 갖고 있다.**
 *
 * 그래서 `EACCES` 가 나면 **b15 이하로 만들어진 디렉토리**가 먼저 의심이고, 그것은 고칠
 * 수 없다(소유자가 uid 10001 이다). 새로 만든 것에서 나면 그쪽이 결함이다. 두 경우를
 * 가릴 수 있게 **이유를 적어 한 줄만 남기고 넘어간다** — 프로비저닝 결과를 뒤집지 않는다.
 */
async function collectTofuLogs(input: RecordInput): Promise<void> {
  if (!input.stateDir) return;
  const dir = path.join(input.stateDir, 'logs');

  let names: string[];
  try {
    names = (await fs.readdir(dir)).filter((n) => n.endsWith('.log'));
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === 'ENOENT') return; // 로그를 안 남기는 경로다 — 조용히 넘어간다.
    log.warn(
      'prov',
      `${dir} 를 읽지 못했다 (${code}) — b15 이하로 만든 디렉토리면 ` +
        'logs/ 가 0600 이라 api(uid 1000)가 못 읽는다. b16 이후 것이면 결함이다',
    );
    return;
  }
  if (names.length === 0) return;

  // `migration_log_file.nMigrationID` 는 NOT NULL 이다. `requestId` 로 되짚는다.
  const [mig] = await pool.query<(RowDataPacket & { nID: number })[]>(
    'SELECT nID FROM migration WHERE sRequestID = ?',
    [input.requestId],
  );
  const migrationId = mig[0]?.nID;
  if (migrationId === undefined) {
    log.warn('prov', `${input.requestId} 의 migration 을 못 찾아 tofu 로그를 넣지 않았다`);
    return;
  }

  for (const name of names.sort()) {
    try {
      const bytes = await fs.readFile(path.join(dir, name));
      await logfile.store({
        migrationId,
        targetId: input.targetId,
        source: 'tofu',
        // `tofu-apply.log` → `tofu-apply`. 파일명이 곧 종류다.
        kind: name.replace(/\.log$/, ''),
        name,
        content: bytes,
        // 파일을 통째로 읽었으므로 완전하다. `store()` 가 8MB 에서 자르면 거기서 0 이 된다.
        complete: true,
        // 같은 요청의 같은 파일은 한 번만. 재실행이 로그를 덮어쓰면 **먼저 들어온 것이
        // 남는다** — 뒤의 실행은 다른 `stateDir` 을 쓰므로 실제로는 겹치지 않는다.
        idempotencyKey: `tofu:${input.requestId}:${input.seq}:${name}`,
        at: input.finishedAt,
      });
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code;
      log.warn('prov', `${name} 을 읽지 못했다 (${code ?? (err as Error).message})`, {
        migrationId,
        targetId: input.targetId,
      });
    }
  }
}

/**
 * **`migration_target.dtProvisionedAt` 을 채운다.**
 *
 * 2026-09-30 까지 이 칼럼은 DDL 에만 있고 **쓰는 코드가 한 줄도 없었다**
 * (`grep -rn dtProvisionedAt api/src/ db/` 가 DDL 한 줄만 돌려줬다). 프로비저닝이
 * 성공해 IP 까지 받아도 target 행에는 그 시각이 남지 않아서, 진행을 보는 쪽은
 * `vm_prov_run` 을 `sRequestID` 로 따로 조인해야만 "언제 VM 이 준비됐나" 를 알 수
 * 있었다 — `scripts/migrate_watch.sh` 가 실제로 그렇게 우회하고 있다.
 *
 * `COALESCE` 로 **처음 값을 지킨다.** 같은 target 에 재실행이 걸려도 최초 완료
 * 시각이 뒤로 밀리지 않는다.
 */
async function markProvisioned(targetId: number, at: Date): Promise<void> {
  await pool.execute(
    'UPDATE migration_target SET dtProvisionedAt = COALESCE(dtProvisionedAt, ?) WHERE nID = ?',
    [toSqlDateTime(at), targetId],
  );
}

/**
 * `migration_target.sCloudVMID` · `sCloudIP` 를 채운다.
 *
 * **인스턴스 행이 2개 이상이면 아무것도 쓰지 않는다.** 요청 하나가 VM 하나이므로
 * 2개는 전제가 깨진 것이고, 짐작으로 하나를 고르면 `sCloudVMID` 가 조용히 틀린 채
 * 남아 그 값으로 복구를 돌리게 된다. `inventory.findOne` 의 `ambiguous_reference` 와
 * 같은 원칙이다 — **모호하면 고르지 않는다.**
 */
async function fillTarget(
  targetId: number,
  rows: { type: string; id: string; attrs: unknown }[],
  requestId: string,
): Promise<void> {
  const instances = rows.filter((r) => r.type === INSTANCE_TYPE);
  if (instances.length === 0) return;
  if (instances.length > 1) {
    log.warn(
      'prov',
      `${requestId}: 인스턴스 행이 ${instances.length}개다 — ` +
        'sCloudVMID 를 짐작하지 않고 비워 둔다',
      { targetId },
    );
    return;
  }

  const inst = instances[0]!;
  const a = (inst.attrs ?? {}) as { access_ip_v4?: unknown; fixed_ips?: unknown };
  const ip =
    typeof a.access_ip_v4 === 'string' && a.access_ip_v4
      ? a.access_ip_v4
      : Array.isArray(a.fixed_ips) && typeof a.fixed_ips[0] === 'string'
        ? (a.fixed_ips[0] as string)
        : null;

  await pool.execute('UPDATE migration_target SET sCloudVMID = ?, sCloudIP = ? WHERE nID = ?', [
    inst.id,
    ip,
    targetId,
  ]);
  log.info('prov', `target ${targetId} 기록 — 인스턴스 ${inst.id}${ip ? ` (${ip})` : ''}`, {
    targetId,
  });
}

/**
 * `resources.json` 을 행 목록으로 편다. **모양이 아니면 조용히 건너뛴다** —
 * 기록이 안 되는 것보다 프로비저닝 결과를 뒤집는 쪽이 나쁘다.
 */
function resourcesOf(
  raw: unknown,
): { type: string; id: string; provider: string; address: string | null; status: string; attrs: unknown }[] {
  if (!raw || typeof raw !== 'object') return [];
  const list = (raw as { resources?: unknown }).resources;
  if (!Array.isArray(list)) return [];

  const out: ReturnType<typeof resourcesOf> = [];
  for (const item of list) {
    if (!item || typeof item !== 'object') continue;
    const r = item as ResourceRow;
    const type = typeof r.resource_type === 'string' ? r.resource_type : '';
    const id = typeof r.resource_id === 'string' ? r.resource_id : '';
    // 이 둘이 판정 키다. 없으면 그 행은 의미가 없다.
    if (!type || !id) continue;
    out.push({
      type,
      id: id.slice(0, 512),
      provider: (typeof r.provider === 'string' ? r.provider : 'openstack').slice(0, 32),
      address: typeof r.address === 'string' && r.address ? r.address.slice(0, 128) : null,
      status: (typeof r.status === 'string' ? r.status : 'active').slice(0, 16),
      attrs: r.attributes,
    });
  }
  return out;
}

/**
 * `result.json` 의 **`result.vm`** 에서 인스턴스 정보를 뽑는다.
 *
 * 실측한 모양(2026-09-30, `migration 39`):
 *
 * ```json
 * { "status":"ok", "exit_code":0,
 *   "result": { "op":"create", "state":"/state/terraform.tfstate",
 *               "vm": { "id":"acf24746-…", "access_ip_v4":"10.77.0.218",
 *                       "fixed_ips":["10.77.0.218"], "floating_ip":"", "name":"…" } } }
 * ```
 *
 * **`vm_prov_run` 에 `sVMID`·`sAccessIP`·`sFloatingIP` 칼럼이 있는데 채우지 않고
 * 있었다.** 전수 조사(2026-09-30)에서 드러났다 — 값도 있고 칼럼도 있는데 잇는 줄이
 * 없었다. floating IP 를 쓰는 환경에서는 **접속 주소를 DB 가 모르게 된다.**
 *
 * `vm` 은 **한 단 더 안쪽**이다(`result.result.vm`). 바깥 `result` 는 컨테이너 실행
 * 봉투이고 안쪽이 tofu 의 산출물이다 — 한 단만 보면 아무것도 못 찾는다.
 */
function vmOf(result: unknown): { id: string | null; accessIp: string | null; floatingIp: string | null } {
  const none = { id: null, accessIp: null, floatingIp: null };
  if (!result || typeof result !== 'object') return none;
  const inner = (result as { result?: unknown }).result;
  if (!inner || typeof inner !== 'object') return none;
  const vm = (inner as { vm?: unknown }).vm;
  if (!vm || typeof vm !== 'object') return none;

  const v = vm as { id?: unknown; access_ip_v4?: unknown; fixed_ips?: unknown; floating_ip?: unknown };
  const s = (x: unknown, max: number) => (typeof x === 'string' && x !== '' ? x.slice(0, max) : null);
  return {
    id: s(v.id, 128),
    // `access_ip_v4` 가 비면 `fixed_ips[0]` 를 쓴다 — 고정 IP만 있는 환경이 그렇다.
    accessIp: s(v.access_ip_v4, 64) ?? (Array.isArray(v.fixed_ips) ? s(v.fixed_ips[0], 64) : null),
    floatingIp: s(v.floating_ip, 64),
  };
}

/**
 * `result.json` 에서 오류 코드를 뽑는다.
 *
 * `error` 는 **객체다** — `{code, detail, retryable}`. 2026-09-29 에 이것을 문자열로
 * 다뤄 `[object Object]` 가 기록된 적이 있다(`provisioner.reason()` 주석 참고).
 */
function errorCodeOf(result: unknown): string | null {
  if (!result || typeof result !== 'object') return null;
  const e = (result as { error?: unknown }).error;
  if (typeof e === 'string') return e.slice(0, 64);
  if (e && typeof e === 'object') {
    const code = (e as { code?: unknown }).code;
    if (typeof code === 'string') return code.slice(0, 64);
  }
  return null;
}

/** `retryable` 은 `error` 안에 있다. 모르면 NULL — "재시도해도 된다" 로 단정하지 않는다. */
function retryableOf(result: unknown): number | null {
  if (!result || typeof result !== 'object') return null;
  const e = (result as { error?: unknown }).error;
  if (e && typeof e === 'object') {
    const v = (e as { retryable?: unknown }).retryable;
    if (typeof v === 'boolean') return v ? 1 : 0;
  }
  return null;
}
