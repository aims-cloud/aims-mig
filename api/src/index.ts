import { randomUUID } from 'node:crypto';
import express from 'express';
import { config } from './config.js';
import { log } from './log.js';
import { pool } from './db.js';
import { HttpError } from './errors.js';
import * as health from './health.js';
import { policyRoutes } from './api/policies.js';
import { tokenRoutes } from './api/tokens.js';
import { migrationRoutes } from './api/migrations.js';
import { repositoryRoutes } from './api/repositories.js';
import { serverRoutes } from './api/servers.js';
import { logRoutes } from './api/logs.js';
import { identityRoutes } from './api/identity.js';
import { cloudCredRoutes } from './api/cloudcreds.js';
import { closeMq, connectMq, publish } from './mq.js';
import * as inventory from './openstack/inventory.js';
import * as dedup from './report/dedup.js';
import * as reaper from './migrate/reaper.js';
import * as recovery from './migrate/recovery.js';
import * as migrateService from './migrate/service.js';
import { reportRoutes } from './report/routes.js';
import { mqReportRoutes } from './report/mqreports.js';
import * as progresslog from './report/progresslog.js';
import * as apilog from './report/apilog.js';

const app = express();
app.disable('x-powered-by');
// 리다이렉트를 만들지 않는다 — agent 가 3xx 를 따라가지 않고 영구 실패로 버린다.
// Express 의 기본 경로 정리(/a// → /a/)가 301 을 내지 않도록 strict 를 끈 상태를 유지한다.
// **업로드 경로만 본문 한도를 올린다.** 전역 1MB 를 올리지 않는다 — 그 한도는 진행률
// 배치 같은 평소 본문에 대한 방어이고, 로그 파일 하나 때문에 전부 느슨해지면 안 된다.
//
// 먼저 등록해야 한다. `body-parser` 는 이미 파싱된 본문을 건너뛰므로(`req._body`),
// 뒤의 전역 파서가 큰 본문을 `PayloadTooLarge` 로 먼저 거절하는 일이 없다.
//
// 8MB(`logfile.MAX_BYTES`)를 base64 로 싣으면 약 10.7MB 가 되므로 12MB 로 둔다.
const uploadJson = express.json({ limit: '12mb' });
app.use((req, res, next) =>
  req.method === 'POST' && /^\/report\/v1\/jobs\/\d+\/output$/.test(req.path)
    ? uploadJson(req, res, next)
    : next(),
);
app.use(express.json({ limit: '1mb' }));

// DB 연결만 보지 않는다 — 마이그레이션이 적용되지 않았으면 요청이 전부 500 이 되는데
// 그 상태가 눈에 안 띈다(health.ts 주석 참고). 표가 없으면 503 이다.
app.get('/health', async (_req, res) => {
  const h = await health.check();
  res.status(h.status === 'ok' ? 200 : 503).json(h);
});

// 배선 확인용 — api → RabbitMQ → mq 왕복이 도는지만 본다.
// 업무 로직도, DB 기록도 없다. 실제 API 가 자리를 잡으면 사라진다.
app.post('/ping', async (_req, res) => {
  const id = randomUUID();
  await publish({ id, sentAt: new Date().toISOString() });
  res.status(202).json({ id });
});

// 외부 제어면. 사용자 토큰만 통한다(api/auth.ts).
app.use('/api/v1', tokenRoutes);
app.use('/api/v1', policyRoutes);
app.use('/api/v1', migrationRoutes);
app.use('/api/v1', repositoryRoutes);
app.use('/api/v1', serverRoutes);
app.use('/api/v1', logRoutes);
app.use('/api/v1', identityRoutes);
app.use('/api/v1', cloudCredRoutes);

// VM 보고면. 인증 등급이 달라 외부 제어면(/api/v1)과 분리해 둔다.
app.use('/report/v1', reportRoutes);

// MQ 서버의 명령 전달 보고. **두 경로에 함께 단다** — MQ 가 지금 `/api/v1` 로 보내고
// 있어 그쪽을 막으면 손실이 이어지고, 제자리는 응답 코드 계약이 사는 `/report/v1` 이다.
// MQ 가 `MIG_RESTAPI_REPORT_PATH` 를 옮기면 `/api/v1` 쪽을 걷는다.
app.use('/report/v1', mqReportRoutes);
app.use('/api/v1', mqReportRoutes);

app.use((req, res) => {
  res.status(404).json({ reason: 'not_found', detail: `${req.method} ${req.path}` });
});

app.use((err: Error, req: express.Request, res: express.Response, _next: express.NextFunction) => {
  if (err instanceof HttpError) {
    // **4xx·422 를 남긴다.** 2026-10-02 까지 이 응답은 어디에도 찍히지 않았다.
    //
    // `/report/v1` 면에서 4xx 는 **agent 에게 영구 폐기**를 뜻한다(설계서 §3.3) —
    // 가장 비싼 응답인데 우리 쪽 흔적이 0이었다. 그날 진행률 유실을 쫓다가 api 로그가
    // 비어 있는 것을 "오류가 없었다" 로 읽을 뻔했는데, 사실은 **"4xx 는 안 찍는다"**
    // 였다. 없는 신호를 없는 사실로 읽은 것이고, 그 때문에 원인 추적이 상대 세션
    // 코드로만 몰렸다.
    log.warn(
      'http',
      `${err.status} ${req.method} ${req.originalUrl} — ${err.reason}` +
        (err.detail ? `: ${err.detail}` : ''),
    );
    res.status(err.status).json({ reason: err.reason, detail: err.detail });
    return;
  }
  // 예상 못 한 것은 전부 500 이다. agent 는 5xx 만 재시도하므로, 일시적 장애에
  // 4xx 를 내면 그 보고는 영원히 사라진다 (설계서 §3.3).
  // **스택을 그대로 찍는다.** 여기만 `console.error` 를 직접 쓰는 이유 — 로거는 한 줄을
  // 만드는 자리이고, 예상 못 한 예외에서 잃으면 안 되는 것은 **스택**이다. 한 줄로 접으면
  // 어디서 터졌는지가 사라진다.
  console.error(err);
  res.status(500).json({ reason: 'internal_error' });
});

// 자기 로그를 그 마이그레이션의 기록으로 모은다.
// **MQ 연결보다 먼저 켠다** — 연결 중에 나는 로그도 기록에 들어가야 한다.
apilog.start();

await connectMq();
const server = app.listen(config.port, () => {
  log.info('api', `listening on :${config.port}`);
});

// report_dedup 은 보고가 올 때마다 자란다. 지우는 것이 없으면 무한정 커진다.
const sweepTimer =
  config.report.dedupSweepIntervalSec > 0
    ? setInterval(() => {
        dedup
          .sweep(config.report.dedupRetentionDays)
          .then((n) => n > 0 && log.info('dedup', `${n}행 정리`))
          .catch((err) => log.error('dedup', `정리 실패: ${(err as Error).message}`));
      }, config.report.dedupSweepIntervalSec * 1000)
    : undefined;
sweepTimer?.unref();

// OpenStack 인벤토리 캐시. 프로비저닝은 자원을 UUID 로만 받는데, 그 UUID 를 사용자가
// 고르려면 목록이 있어야 한다. 첫 실행을 조금 미루는 것은 기동 직후와 겹치지 않게 하려는 것뿐.
const inventoryTimer =
  config.openstack.syncIntervalHours > 0
    ? setInterval(
        () => {
          inventory
            .syncAllLocked()
            .catch((err) => log.error('openstack', `동기화 실패: ${(err as Error).message}`));
        },
        config.openstack.syncIntervalHours * 3600 * 1000,
      )
    : undefined;
inventoryTimer?.unref();
const inventoryFirstRun = config.openstack.syncIntervalHours > 0
  ? setTimeout(() => {
      inventory
        .syncAllLocked()
        .catch((err) => log.error('openstack', `최초 동기화 실패: ${(err as Error).message}`));
    }, 60_000)
  : undefined;
inventoryFirstRun?.unref();

// 고아 자원 보상. **이것이 돌지 않으면 tofu-prov 가 apply 도중 죽여 놓고 간 VM 이
// 클라우드에 과금되며 남고 아무 기록에도 안 잡힌다**(migrate/reaper.ts).
const reapTimer =
  config.provision.reapIntervalSec > 0
    ? setInterval(() => {
        reaper.reap().catch((err) => log.error('reaper', `실패: ${(err as Error).message}`));
      }, config.provision.reapIntervalSec * 1000)
    : undefined;
reapTimer?.unref();

// recovery 발행. 보고가 올 때마다 즉시 시도하지만(routes.ts), 그 경로가 막히거나
// 인벤토리 대기 상한을 넘긴 target 을 정리하려면 주기 실행도 있어야 한다.
const recoveryTimer = setInterval(() => {
  recovery.dispatch().catch((err) => log.error('recovery', `발행 실패: ${(err as Error).message}`));
  // 재부팅을 기다리다 상한을 넘긴 target 을 정리한다 — `/ready` 가 영영 안 올 수 있다.
  migrateService
    .settleStuckReboots()
    .catch((err) => log.error('recovery', `재부팅 대기 정리 실패: ${(err as Error).message}`));
}, 60_000);
recoveryTimer.unref();

// 진행률 이력 정리. **이것이 돌지 않으면 `migration_progress_log` 가 조용히 커진다** —
// 5초마다 한 행이라 10시간 백업 하나가 7,200행이다(progresslog.sweep 주석).
const progressLogTimer =
  config.report.progressLogSweepIntervalSec > 0 && config.report.progressLogRetentionDays > 0
    ? setInterval(() => {
        progresslog.sweep().catch((err) => log.error('progress-log', `정리 실패: ${(err as Error).message}`));
      }, config.report.progressLogSweepIntervalSec * 1000)
    : undefined;
progressLogTimer?.unref();

async function shutdown() {
  // **남은 로그를 먼저 쓴다.** 안 쓰면 종료 직전 창이 빈다 — 종료 경위가 가장 보고 싶은
  // 구간인데 하필 그것이 사라진다.
  await apilog.stop();
  clearInterval(recoveryTimer);
  if (reapTimer) clearInterval(reapTimer);
  if (sweepTimer) clearInterval(sweepTimer);
  if (progressLogTimer) clearInterval(progressLogTimer);
  if (inventoryTimer) clearInterval(inventoryTimer);
  if (inventoryFirstRun) clearTimeout(inventoryFirstRun);
  server.close();
  await closeMq();
  await pool.end();
  process.exit(0);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
