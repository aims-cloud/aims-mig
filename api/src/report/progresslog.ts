import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { config } from '../config.js';
import { toSqlDateTime } from '../errors.js';

/**
 * 진행률 **이력**. `migration_progress_log` 에 줄마다 한 행씩 쌓는다.
 *
 * ## 왜 있나 — 한 칸을 덮어쓰면 이력이 아니다
 *
 * 2026-10-02 까지 진행률 보고는 `migration_command` 의 `nPercent`·`sProgressPhase`·
 * `sProgressMessage` **세 칸을 덮어쓰기만** 했다. 명령당 행이 하나뿐이라 **한 실행
 * 51건 중 1건만 남았다** — `nPercent` 과 같은 성격의 "현재 값" 칸이지 로그가 아니다.
 *
 * 그런데 **전송은 이미 흐르고 있었다.** agent 가 5초마다 줄을 보내고 받는 쪽이
 * 받아서 한 칸에 덮고 버렸다. 그래서 실시간 모니터링에 필요한 것은 새 전송 경로가
 * 아니라 **쌓는 것**뿐이었다(파일 업로드 보류 근거, `db/migrations/0014` 주석).
 *
 * ## 문장은 `tRaw` 에서 뽑는다 — `message` 를 믿지 마라
 *
 * agent 의 `Store.Set`(`internal/program/progress.go`)은 저장 전에 **이어받기 보정**을
 * 적용한다 — `message` 가 빈 줄에는 앞 줄 문장을 채워 넣고, `percent` 가 뒷걸음질치면
 * 앞 값으로 누른다. 벤더가 `event: monit` 95줄에 `message: ""` 를, `event: log` 107줄에
 * `percent: 0` 을 보내기 때문에 **"지금 무엇을 하는 중인가" 한 칸에는 반드시 필요한
 * 보정**이다(2026-09-30 실측, 백업 stdout 43,755바이트).
 *
 * 문제는 줄마다 발화하는 콜백이 받는 사본도 그 보정이 적용된 값이라는 것이다. 그래서
 * **보정된 `message` 를 이력 행에 그대로 적으면 같은 문장이 수십 행에 복제된다** —
 * 이력이 "무슨 일이 있었나" 에 거짓으로 답한다. `phase` 도 같은 이어받기 대상이다.
 *
 * `raw` 는 보정 전 원본 바이트라 정직하다. 그래서 **다섯 값을 모두 `tRaw` 에서 뽑는다.**
 *
 * ## 표본이다 — 빠진 줄은 결함이 아니다
 *
 * agent 는 진행률 큐를 **메모리에 두고 상한을 둔다**(내구 outbox 가 아니다). 네트워크가
 * 끊긴 배치는 사라지고, 수집 1초 / 전송 5초라 그 사이 줄은 전송 자체가 안 된다. 실측
 * 한 실행 stdout 210줄 중 5초 표본은 약 100틱이다 — **절반 가까이 못 본다.**
 *
 * 그래서 이 표는 **연속된 전문이 아니라 표본**이다. 연번을 보장하는 필드를 내지 않는
 * 것이 그 뜻이고(`nID` 는 도착 순서일 뿐 줄 번호가 아니다), 전문이 필요해지면 그때가
 * 파일 업로드(`POST /report/v1/jobs/{id}/output`, 미구현) 결정 시점이다.
 */

/**
 * 벤더 키 이름은 agent 와 **같은 순서**로 본다 — 두 쪽이 다른 값을 고르면 안 된다.
 *
 * **`operation` 을 `PHASE_KEYS` 에 넣지 않는다.**
 *
 * 맨 뒤에 넣자는 안이 있었고 양쪽에서 재어 본 뒤 **둘 다 넣지 않기로** 했다. 근거 둘:
 *
 *   · **거의 영영 이기지 못한다.** 맨 뒤라 앞의 여섯이 전부 없을 때만 이기는데, 벤더는
 *     `backup_name` 을 항상 보낸다(그래서 그것이 이겨 2026-10-13 사고가 났다).
 *   · **이기는 몇 행조차 화면을 망친다.** client 실측 — `backup_name` 이 빈 행이
 *     2,699 중 166 이고 그중 136 이 `recovery`+`log` 인데, 고른 구간이 아니라
 *     `root`/`boot`/`efi` 줄들 **사이사이**로 온다. 화면에 다른 말이 깜빡이며 끼어든다.
 *
 * 얻는 것이 로그 166행이고 잃는 것이 읽는 사람의 신뢰다. 그리고 **이미 사고를 낸 목록에
 * 키를 하나 더 붙이는 일**이다. client 쪽도 넣지 않기로 확정돼 있어 양쪽이 같다.
 */
const PERCENT_KEYS = ['percent', 'progress', 'percentage', 'pct'] as const;
const PHASE_KEYS = ['phase', 'stage', 'step', 'state', 'process_name', 'backup_name'] as const;
const MESSAGE_KEYS = ['message', 'detail'] as const;

/**
 * `tRaw` 에 넣는 원문의 상한. 벤더 한 줄은 200바이트 안쪽이고(실측 210줄 총 43,755바이트)
 * 칼럼은 LONGTEXT 라 넉넉하지만, **상한이 없으면 프로그램 하나가 긴 줄을 뱉어 표를
 * 밀어낼 수 있다.** 자르고 남기는 쪽이 기록을 잃는 쪽보다 낫다. agent 쪽에는 상한이
 * 없어서 한 줄이 그대로 오므로, 자르는 자리는 여기뿐이다.
 *
 * ## `tRaw` 는 **원본 바이트가 아니다** — 해시를 떠서 대조하지 마라
 *
 * agent 가 보내는 것은 프로그램이 찍은 줄 그대로지만, 저장되는 값은 그렇지 않다.
 * 바이트 동일성이 깨지는 자리가 **둘**이다:
 *
 * | 자리 | 무엇이 바뀌나 |
 * |---|---|
 * | Express 본문 파서 → 재직렬화 | 공백·이스케이프 표기. 키 순서와 값은 보존된다 |
 * | 여기서 `RAW_MAX` 절단 | 64KB 넘으면 뒤가 잘린다 |
 *
 * 파싱에 필요한 것은 잃지 않는다. 잃는 것은 **바이트 수준의 동일성**이고, 그것을 믿고
 * 해시를 떠서 agent 쪽과 대조하면 틀린다.
 */
const RAW_MAX = 64 * 1024;

export interface LogInput {
  commandId: number;
  migrationId: number | null;
  vmId: string;
  idempotencyKey: string;
  at: Date;
  /** agent 가 실은 벤더 줄 원문. 아직 안 싣는 판이면 `null` 이다. */
  raw: string | null;
  /** `stderr` 는 JSON 이 아니라 평문이다 — 파싱하지 않고 문장으로 쓴다. */
  stream: 'stdout' | 'stderr';
  /**
   * **`stderr` 전용이다.** stderr 가 `raw` 대신 `message` 에 실려 올 때 그것을 받는다.
   *
   * stdout 행에는 **쓰지 않는다** — 원문이 없는 stdout 행은 애초에 남기지 않으므로
   * (`record()` 의 "원문 없으면 남기지 않는다") 여기 도달하는 stdout 행은 항상 원문을
   * 가지고 있고, 거기에 이 값을 쓰면 agent 의 이어받기 보정이 이력에 복제된다.
   */
  fallback: { percent: number | null; phase: string | null; message: string | null };
}

interface Parsed {
  event: string | null;
  jobName: string | null;
  phase: string | null;
  percent: number | null;
  message: string | null;
}

/**
 * 벤더 줄 원문에서 다섯 값을 뽑는다. **JSON 이 아니면 전부 `null` 이다** —
 * 프로그램의 보통 stdout 줄과 NDJSON 보고를 가르는 것이 agent 쪽과 같은 기준이다.
 */
export function parseRaw(raw: string | null): Parsed {
  const empty: Parsed = { event: null, jobName: null, phase: null, percent: null, message: null };
  if (!raw) return empty;
  const text = raw.trim();
  if (!text.startsWith('{')) return empty;

  let doc: Record<string, unknown>;
  try {
    const v: unknown = JSON.parse(text);
    if (v === null || typeof v !== 'object' || Array.isArray(v)) return empty;
    doc = v as Record<string, unknown>;
  } catch {
    // 깨진 줄로 배치를 깨지 않는다 — 원문은 `tRaw` 에 그대로 남으므로 잃는 것이 없다.
    return empty;
  }

  const text_ = (key: string): string | null => {
    const v = doc[key];
    return typeof v === 'string' && v.length > 0 ? v : null;
  };

  let percent: number | null = null;
  for (const key of PERCENT_KEYS) {
    const v = doc[key];
    const n = typeof v === 'string' ? Number(v) : v;
    if (typeof n === 'number' && Number.isFinite(n)) {
      percent = Math.min(100, Math.max(0, Math.round(n)));
      break;
    }
  }

  let phase: string | null = null;
  for (const key of PHASE_KEYS) {
    phase = text_(key);
    if (phase) break;
  }

  let message: string | null = null;
  for (const key of MESSAGE_KEYS) {
    message = text_(key);
    if (message) break;
  }

  return { event: text_('event'), jobName: text_('job_name'), phase, percent, message };
}

/**
 * 한 줄을 남긴다. **던지지 않는다.**
 *
 * 이력 기록이 실패해서 진행률 반영이나 응답이 바뀌면 안 된다. 2026-09-28 에 신원 감사
 * 기록이 실패해 **거절(401)이 500 으로 바뀌었고** agent 가 5xx 를 "나중에 재시도" 로
 * 읽어 거절이 전달되지 않았다. 같은 실수를 반복하지 않는다 — 여기서 터지면 보고 전체가
 * 5xx 가 되고 agent 가 같은 배치를 영원히 다시 보낸다.
 */
export async function record(input: LogInput): Promise<void> {
  return recordMany([input]);
}

/**
 * 여러 줄을 **한 문장으로** 넣는다. **던지지 않는다.**
 *
 * 건당 INSERT 를 걸면 왕복이 줄 수만큼 난다. 진행률 배치가 최대 200줄이라 그것만으로
 * 200회이고, 다른 네 왕복과 합쳐 2026-10-02 에 **agent 의 15초 제한을 넘겼다.**
 * 그러면 agent 가 배치를 버리고 다시 보내는데 **서버는 둘 다 처리하므로** 역순 INSERT 와
 * 현재값 뒷걸음질이 난다. 오늘 추적한 것 전부가 그 하나에서 나왔다.
 */
export async function recordMany(inputs: LogInput[]): Promise<void> {
  if (inputs.length === 0) return;
  try {
    const args: unknown[] = [];
    for (const input of inputs) {
      const v = valuesOf(input);
      if (v) args.push(...v);
    }
    if (args.length === 0) return;
    const rows = args.length / 11;
    // 중복은 `uq_progress_log_idem` 이 잡는다. `INSERT IGNORE` 를 쓰지 않는 이유는
    // 그것이 **절단·타입 오류까지 함께 삼켜** 안 들어간 이유를 숨기기 때문이다.
    await pool.query(
      `INSERT INTO migration_progress_log
         (nCommandID, nMigrationID, sVMID, sIdempotencyKey, dtAt,
          sEvent, sJobName, sPhase, nPercent, sMessage, tRaw)
       VALUES ` +
        Array.from({ length: rows }, () => '(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)').join(', ') +
        ` ON DUPLICATE KEY UPDATE nID = nID`,
      args,
    );
  } catch (err) {
    log.error(
      'progress-log',
      `기록 실패 (${inputs.length}건) — 진행률 반영은 그대로 둔다: ` + (err as Error).message,
      { commandId: inputs[0]?.commandId ?? null, migrationId: inputs[0]?.migrationId ?? null },
    );
  }
}

/** 한 줄의 INSERT 인자. 남기지 않을 줄이면 `null` 이다. */
function valuesOf(input: LogInput): unknown[] | null {
  {
    const stderr = input.stream === 'stderr';

    // **원문이 없으면 이력에 남기지 않는다.**
    //
    // agent 가 `raw` 를 싣기 전 판에서는 항목의 `message`·`phase` 가 이어받기 보정을
    // 거친 사본뿐이다. 그것을 행으로 쌓으면 **같은 문장이 수십 행에 복제되고**, 화면은
    // 이력 표에 행이 있으면 폴백을 버리고 이 표를 쓰므로(`scripts/migrate_watch.sh`)
    // 사용자에게 **"벤더가 같은 줄을 반복했다" 로 보인다.** 실제로 벤더가 같은 줄을
    // 반복하는 경우가 있어서 둘을 구별할 수도 없다.
    //
    // 비워 두면 화면은 지금처럼 `migration_command` 의 마지막 한 줄을 쓴다 — 바뀌는
    // 것이 없고, agent 가 `raw` 를 싣는 순간 정직한 행으로 채워진다. **틀린 값을
    // 남기는 것보다 비워 두는 쪽이 낫다**(같은 판단: `migration.sError` 를 비워 두는
    // 이유, `fillTarget` 이 모호하면 `sCloudVMID` 를 안 쓰는 이유).
    //
    // `stderr` 는 예외다 — 평문이라 파싱할 것이 없고 보정도 받지 않으므로 `message` 에
    // 실려 와도 그 줄 자체가 사실이다.
    if (!stderr && !input.raw) return null;

    const p = parseRaw(input.raw);

    // **`sEvent` 는 "이 줄이 어떤 종류인가" 다.** 벤더 stdout 은 `log`·`monit`·`summary`
    // 를 주고, stderr 는 JSON 이 아니라 벤더 event 가 없다. 같은 질문에 답하는 값이므로
    // 같은 칸에 `stderr` 로 넣는다 — 읽는 쪽은 `sEvent = 'stderr'` 로 에러 줄만 고를 수
    // 있다. 별도 `sStream` 칼럼이 더 맞다는 판단이면 `db/` 가 루트 몫이라 요청한다.
    const event = stderr ? 'stderr' : p.event;

    // **`tRaw` 가 있는 행에는 `fallback` 을 쓰지 않는다.**
    //
    // 2026-10-02 실측: `monit` 97행 중 **88행이 원문에 `"message":""`** 인데 전부 문장을
    // 담고 있었고 서로 다른 문장은 7개뿐이었다. 222행 중 **105행이 벤더가 그 줄에서 하지
    // 않은 말**을 보여 줬다(원본 stdout 과 대조해 찾았다).
    //
    // 원인은 내가 만든 것이다. 이 모듈의 머리말이 *"보정된 `message` 를 이력 행에 적으면
    // 같은 문장이 수십 행에 복제된다"* 라고 적어 두고, 바로 아래에서 `p.message` 가
    // `null` 일 때 그 보정값으로 떨어지게 했다. **막으려던 것을 내가 뒤로 들여놨다.**
    //
    // `message` 가 비어 있다는 것은 **벤더가 그 줄에서 아무 말도 안 했다는 사실**이다.
    // 비워 두는 것이 정직하다. `phase`·`percent` 도 같은 보정을 받으므로 같이 적용한다.
    //
    // `fallback` 은 **`stderr` 전용**으로 남는다 — stdout 행은 원문이 없으면 위에서 이미
    // 돌아가므로(`if (!stderr && !input.raw) return;`) 여기에 도달하는 stdout 행은 **항상
    // 원문을 가지고 있다.** 즉 stdout 에서 `fallback` 은 쓰일 일이 없고 해만 있었다.
    // **평문 stdout 도 `stderr` 와 같다 — 원문을 그대로 `message` 로 쓴다** (2026-10-12).
    //
    // 위 `stderr` 예외의 근거가 *"평문이라 파싱할 것이 없고 보정도 받지 않으므로 `message`
    // 에 실려 와도 그 줄 자체가 사실이다"* 인데, **평문 stdout 이 그 서술에 그대로
    // 들어맞는다.** 조건이 `stream === 'stderr'` 로만 걸려 있어서 못 들어갔다.
    //
    // 벤더는 모드마다 형식이 다르다 — `backup`·`recovery` 는 NDJSON 을 내고
    // `recoveryready`·`setupbootdisk` 는 **평문**을 낸다. 평문 줄에는 `event` 키가 없으니
    // `parseRaw` 가 아무것도 못 뽑고, 그러면 `p.message` 가 `null` 이라 `sMessage` 가
    // 통째로 비었다. **실측 migration 61: `sEvent IS NULL` 150줄 전부 메시지 없음,
    // 그중 24줄이 `[2026.10.12 05:47:16][root] update progress 0% (0 B / 1.69 GB)`** —
    // 복구 구간에서 "멈췄나 도나" 를 보여 주는 유일한 줄이다.
    //
    // **데이터를 잃은 것은 아니다**(`tRaw` 에 다 있다). 잃은 것은 **보이는 것**이고, 2차
    // 피해가 측정됐다 — `sMessage` 로 세어 "접두어 없는 줄이 93줄" 이라는
    // 정반대 결론을 냈다가 `tRaw` 로 다시 쟀다. 지금은 **원문을 보려면 `tRaw` 를 봐야
    // 한다는 것을 아는 사람만** 제대로 잰다.
    //
    // **보정 사본을 거부한 이유(아래 2026-10-02 주석)는 NDJSON 줄에만 해당한다.** agent 의
    // `StdoutTextLine` 은 `Message` 와 `Raw` 에 **같은 문자열**을 넣는다 — 이어받기 보정도
    // 없고 퍼센트·단계도 싣지 않는다. 그래서 복제될 문장이 없다.
    //
    // **판정은 이미 손에 있는 값으로 한다 — agent 쪽 계약을 늘리지 않는다.** `parseRaw` 가
    // `event`·`message`·`percent`·`phase` 를 **하나도** 못 뽑으면 그 원문은 JSON 이 아니다.
    // 새 필드(`TextOnly` 같은 것)를 와이어에 추가하는 쪽은 양쪽이 같은 이름을 다르게 읽을
    // 자리를 만든다 — 2026-10-02 `raw` 타입 건이 그 비용이었다(agent 가 `json.RawMessage`
    // 로 보내는 것을 내가 문자열로 읽어 **전 행이 걸러졌다**).
    //
    // **`phase`·`percent` 는 그대로 비운다.** 평문 줄의 퍼센트는 문장 안에 있을 뿐
    // 구조화된 값이 아니고, 모드별 정규식으로 뽑기 시작하면 모드가 늘 때마다 갈린다
    // (`recoveryready` 전용 `(\d+)%` 파서는 필요 없다는 것이 결론이다).
    const plain = !stderr && p.event === null && p.message === null && p.percent === null && p.phase === null;
    const message = stderr || plain ? (input.raw ?? input.fallback.message) : p.message;
    const phase = stderr ? null : p.phase;
    const percent = stderr ? null : p.percent;

    return [
      input.commandId,
      input.migrationId,
      input.vmId.slice(0, 128),
      input.idempotencyKey.slice(0, 255),
      toSqlDateTime(input.at),
      event ? event.slice(0, 24) : null,
      p.jobName ? p.jobName.slice(0, 128) : null,
      phase ? phase.slice(0, 64) : null,
      percent,
      message ? message.slice(0, 512) : null,
      input.raw ? input.raw.slice(0, RAW_MAX) : null,
    ];
  }
}

export interface LogRow extends RowDataPacket {
  nID: number;
  nCommandID: number;
  sVMID: string | null;
  dtAt: Date;
  sEvent: string | null;
  sJobName: string | null;
  sPhase: string | null;
  nPercent: number | null;
  sMessage: string | null;
  tRaw: string | null;
  dtReceivedAt: Date;
}

export interface ListQuery {
  migrationId: number;
  /** 이 `nID` **뒤**의 행만. 폴링하는 쪽이 받은 마지막 `id` 를 그대로 준다. */
  sinceId?: number;
  commandId?: number;
  /** `stderr` 만 또는 stdout 만 보고 싶을 때. */
  event?: string;
  limit: number;
}

/**
 * 이력을 읽는다. **`nID` 오름차순**이다 — 도착 순서이고 줄 번호가 아니다.
 *
 * `since` 를 `dtAt` 이 아니라 `nID` 로 받는 이유: 같은 밀리초에 여러 줄이 들어오고
 * (배치 한 번에 여러 건), `dtAt` 은 **프로그램이 말한 시각**이라 중복될 수 있다.
 * 시각으로 자르면 같은 줄을 다시 받거나 건너뛴다.
 */
export async function list(q: ListQuery): Promise<LogRow[]> {
  const where: string[] = ['nMigrationID = ?'];
  const args: unknown[] = [q.migrationId];
  if (q.sinceId !== undefined) {
    where.push('nID > ?');
    args.push(q.sinceId);
  }
  if (q.commandId !== undefined) {
    where.push('nCommandID = ?');
    args.push(q.commandId);
  }
  if (q.event !== undefined) {
    where.push('sEvent = ?');
    args.push(q.event);
  }
  args.push(q.limit);
  const [rows] = await pool.query<LogRow[]>(
    `SELECT nID, nCommandID, sVMID, dtAt, sEvent, sJobName, sPhase, nPercent,
            sMessage, tRaw, dtReceivedAt
       FROM migration_progress_log
      WHERE ${where.join(' AND ')}
      ORDER BY nID
      LIMIT ?`,
    args,
  );
  return rows;
}

/**
 * **오래된 이력을 지운다 — 기간 만료 + rest-api 주기 작업.**
 *
 * 5초마다 한 행이면 10분 작업이 120행이지만 **10시간 백업은 한 명령에 7,200행**이다.
 * 상한을 두지 않으면 표가 조용히 커지고, 커진 뒤에 지우는 결정을 하게 된다.
 *
 * **명령당 행 상한이 아니라 기간 만료를 쓴다.** 상한은 "긴 작업의 앞부분을 먼저
 * 버린다" 는 뜻이 되는데, 실패 원인은 대개 초반 줄에 있다 — 정작 보려던 것을 잃는다.
 *
 * 기준은 client VM 쪽 `work_retention_days = 7` 과 맞춘다. 양쪽이 같은 날 사라지므로
 * "DB 에는 있는데 VM 에는 없다"(또는 그 반대)가 생기지 않는다.
 *
 * `dtReceivedAt` 으로 센다 — `dtAt` 은 프로그램이 말한 시각이라 VM 시계가 틀리면
 * 미래나 먼 과거가 들어올 수 있고, 그러면 방금 받은 행이 즉시 지워지거나 영영 안 지워진다.
 *
 * **한 번에 지우는 양에 상한을 둔다.** 처음 켤 때 밀린 행이 많으면 한 문장이 표를 길게
 * 잠근다 — 그 사이 들어오는 보고가 막힌다. 남으면 다음 주기가 이어서 지운다.
 */
export async function sweep(): Promise<number> {
  const days = config.report.progressLogRetentionDays;
  if (days <= 0) return 0;
  try {
    const [res] = await pool.execute<ResultSetHeader>(
      `DELETE FROM migration_progress_log
        WHERE dtReceivedAt < DATE_SUB(UTC_TIMESTAMP(3), INTERVAL ? DAY)
        LIMIT ?`,
      [days, config.report.progressLogSweepMax],
    );
    if (res.affectedRows > 0) {
      log.info('progress-log', `${days}일 넘은 이력 ${res.affectedRows}행 삭제`);
    }
    return res.affectedRows;
  } catch (err) {
    log.error('progress-log', `이력 정리 실패: ${(err as Error).message}`);
    return 0;
  }
}
