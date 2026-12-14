import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { config } from '../config.js';
import * as commands from './commands.js';

/**
 * recovery 발행 — **조건 셋이 다 차야 건다**.
 *
 *   1. source VM 의 **backup 이 complete**        (`migration_command.sRunStatus`)
 *   2. 그 target 이 **등록을 마쳤다**             (`migration_target.dtRegisteredAt`)
 *   3. 그 target 의 **인벤토리를 받았다**          (`vm_server.dtLastInventoryAt`)
 *
 * 3번이 왜 필요한가 — recovery 사양의 `recovery_device` 가 명시 필드인데 **등록만으로는
 * 블록 장치 이름을 모른다.** 인벤토리(`/report/v1/resources`)가 와야 디스크 목록이 생긴다.
 *
 * **VM 별로 따로 건다.** MQ 는 같은 VM 안에서만 순서를 보장하고 VM 사이에는 순서가 없다
 * (`MQ_COMMAND_API.md` §7) — "여러 VM 에 걸친 순서가 필요하면 rest-api 가 앞 VM 의 보고를
 * 받고 다음 명령을 넣는다". 시나리오 5 의 *"확인되는 순서대로 순차적으로 바로 recovery
 * 진행"* 이 정확히 이것이다.
 *
 * **영원히 기다리지 않는다.** VM 이 인벤토리를 보내기 전에 죽으면 3번이 영영 안 찬다.
 * `MIG_RECOVERY_WAIT_SEC`(기본 900초)를 넘으면 그 target 을 `failed` 로 내린다 — 막연히
 * "진행 중" 으로 두면 아무도 원인을 모른 채 기다린다.
 */

interface Candidate extends RowDataPacket {
  nTargetID: number;
  nMigrationID: number;
  sRequestID: string;
  sVMID: string;
  nSeq: number;
  tRequest: string | null;
  /** 등록 후 지난 초. 대기 상한 판정에 쓴다 */
  nWaitedSec: number;
  bHasInventory: number;
}

/**
 * 걸 수 있는(또는 기다리다 지친) target 을 찾는다.
 *
 * backup 완료를 **migration 단위로** 본다 — backup 은 source VM 하나에 한 번이고
 * `migration_command.nTargetID` 가 NULL 인 행이 그것이다.
 */
const CANDIDATES = `
  SELECT t.nID AS nTargetID, t.nMigrationID, t.nSeq, t.sVMID,
         m.sRequestID, m.tRequest,
         TIMESTAMPDIFF(SECOND, t.dtRegisteredAt, UTC_TIMESTAMP(3)) AS nWaitedSec,
         (v.dtLastInventoryAt IS NOT NULL) AS bHasInventory
    FROM migration_target t
    JOIN migration m ON m.nID = t.nMigrationID
    LEFT JOIN vm_server v ON v.sVMID = t.sVMID
   WHERE t.sStatus = 'registered'
     AND t.sVMID IS NOT NULL
     AND t.dtRegisteredAt IS NOT NULL
     AND m.sStatus = 'running'
     -- 1) backup 이 끝났는가
     AND EXISTS (
       SELECT 1 FROM migration_command c
        WHERE c.nMigrationID = m.nID AND c.nTargetID IS NULL
          AND c.sRunStatus = 'complete'
     )
     -- 이미 recovery 를 건 target 은 제외한다
     AND NOT EXISTS (
       SELECT 1 FROM migration_command c2
        WHERE c2.nTargetID = t.nID AND c2.sKind = ?
     )`;

export interface DispatchReport {
  eligible: number;
  dispatched: number;
  timedOut: number;
  failed: number;
}

/**
 * **겹쳐 돌지 않는다** (2026-10-14).
 *
 * `dispatch()` 는 두 곳에서 불린다 — `index.ts` 의 60초 주기와 `report/routes.ts` 의 보고
 * 처리다. 둘 다 `.catch()` 로 던지는 배경 호출이라 **겹칠 수 있었고, 겹쳤다.**
 *
 * migration 71 에서 두 번이 07:22:10 에 겹쳐 같은 종류의 명령이 두 번 발행됐다 —
 * `setupbootdisk` 가 **153·159**, `recovery.start` 가 **161·162** 이고 뒤 둘은 발행 시각이
 * **15마이크로초** 차이다. `commands.enqueue` 의 멱등은 `migration_command` 의 UNIQUE 가
 * 받치지만 **MQ 로 POST 하는 구간은 그 보호 밖**이라, 진 쪽이 "앞선 시도가 죽었나" 를
 * 확인하러 MQ 에 묻고 아직 없다는 답을 받아 자기도 POST 했다(`enqueue` 의 `enqueuing`
 * 분기 — 거기도 같이 고쳤다).
 *
 * 그 중복이 큐에 남아 **복원본에 재배달**됐고, 복원본은 이미 복구된 시스템이라 즉시
 * 실패해(`overlaps mounted filesystem` · `unknown_kind`) **성공한 복구 2대를 `failed` 로
 * 뒤집었다.** 중복을 안 만드는 것이 첫 번째 방어이고 이 함수가 그 자리다.
 *
 * **건너뛰지 않고 한 번 더 돌린다.** 돌고 있는 동안 들어온 요청은 **새 target 을 들고
 * 올 수 있다**(보고가 올 때마다 부르는 것이 그 목적이다). 그냥 버리면 그 target 의 발행이
 * 다음 주기(60초)까지 밀린다.
 */
let running: Promise<DispatchReport> | null = null;
let rerunRequested = false;

export async function dispatch(): Promise<DispatchReport> {
  if (running) {
    rerunRequested = true;
    return running;
  }
  running = (async () => {
    try {
      let last = await dispatchOnce();
      while (rerunRequested) {
        rerunRequested = false;
        last = await dispatchOnce();
      }
      return last;
    } finally {
      running = null;
      rerunRequested = false;
    }
  })();
  return running;
}

async function dispatchOnce(): Promise<DispatchReport> {
  const kind = config.cmdApi.recoveryKind;
  const [rows] = await pool.query<Candidate[]>(CANDIDATES, [kind]);
  const report: DispatchReport = { eligible: 0, dispatched: 0, timedOut: 0, failed: 0 };

  for (const c of rows) {
    if (c.bHasInventory !== 1) {
      // 3번이 아직 안 찼다. 상한을 넘었으면 포기한다.
      if (c.nWaitedSec > config.provision.recoveryWaitSec) {
        report.timedOut++;
        await pool.execute(
          `UPDATE migration_target SET sStatus = 'failed', sError = ? WHERE nID = ?`,
          [
            `인벤토리(/report/v1/resources)를 ${config.provision.recoveryWaitSec}초 안에 받지 못했다 — ` +
              'recovery 사양의 recovery_device 를 정할 수 없다',
            c.nTargetID,
          ],
        );
        log.warn('recovery', `target ${c.nTargetID}(${c.sVMID}) 인벤토리 대기 시간 초과`, {
          targetId: c.nTargetID,
          vmId: c.sVMID,
        });
      }
      continue;
    }

    report.eligible++;
    const spec = recoverySpecOf(c.tRequest, c.nSeq);
    if (!spec) {
      report.failed++;
      await pool.execute(
        `UPDATE migration_target SET sStatus = 'failed', sError = ? WHERE nID = ?`,
        ['요청에 recovery 사양이 없다 — recovery 를 걸 수 없다', c.nTargetID],
      );
      continue;
    }

    try {
      // **준비 2단계를 먼저, 순서대로 넣는다. 기다리지 않는다.**
      //
      // `recoveryready` 가 추가 디스크에 루트를 복제하고 `setupbootdisk` 가 다음 부팅을
      // 그 복제본으로 무장한다. 그래야 복구가 **마운트되지 않은** 파일시스템에 쓸 수 있다
      // — 벤더 프로그램은 마운트된 대상에는 복구하지 않는다
      // (`recovery target overlaps mounted filesystem: /`).
      //
      // **게이트가 필요 없다.** MQ 는 한 응답에 여러 건을 주므로 `recovery.start` 가
      // 재부팅 전에 이미 agent 손에 들어가 있는데, agent 는 재부팅을 요청한 명령을 ack 한
      // 뒤 **폴링을 멈추면서 그 배치의 나머지를 버린다.** 리스가 풀리면 MQ 가 재배달하고,
      // 그때는 기계가 복제본으로 올라와 있다(실측: 45·46 배달 시각이
      // 밀리초까지 같고 47 만 `nDeliveryCount = 2`).
      //
      // 그래서 **`setupbootdisk` 의 payload 에 `post_action: reboot` 이 반드시 있어야
      // 한다.** 없으면 agent 가 재부팅하지 않고 `recovery.start` 가 원래 루트에서 돌아
      // 거부된다.
      const prep = [
        { kind: config.cmdApi.recoveryReadyKind, payload: {} as Record<string, unknown> },
        { kind: config.cmdApi.setupBootDiskKind, payload: { post_action: 'reboot' } },
      ];
      for (const step of prep) {
        const r = await commands.enqueue({
          migrationId: c.nMigrationID,
          targetId: c.nTargetID,
          requestId: c.sRequestID,
          vmId: c.sVMID,
          kind: step.kind,
          payload: step.payload,
        });
        log.info(
          'recovery',
          `target ${c.nTargetID}(${c.sVMID}) ${step.kind} 발행 command_id=${r.commandId}` +
            (r.reused ? ' (이미 보낸 것)' : ''),
          { targetId: c.nTargetID, vmId: c.sVMID, commandId: r.commandId },
        );
      }

      const result = await commands.enqueueRecovery({
        migrationId: c.nMigrationID,
        targetId: c.nTargetID,
        requestId: c.sRequestID,
        vmId: c.sVMID,
        payload: spec,
      });
      await pool.execute(
        `UPDATE migration_target SET sStatus = 'recovering', sPhase = 'converting' WHERE nID = ?`,
        [c.nTargetID],
      );
      report.dispatched++;
      log.info(
        'recovery',
        `target ${c.nTargetID}(${c.sVMID}) 발행 command_id=${result.commandId}` +
          (result.reused ? ' (이미 보낸 것)' : ''),
        { targetId: c.nTargetID, vmId: c.sVMID, commandId: result.commandId },
      );
    } catch (err) {
      report.failed++;
      const e = err as commands.CommandEnqueueError;
      await pool.execute(
        `UPDATE migration_target SET sStatus = 'failed', sError = ? WHERE nID = ?`,
        [`recovery 명령 발행 실패: ${e.reason ?? (err as Error).message}`.slice(0, 512), c.nTargetID],
      );
    }
  }
  return report;
}

/**
 * 요청에 실려 온 recovery 사양을 꺼낸다.
 *
 * **rest-api 가 만들지 않는다**(결정 ① — 작업 정의를 저장하지 않는다). backup 과 같은
 * 원칙이다. `targets[n].recovery` 에 담긴 것을 그대로 쓰고, 없으면 그 target 은 걸 수 없다.
 */
function recoverySpecOf(rawRequest: string | null, seq: number): Record<string, unknown> | null {
  if (!rawRequest) return null;
  try {
    const req = JSON.parse(rawRequest) as { targets?: unknown };
    const targets = Array.isArray(req.targets) ? req.targets : [];
    const t = targets[seq - 1];
    if (t && typeof t === 'object' && !Array.isArray(t)) {
      const spec = (t as Record<string, unknown>).recovery;
      if (spec && typeof spec === 'object' && !Array.isArray(spec)) {
        return spec as Record<string, unknown>;
      }
    }
  } catch {
    // 저장된 요청이 깨졌다. 여기서 던지면 다른 target 까지 못 건다.
  }
  return null;
}
