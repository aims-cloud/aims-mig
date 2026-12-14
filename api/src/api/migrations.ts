import { Router, type Request, type Response, type NextFunction } from 'express';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, conflict, notFound, requireObject, requireString } from '../errors.js';
import { config } from '../config.js';
import { log } from '../log.js';
import { requireRole, type AuthedRequest } from './auth.js';
import * as service from '../migrate/service.js';
import * as reaper from '../migrate/reaper.js';
import * as backupspec from '../migrate/backupspec.js';
import * as recoveryspec from '../migrate/recoveryspec.js';
import * as progresslog from '../report/progresslog.js';
import * as logfile from '../report/logfile.js';

/**
 * migration — 최상위 자원.
 *
 * 외부 요청 1건 = migration 1건이고 내부에서 backup 1 + 프로비저닝 N + recovery N
 * 으로 갈라진다. backup · recovery 단독 엔드포인트는 "백업만" · "이미지로 복구만"
 * 용도로 따로 남긴다(아직 미구현).
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

const IDEM_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$/;

export const migrationRoutes = Router();

/**
 * 시작. `Idempotency-Key` 헤더가 **필수**다.
 *
 * 없으면 받지 않는다 — 요청이 타임아웃돼 호출자가 재시도하면 **VM 이 N 대 더
 * 생긴다.** 돈이 드는 되돌리기 어려운 부작용이라 "한 번 더 눌러도 괜찮다" 로 둘 수
 * 없다. MQ 쪽 계약도 중복 제거 책임을 rest-api 에 두고 있다(`MQ_COMMAND_API.md` §3).
 *
 * 같은 키로 다시 부르면 **기존 결과를 그대로 돌려준다**(200). 새로 만들면 201 이다.
 */
migrationRoutes.post(
  '/migrations',
  requireRole('operator'),
  wrap(async (req: AuthedRequest, res) => {
    const key = req.header('idempotency-key');
    if (!key) {
      throw badRequest(
        'idempotency_key_required',
        'Idempotency-Key 헤더가 필요하다 — 재시도가 VM 을 중복 생성하는 것을 막는다',
      );
    }
    if (!IDEM_RE.test(key)) {
      throw badRequest('invalid_header', 'Idempotency-Key 는 8~128자의 [A-Za-z0-9._:-] 여야 한다');
    }

    const body = requireObject(req.body, 'migrations 본문');
    const sourceVmId = requireString(body, 'source_vm_id', { max: 128 })!;
    const platformId = Number(body.platform_id);
    if (!Number.isSafeInteger(platformId) || platformId <= 0) {
      throw badRequest('invalid_field', 'platform_id 는 /platforms 의 id 여야 한다');
    }
    if (!Array.isArray(body.targets)) {
      throw badRequest('invalid_field', 'targets 는 배열이어야 한다');
    }
    const targets = body.targets.map((t, i) => requireObject(t, `targets[${i}]`));

    // 포터블 백업 프로그램 사양. **요청이 실어 와야 한다** — rest-api 는 작업 정의를
    // 저장하지 않으므로(결정 ①) 이 값을 만들어 낼 근거가 없다. 없으면 backup 명령을
    // 넣을 수 없고, 그러면 VM 만 만들어지고 복구할 이미지가 영원히 안 생긴다.
    //
    // 여기서 만들지 않고 **통과시키되**, 프로그램이 확실히 깨지는 타입 오류만 막는다
    // (`backupspec.validate`). 특히 `exclude_dir` 는 문서 예시가 배열처럼 보이지만
    // 실물은 문자열만 받는다.
    //
    // v2 바이너리는 2026-09-22 에 저장소에 들어왔고(`mq/new_agent/ZConLinuxCloudAgent`,
    // `v5.0 build 5005`) 벤더 spec 예시가 그대로 파싱되는 것을 실측했다.
    if (body.backup === undefined) {
      throw badRequest(
        'backup_spec_required',
        'backup 에 포터블 프로그램 사양(v2)을 실어야 한다 — 없으면 백업을 시작할 수 없다',
      );
    }
    const { spec } = backupspec.validate(body.backup);

    // **복구 사양도 여기서 본다**. 없거나 모양이 틀리면
    // `recovery.dispatch()` 가 **VM 을 만들고 백업을 다 돌린 뒤에야** 그 target 을
    // `failed` 로 내린다 — 요청을 받던 순간에 이미 정해져 있던 결과다.
    // 근거와 과거 요청 18건 실측은 `migrate/recoveryspec.ts` 머리말에 있다.
    recoveryspec.validateAll(targets);

    const { migration, reused } = await service.start({
      idempotencyKey: key,
      sourceVmId,
      repositoryId: typeof body.repository_id === 'number' ? body.repository_id : undefined,
      platformId,
      targets,
      backupSpec: spec,
      createdBy: req.user?.sName ?? null,
      raw: body,
    });
    // **202 다 — 201 이 아니다.** 응답이 돌아가는 시점에 프로비저닝은 **아직 돌고 있다**
    // (2026-10-06, `service.start` 주석). `201 Created` 는 "다 만들었다" 를 뜻하므로
    // 거짓이 된다. `202 Accepted` 를 받은 쪽은 `targets[].status` 를 폴링해야 한다는 것을
    // 코드로 안다 — 응답 직후에는 `pending` 이거나 `provisioning` 이다.
    //
    // 같은 `Idempotency-Key` 로 다시 부른 것(`reused`)은 **200** 그대로다. 그때는 새로
    // 시작한 것이 없고 기존 결과를 돌려주는 것뿐이다.
    res.status(reused ? 200 : 202).json(await view(migration.nID));
  }),
);

// ---------------------------------------------------------------------------
// DELETE /api/v1/migrations/:id — 작업 기록을 지운다 (사용자 승인 2026-10-16)
//
// TUI 목록 화면 `x` 가 부르는 창구다. **TUI 는 DB 에 직접 쓰지 않는다** —
// 모든 변경이 이 면을 거치는 구조이므로 창구가 없으면 그 기능이 막힌다.
//
// ## 끝나지 않은 작업은 409 로 막는다 — 조건이 **셋**이다
//
// `sStatus` 하나로는 모자란다. **`bProvPending = 1` 이 제일 비싼 자리**다 — 그것은
// 프로비저닝 컨테이너가 **아직 돌고 있다**는 뜻이고(`service.ts` 가 켜고 끝나면 끈다),
// 그 상태에서 행을 지우면 컨테이너가 결과를 적을 자리가 없어진다. OpenTofu 가 VM 을
// 이미 만들었으면 **우리가 모르는 고아 VM 이 남아 과금된다.** `sStatus` 가
// `provisioning` 이 아닌데 그 플래그가 1 인 구간이 실제로 있다.
//
// **`sPhase` 는 조건에 쓰지 않는다.** 그것은 표시·집계용이고 판정용이 아니다 —
// `sStatus` 가 "살아 있나/어떻게 끝났나" 를 답한다(2026-10-15 에 그 구분을 고정했다).
//
// **`?force=true` 는 두지 않는다**. 끝나지 않은 작업을 안전하게
// 지우는 길이 지금 없고, 두면 **그것이 기본 습관이 되어** 고아 VM 이 남는다. 정지는
// `POST /migrations/:id/stop` 이 하는 일이고 그쪽이 정답이다.
//
// ## `vm_prov_run` 은 **지우지 않는다**
//
// 이유가 둘이고 둘 다 세다. 첫째, `destroy` 기록은 **그 VM 이 정말 지워졌다는 유일한
// 증거**다 — 지우면 고아 VM 이 통째로 안 보인다. **작업 기록을 지우는 기능이 과금
// 증거를 지우는 기능이 되면 안 된다.** 둘째, `잡부` 의 서버 화면 `deleted` 칸이 이 표에
// 달려 있다 — **IP 는 재사용되므로** ping 이 닿는다고 그 행의 VM 이라는 뜻이 아니고,
// 그 거짓을 막는 증거가 이것뿐이다.
//
// 그 표에는 `nMigrationID` 가 없고 `sRequestID` 만 있다. **`sRequestID` 로도 쓸어내지
// 않는다.**
//
// ## 폐기되는 것은 **`enroll` 토큰뿐**이다 — VM 의 보고 권한은 끊기지 않는다
//
// **처음에 「VM 토큰을 폐기한다」로 적었는데 틀렸다**(2026-10-16 실측으로 정정). 조건이
// `nMigrationID` 인데 **그 칼럼이 들어가는 것은 `enroll` 토큰뿐이다**:
//
//     migrate/service.ts:501   INSERT … (… nMigrationID …) VALUES (… 'enroll' …)   ← 들어간다
//     tokens.ts:156            INSERT … (… sVMID …)        VALUES (… 'vm' …)        ← 없다
//
// 실측이 그대로 보여 준다 — 작업 삭제 뒤 `enroll` 은 `revoked` 이고 `vm` 은 `live` 였다
// (2026-10-16 09:51:44 · 10:11:49). `vm` 토큰이 보고를 인증하는 그 토큰이다.
//
// **그래서 지워진 작업의 VM 은 401 도 없이, 공백도 없이 그대로 보고한다.** 재등록조차
// 필요 없다. 한때 「폐기해도 재등록으로 돌아온다」로 알았는데 그보다 약한 장치였다.
//
// **범위를 넓히지 않는다.** `sVMID` 로 `vm` 토큰까지
// 폐기해도 **얻는 것은 401 한 번뿐**이다 — `/register` 가 폐기된 토큰도 유예
// (`REPORT_REREGISTER_GRACE_SEC`, 기본 90일) 안이면 받아 주고 새 장기 토큰을 발급하므로
// 그 VM 은 돌아온다(그 유예를 막으면 수동 설치 VM 이 영영 복구 불가가 되어 일부러 열어
// 둔 것이다). 대가로 **재등록 흔적과 토큰이 하나씩 더 쌓인다** — 실측으로 한 VM 에 `vm`
// 토큰이 넷까지 쌓인 것을 봤다. **침묵시키려면 등록 자체를 막아야 하고 그것은 별건이다.**
//
// 그래서 응답 칸 이름도 `enroll_tokens_revoked` 다. **`tokens_revoked` 였다가 좁혔다** —
// 종류를 말하지 않는 이름이 「보고 권한이 끊겼다」로 읽혔다. 넓히는 날 이름도 함께 넓혀라.
//
// ## 지운 작업 번호로 기록 층 **두 표**에 행이 늘 수 있다
//
// 그 VM 이 없어진 명령으로 보내는 보고는 조용히 흘러간다 — `route(commandId)` 가 못 찾아
// target·migration 쪽 UPDATE 를 건너뛰고 명령 UPDATE 는 0행이 된다. 다만 **외래 키가
// 없어 행 자체는 들어간다.** 두 경로다:
//
//     migration_progress_log   그 VM 의 진행률 보고
//     migration_log_file       `잡부` 의 자동 로그 수집(`control.sh` → `test/collect_logs.sh`)
//                              이 **작업이 아직 있는지 보지 않고** 전문을 올린다
//                              (2026-10-16 실측: 지운 뒤 438·439·440 세 행이 생겼다)
//
// **깨지지 않고 화면에도 안 보인다**(목록에 없는 작업이다). 지운 작업 번호로 이력이
// 늘어나는 것이 보이면 고장이 아니라 이것이다. 입구를 막는 것은 별건이고, `migration_log_file`
// 쪽은 발행 주체가 `잡부` 라 그쪽 몫이다.
//
// ## MQ 행은 남긴다
//
// `mig_manager.vm_command` 는 **다른 DB** 이고 이쪽 창구는 MQ 제어면 HTTP 다. DB 를
// 직접 지우는 길은 쓰지 않는다. ack 된 행은 재배달되지 않으므로 남아도 해가 없다.
// **응답에도 적지 않는다** — `잡부` 화면이 그 DB 를 읽지 않으므로, 안 읽는 값을 꼬리말에
// 적으면 그것이 다음 거짓이 된다(그쪽 요청 2026-10-16).
//
// ## `user_info.migration_count` · `user_permission.nMigration` 은 건드리지 않는다
//
// `api/src` 에서 읽는 곳도 쓰는 곳도 **0건**이라 뜻을 보증할 수 없다. 벤더 제품 표 쪽
// 값으로 보인다. **모르는 칼럼을 추측으로 감소시키는 것이 다음 사고다.**
// ---------------------------------------------------------------------------
migrationRoutes.delete(
  '/migrations/:id',
  requireRole('operator'),
  wrap(async (req: AuthedRequest, res) => {
    const mid = id(req);

    const [mrows] = await pool.query<(RowDataPacket & { nID: number; sStatus: string })[]>(
      'SELECT nID, sStatus FROM migration WHERE nID = ?',
      [mid],
    );
    const m = mrows[0];
    if (!m) throw notFound('migration_not_found');

    if (m.sStatus === 'preparing' || m.sStatus === 'running' || m.sStatus === 'stopping') {
      throw conflict('migration_not_finished', { status: m.sStatus });
    }

    const [trows] = await pool.query<
      (RowDataPacket & { nID: number; sStatus: string; bProvPending: number })[]
    >('SELECT nID, sStatus, bProvPending FROM migration_target WHERE nMigrationID = ?', [mid]);

    const pending = trows.find((t) => t.bProvPending === 1);
    if (pending) {
      throw conflict('provisioning_in_flight', { target_id: pending.nID });
    }
    const unfinished = trows.find((t) => t.sStatus !== 'completed' && t.sStatus !== 'failed');
    if (unfinished) {
      throw conflict('target_not_finished', {
        target_id: unfinished.nID,
        status: unfinished.sStatus,
      });
    }

    // **한 트랜잭션으로 지운다.** 중간에 끊기면 `migration` 은 사라졌는데 자식 행이 남아
    // 어느 작업 것인지 되짚을 길이 없어진다(제품 표에 외래 키가 없어 자동으로 안 지워진다).
    const conn = await pool.getConnection();
    let removed = { targets: 0, commands: 0, log_files: 0, progress_logs: 0 };
    let revoked = 0;
    try {
      await conn.beginTransaction();
      const del = async (sql: string): Promise<number> => {
        const [r] = await conn.execute<ResultSetHeader>(sql, [mid]);
        return r.affectedRows;
      };
      // **토큰을 먼저 폐기한다.** 뒤에 두면 그 사이에 온 보고가 아직 유효한 토큰으로
      // 통과해 방금 지운 작업에 행을 다시 만든다. **다만 `enroll` 만 걸리므로 이 순서가
      // 막아 주는 것은 「프로비저닝이 아직 등록을 시도하는 경우」뿐이다** — `vm` 토큰으로
      // 오는 보고는 순서와 무관하게 통과한다(머리말의 두 표 항목).
      // **`enroll` 만 걸린다** — `vm` 토큰에는 `nMigrationID` 가 없다(머리말 참고).
      // 조건을 `sVMID` 로 넓히려면 응답 칸 이름도 함께 넓혀라.
      const [rv] = await conn.execute<ResultSetHeader>(
        `UPDATE api_token SET dtRevokedAt = UTC_TIMESTAMP(3)
          WHERE nMigrationID = ? AND dtRevokedAt IS NULL`,
        [mid],
      );
      revoked = rv.affectedRows;

      removed.progress_logs = await del('DELETE FROM migration_progress_log WHERE nMigrationID = ?');
      removed.log_files = await del('DELETE FROM migration_log_file WHERE nMigrationID = ?');
      removed.commands = await del('DELETE FROM migration_command WHERE nMigrationID = ?');
      removed.targets = await del('DELETE FROM migration_target WHERE nMigrationID = ?');
      await del('DELETE FROM migration WHERE nID = ?');
      await conn.commit();
    } catch (err) {
      await conn.rollback();
      throw err;
    } finally {
      conn.release();
    }

    const [kept] = await pool.query<(RowDataPacket & { n: number })[]>(
      'SELECT COUNT(*) AS n FROM vm_prov_run',
    );

    log.info('api', `migration ${mid} 기록 삭제 — enroll 토큰 ${revoked}개 폐기`, {
      migrationId: mid,
    });

    // `kept` 를 응답에 넣는 이유: **응답이 스스로 그 보장을 말하게** 한다. 없으면 다음
    // 사람이 「왜 프로비저닝 기록은 안 지워졌나」로 들어온다(`잡부` 제안 2026-10-16).
    res.json({
      id: mid,
      deleted: true,
      removed,
      enroll_tokens_revoked: revoked,
      kept: { vm_prov_run: kept[0]?.n ?? 0 },
    });
  }),
);

migrationRoutes.get(
  '/migrations',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const status = typeof req.query.status === 'string' ? req.query.status.split(',') : undefined;
    const limit = Math.min(Number(req.query.limit) || 50, 500);
    const offset = Math.max(Number(req.query.offset) || 0, 0);
    const [rows] = await pool.query<ListRow[]>(
      `SELECT m.*, ${JOB_NAME} FROM migration m
        ${status ? `WHERE m.sStatus IN (${status.map(() => '?').join(',')})` : ''}
        ORDER BY m.nID DESC LIMIT ? OFFSET ?`,
      [...(status ?? []), limit, offset],
    );
    const [[{ total }]] = await pool.query<(RowDataPacket & { total: number })[][]>(
      'SELECT COUNT(*) AS total FROM migration',
    ) as unknown as [[{ total: number }]];
    res.json({ items: rows.map(brief), total, limit, offset });
  }),
);

migrationRoutes.get(
  '/migrations/:id',
  requireRole('readonly'),
  wrap(async (req, res) => {
    res.json(await view(id(req)));
  }),
);

migrationRoutes.get(
  '/migrations/:id/targets',
  requireRole('readonly'),
  wrap(async (req, res) => {
    res.json({ items: await targetsOf(id(req)) });
  }),
);

/**
 * 진행률 **이력**. 실시간 모니터링이 이것을 폴링한다.
 *
 * ```
 * GET /api/v1/migrations/44/progress-log?since=1820&command_id=57&event=stderr&limit=200
 * ```
 *
 * | 질의 | 뜻 |
 * |---|---|
 * | `since` | 그 `id` **뒤**의 행만. 받은 마지막 `id` 를 그대로 준다 |
 * | `command_id` | 한 명령만(`migration_command.nCommandID` — `id` 가 아니다) |
 * | `event` | `log`·`monit`·`summary`(벤더 stdout) 또는 `stderr` |
 * | `limit` | 1..1000, 기본 200 |
 *
 * **`since` 는 시각이 아니라 `id` 다.** 같은 밀리초에 여러 줄이 들어오고(배치 한 번에
 * 여러 건) `at` 은 **프로그램이 말한 시각**이라 중복된다 — 시각으로 자르면 같은 줄을
 * 다시 받거나 건너뛴다.
 *
 * ## 이 응답은 표본이다 — **빠진 줄은 결함이 아니다**
 *
 * agent 는 진행률 큐를 메모리에 두고 상한을 둔다(내구 outbox 가 아니다). 네트워크가
 * 끊긴 배치는 사라지고, 수집 1초 / 전송 5초라 그 사이 줄은 전송되지 않는다 — 실측 한
 * 실행 stdout 210줄 중 5초 표본은 약 100틱이다. `id` 는 **도착 순서일 뿐 줄 번호가
 * 아니므로** 연속성을 뜻하지 않는다. 전문이 필요하면 그것은 로그 업로드의 일이다.
 *
 * **빠지는 자리가 중간만이 아니다.** agent 의 큐는 명령당 512줄이고 넘치면 **가장 오래된
 * 줄을 버린다**(지금 퍼센트를 마지막 줄에서 읽으므로 그쪽을 지키는 선택이다).
 * 그래서 줄이 많이 쏟아진 실행에서는 **앞부분이 통째로 없을 수 있다** —
 * 실패 원인이 대개 초반에 있으므로 "처음 줄이 없다" 를 결함으로 읽지 말고 **그 실행은
 * 조사에 못 쓴다**로 읽어야 한다. `raw` 가 `null` 인 행은 애초에 쌓지 않는다
 * (keepalive 반복이거나 원문을 안 싣는 옛 agent 다 — `progresslog.record`).
 *
 * `raw` 가 `null` 인 행은 **원문 없이 받은 행**이다. 그 행의 `message`·`phase` 는 agent
 * 가 이어받기 보정을 적용한 사본이라 앞 줄 값이 복제돼 있을 수 있다(`progresslog.ts`).
 */
migrationRoutes.get(
  '/migrations/:id/progress-log',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const migrationId = id(req);
    const rows = await progresslog.list({
      migrationId,
      sinceId: optInt(req.query.since, 'since'),
      commandId: optInt(req.query.command_id, 'command_id'),
      event: typeof req.query.event === 'string' && req.query.event ? req.query.event : undefined,
      limit: optInt(req.query.limit, 'limit') ?? 200,
    });
    res.json({
      // 다음 폴링에 그대로 넘기면 된다. 빈 응답이면 `since` 를 그대로 유지한다.
      next_since: rows.length > 0 ? rows[rows.length - 1]!.nID : (optInt(req.query.since, 'since') ?? 0),
      // **표본이라는 사실을 응답에 박아 둔다.** 이 줄이 없으면 다음 사람이 연번을
      // 기대하고 "빠진 줄 = 결함" 으로 읽는다.
      sampled: true,
      // **어디서 전문을 받는지도 같이 준다** (2026-10-12).
      //
      // `sampled: true` 만으로는 "그럼 전문은 어디 있나" 에 답하지 않는다. 받는 쪽이
      // 그 경로를 모르면 **표본을 전문으로 쓰거나**, 앞부분이 비어 있을 때 결함으로
      // 읽는다. 문서를 읽지 않은 호출자에게도 닿는 자리는 응답뿐이다.
      //
      // 수치가 이 안내를 필요하게 만든다 — agent 큐가 **명령당 512줄**이고 `monit` 은
      // 초당 한 줄 수준이라 **백업이 9분을 넘으면 그때부터 오래된 줄이 버려진다**.
      // 실측 migration 61 은 1.69GB / `backup` 210줄로 한도 아래여서 전수였다 —
      // **운이 좋았던 것이고 길이에 달려 있다**(`reporter.go` 의
      // `DefaultProgressQueueMax = 512`).
      full_log_path: `/api/v1/migrations/${migrationId}/log-files`,
      items: rows.map((r) => ({
        id: r.nID,
        command_id: r.nCommandID,
        vm_id: r.sVMID,
        at: r.dtAt,
        received_at: r.dtReceivedAt,
        event: r.sEvent,
        job_name: r.sJobName,
        phase: r.sPhase,
        percent: r.nPercent,
        message: r.sMessage,
        raw: r.tRaw,
      })),
    });
  }),
);

/**
 * 로그 **기록 층** 목록. 본문은 싣지 않는다 — 한 건이 최대 8MB 라 목록에 넣으면 응답이
 * 수십 MB 가 된다. 본문은 `/logs/{log_id}` 로 한 건씩 읽는다.
 *
 * **경로가 `/logs` 가 아니라 `/log-files` 인 이유 — 2026-10-06 에 충돌을 만들었다.**
 * `api/logs.ts` 가 **`GET /migrations/:id/logs` 를 이미 쓰고 있다**(ZDM 레거시 표
 * `log_event_backup`·`log_event_recovery`… 의 이벤트 행 조회, 09-29 부터). 두 라우터가
 * 같은 `/api/v1` 에 붙고 `migrationRoutes` 가 **먼저 등록되므로**(`index.ts`) 같은 경로를
 * 쓰면 이쪽이 그쪽을 **조용히 가린다** — 부르는 사람은 404 도 오류도 못 보고 **다른 표의
 * 내용**을 받는다. 이름을 나눠서 둘이 공존한다. 여기에 `/logs` 를 다시 쓰지 마라.
 *
 * 이름도 내용에 맞다 — 그쪽은 **이벤트 행**이고 이쪽은 **파일**이다.
 *
 * ```
 * GET /api/v1/migrations/55/log-files
 * → { items: [{ id, source, kind, name, command_id, vm_id,
 *               original_bytes, stored_bytes, complete, sha256, at, received_at }] }
 * ```
 *
 * **`complete` 를 읽는 법이 소스마다 다르다:**
 *
 * | `source` | 한 행 | `complete` 의 뜻 |
 * |---|---|---|
 * | `agent` | 명령의 `stdout`/`stderr` 파일 | 원본 파일 전부인가 |
 * | `tofu` | `tofu-apply.log` 등 | 같음 (서버가 직접 읽었으므로 보통 `true`) |
 * | `api` | **한 번의 flush 에 모인 줄 묶음(조각)** | **그 조각이 온전한가** — 전체 api 로그가 완전한가가 아니다 |
 *
 * `api` 의 전체 로그는 같은 마이그레이션의 `source=api` 행을 `id` 순으로 이어붙인 것이고,
 * **중간이 빌 수 있다**(flush 전에 프로세스가 죽거나 버퍼 상한을 넘긴 경우 —
 * `report/apilog.ts`). `id` 가 연속이라고 줄이 연속인 것은 아니다.
 */
migrationRoutes.get(
  '/migrations/:id/log-files',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const rows = await logfile.list(id(req));
    res.json({
      items: rows.map((r) => ({
        id: r.nID,
        source: r.sSource,
        kind: r.sKind,
        name: r.sName,
        command_id: r.nCommandID,
        vm_id: r.sVMID,
        original_bytes: r.nOriginalBytes,
        stored_bytes: r.nStoredBytes,
        complete: r.bComplete === 1,
        // 보낸 쪽이 계산한 값이다. 우리 저장값으로 재계산한 것이 아니다.
        sha256: r.sOriginalSha256,
        at: r.dtAt,
        received_at: r.dtReceivedAt,
      })),
    });
  }),
);

/**
 * 로그 한 건의 **본문**. 바이트를 그대로 내보낸다.
 *
 * `text/plain` 이 아니라 **`application/octet-stream`** 이다. `tContent` 가 `LONGBLOB` 인
 * 이유가 여기서도 같다 — stderr 에는 유효하지 않은 UTF-8 이 올 수 있고, 문자 집합을
 * 선언해 내보내면 받는 쪽이 치환하거나 깨진다. **바이트 보존이 이 층의 약속이다.**
 */
migrationRoutes.get(
  '/migrations/:id/log-files/:logId',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const logId = optInt(req.params.logId, 'log_id');
    if (logId === undefined) throw badRequest('invalid_field', 'log_id 가 필요하다');
    const found = await logfile.content(id(req), logId);
    if (!found) throw notFound('log_not_found');
    res.setHeader('Content-Type', 'application/octet-stream');
    res.setHeader(
      'Content-Disposition',
      `inline; filename="${(found.row.sName ?? `${found.row.sKind}.log`).replace(/"/g, '')}"`,
    );
    // 잘린 사본이라는 사실을 헤더로도 말해 준다 — 본문만 받는 쪽이 모르면 안 된다.
    res.setHeader('X-Log-Complete', found.row.bComplete === 1 ? 'true' : 'false');
    res.status(200).send(found.bytes);
  }),
);

/** 질의 문자열의 정수. 없으면 `undefined`, 모양이 아니면 400 이다. */
function optInt(raw: unknown, name: string): number | undefined {
  if (raw === undefined || raw === '') return undefined;
  const n = Number(raw);
  if (!Number.isSafeInteger(n) || n < 0) {
    throw badRequest('invalid_field', `${name} 는 0 이상의 정수여야 한다`);
  }
  // `limit` 만 상한을 둔다 — 한 번에 표를 다 긁어 가면 응답이 수십 MB 가 된다.
  return name === 'limit' ? Math.min(1000, Math.max(1, n)) : n;
}

/**
 * 정지. 기본은 **진행만 멈추고 VM 은 남긴다**(결정 ④).
 * `?cleanup=true` 일 때만 tofu-prov destroy 까지 간다.
 *
 * 응답의 세 수가 각각 다른 것을 말한다:
 *
 * | 필드 | 뜻 |
 * |---|---|
 * | `stopped` | `failed` 로 내린 target 수 |
 * | `cancelled` | **MQ 큐에서 빼낸 명령 수** — 이것이 재부팅 뒤 재배달을 막는다 |
 * | `running` | **VM 이 이미 집어가 돌고 있던 명령 수** |
 * | `cleaned` | destroy 한 VM 수(`?cleanup=true` 일 때만) |
 *
 * **`running > 0` 이면 이 응답은 "완전히 멈췄다" 를 뜻하지 않는다.** 그 명령은 큐에서
 * 뺄 수 없어(이미 전달됐다) `backup.cancel` 을 보냈고, 그것이 먹으려면 **agent 쪽
 * 취소 감시가 깔린 번들**이어야 한다(`GET /agent/v1/inbox/peek` 기반).
 * 백업이 아닌 명령에는 벤더 취소 자체가 없어 끝까지 돈다 — 그 경우는 로그에 남는다.
 */
migrationRoutes.post(
  '/migrations/:id/stop',
  requireRole('operator'),
  wrap(async (req, res) => {
    const cleanup = req.query.cleanup === 'true';
    const result = await service.stop(id(req), cleanup);
    res.json({ ...result, cleanup, ...(await view(id(req))) });
  }),
);

/** 재개 — 실패한 target 만 다시 돌린다(결정 ⑤). */
migrationRoutes.post(
  '/migrations/:id/retry',
  requireRole('operator'),
  wrap(async (req, res) => {
    const result = await service.retry(id(req));
    res.json({ ...result, ...(await view(id(req))) });
  }),
);

/**
 * 고아 자원 — **아직 지우지 못한 것**들.
 *
 * `bProvPending` 이 켜진 채 남은 target 이다. 클라우드에 VM 이 있을 수 있는데 아무
 * migration 도 그것을 쓰지 않는다. **이 목록이 비어 있지 않으면 돈이 새고 있다.**
 *
 * 스위퍼(`migrate/reaper.ts`)가 주기적으로 지우지만, 실행기가 없으면 지우지 못한 채
 * 쌓인다(§9.2-20). 그래서 사람이 직접 볼 수 있는 창구를 둔다.
 */
migrationRoutes.get(
  '/orphans',
  requireRole('readonly'),
  wrap(async (_req, res) => {
    const items = await reaper.list();
    res.json({
      count: items.length,
      provision_mode: config.provision.mode,
      items: items.map((o) => ({
        migration_id: o.nMigrationID,
        request_id: o.sRequestID,
        migration_status: o.sMigStatus,
        target_id: o.nID,
        seq: o.nSeq,
        vm_id: o.sVMID,
        target_status: o.sStatus,
        state_dir: o.sStateDir,
        idle_sec: o.nIdleSec,
      })),
    });
  }),
);

/** 지금 한 바퀴 돌린다. 주기를 기다리지 않고 확인하고 싶을 때. */
migrationRoutes.post(
  '/orphans/reap',
  requireRole('operator'),
  wrap(async (_req, res) => {
    res.json(await reaper.reap());
  }),
);

// --- 조회 도우미 -------------------------------------------------------------

function id(req: Request): number {
  const n = Number(req.params.id);
  if (!Number.isSafeInteger(n) || n <= 0) throw badRequest('invalid_field', 'id');
  return n;
}

/**
 * **작업 이름(`job_name`)을 목록에 함께 싣는다**.
 *
 * 이 값은 `migration` 행에 칼럼으로 없다 — 포터블 프로그램 사양 안에 있고, rest-api 는
 * 그 사양을 **만들지 않고 통과만 시킨다**(결정 ①). 그래서 저장해 둔 요청 본문에서 꺼낸다.
 *
 * ## 왜 목록에 필요한가
 *
 * 작업 이름은 **저장소 디렉토리 이름**이다(`/srv/mig-repository/<system>/<job_name>/`).
 * 같은 이름으로 백업을 다시 돌리면 벤더 프로그램이 그 디렉토리를 **먼저 비운다** —
 * 2026-10-12 에 `test10060645` 의 **`root` 이미지 4개**(`root`·`root.ZIA`·`root.ZIA_a.log`·
 * `root.ZLA`)가 그렇게 사라졌다 — 루트 파일시스템 이미지다. `boot`·`efi` 8개는 10-06 자로
 * 남아 있고 디렉토리 mtime 만 10-12 01:29 로 바뀌었다(실측). 그래서
 * `POST /migrations` 가 이미 쓰인 이름을 거절하는데(`service.refuseIfJobNameTaken`),
 * **요청하는 사람이 어떤 이름이 이미 쓰였는지 볼 창구가 없었다.** 목록에서 보이면
 * 거절당하기 전에 피할 수 있다.
 *
 * ## `tRequest` 에서 꺼낸다 — 명령 payload 가 아니다
 *
 * 같은 값이 `migration_command.tPayload` 에도 있고 이름 가드는 그쪽을 본다. 여기서
 * 요청 본문을 쓰는 이유는 **상관 부질의가 필요 없고**(한 표에서 끝난다), backup 명령을
 * 넣기 전에 실패한 migration 도 자기가 **요구한** 이름을 보여 주기 때문이다 — 그때가
 * 바로 "어느 이름으로 넣었더라" 를 묻는 상황이다.
 *
 * 두 값이 갈라질 수 있나 — `startBackup` 이 `body.backup` 을 그대로 payload 로 넣으므로
 * 갈라지지 않는다. 2026-10-12 에 남아 있는 18건 전부에서 두 값이 같고 둘 다 NULL 이 아니다.
 */
const JOB_NAME = `JSON_VALUE(m.tRequest, '$.backup.info[0].job_name') AS sJobName`;

type ListRow = service.MigrationRow & { sJobName: string | null };

const brief = (m: service.MigrationRow & { sJobName?: string | null }) => ({
  id: m.nID,
  request_id: m.sRequestID,
  status: m.sStatus,
  phase: m.sPhase,
  source_vm_id: m.sSourceVMID,
  // 포터블 프로그램의 작업 이름 = 저장소 디렉토리 이름. 위 `JOB_NAME` 주석 참고.
  job_name: m.sJobName ?? null,
  target_count: m.nTargetCount,
  error: m.sError,
  started_at: m.dtStartedAt,
  ended_at: m.dtEndedAt,
  created_at: m.dtCreatedAt,
});

interface TargetRow extends RowDataPacket {
  nID: number;
  nSeq: number;
  sVMID: string | null;
  sStatus: string;
  sPhase: string;
  nPercent: number;
  sStateDir: string | null;
  bProvPending: number;
  sError: string | null;
  dtProvisionedAt: Date | null;
  dtRegisteredAt: Date | null;
  dtReadyAt: Date | null;
}

async function targetsOf(migrationId: number) {
  const [rows] = await pool.query<TargetRow[]>(
    'SELECT * FROM migration_target WHERE nMigrationID = ? ORDER BY nSeq',
    [migrationId],
  );
  return rows.map((t) => ({
    id: t.nID,
    seq: t.nSeq,
    vm_id: t.sVMID,
    status: t.sStatus,
    phase: t.sPhase,
    percent: t.nPercent,
    state_dir: t.sStateDir,
    // 1 이면 "클라우드에 VM 이 남아 있을 수 있다 → destroy 를 돌려야 한다".
    // 숨기지 않고 그대로 보여 준다 — 이것이 고아 자원의 유일한 단서다.
    needs_cleanup: t.bProvPending === 1,
    error: t.sError,
    // `registered_at`·`ready_at` 은 내보내면서 이것만 빠져 있었다 — VM 이 언제
    // 준비됐는지를 보려면 `vm_prov_run` 을 따로 조인해야 했다(2026-09-30).
    provisioned_at: t.dtProvisionedAt,
    registered_at: t.dtRegisteredAt,
    ready_at: t.dtReadyAt,
  }));
}

interface CommandRow extends RowDataPacket {
  nID: number;
  nTargetID: number | null;
  sVMID: string | null;
  sKind: string;
  nCommandID: number | null;
  sStatus: string;
  sRunStatus: string | null;
  nPercent: number | null;
  sProgressPhase: string | null;
  sProgressMessage: string | null;
  dtProgressAt: Date | null;
  nSourceReadBytes: number | null;
  dtRunStartedAt: Date | null;
  dtRunEndedAt: Date | null;
  sError: string | null;
}

/**
 * 이 migration 이 발행한 명령과 **그 진행률**.
 *
 * `migration_target` 만으로는 부족하다 — 소스 백업 명령은 `nTargetID` 가 NULL 이라
 * target 행이 아예 없어서, 화면에 백업 진행률을 보여 줄 자리가 없었다.
 *
 * `percent` 가 **`null` 이면 "보고가 한 번도 안 왔다"** 이고 `0` 은 "0% 라고 보고받았다"
 * 다. 둘을 0 으로 뭉개지 않는다 — 실제로 "백업은 성공하는데 진행률 0건" 인 상태가 있었고
 * (agent 의 progress_mode 기본값 문제), 그때 화면에서는 멈춘 작업과 구분되지 않았다.
 * `progress_at` 이 "마지막 소식이 언제" 를 따로 답한다.
 */
async function commandsOf(migrationId: number) {
  const [rows] = await pool.query<CommandRow[]>(
    `SELECT nID, nTargetID, sVMID, sKind, nCommandID, sStatus, sRunStatus,
            nPercent, sProgressPhase, sProgressMessage, dtProgressAt, nSourceReadBytes,
            dtRunStartedAt, dtRunEndedAt, sError
       FROM migration_command WHERE nMigrationID = ? ORDER BY nID`,
    [migrationId],
  );
  return rows.map((c) => ({
    id: c.nID,
    // NULL 이면 소스 백업이다 — 이 migration 에 한 번만 있다.
    target_id: c.nTargetID,
    vm_id: c.sVMID,
    kind: c.sKind,
    command_id: c.nCommandID,
    status: c.sStatus,
    run_status: c.sRunStatus,
    percent: c.nPercent,
    // **퍼센트만으로는 정체와 진행을 구분할 수 없다.** 8분짜리 백업이 도는 내내
    // 숫자만 움직이고 무엇을 읽고 쓰는지가 안 보였다 — `dtProgressAt` 은 무변화
    // keepalive 로 계속 새로워져서 시각만으로도 알 수 없다(2026-09-30).
    // `progress_phase` 는 프로그램이 말한 단계, `progress_message` 는 그 stdout 마지막 줄.
    progress_phase: c.sProgressPhase,
    progress_message: c.sProgressMessage,
    progress_at: c.dtProgressAt,
    // **원본에서 읽은 누적 바이트.**
    //
    // **`0` 은 agent 가 보내지 않는다 — 다만 "값은 양수뿐" 이라고 적지 마라.** 지금은
    // 참이지만 **순서 ③(`start` 에서 이 칸을 비운다)이 들어오면 0 이 생긴다**. 그 0 을
    // 넣는 쪽은 우리다. 「지금 참인 사실」을 「언제나 참인 규칙」으로 적으면 바뀌는 날
    // 조용히 죽는다 — 이 저장소에서 `sCreatedBy` 와 `no_vm_id` 가 그렇게 죽었다.
    // (아래 좌표는 2026-10-16 에 직접 열어 확인했다. 전해 들은 값이 아니다.)
    //
    //     sender.go:362       싣는 조건이 `> 0`
    //     event.go:85         와이어 태그가 `omitempty`
    //
    // **`null` 의 뜻이 셋이고 증상은 같은데 진단이 갈린다:**
    //
    //     ① b23 이전 번들이다                      (2026-10-16 기준 43대 중 41대)
    //     ② b23 이지만 `progress_source=program`    전달 자체가 꺼진다
    //                                              (`main.go:791` 의 `ForwardProgress`,
    //                                               기본값은 `agent` — `config.go:167`)
    //     ③ 아직 첫 표본 전이다
    //
    // **그래서 `null` 은 셋 중 하나를 암시하지 않게 다뤄야 한다.** 「—」처럼 *빈 자리*를
    // 찍는 것도 암시다 — 「여기 올 숫자가 있는데 안 온다」로 읽히고, 운영자는 그것을
    // 「번들을 올려라」로 받는다. 원인이 ②면 그 사람은 번들을 올리고도 같은 표시를 본다.
    // (TUI 쪽은 **줄 자체를 그리지 않는 쪽**으로
    // 갔다. 화면 쪽 결정이므로 여기서는 그 모양을 규정하지 않는다 — 우리가 보장할
    // 것은 **`null` 과 `0` 을 섞어 내보내지 않는 것**까지다.)
    //
    // `null` 을 `0` 으로 뭉개면 옛 agent 가 전부 「진행 0%」로 보인다 — 지금 고치려는
    // 거짓말과 같은 모양이다(방향만 반대).
    //
    // **이 값을 실은 항목에는 `percent` 가 없다**(`sender.go:359` 가
    // `SourceReadBytes == 0` 일 때만 `percent` 를 싣는다). 그래서 둘은 **다른 항목으로**
    // 오고, 받는 쪽이 「마지막 한 줄」만 보면 한쪽을 놓친다.
    //
    // **분모는 여기서 내보내지 않는다.** 보는 쪽이 `server_partition.nPartUsed` 로
    // 만든다 — 한 분수의 두 값이 출처가 갈리면 서로 다른 시점을 가리킨다.
    //
    // 속도·남은 시간도 내보내지 않는다. 이 값과 `progress_at` 한 쌍을 주기로 읽어
    // **표본 둘의 차이**로 만드는 것이 맞다. 서버가 계산하면 응답 시점의 속도가 박혀
    // 화면을 1초마다 갱신해도 숫자가 안 움직인다. 그리고 한 작업 안에서도 구간마다
    // 속도가 자릿수로 갈린다(migration 77 실측: 이미징 2.8 MB/s, 복구 16~25 MB/s).
    source_read_bytes: c.nSourceReadBytes,
    started_at: c.dtRunStartedAt,
    ended_at: c.dtRunEndedAt,
    error: c.sError,
  }));
}

/**
 * 단건 + 4단계 집계.
 *
 * **대표 단계는 target 중 가장 뒤처진 것**이다(설계서 §2). 진행이 겹치기 때문이다 —
 * backup 과 프로비저닝은 동시에 시작하고, recovery 는 VM 별로 순차 시작한다.
 * 그래서 migration 의 단계는 단일 값이 아니라 target 별 단계의 집합이고, 하나로
 * 줄여 보여 줄 때는 가장 뒤처진 것을 쓴다.
 */
const PHASE_ORDER = ['imaging', 'provisioning', 'converting', 'done'] as const;

/**
 * 옛 단계 이름 → 지금 이름.
 *
 * **지우지 마라. 이것과 아래 "못 알아보면 떨어뜨린다" 는 서로 다른 일을 한다.**
 *
 * | | 몫 |
 * |---|---|
 * | 이 표 | **섞인 상태에서 순위를 지킨다** — 옛 `preparing_vm` 행과 새 `converting` 행이 한 작업에 같이 있을 때, 표가 없으면 옛 행이 건너뛰어져 대표 단계가 `converting` 으로 **앞서 보인다**(실제로 가장 뒤처진 것은 옛 행이다) |
 * | 떨어뜨리기 | **모르는 값 전체에 대한 보험** — 개명·손으로 넣은 행·옛 덤프 복원 |
 *
 * `db/` 가 행을 옮긴 뒤에도 남긴다 — 옛 백업·덤프를 읽는 경로가 남고, 이 표가
 * **개명이 있었다는 사실의 기록**이기도 하다.
 */
const PHASE_ALIAS: Record<string, string> = {
  preparing_vm: 'provisioning',
  deploy: 'imaging',
};

async function view(migrationId: number) {
  const [rows] = await pool.query<ListRow[]>(
    `SELECT m.*, ${JOB_NAME} FROM migration m WHERE m.nID = ?`,
    [migrationId],
  );
  const m = rows[0];
  if (!m) throw notFound('migration_not_found');
  const targets = await targetsOf(migrationId);

  // **하나도 못 알아보면 `done` 이라고 말하지 않는다** (2026-10-15).
  //
  // 전에는 초기값이 `PHASE_ORDER.length - 1`(= `done`)이고 모르는 값은 조용히 건너뛰어서,
  // **target 의 단계를 하나도 못 알아보면 그 초기값이 그대로 나갔다.** 즉 방금 시작한
  // 작업이나 실패로 끝난 작업이 조회에서 `done` 으로 보였다 — 오류도 로그도 없이.
  // 2026-10-15 에 `preparing_vm` → `provisioning` 개명을 앞두고 실측으로 확인했다:
  // 그 값인 7건(migration 59·60·63·64·65·66·67, 전부 대상 1개)이 목록에서 이름만 빠지면
  // 즉시 `done` 으로 나간다. 개명뿐 아니라 **모르는 값이 생기는 모든 경로**가 같다.
  //
  // 그래서 알아본 것이 하나도 없으면 `m.sPhase` 로 떨어뜨린다. **새 규칙이 아니다** —
  // 이 함수는 target 이 아예 없을 때 이미 그렇게 했고, 그 규칙을 "알아본 것이 없을 때"
  // 로 넓힌 것이다. 위 7건은 `m.sPhase` 가 전부 `imaging` 이고 그것이 참값이다.
  let slowest = -1;
  for (const t of targets) {
    const raw = t.phase == null ? '' : String(t.phase);
    const i = PHASE_ORDER.indexOf((PHASE_ALIAS[raw] ?? raw) as (typeof PHASE_ORDER)[number]);
    if (i < 0) continue;
    slowest = slowest < 0 ? i : Math.min(slowest, i);
  }

  return {
    ...brief(m),
    phase_rollup: slowest >= 0 ? PHASE_ORDER[slowest] : m.sPhase,
    // 실행 중인 명령의 진행률. **소스 백업은 target 행이 없어** targets[] 에 안 나온다 —
    // 여기가 그것을 보는 유일한 자리다(2026-09-28).
    commands: await commandsOf(migrationId),
    targets_summary: {
      total: targets.length,
      completed: targets.filter((t) => t.status === 'completed').length,
      failed: targets.filter((t) => t.status === 'failed').length,
      needs_cleanup: targets.filter((t) => t.needs_cleanup).length,
    },
    targets,
  };
}
