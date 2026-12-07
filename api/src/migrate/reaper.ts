import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { config } from '../config.js';
import * as provisioner from './provisioner.js';
import * as provrecord from './provrecord.js';

/**
 * 고아 자원 보상 — `migration_target.bProvPending` 을 보고 destroy 를 돌린다.
 *
 * **왜 있어야 하나.** tofu-prov 는 `tofu apply` **전에** pending marker 를 남긴다.
 * 컨테이너가 apply 도중 죽어 `result.json` 이 없어도 "이 state 는 VM 을 갖고 있을 수
 * 있다" 를 알 수 있게 하려는 장치다. **그 marker 를 보고 destroy 를 돌려
 * 줄 주체가 rest-api 밖에 없다** — MQ 서버가 보상 발행을 대신하던 구조가 사라졌다.
 *
 * 아무도 돌리지 않으면 **클라우드에 과금되는 VM 이 남고 아무 기록에도 안 잡힌다.**
 * 화면에는 실패한 migration 하나로만 보인다.
 *
 * **배선은 돼 있다**(2026-12-04 실측 — 옛 주석의 「api 컨테이너에 docker 소켓이 없다」는
 * 더 이상 사실이 아니다). `compose.yaml` 이 `api` 서비스에 `/var/run/docker.sock` 을
 * 마운트하고, api 는 uid 1000 이지만 docker 그룹(gid 988)에 속해 그 소켓을 호출할 수
 * 있다. `MIG_PROVISION_MODE=docker` 에서 `index.ts` 의 타이머가 `reap()` 을 부른다.
 *
 * **그러나 이 경로가 실제로 destroy 를 성공시킨 기록은 아직 없다.** 지금까지
 * `bProvPending = 1` 인 후보가 0건이어서 한 번도 밟히지 않았다(`vm_prov_run` 의 destroy
 * 기록은 모두 사람이 부른 경로이고, `sOp` 만으로는 구분되지 않는다). 첫 보상이 돌 때는
 * `GET /api/v1/orphans` 와 경고 로그로 결과를 직접 확인한다.
 */

/** 보상 대상: migration 이 끝났는데 아직 pending marker 가 남아 있는 target. */
const CANDIDATES = `
  SELECT t.nID, t.nSeq, t.sStateDir, t.sVMID, t.sStatus,
         m.nID AS nMigrationID, m.sRequestID, m.sStatus AS sMigStatus, m.nCloudAuthID,
         TIMESTAMPDIFF(SECOND, t.dtUpdatedAt, UTC_TIMESTAMP(3)) AS nIdleSec
    FROM migration_target t
    JOIN migration m ON m.nID = t.nMigrationID
   WHERE t.bProvPending = 1
     AND t.sStateDir IS NOT NULL
     AND (
       -- migration 이 끝났다: 더 기다릴 이유가 없다
       m.sStatus IN ('failed','stopped','completed')
       -- 또는 진행 중인데 너무 오래 멈춰 있다: 컨테이너가 죽었을 가능성
       OR TIMESTAMPDIFF(SECOND, t.dtUpdatedAt, UTC_TIMESTAMP(3)) > ?
     )`;

export interface Orphan extends RowDataPacket {
  nID: number;
  nSeq: number;
  sStateDir: string;
  sVMID: string | null;
  sStatus: string;
  nMigrationID: number;
  sRequestID: string;
  sMigStatus: string;
  /**
   * 어느 자격증명으로 만들었나. **destroy 는 이것이 없으면 뜨지도 않는다.**
   *
   * 2026-09-29 에 빠져 있어서 reaper 가 무한 재시도에 들어갔다: `cloudAuthId` 가 없어
   * `buildEnv` 가 `ProvisionerUnavailable` 을 던지고 → 컨테이너를 못 띄우고 →
   * `bProvPending` 이 안 내려가고 → 다음 주기에 같은 target 을 또 집었다. `migration`
   * 표에 `nCloudAuthID` 가 **이미 있었는데** 여기서 읽지 않은 것이 전부였다.
   */
  nCloudAuthID: number | null;
  nIdleSec: number;
}

export async function list(): Promise<Orphan[]> {
  const [rows] = await pool.query<Orphan[]>(`${CANDIDATES} ORDER BY t.nID`, [
    config.provision.reapAfterSec,
  ]);
  return rows;
}

export interface ReapReport {
  found: number;
  /** 실제로 destroy 를 띄운 것. **이것만 marker 를 끈다** */
  cleaned: number;
  failed: number;
  /** 실행기가 던지지는 않았지만 띄우지도 않은 것(dry_run). marker 는 그대로 둔다 */
  skipped: number;
  /** 실행기가 없어서 한 건도 시도하지 못했는가 */
  unavailable: boolean;
}

/**
 * 한 바퀴 돈다.
 *
 * **보상에 실패하면 `bProvPending` 을 그대로 둔다.** 그것이 "아직 지울 것이 남았다" 는
 * 유일한 표시다 — 끄면 과금되는 VM 이 기록에서 사라진다. 다음 바퀴에 다시 잡힌다.
 */
export async function reap(): Promise<ReapReport> {
  // **끝나지 않은 실행 행을 먼저 내린다** (2026-10-12, 선행 INSERT 와 한 묶음).
  //
  // 컨테이너를 띄울 때 `vm_prov_run` 을 `running` 으로 먼저 넣으므로, 끝낼 주체가 사라지면
  // 그 행이 영원히 "지금 프로비저닝 중" 으로 읽힌다. 이 자리에 붙인 이유는 **같은 사건을
  // 보는 두 흔적**이기 때문이다 — `docker.wait` 타임아웃은 `bProvPending` 과 `running` 행을
  // 함께 남기고, api 가 죽는 경우도 그렇다. 따로 돌리면 한쪽만 정리되는 주기가 생긴다.
  //
  // **대상을 찾기 전에 한다.** 아래 `list()` 와 조건이 겹치지 않으므로 순서가 결과를 바꾸지는
  // 않지만, 보상이 길어져도 상태 정리는 이미 끝나 있다.
  await provrecord.settleStaleRuns();

  const targets = await list();
  const report: ReapReport = { found: targets.length, cleaned: 0, failed: 0, skipped: 0, unavailable: false };
  if (targets.length === 0) return report;

  for (const t of targets) {
    try {
      const startedAt = new Date();
      // 보상 destroy 도 뜨는 순간 행을 남긴다 — 보상이 도는 중인지
      // 끝났는지가 `/orphans` 를 보는 사람에게 보여야 한다.
      let runId: number | null = null;
      const result = await provisioner.launch({
        request: t.sRequestID,
        seq: t.nSeq,
        op: 'destroy',
        cloudType: 'openstack',
        onLaunched: async ({ containerName, at }) => {
          runId = await provrecord.beginRun({
            requestId: t.sRequestID,
            seq: t.nSeq,
            op: 'destroy',
            initiatedBy: 'reaper',
            cloudAuthId: t.nCloudAuthID ?? undefined,
            stateDir: t.sStateDir,
            containerName,
            startedAt: at,
          });
        },
        // destroy 는 새 VM 에 심을 것이 없다. tofu-prov 계약이 값을 요구하므로 자리만 채운다.
        token: 'destroy-no-token',
        mqUrl: config.provision.mqUrl,
        reportUrl: config.provision.reportUrl,
        stateDir: t.sStateDir,
        // **만들 때 쓴 자격증명으로 지운다.** 없으면 `buildEnv` 가 던져 영구히 못 지운다.
        cloudAuthId: t.nCloudAuthID ?? undefined,
      });

      // **`launched` 를 반드시 본다.** 예외가 없다고 지운 것이 아니다 —
      // `dry_run` 은 던지지 않고 `launched: false` 를 돌려준다. 그것을 성공으로
      // 세면 **아무것도 안 지운 채 marker 만 꺼져서 고아 자원이 추적에서 영구히
      // 사라진다.** 실제로 그렇게 짰다가 시험에서 `cleaned: 2` 를 받았다(2026-09-22).
      if (!result.launched) {
        report.skipped++;
        await pool.execute(
          'UPDATE migration_target SET sError = ? WHERE nID = ?',
          [`보상 미실행: ${result.detail}`.slice(0, 512), t.nID],
        );
        continue;
      }

      // 보상으로 지운 것도 기록에 남긴다 — 테스트 4(삭제 기록 별도 관리)가 볼 대상이다.
      await provrecord.record({
        requestId: t.sRequestID,
        seq: t.nSeq,
        op: 'destroy',
        initiatedBy: 'reaper',
        targetId: t.nID,
        cloudAuthId: t.nCloudAuthID ?? undefined,
        stateDir: t.sStateDir,
        result,
        startedAt,
        finishedAt: new Date(),
        runId,
      });
      // **종료 코드를 본다. `launched` 만으로는 부족하다.**
      //
      // 위 `!result.launched` 는 `dry_run` 만 막는다. 컨테이너가 떴는데 apply 가
      // 실패한 경우(종료 4 등)에도 마커를 내리고 있었고, 그러면 자원이 남았는데
      // `/orphans` 의 조건(`bProvPending = 1`)에서 빠져 **목록이 0건이 된다** —
      // "이 목록이 비어 있지 않으면 돈이 새는 중" 이라는 설계가 정작 새는 순간에
      // 침묵했다(2026-09-29, VM 3대로 확인).
      //
      // 실패하면 마커를 **그대로 둔다.** 다음 주기에 다시 시도하고, 그 사이에는
      // `/orphans` 에 보인다. 지우지 못한 자원이 추적에서 사라지는 것보다 낫다.
      if (result.exitCode !== 0) {
        report.failed++;
        await pool.execute('UPDATE migration_target SET sError = ? WHERE nID = ?', [
          `보상 실패: ${result.detail}`.slice(0, 512),
          t.nID,
        ]);
        continue;
      }

      // **종료 0 도 "지웠다" 가 아니다** (2026-10-13).
      //
      // `run.py` 의 destroy 는 반환 경로가 둘이고 **양쪽 다 0** 이다. 상태 파일이 없으면
      // tofu 를 돌리지도 않고 `note: "no resources in this state directory"` 로 끝난다 —
      // 실측 38건 중 **8건이 그 경로**였고, 그것을 여기서 "지웠다" 로 세면 마커가 내려가
      // **`/orphans` 가 남은 자원을 못 보여 준다.** 판정과 근거는 `provrecord.classifyDestroy`
      // 머리말에 있다.
      const verdict = await provrecord.classifyDestroy(result, t.sStateDir);
      if (!verdict.reclaimed) {
        report.failed++;
        await pool.execute('UPDATE migration_target SET sError = ? WHERE nID = ?', [
          `보상 확인 불가: ${verdict.why ?? '사유 미기록'}`.slice(0, 512),
          t.nID,
        ]);
        log.warn(
          'reaper',
          `target ${t.nID}(${t.sVMID ?? '-'}) 보상이 아무것도 지우지 않았다 — ` +
            `마커를 그대로 둔다: ${verdict.why ?? ''}`,
          { targetId: t.nID, vmId: t.sVMID },
        );
        continue;
      }

      await pool.execute<ResultSetHeader>(
        'UPDATE migration_target SET bProvPending = 0 WHERE nID = ?',
        [t.nID],
      );
      report.cleaned++;
    } catch (err) {
      report.failed++;
      if (err instanceof provisioner.ProvisionerUnavailable) report.unavailable = true;
      await pool.execute(
        'UPDATE migration_target SET sError = ? WHERE nID = ?',
        [`보상 대기: ${(err as Error).message}`.slice(0, 512), t.nID],
      );
    }
  }

  if (report.unavailable) {
    // 실행기가 없는 것은 **설정 문제**다. 매 바퀴 같은 말을 반복하지 않도록 한 줄로
    // 요약하되, 조용히 넘어가지는 않는다 — 과금되는 VM 이 쌓이는 중일 수 있다.
    // **"실행기가 없다" 고 단정하지 않는다.** `ProvisionerUnavailable` 은 두 가지를
    // 함께 뜻한다 — 실행기가 없는 것(`mode=disabled`)과 자격증명을 못 읽은 것
    // (`buildEnv` 가 던지는 경우). 2026-09-29 에 후자였는데 이 문구가 전자를 가리켜
    // 도커 소켓을 의심했다. 소켓과 이미지는 정상이었고 `cloudAuthId` 가 빠져
    // 있었다. **원인을 추측해서 적지 말고 받은 메시지를 그대로 싣는다.**
    log.warn(
      'reaper',
      `보상 대상 ${report.found}건을 찾았지만 한 건도 지우지 못했다 ` +
        `(MIG_PROVISION_MODE=${config.provision.mode}) — 이유는 각 target 의 sError 에 있다. ` +
        `설계서 §9.2-20`,
    );
  } else if (report.skipped > 0 && report.cleaned === 0 && report.failed === 0) {
    log.warn(
      'reaper',
      `보상 대상 ${report.found}건이 남아 있다 — 실행기가 띄우지 않았다 ` +
        `(MIG_PROVISION_MODE=${config.provision.mode}). marker 는 그대로 둔다`,
    );
  } else if (report.cleaned > 0 || report.failed > 0 || report.skipped > 0) {
    log.info(
      'reaper',
      `보상 ${report.cleaned}건 완료, ${report.failed}건 실패, ${report.skipped}건 미실행`,
    );
  }
  return report;
}
