import { randomUUID } from 'node:crypto';
import type { PoolConnection } from 'mysql2/promise';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { config } from '../config.js';
import { badRequest, conflict, notFound, toSqlDateTime, unprocessable } from '../errors.js';
import { generate } from '../tokens.js';
import * as inventory from '../openstack/inventory.js';
import * as sourcespec from './sourcespec.js';
import { KINDS, type Kind } from '../openstack/client.js';
import * as provisioner from './provisioner.js';
import * as provrecord from './provrecord.js';
import * as commands from './commands.js';
import * as backupspec from './backupspec.js';

/**
 * migration — 최상위 실행 단위 (설계서 §2).
 *
 * 외부 요청 1건 = `migration` 1행이고, 그 안에서 backup ×1 + 프로비저닝 ×N +
 * recovery ×N 으로 갈라진다. target 쪽은 `migration_target` 이 받는다.
 *
 * 작업 "정의" 를 저장하지 않는다(결정 ①) — 실행만 남는다.
 */

/** 사양에서 정책 검증 대상이 되는 키 → 인벤토리 종류 */
const REF_FIELDS: Record<string, Kind> = {
  image: 'image',
  flavor: 'flavor',
  network: 'network',
  security_group: 'security_group',
  volume_type: 'volume_type',
  availability_zone: 'availability_zone',
  floating_ip_pool: 'floating_ip_pool',
};

export interface StartInput {
  idempotencyKey: string;
  sourceVmId: string;
  repositoryId?: number;
  platformId: number;
  targets: Record<string, unknown>[];
  /**
   * source VM 에서 돌릴 포터블 백업 프로그램의 사양(v2).
   *
   * **rest-api 가 만들지 않는다**(결정 ① — 작업 정의를 저장하지 않는다). 요청이
   * 실어 온 것을 MQ 로 그대로 통과시키고 MQ 가 바이트를 보존한다. 여기서는
   * 프로그램이 확실히 깨지는 것만 막는다(`backupspec.validate`).
   */
  backupSpec: Record<string, unknown>;
  createdBy: string | null;
  raw: unknown;
}

export interface MigrationRow extends RowDataPacket {
  nID: number;
  sRequestID: string;
  sIdempotencyKey: string;
  sStatus: string;
  sPhase: string;
  sSourceVMID: string | null;
  nTargetCount: number;
  /** 어느 자격증명으로 만들었나. destroy 가 이것으로 자격증명을 찾는다 */
  nCloudAuthID: number | null;
  sError: string | null;
  dtStartedAt: Date | null;
  dtEndedAt: Date | null;
  dtCreatedAt: Date;
}

/**
 * 같은 `Idempotency-Key` 로 다시 부르면 **기존 행을 그대로 돌려준다**(결정 ⑤).
 * 새 작업을 만들지 않는다 — 재시도가 VM 을 N 대 더 만드는 것을 막는 유일한 장치다.
 * 재개는 별도 경로(`retry`)다.
 */
export async function findByKey(key: string): Promise<MigrationRow | undefined> {
  const [rows] = await pool.query<MigrationRow[]>(
    'SELECT * FROM migration WHERE sIdempotencyKey = ?',
    [key],
  );
  return rows[0];
}

/**
 * 정책 강제 — 사양에 적힌 UUID 가 **우리가 지정한 것 안에 있는지** 확인한다.
 *
 * 카탈로그(`GET /policies/*`)를 보여 주는 것과 값을 강제하는 것은 별개다 — 목록을
 * 안 보고 바로 POST 하는 호출자가 있다. `resolveAll` 은 하나라도 없으면 전체를
 * 실패시키고, 캐시에 없으면 그 종류만 즉시 재동기화한 뒤 다시 본다. **컨테이너를
 * 띄우기 전에** 막는 자리다.
 */
/**
 * `nSeq` 에 해당하는 요청 항목을 찾는다.
 *
 * `migration_target.nSeq` 는 1부터이고 `input.targets` 는 0부터다. 이 어긋남을 조용히
 * 넘기면 **1번 VM 이 2번 사양으로 만들어진다** — 실패하지 않고 잘못 만들어지는 쪽이라
 * 나중에 알아채기 어렵다. 그래서 없으면 던진다.
 */
function specOf(input: StartInput, seq: number): Record<string, unknown> {
  const t = input.targets[seq - 1];
  if (!t) {
    throw new Error(`요청에 seq=${seq} 의 사양이 없다 (targets ${input.targets.length}개)`);
  }
  return t;
}

/** UUID 로 보이나. 이름과 갈라 `*_id` · `*_name` 중 어디에 넣을지 정한다. */
const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

/**
 * 요청의 `targets[i]` → 컨테이너가 읽는 `/state/spec.json`.
 *
 * **`run.py` 의 `SPEC_KEYS` 와 바이트 단위로 맞아야 한다.** 그쪽은 **모르는 키를 무시하지
 * 않고 거절한다** — *"a typo that is ignored silently builds the wrong VM"*. 그래서 여기서
 * 키를 하나라도 잘못 적으면 종료 2 로 끝나고, 그것이 옳다.
 *
 * 허용 키(create): `name` · `image_id`/`image_name` · `flavor_id`/`flavor_name` ·
 * `networks`(**복수, 배열**) · `security_groups` · `key_pair` · `availability_zone` ·
 * `config_drive` · `boot_volume_gb` · `boot_volume_precreate` · `boot_volume_type` ·
 * `floating_ip_pool` · `metadata` · `tags` · `organization` · `agent`.
 * 공통: `schema` · `target` · `op` · `timeouts`.
 *
 * ## UUID 와 이름을 갈라 담는다
 *
 * 컨테이너는 `image_id`(UUID)와 `image_name`(이름)을 **따로** 받는다. 요청에 온 값이
 * UUID 모양이면 `_id`, 아니면 `_name` 에 넣는다. 둘을 함께 주지 않는다 — 사양이 두
 * 군데서 오면 어느 쪽이 이겼는지가 구현에 달리게 된다.
 *
 * `availability_zone` · `floating_ip_pool` 은 **이름이 곧 식별자**라 갈라 담을 것이 없다.
 *
 * ## `op` 과 `target` 을 여기서도 적는 이유
 *
 * `run.py` 는 `spec.op` · `spec.target` 이 env 의 `MIG_OP` · `MIG_CLOUD_TYPE` 과
 * **같은지 검사한다.** 다르면 "rest-api 가 한 요청의 디렉토리를 만들고 다른 요청의
 * 컨테이너를 띄웠다" 는 뜻이라 거절한다. 그래서 둘 다 채워 보낸다.
 */
function buildVmSpec(
  target: Record<string, unknown>,
  seq: number,
  requestId: string,
  sizing: sourcespec.DerivedSizing,
): Record<string, unknown> {
  const spec: Record<string, unknown> = {
    schema: 'mig.prov.spec.v1',
    target: 'openstack',
    op: 'create',
    // 이름은 요청이 주면 그것, 없으면 요청 id + 순번으로 만든다. `run.py` 의
    // `_NAME_RE` 가 63자 · `[A-Za-z0-9._-]` 만 받으므로 그 안에서 만든다.
    name: str(target.name) ?? `mig-${requestId.slice(0, 20)}-${String(seq).padStart(2, '0')}`,
  };

  ref(spec, 'image', target.image);
  // **flavor 는 요청이 고르는 것이 아니라 source 에서 유도된다** — 복구용 VM 은
  // source 의 cpu/mem/disk 스펙을 그대로 받는다. 요청이 명시하면
  // `deriveSizing` 이 그것을 그대로 돌려주므로 여기서는 결과만 쓴다.
  ref(spec, 'flavor', sizing.flavorName);

  // 루트 디스크. flavor 대부분이 `disk: 0` 이라 부팅 볼륨으로 만들어야 한다.
  spec.boot_volume_gb = sizing.bootVolumeGb;
  // source 의 두 번째 이후 디스크 + **복구용 20GB(마지막)**.
  // `data_volumes` 는 tofu-prov 템플릿 쪽 구현 대기다 — 들어오면 이 줄이 그대로 통한다.
  spec.data_volumes = sizing.dataVolumesGb.map((size_gb) => ({ size_gb }));

  // **`networks` 는 복수이고 배열이다.** 요청은 `network` 하나로 받는다(정책 검사도
  // 그 이름으로 한다) — 여기서 배열로 감싼다. 여러 NIC 이 필요해지면 요청 쪽을
  // 배열로 넓히고 이 줄만 고치면 된다.
  const net = str(target.network);
  if (net) spec.networks = [net];

  const sg = str(target.security_group);
  if (sg) spec.security_groups = [sg];

  for (const [from, to] of [
    ['key_pair', 'key_pair'],
    ['availability_zone', 'availability_zone'],
    ['floating_ip_pool', 'floating_ip_pool'],
    ['volume_type', 'boot_volume_type'],
    ['organization', 'organization'],
  ] as const) {
    const v = str(target[from]);
    if (v) spec[to] = v;
  }

  // 요청이 부팅 볼륨 크기를 명시하면 그것이 이긴다 — source 보다 크게 잡아야 하는
  // 사정(복구 여유 공간)이 있을 수 있다. 작게 잡는 것도 막지 않는다: 명시를 뒤집으면
  // 명시가 명시가 아니게 된다. 근거는 `sizing.why` 에 남는다.
  if (typeof target.boot_volume_gb === 'number') spec.boot_volume_gb = target.boot_volume_gb;
  if (target.boot_volume_precreate === true) spec.boot_volume_precreate = true;
  if (target.config_drive === true) spec.config_drive = true;
  if (target.metadata && typeof target.metadata === 'object') spec.metadata = target.metadata;
  if (Array.isArray(target.tags)) spec.tags = target.tags;

  // agent 번들 — 새 VM 의 user-data 가 이것으로 agent 를 깐다. 둘 다 있어야 의미가 있다
  // (`run.py` 가 url 과 sha256 을 함께 요구한다). 없으면 넣지 않는다 — 맨 OS 로 뜨고
  // 등록은 사람이 한다(㉡ 미해결).
  const bundleUrl = str(target.agent_bundle_url) ?? config.provision.agentBundleUrl;
  const bundleSha = str(target.agent_bundle_sha256) ?? config.provision.agentBundleSha256;
  if (bundleUrl && bundleSha) spec.agent = { bundle_url: bundleUrl, bundle_sha256: bundleSha };

  return spec;
}

/** `image` → `image_id` 또는 `image_name`. 둘을 함께 넣지 않는다. */
function ref(spec: Record<string, unknown>, field: 'image' | 'flavor', raw: unknown): void {
  const v = str(raw);
  if (!v) return;
  spec[UUID_RE.test(v) ? `${field}_id` : `${field}_name`] = v;
}

function str(v: unknown): string | undefined {
  return typeof v === 'string' && v.length > 0 ? v : undefined;
}

async function enforcePolicy(platformId: number, targets: Record<string, unknown>[]): Promise<void> {
  const refs: { kind: Kind; uuid: string }[] = [];
  for (const [i, t] of targets.entries()) {
    for (const [field, kind] of Object.entries(REF_FIELDS)) {
      const v = t[field];
      if (v === undefined || v === null) continue;
      if (typeof v !== 'string' || v.length === 0) {
        throw badRequest('invalid_field', `targets[${i}].${field} 는 UUID 또는 이름이어야 한다`);
      }
      refs.push({ kind, uuid: v });
    }
  }
  if (refs.length === 0) return;
  // 중복 제거 — 같은 flavor 를 N 대가 쓰면 확인도 N 번 할 이유가 없다.
  const seen = new Set<string>();
  const unique = refs.filter((r) => {
    const k = `${r.kind}:${r.uuid}`;
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
  await inventory.resolveAll(platformId, unique);
}

/**
 * 백업 사양에서 `job_name` 을 꺼낸다. 모양이 아니면 `null` 이고 검사를 건너뛴다 —
 * 모양 검증은 `backupspec.validate` 의 일이고 여기서 두 번 하지 않는다.
 */
function jobNameOf(spec: Record<string, unknown> | undefined): string | null {
  const info = spec?.info;
  if (!Array.isArray(info) || info.length === 0) return null;
  const first = info[0] as Record<string, unknown> | undefined;
  const name = first?.job_name;
  return typeof name === 'string' && name.length > 0 ? name : null;
}

/**
 * **같은 `job_name` 으로 완료된 백업이 이미 있으면 거부한다.**
 *
 * ## 2026-10-12 에 백업 이미지가 실제로 날아갔다
 *
 * `job_name` 은 요청 본문에서 오고(`backupspec.ts`) 중복 검사가 없었다. migration 59·60
 * 이 58 과 **같은 이름**으로 들어와 벤더가 같은 저장소 디렉토리에 다시 썼고,
 * `/srv/mig-repository/source/test10060645/` 에서 **`root*` 넷이 사라졌다**(다른
 * 디렉토리는 전부 `boot`·`efi`·`root` 넷씩 12개, 그 하나만 8개). `root` 가 본체(2.8GB)라
 * **migration 58 의 이미지로는 복구 시험을 다시 못 돌린다.**
 *
 * **손실을 만든 것은 스키마 검증 부재가 아니라 이름 충돌이다.** `targets[].recovery`
 * 스키마 검증이 있었어도 *"이름을 재사용한 정상 요청"* 은 통과하고 같은 일이 났다 —
 * 그 둘은 별개 항목이고 이 검사로 그쪽이 닫히지 않는다.
 *
 * ## 왜 `complete` 만 세나 — 넓히지 마라
 *
 * **막아야 할 것은 "전에 실패했는가" 가 아니라 "덮일 완료본이 있는가" 다.**
 *
 * 실패한 실행도 남의 완료본을 파괴한다 — 59·60 은 `fail` 로 끝났지만 **그 전에 이미 58 의
 * `root.ZLA` 를 덮어쓰기 시작했고** 벤더 취소 정리가 그것까지 지웠다. 그래서 "실패한
 * 백업은 쓸 만한 것을 남기지 않는다" 는 근거는 **틀렸다.**
 *
 * 그런데도 `fail` 을 조건에 넣지 않는다. 넣으면 **실패 뒤 같은 이름으로 다시 돌리는 정상
 * 경로가 막힌다** — 59·60 자신이 그 예다. 그 재시도가 위험한 경우는 **그 이름에 완료본이
 * 있을 때**이고, 그것은 `complete` 조건이 이미 잡는다. **정상 재시도를 막는 쪽이 더 비싸다.**
 *
 * ## 왜 DB 이고 저장소가 아닌가
 *
 * 저장소를 `stat` 하는 쪽도 되지만 **설계상 저장소는 전용 스토리지로 나간다**
 * (지금 관리 VM NFS 는 임시다). DB 는 어디로 가도 같은
 * 자리다. 그래서 **거부는 저장소에 닿지 못해도 되어야 한다** — 이 함수는 저장소를
 * 읽지 않는다.
 */
async function refuseIfJobNameTaken(spec: Record<string, unknown> | undefined): Promise<void> {
  const jobName = jobNameOf(spec);
  if (jobName === null) return;

  const [rows] = await pool.query<(RowDataPacket & { nMigrationID: number; dtRunEndedAt: Date | null })[]>(
    `SELECT nMigrationID, dtRunEndedAt
       FROM migration_command
      WHERE sKind = ?
        AND sRunStatus IN ('complete', 'completed', 'done')
        AND JSON_VALUE(tPayload, '$.info[0].job_name') = ?
      ORDER BY nMigrationID`,
    [config.cmdApi.backupKind, jobName],
  );
  if (rows.length === 0) return;

  // **무엇이 덮이는지를 메시지에 담는다.** `409 job_name_in_use` 만 돌려주면 운영자가
  // 이름을 하나씩 바꿔 보게 된다 — 이번 사고에서 실제로 알고 싶었던 것은 "누가 썼나"
  // 보다 **"무엇이 덮이나"** 였고, 그것을 저장소를 직접 열어 본 뒤에야 알았다.
  const who = rows
    .map((r) => `migration ${r.nMigrationID}` + (r.dtRunEndedAt ? ` (${toSqlDateTime(r.dtRunEndedAt)} 완료)` : ''))
    .join(' · ');
  throw conflict(
    'job_name_in_use',
    `job_name '${jobName}' 으로 완료된 백업이 이미 있다 — ${who}. ` +
      '같은 이름으로 다시 돌리면 벤더가 같은 저장소 디렉토리에 덮어써 그 이미지를 잃는다 ' +
      '(2026-10-12 실측). 다른 이름을 쓰거나, 그 백업이 더 필요 없으면 저장소에서 치운 뒤 다시 보내라.',
  );
}

/** 요청 id — MQ 의 `request` 와 같은 값이고 `^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$` 를 지켜야 한다. */
const newRequestId = () => `mig-${randomUUID().replace(/-/g, '').slice(0, 20)}`;

export async function start(input: StartInput): Promise<{ migration: MigrationRow; reused: boolean }> {
  const existing = await findByKey(input.idempotencyKey);
  if (existing) return { migration: existing, reused: true };

  if (input.targets.length === 0) throw badRequest('invalid_field', 'targets 가 비어 있다');
  if (input.targets.length > config.provision.maxTargets) {
    throw unprocessable(
      'too_many_targets',
      `한 번에 ${config.provision.maxTargets} 대까지다 (MIG_PROVISION_MAX_TARGETS)`,
    );
  }

  // source VM 이 실제로 등록된 것인지 본다. 없는 VM 으로 시작하면 backup 명령이
  // 아무도 가져가지 않는 큐에 쌓인다.
  const [src] = await pool.query<RowDataPacket[]>(
    'SELECT sVMID FROM vm_identity WHERE sVMID = ?',
    [input.sourceVmId],
  );
  if (src.length === 0) throw notFound('source_vm_not_registered');

  await refuseIfJobNameTaken(input.backupSpec);

  await enforcePolicy(input.platformId, input.targets);

  const requestId = newRequestId();
  const conn = await pool.getConnection();
  let migrationId: number;
  try {
    await conn.beginTransaction();
    const [ins] = await conn.execute<ResultSetHeader>(
      `INSERT INTO migration
         (sRequestID, sIdempotencyKey, sStatus, sPhase, sSourceVMID, nRepositoryID,
          nCloudAuthID, nTargetCount, tRequest, sCreatedBy, dtStartedAt)
       VALUES (?, ?, 'preparing', 'imaging', ?, ?, ?, ?, ?, ?, UTC_TIMESTAMP(3))`,
      [
        requestId,
        input.idempotencyKey,
        input.sourceVmId,
        input.repositoryId ?? null,
        input.platformId,
        input.targets.length,
        JSON.stringify(input.raw),
        input.createdBy,
      ],
    );
    migrationId = ins.insertId;
    for (let i = 0; i < input.targets.length; i++) {
      await conn.execute(
        `INSERT INTO migration_target (nMigrationID, nSeq, sStatus, sPhase)
         VALUES (?, ?, 'pending', 'provisioning')`,
        [migrationId, i + 1],
      );
    }
    await conn.commit();
  } catch (err) {
    await conn.rollback();
    throw err;
  } finally {
    conn.release();
  }

  // 시나리오 3-1 과 3-2 는 **동시에** 시작한다 — source VM 의 backup 과 target
  // 프로비저닝이 병렬이다. 그래서 backup 명령을 먼저 넣고 프로비저닝으로 넘어간다.
  await startBackup(migrationId, requestId, input);

  // **프로비저닝을 기다리지 않는다 — 응답은 여기서 돌아간다.**
  //
  // 2026-10-06 까지 이 줄이 `await` 였고 `POST /migrations` 가 **1분 4초** 블록됐다
  // (실측 migration 56). 그런데 **그 1분 동안 백업은 이미 돌며 DB 를
  // 채운다** — 그래서 "DB 는 바로 차는데 화면은 한참 뒤에 쏟아진다" 가 됐다.
  //
  // 기다려서 얻는 것이 거의 없다는 것이 핵심이다. **`provisionTargets` 는 던지지
  // 않는다** — target 별 실패를 잡아 `migration_target.sError`·`sStatus='failed'` 에
  // 적고 끝에서 `migration.sStatus='failed'` 까지 쓴다. 즉 **실패 보고는 이미 전부 DB
  // 경로**이고 HTTP 응답은 프로비저닝 오류를 나르지 않았다. 1분이 더 주던 것은 "이미
  // `failed` 로 바뀐 상태를 폴링 없이 한 번에 본다" 하나뿐이고, 그것은
  // `GET /migrations/{id}` 가 답한다.
  //
  // 비용은 실재했다 — 웹 UI 나 다른 도구의 타임아웃(보통 30~60초)에 걸리면
  // **클라이언트는 실패로 보는데 VM 은 만들어진다.** 대상이 여럿이면 그만큼 길어진다.
  // 그리고 `targets[].status` 에 `pending`·`provisioning` 칸이 있는 것 자체가 **비동기를
  // 전제한 설계**인데, 응답을 붙들면 그 칸이 쓰일 일이 없다.
  //
  // **`.catch()` 가 없으면 안 된다.** target 별 실패는 안쪽에서 잡히지만 그 밖(초기
  // target 조회, 끝의 `UPDATE migration`)은 던질 수 있고, 배경 프로미스의 거절을 아무도
  // 받지 않으면 **unhandled rejection 이 Node 를 종료시킨다.** 떨어진 예외는 로그에
  // 남기고 migration 을 `failed` 로 닫는다 — 아무도 받지 않으면 그 작업이 `preparing`
  // 에 영원히 남는다.
  //
  // api 가 프로비저닝 중에 죽는 경우는 **기존 장치가 이미 받는다**: `bProvPending = 1`
  // 을 컨테이너 돌기 전에 세우고(아래 `provisionTargets`) `reaper` 가 그 표시를
  // 집어간다. 새 장치가 필요하지 않다.
  void provisionTargets(migrationId, requestId, input).catch(async (err) => {
    log.error(`migration ${migrationId}`, `프로비저닝 배경 처리 실패: ${(err as Error).message}`, {
      migrationId,
    });
    await pool
      .execute(
        `UPDATE migration
            SET sStatus = 'failed', sError = ?, dtEndedAt = UTC_TIMESTAMP(3)
          WHERE nID = ? AND sStatus IN ('preparing', 'running')`,
        [`프로비저닝 배경 처리 실패: ${(err as Error).message}`.slice(0, 512), migrationId],
      )
      .catch(() => undefined);
  });

  const [rows] = await pool.query<MigrationRow[]>('SELECT * FROM migration WHERE nID = ?', [migrationId]);
  return { migration: rows[0]!, reused: false };
}

/**
 * source VM 에 backup 실행 명령을 넣는다.
 *
 * MQ 서버(`POST /api/v1/commands`)로 보낸다. `mig_manager.vm_command` 에 직접 INSERT
 * 하지 않는다 — MQ 가 지키는 불변식(VM 단위 연속 번호, payload 바이트 보존, lease ·
 * 재전달 · dead-letter)을 여기서 베끼면 두 구현이 갈라진다.
 *
 * **실패하면 migration 을 실패로 남긴다.** 프로비저닝만 돌고 backup 이 없으면 VM 은
 * 만들어지는데 복구할 이미지가 영원히 생기지 않는다 — 그 상태를 "진행 중" 으로
 * 두면 아무도 원인을 모른 채 기다린다.
 */
async function startBackup(
  migrationId: number,
  requestId: string,
  input: StartInput,
): Promise<void> {
  try {
    const result = await commands.enqueueBackup({
      migrationId,
      requestId,
      vmId: input.sourceVmId,
      payload: input.backupSpec,
    });
    await pool.execute("UPDATE migration SET sPhase = 'imaging' WHERE nID = ?", [migrationId]);
    log.info(
      `migration ${migrationId}`,
      `backup 명령 발행 command_id=${result.commandId} ` +
        `seq=${result.seq}${result.reused ? ' (이미 보낸 것)' : ''}`,
      { migrationId, commandId: result.commandId },
    );
  } catch (err) {
    const e = err as commands.CommandEnqueueError;
    await pool.execute(
      `UPDATE migration SET sStatus = 'failed', sError = ?, dtEndedAt = UTC_TIMESTAMP(3) WHERE nID = ?`,
      [`backup 명령 발행 실패: ${e.reason ?? (err as Error).message}`.slice(0, 512), migrationId],
    );
    throw err;
  }
}

/**
 * target 마다 enroll 토큰을 내고 컨테이너를 띄운다.
 *
 * **토큰을 먼저 내고 `bProvPending` 을 먼저 켠다.** 순서가 중요하다 — 컨테이너를
 * 띄운 뒤에 기록하려 하면, 띄우자마자 rest-api 가 죽으면 그 VM 은 아무 기록에도
 * 없이 클라우드에만 남는다. 반대 순서는 "없는 VM 에 대한 destroy" 를 한 번 돌리는
 * 것으로 끝나고 그것은 무해하다(tofu-prov 의 pending marker 와 같은 논리다).
 */
async function provisionTargets(
  migrationId: number,
  requestId: string,
  input: StartInput,
): Promise<void> {
  const [targets] = await pool.query<(RowDataPacket & { nID: number; nSeq: number })[]>(
    'SELECT nID, nSeq FROM migration_target WHERE nMigrationID = ? ORDER BY nSeq',
    [migrationId],
  );

  // **source 스펙을 한 번만 읽어 모든 target 에 쓴다.** target 마다 다시 읽으면 그 사이
  // 인벤토리가 갱신돼 1번과 2번 VM 의 크기가 달라질 수 있다 — 같은 요청 안에서 그러면 안 된다.
  const source = await sourcespec.loadSourceSpec(input.sourceVmId);
  const sizing = await sourcespec.deriveSizing(
    input.platformId,
    source,
    str(input.targets[0]?.flavor),
  );
  log.info('prov', `${requestId} 크기 결정 — ${sizing.why}`, { migrationId });

  let failures = 0;
  for (const t of targets) {
    const stateDir = `${config.provision.stateRoot}/${requestId}-${String(t.nSeq).padStart(2, '0')}`;
    const { raw, hash, hint } = generate('enroll');
    await pool.execute(
      `INSERT INTO api_token
         (sName, sKind, sKeyHash, sKeyHint, nMigrationID, bSingleUse, dtExpiresAt, sCreatedBy)
       VALUES (?, 'enroll', ?, ?, ?, 1, UTC_TIMESTAMP(3) + INTERVAL ? SECOND, 'migration')`,
      [`enroll:${requestId}:${t.nSeq}`, hash, hint, migrationId, config.provision.enrollTtlSec],
    );
    await pool.execute(
      'UPDATE migration_target SET sStateDir = ?, bProvPending = 1, sStatus = \'provisioning\' WHERE nID = ?',
      [stateDir, t.nID],
    );

    const vmSpec = buildVmSpec(specOf(input, t.nSeq), t.nSeq, requestId, sizing);
    const startedAt = new Date();
    // **컨테이너가 뜨는 순간 실행 행을 먼저 남긴다**.
    // `onLaunched` 가 `docker.start()` 직후에 불리고, 그 안에서 받은 id 를 끝에서
    // `record()` 에 넘겨 같은 행을 갱신한다. 실패하면 `null` 이라 예전처럼 끝에서
    // 한 번에 쓴다 — `provrecord.beginRun` 머리말에 그 근거가 있다.
    let runId: number | null = null;

    try {
      const result = await provisioner.launch({
        request: requestId,
        seq: t.nSeq,
        op: 'create',
        onLaunched: async ({ containerName, at }) => {
          runId = await provrecord.beginRun({
            requestId,
            seq: t.nSeq,
            op: 'create',
            initiatedBy: 'user',
            cloudAuthId: input.platformId,
            stateDir,
            spec: vmSpec,
            containerName,
            startedAt: at,
          });
        },
        cloudType: 'openstack',
        token: raw,
        mqUrl: config.provision.mqUrl,
        reportUrl: config.provision.reportUrl,
        stateDir,
        cloudAuthId: input.platformId,
        // `nSeq` 는 1부터다(INSERT 에서 그렇게 넣는다) — `input.targets` 는 0부터라 하나 뺀다.
        // 짝이 어긋나면 **엉뚱한 사양으로 VM 이 만들어진다.** 없으면 빈 사양을 보내지 않고
        // 던진다 — 빈 사양은 컨테이너가 종료 2 로 거절하지만 그 원인이 여기 있다는 것이
        // 로그에 남지 않는다.
        vmSpec,
      });

      // **결과를 DB 에 옮겨 적는다 — 종료 코드와 무관하게.** 실패했을 때야말로
      // "무엇이 만들어져 남았나" 가 필요하다. 던지지 않으므로 여기서 감싸지 않는다.
      if (result.launched) {
        await provrecord.record({
          requestId,
          seq: t.nSeq,
          op: 'create',
          initiatedBy: 'user',
          targetId: t.nID,
          cloudAuthId: input.platformId,
          stateDir,
          spec: vmSpec,
          result,
          startedAt,
          finishedAt: new Date(),
          runId,
        });
      }

      if (!result.launched) {
        // dry_run — 띄우지 않았다는 사실을 그대로 남긴다. pending 으로 되돌린다.
        await pool.execute(
          'UPDATE migration_target SET sStatus = \'pending\', bProvPending = 0, sError = ? WHERE nID = ?',
          [result.detail.slice(0, 512), t.nID],
        );
      } else if (result.exitCode === 0) {
        // **apply 가 성공했다 → 보상 표시를 내린다.**
        //
        // 이 줄이 없어서 2026-09-29 에 결함이 하나 있었다.
        // `bProvPending = 1` 이 성공 뒤에도 남았고, `reaper.ts` 의 대상 조건에
        // `m.sStatus IN ('failed','stopped','completed')` 가 있어서 **마이그레이션이 정상
        // 완료되는 순간 reaper 가 그 VM 을 고아로 보고 destroy 를 돌렸다.** 복구된 VM 과
        // 복구용 20GB 디스크가 함께 사라지는데, 사용자는 그 디스크가 *"복구 후에도 남아
        // 있어야 함"* 이라고 확정했다. 지금까지 드러나지 않은 이유는 단순하다 — 오늘까지
        // 프로비저닝이 한 번도 성공한 적이 없어 실패 경로만 돌았다.
        //
        // **종료 0 에서만 내린다.** 0 이 아니면 자원이 일부만 만들어졌을 수 있고, 그때는
        // 표시를 남겨 두는 것이 맞다 — 그것이 reaper 의 본래 용도다.
        //
        // **VM 등록(`register`)을 기다리지 않는다.** 등록 시점에 내리면, VM 은 멀쩡히
        // 떴는데 agent 가 신고만 못 한 경우(네트워크·agent 설정)에 reaper 가 정상 VM 을
        // 지운다. 프로비저닝의 성공 여부를 agent 의 통신 성공에 매달 수 없다.
        await pool.execute(
          "UPDATE migration_target SET sStatus = 'provisioned', bProvPending = 0 WHERE nID = ?",
          [t.nID],
        );
      } else {
        // **컨테이너가 0 이 아닌 코드로 끝났다 = 실패다.**
        //
        // 이 `else` 가 없어서 2026-09-29 에 결함이 있었다. `failures++` 가 `catch` 안에만
        // 있었으므로, 컨테이너가 종료 2·3·4·5·6 으로 끝나도 `failures` 가 0 이고 아래에서
        // migration 이 `'running'` 이 됐다 — **API 응답에는 성공처럼 보였다.** 자원은
        // `bProvPending = 1` 로 남아 결국 보상되니 자원이 새는 결함은 아니었지만, 실패가
        // 성공으로 보고되면 **테스트 결과를 믿을 수 없다.** 실제로 그때
        // `MIG_PROVISION_REPORT_URL` 이 비어 있어 모든 `create` 가 종료 2 로 거절되는
        // 상태였고, 그것이 전부 "성공" 으로 보일 상황이었다.
        //
        // **`bProvPending` 은 내리지 않는다.** 0 이 아닌 종료는 자원이 일부만 만들어졌을 수
        // 있다는 뜻이고, 그때 표시를 지우면 과금되는 고아가 기록에서 사라진다. 여기서
        // 남겨 두면 `reaper.ts` 가 보상한다 — migration 이 `'failed'` 가 되므로 대상
        // 조건에 바로 걸린다.
        //
        // **테스트 판정식에 영향이 있다**: 이 분기가 없던 동안의 판정은
        // "성공은 `sStatus='provisioned'` + `bProvPending=0`, 실패는 `'provisioning'` 이
        // 그대로 남는 것" 이었다. 이제 실패는 `'failed'` 로 갱신되므로
        // **실패 쪽 판정만 바뀐다.** 성공 조건은 그대로다.
        failures++;
        await pool.execute(
          "UPDATE migration_target SET sStatus = 'failed', sError = ? WHERE nID = ?",
          [result.detail.slice(0, 512), t.nID],
        );
      }
    } catch (err) {
      failures++;
      // **띄우려는 시도조차 없었다면 bProvPending 을 내린다.**
      // 그 값의 뜻은 "클라우드에 VM 이 남아 있을 수 있다 → destroy 를 돌려라" 다.
      // 실행기가 아예 없어서(ProvisionerUnavailable) 컨테이너를 만들지도 않았다면
      // 남아 있을 VM 이 없다. 거짓 양성을 남기면 운영자가 없는 VM 을 찾아다니고,
      // 무엇보다 **진짜 고아 자원의 신호가 묻힌다.**
      //
      // 다른 예외는 내리지 않는다 — 어디까지 갔는지 알 수 없으면 "있을 수 있다" 가 맞다.
      const neverStarted = err instanceof provisioner.ProvisionerUnavailable;
      await pool.execute(
        `UPDATE migration_target
            SET sStatus = 'failed', sError = ?${neverStarted ? ', bProvPending = 0' : ''}
          WHERE nID = ?`,
        [(err as Error).message.slice(0, 512), t.nID],
      );
    }
  }

  // **끝난·정지된 작업을 되살리지 않는다** (2026-10-12 실측으로 고쳤다).
  //
  // 이 함수는 **배경에서 돈다**(2026-10-06 에 `POST /migrations` 를 202 로 바꾼 뒤). 그래서
  // 사용자가 그 사이에 정지시키면 **프로비저닝이 나중에 끝나면서 정지를 덮는다.**
  //
  // 실측(migration 64, 2026-10-12 08:10): 백업 1% 에서 정지를 걸어 응답이
  // `status: stopped` 였는데, 1분 뒤 조회하니 `running`·`imaging` 이었다. 아래 `else` 가
  // 조건 없이 `running` 을 쓴 것이다. target 도 같이 되살아났다 — `사용자가 정지시켰다` 가
  // `sError` 에 남아 있는데 `sStatus` 는 `provisioned` 였다. **상태와 사유가 서로 다른 말을
  // 한다.**
  //
  // 오늘 같은 모양을 셋 고쳤다 — `stop()` 이 `completed` 를 덮던 것, `haltCommands` 가
  // 프로그램을 멈추지 못하던 것, 그리고 이것. 공통점은 **늦게 끝난 쪽이 이미 내려진 결정을
  // 덮는다**는 것이고, 조건은 전부 `settleMigration`(`:815`)과 같은 모양이다.
  //
  // **자원 기록은 그대로 남긴다.** 위에서 `migration_target`·`vm_prov_run`·`sCloudVMID` 는
  // 이미 다 썼다 — VM 은 실제로 만들어졌으므로 그 사실을 지우면 과금되는 자원이 기록 밖에
  // 남는다. 여기서 막는 것은 **작업의 결과 기록**뿐이다.
  const REOPEN_GUARD = `AND sStatus IN ('preparing','running')`;
  if (failures > 0) {
    await pool.execute(
      `UPDATE migration SET sStatus = 'failed', sError = ?, dtEndedAt = UTC_TIMESTAMP(3)
        WHERE nID = ? ${REOPEN_GUARD}`,
      [`프로비저닝 실패 ${failures}/${targets.length}`, migrationId],
    );
  } else {
    await pool.execute(
      `UPDATE migration SET sStatus = 'running' WHERE nID = ? ${REOPEN_GUARD}`,
      [migrationId],
    );
  }
}

/**
 * **복구가 끝나고 복원본이 돌아왔으면 target 을 닫는다.**
 *
 * 완료 신호가 `/ready` 가 아닌 이유:
 * 준비 2단계를 거치는 복구에서 **`/ready` 는 구조적으로 올 수 없다.** 그것을 촉발할
 * 작업 기록이 복제본 디스크(`/dev/vdb`)에 있는데, 재부팅해서 올라오는 것은 **그 명령을
 * 모르는 복원된 루트**(`/dev/vda1`)다. 실측으로 보고 43건 어디에도 `ready` 가 없었다.
 *
 * 그래서 두 신호로 판정한다:
 *
 * | | |
 * |---|---|
 * | 전제 | `recovery.start` 가 `complete` |
 * | 판정 | 그 target 의 VM 이 **`restored` 판정으로 `/register`** (필수) |
 * | 보강 | 그 뒤 `resources` 도착 — **확인 로그일 뿐 필수가 아니다** |
 * | 상한 | `MIG_REBOOT_WAIT_SEC` (안에 MQ lease 60초가 들어 있다) |
 *
 * **`resources` 를 필수로 두지 않는 이유**: 인벤토리 수집이 실패하거나 느린 VM 이 있으면
 * **정상 복구가 상한에 걸린다.** 더 확실한 신호라도 실패 가능성이 더 크면 닫는 조건으로는
 * 나쁘다.
 *
 * **두 신호는 순서가 정해져 있지 않다.** 실측 흐름에서는 복구 완료(04:52:16) 뒤 16초에
 * `restored`(04:52:32)가 왔지만, 준비 단계에서 신원이 먼저 바뀌는 구성도 있을 수 있다.
 * 그래서 **양쪽 도착 지점에서 모두 이 함수를 부른다.**
 *
 * **던지지 않는다** — 마무리 처리가 실패했다고 보고를 5xx 로 돌려주면 agent 가 영원히
 * 재시도한다.
 */
export async function tryCloseRecovered(targetId: number): Promise<boolean> {
  try {
    const [rows] = await pool.query<(RowDataPacket & {
      nMigrationID: number; sStatus: string; sVMID: string | null;
      nRecoveryDone: number; nRestored: number;
    })[]>(
      `SELECT t.nMigrationID, t.sStatus, t.sVMID,
              (SELECT COUNT(*) FROM migration_command c
                WHERE c.nTargetID = t.nID AND c.sKind = ? AND c.sRunStatus = 'complete') AS nRecoveryDone,
              (SELECT COUNT(*) FROM vm_identity_event e
                WHERE e.sVMID = t.sVMID AND e.sVerdict = 'restored' AND e.bAccepted = 1) AS nRestored
         FROM migration_target t WHERE t.nID = ?`,
      [config.cmdApi.recoveryKind, targetId],
    );
    const t = rows[0];
    if (!t) return false;
    // 이미 끝난 것은 건드리지 않는다(R8 — 보고를 반영할 때 현재 상태를 조건에 넣는다).
    if (t.sStatus === 'completed' || t.sStatus === 'failed') return false;
    if (Number(t.nRecoveryDone) === 0 || Number(t.nRestored) === 0) return false;

    // **`dtReadyAt` 은 여기서 두 번째 뜻을 갖는다.** 표 주석은 `/report/v1/ready 수신
    // 시각` 인데, 이 흐름에서 `/ready` 는 오지 않고(복구 뒤 agent 는 register 를 부른다)
    // 대신 두 신호가 모인 시각이 들어간다. 두 값이 가리키는 사실은 같다 — **복원본이 쓸
    // 수 있게 된 시각**. 비워 두면 제품 경로로 성공한 모든 target 의
    // `ready_at`(`api/migrations.ts`)이 항상 null 이 된다.
    const [res] = await pool.execute<ResultSetHeader>(
      // **성공으로 닫을 때 낡은 실패 문구를 지운다**(2026-10-14).
      //
      // 복구 도중 들어온 `interrupt`·`fail` 이 `sError` 에 남아 있을 수 있는데, 여기까지
      // 왔으면 **그 사건은 뒤집힌 것**이다(복구 완료 + 복원본의 restored 등록이 모두
      // 도착했다는 뜻이다). 안 지우면 `completed · 100%` 인 target 에 실패 문구가 붙어
      // 화면이 "완료인데 오류" 로 보인다 — migration 72 의 target 80 이 그랬다
      // (`08:08:53.267` complete → `.292` interrupt → `08:09:26` 완료로 닫힘).
      //
      // **`report/routes.ts` 의 "덮어쓰지 않는다" 규칙과 반대 방향이 아니다.** 그 규칙은
      // *끝나지 않은* 보고가 남의 실패 문구를 지우는 것을 막는다(`markDead()` 가 적은
      // 전달 실패 같은 것). 여기는 **최종 성공을 선언하는 자리**이고, 그 시점에 남은
      // 실패 문구는 정의상 낡은 것이다.
      `UPDATE migration_target
          SET sStatus = 'completed', sPhase = 'done', nPercent = 100,
              sError = NULL,
              dtReadyAt = COALESCE(dtReadyAt, UTC_TIMESTAMP(3))
        WHERE nID = ? AND sStatus NOT IN ('completed', 'failed')`,
      [targetId],
    );
    if (res.affectedRows === 0) return false;

    log.info(
      'recovery',
      `target ${targetId}(${t.sVMID ?? '-'}) 완료 — ` +
        'recovery complete + 복원본의 restored 등록이 모두 도착했다',
      { targetId, migrationId: t.nMigrationID, vmId: t.sVMID },
    );
    await settleMigration(t.nMigrationID);
    return true;
  } catch (err) {
    log.error('recovery', `target ${targetId} 완료 처리 실패: ${(err as Error).message}`, {
      targetId,
    });
    return false;
  }
}

/**
 * **재부팅을 기다리다 상한을 넘긴 target 을 실패로 내린다.**
 *
 * `reboot_expected` 인 `complete` 는 target 을 `rebooting` 으로 두고(`report/routes.ts`)
 * **복원본의 `restored` 등록**을 기다린다. 그런데 복원된 디스크로 부팅하지 못하면 그
 * 등록이 **영영 오지 않는다** — 올라온 agent 가 register 를 부르는 것이 유일한 신호이기
 * 때문이다. 상한이 없으면 `rebooting` 이 영구 상태가 되고 migration 도 닫히지 않는다.
 *
 * 즉 이것은 `tryCloseRecovered()` 가 기다리는 두 신호에 거는 제한 시간이다.
 *
 * 주기 실행(`index.ts` 의 recovery 타이머, 60초)에서 부른다. **던지지 않는다.**
 */
export async function settleStuckReboots(): Promise<number> {
  try {
    const [rows] = await pool.query<(RowDataPacket & { nID: number; nMigrationID: number; nIdleSec: number })[]>(
      `SELECT nID, nMigrationID,
              TIMESTAMPDIFF(SECOND, dtUpdatedAt, UTC_TIMESTAMP(3)) AS nIdleSec
         FROM migration_target
        WHERE sStatus = 'rebooting'
          AND TIMESTAMPDIFF(SECOND, dtUpdatedAt, UTC_TIMESTAMP(3)) > ?`,
      [config.provision.rebootWaitSec],
    );
    for (const t of rows) {
      await pool.execute(
        // **이 문구는 아직 그대로 둔다.**
        //
        // client 가 복원본 주소 복구를 배포했다(복원본 판정이 난 기동에서만 메타데이터의
        // `mig_server`·`mig_report` 를 우선한다, b23). 그래서 「주소가 틀렸을 수 있다」가
        // 곧 낡은 안내가 된다 — **고쳐진 원인을 계속 지목하는 안내는 그 자체로 거짓말**이다.
        //
        // **그런데 「고쳤다」와 「고친 것이 그 순간에 동작한다」는 다른 주장이다.**
        // migration 77 의 신원 판정 1359 에서 `instance_uuid` 가 비교되지 못했는데, 그
        // 원인이 「복원 직후 메타데이터를 못 읽었다」라면 **주소 복구도 같은 순간 같은
        // 이유로 못 읽는다.** 그러면 이 경로는 막힌 것이 아니고, 문구를 지우는 것은
        // **실제로 일어나는 일을 가리키는 유일한 안내를 없애는 것**이 된다.
        //
        // 확정에 필요한 것은 그 VM 의 `/opt/mig/agent/log` 하나다 — 사용자가 다음 복구
        // 때 떠 주기로 했다. **그 로그가 나온 뒤에 걷는다.**
        `UPDATE migration_target SET sStatus = 'failed', sError = ? WHERE nID = ? AND sStatus = 'rebooting'`,
        [
          `복구 뒤 재부팅을 ${t.nIdleSec}초 기다렸으나 VM 이 돌아오지 않았다 ` +
            `(상한 ${config.provision.rebootWaitSec}초). agent 가 재기동하지 못했을 수 있다. ` +
            `원본과 대상이 다른 망이면 VM 은 살아 있고 주소만 틀린 경우가 있다 — ` +
            `복구가 원본의 /opt/mig/agent/agent.conf 를 덮어써서 복원본이 원본용 ` +
            `report_url 로 말을 걸면 이 상태가 된다(2026-10-15 migration 74 실측)`,
          t.nID,
        ],
      );
      log.warn(
        'recovery',
        `target ${t.nID} 재부팅 대기 시간 초과 (${t.nIdleSec}초) — 실패로 내린다`,
        { targetId: t.nID, migrationId: t.nMigrationID },
      );
      await settleMigration(t.nMigrationID);
    }
    return rows.length;
  } catch (err) {
    log.error('recovery', `재부팅 대기 정리 실패: ${(err as Error).message}`);
    return 0;
  }
}

/**
 * **모든 target 이 끝났으면 migration 을 닫는다.**
 *
 * 2026-09-29 까지 `migration.sStatus` 에 쓰이는 값은 `preparing` · `running` ·
 * `stopping` · `stopped` · `failed` 뿐이었다 — **`completed` 로 올리는 코드가 없었다.**
 * 그래서 target 이 전부 `completed` 가 되어도 migration 은 영원히 `running` 이었고,
 * 조회하는 사람에게는 **끝난 작업이 계속 도는 것으로** 보였다(실측: `completed` 0건,
 * migration 18 이 target 1/1 완료인데 `running`).
 *
 * ## 하나라도 실패하면 `failed` 다
 *
 * "N대 중 2대 성공" 을 `completed` 로 부르면 **운영자가 실패를 놓친다.** 부분 성공을
 * 따로 표현하려면 새 값(`partial`)이 필요한데 그것은 조회하는 쪽 어휘가 늘어나는 일이라
 * 별도 결정으로 남긴다.
 *
 * ## 되살리지 않는다
 *
 * `WHERE sStatus IN ('preparing','running')` 이 핵심이다. 사용자가 정지시킨
 * (`stopped`) migration 에 뒤늦게 보고가 도착해도 **다시 열지 않는다** — 정지는
 * 사람의 결정이고 지연된 보고가 그것을 뒤집으면 안 된다.
 *
 * 보고를 받는 자리마다 부른다(`/ready` · 완료 이벤트 · MQ 전달 실패). **던지지 않는다** —
 * 마무리 처리가 실패했다고 보고 자체를 5xx 로 돌려주면 agent 가 영원히 재시도한다.
 */
export async function settleMigration(migrationId: number): Promise<void> {
  try {
    const [rows] = await pool.query<(RowDataPacket & {
      total: number; done: number; failed: number;
    })[]>(
      `SELECT COUNT(*) AS total,
              SUM(sStatus IN ('completed','failed')) AS done,
              SUM(sStatus = 'failed') AS failed
         FROM migration_target WHERE nMigrationID = ?`,
      [migrationId],
    );
    const c = rows[0];
    if (!c || c.total === 0 || Number(c.done) < Number(c.total)) return;

    const status = Number(c.failed) > 0 ? 'failed' : 'completed';
    const [res] = await pool.execute<ResultSetHeader>(
      `UPDATE migration
          SET sStatus = ?, sPhase = 'done', dtEndedAt = UTC_TIMESTAMP(3)
        WHERE nID = ? AND sStatus IN ('preparing','running')`,
      [status, migrationId],
    );
    if (res.affectedRows > 0) {
      log.info(
        `migration ${migrationId}`,
        `종료 — ${status} (target ${c.total}건 중 실패 ${c.failed})`,
        { migrationId },
      );
    }
  } catch (err) {
    log.error(`migration ${migrationId}`, `마무리 처리 실패: ${(err as Error).message}`, {
      migrationId,
    });
  }
}

/**
 * 배열을 **동시 `limit` 개까지** 처리하고 **입력 순서대로** 결과를 돌려준다.
 *
 * `Promise.all(items.map(...))` 와 다르다 — 그쪽은 N 개를 한꺼번에 띄운다. 여기는 상한이
 * 있어야 한다: 한 항목이 **컨테이너 하나**를 띄우기 때문이다(`stop?cleanup=true` 의 destroy).
 *
 * **`fn` 이 던지면 전체가 거절된다.** 그래서 부르는 쪽이 항목별 `try/catch` 를 갖는다 —
 * 한 대의 실패가 다른 대를 멈추지 않아야 하고, 그것이 순차 루프였을 때의 성질이다.
 */
async function mapLimit<T, R>(
  items: readonly T[],
  limit: number,
  fn: (item: T) => Promise<R>,
): Promise<R[]> {
  const out = new Array<R>(items.length);
  let next = 0;
  const run = async (): Promise<void> => {
    for (;;) {
      const i = next++;
      if (i >= items.length) return;
      out[i] = await fn(items[i]!);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, run));
  return out;
}

/**
 * 정지 (결정 ④) — 기본은 **진행만 멈추고 VM 은 남긴다.**
 * `cleanup` 일 때만 tofu-prov destroy 까지 간다.
 *
 * VM 제거는 되돌릴 수 없고 돈이 걸려 있다. 기본값을 "지운다" 로 두면 실수 한 번에
 * VM N 대가 사라진다. 남은 VM 은 `GET /migrations/{id}/targets` 에 그대로 보인다.
 */
export async function stop(
  id: number,
  cleanup: boolean,
): Promise<{
  stopped: number;
  cleaned: number;
  cleanup_results: (provrecord.DestroyVerdict & { target_id: number; seq: number })[];
  cancelled: number;
  running: number;
}> {
  const [rows] = await pool.query<MigrationRow[]>('SELECT * FROM migration WHERE nID = ?', [id]);
  const m = rows[0];
  if (!m) throw notFound('migration_not_found');

  await pool.execute(
    `UPDATE migration SET sStatus = 'stopping' WHERE nID = ? AND sStatus IN ('preparing','running')`,
    [id],
  );
  // **이 목록은 「종결 둘의 여집합」이어야 한다 — 빠뜨리면 그 작업을 끝낼 길이 없어진다.**
  //
  // `chk_target_status` 의 여덟 값 중 `completed`·`failed` 만 종결이다. 그 둘은 **일부러
  // 건드리지 않는다** — 먼저 온 종결이 이긴다(2026-10-14, migration 72 에서 거짓 실패를
  // 막은 그 가드). 나머지 여섯이 여기 다 들어 있어야 한다.
  //
  // **`rebooting` 이 빠져 있었다 — 2026-10-17 에 실측으로 걸렸다.**
  // 빠지면 정지한 작업의 target 이 `rebooting` 에 남고,
  // `DELETE /migrations/:id` 가 `target_not_finished` 로 거부해 **그 작업을 지울 수 없다.**
  // `cleanup=true` 도 못 메운다 — 정리 경로는 `bProvPending`·`sError` 만 쓰고 `sStatus` 는
  // 끝까지 건드리지 않는다.
  //
  // **영구 교착은 아니었다**(그 판단이 한때 그렇게 전해졌다): `settleStuckReboots` 가
  // 60초마다 돌며 `rebooting` 이고 유휴가 `rebootWaitSec`(기본 600초)를 넘은 target 을
  // `failed` 로 내린다 — 그 조건에 마이그레이션 상태 필터가 없어 `stopped` 여도 걸린다.
  // 실측(2026-10-17 migration 13 / target 101): 12:52:14 정지 → 13:02:53 에 `failed`.
  // **상한 600초 + 틱 간격 최대 60초라 최대 11분**이고, 이 한 낱말이 그 창을 0 으로 만든다.
  //
  // keepalive 가 그 시계를 되살려 영구가 되는 경로도 확인했는데 없다 — keepalive 전용
  // 경로는 `migration_command.dtProgressAt` 만 갱신하고(`report/routes.ts`),
  // `migration_target.dtUpdatedAt` 은 값이 실린 보고에서만 움직인다.
  const [stopped] = await pool.execute<ResultSetHeader>(
    `UPDATE migration_target
        SET sStatus = 'failed', sError = COALESCE(sError, '사용자가 정지시켰다')
      WHERE nMigrationID = ?
        AND sStatus IN ('pending','provisioning','provisioned','registered','recovering','rebooting')`,
    [id],
  );

  // **DB 만 바꾸는 정지는 정지가 아니다.** 큐에 남은 명령을 치우고, 이미 돌고 있는
  // 프로그램에는 취소를 보낸다(아래 `haltCommands`).
  const halted = await haltCommands(id);

  let cleaned = 0;
  /**
   * target 별 정리 결과. **응답에 그대로 실린다**.
   *
   * 받는 쪽이 `cleaned` 만으로는 "정말 지워졌나" 를 알 수 없어서 **`tofu-destroy.log` 를
   * 읽고 있었다.** 그 로그는 state 디렉토리에 **누적**되어 실행을 구분하지 못해, 경로 A
   * (tofu 를 안 돌린 실행) 뒤에도 **직전 성공 기록이 남아** ✓ 로 읽혔다. `note` 는 그
   * 실행의 응답에 담겨 오므로 섞이지 않는다.
   *
   * 부수 효과가 크다 — 받는 쪽이 `/var/lib/mig/prov/<state>/logs/` 를 **아예 안 읽게 된다.**
   * 그 디렉토리는 `640`·uid 10001 이라 호스트에서 `sudo` 없이는 못 읽는다.
   *
   * **`destroyed` 는 목록으로만 쓴다** — 개수로 쓰면 틀린다(`classifyDestroy` 머리말).
   */
  const results: (provrecord.DestroyVerdict & { target_id: number; seq: number })[] = [];
  if (cleanup) {
    // **`bProvPending` 이 아니라 `sStateDir` 을 본다.**
    //
    // 위 성공 경로가 표시를 내리게 됐으므로(같은 날 결함 수정), 여기서 `bProvPending = 1`
    // 을 찾으면 **성공한 VM 은 하나도 안 걸려 사용자가 요청한 cleanup 이 조용히 아무것도
    // 하지 않는다.** 두 조건의 뜻이 다르다:
    //
    // | | 뜻 | 쓰는 곳 |
    // |---|---|---|
    // | `bProvPending = 1` | 아무도 원하지 않는 자원이 남았을 수 있다 | `reaper.ts` (자동 보상) |
    // | `sStateDir IS NOT NULL` | tofu state 가 있으니 destroy 할 수 있다 | 여기 (사용자 지시) |
    //
    // 자동 보상은 "고아만" 이어야 하고, 사용자가 명시적으로 cleanup 을 지시한 정지는
    // 성공한 VM 도 지우는 것이 맞다 — 그것이 `cleanup` 을 켠 뜻이다.
    const [pend] = await pool.query<(RowDataPacket & { nID: number; nSeq: number; sStateDir: string | null })[]>(
      // `ORDER BY nSeq` 는 병렬화 때문에 생겼다 — 응답 `cleanup_results` 의 순서가 "먼저
      // 끝난 순서" 가 되면 호출자가 읽을 수 없다. **seq 순서로 고정한다.**
      'SELECT nID, nSeq, sStateDir FROM migration_target WHERE nMigrationID = ? AND sStateDir IS NOT NULL ORDER BY nSeq',
      [id],
    );
    // **동시에 돌린다**.
    //
    // 순차였을 때 destroy 한 건이 24~33초이고 **대상 수에 비례해 길어졌다.** 2026-10-14 에
    // target 3대 정리가 **84.2초**(33+24+24) 걸려 `control.sh` 의 60초 타임아웃에 걸렸고,
    // **VM 셋은 실제로 다 지워졌는데 호출자에게는 "정리 실패" 로 보였다.** 같은 함정이
    // 이 파일의 `POST /migrations` 머리말에 이미 적혀 있었다 — 생성은 비동기로 바꿔
    // 피했고 정리는 동기로 남아 그대로 터졌다.
    //
    // **destroy 끼리 겹치는 것은 안전하다**: state 디렉토리가 target 마다 다르고 컨테이너
    // 이름도 `prov-<req>-<seq>` 로 갈린다. 겹치면 위험한 것은 **같은 state 에 대한
    // create/destroy** 이고(exit 137), 그 조합은 이 경로에서 생기지 않는다.
    //
    // **이것은 타임아웃 면역이 아니다** — `N / 동시수` 파동이 되므로 20대면 다시 넘긴다.
    // 근본 해결(정리 자체를 비동기로)은 따로 계획으로 있다.
    const settled = await mapLimit(pend, config.provision.destroyConcurrency, async (t) => {
      if (!t.sStateDir) return null;
      const stateDir = t.sStateDir;
      const destroyStartedAt = new Date();
      // create 와 같은 이유로 destroy 도 뜨는 순간 행을 남긴다 — destroy 가 오래 걸릴 때
      // "지우는 중" 이 보여야 한다.
      let destroyRunId: number | null = null;
      try {
        const destroyResult = await provisioner.launch({
          request: m.sRequestID,
          seq: t.nSeq,
          op: 'destroy',
          cloudType: 'openstack',
          onLaunched: async ({ containerName, at }) => {
            destroyRunId = await provrecord.beginRun({
              requestId: m.sRequestID,
              seq: t.nSeq,
              op: 'destroy',
              initiatedBy: 'user',
              cloudAuthId: m.nCloudAuthID ?? undefined,
              stateDir: t.sStateDir as string,
              containerName,
              startedAt: at,
            });
          },
          token: 'destroy-needs-no-token',
          // destroy 는 둘 다 안 보지만 계약상 자리를 채운다.
          mqUrl: config.provision.mqUrl,
          reportUrl: config.provision.reportUrl,
          stateDir: t.sStateDir,
          // **만들 때 쓴 자격증명으로 지운다** — reaper 와 같은 이유(2026-09-29).
          cloudAuthId: m.nCloudAuthID ?? undefined,
        });
        if (destroyResult.launched) {
          await provrecord.record({
            requestId: m.sRequestID,
            seq: t.nSeq,
            op: 'destroy',
            initiatedBy: 'user',
            targetId: t.nID,
            cloudAuthId: m.nCloudAuthID ?? undefined,
            stateDir: t.sStateDir,
            result: destroyResult,
            startedAt: destroyStartedAt,
            finishedAt: new Date(),
            runId: destroyRunId,
          });
        }
        // reaper 와 같은 이유로 **종료 코드를 본다**(2026-09-29). 실패했는데 마커를
        // 내리면 자원이 남은 채 `/orphans` 에서 사라진다.
        if (destroyResult.exitCode !== 0) {
          await pool.execute('UPDATE migration_target SET sError = ? WHERE nID = ?', [
            `보상 실패: ${destroyResult.detail}`.slice(0, 512),
            t.nID,
          ]);
          return null;
        }

        // **종료 0 도 "지웠다" 가 아니다** (2026-10-13). `reaper` 와 **같은 구멍이 이쪽에도
        // 있었다** — 실제로 이 경로로 났다: `--cleanup 62` 를 돌렸을 때
        // `cleaned=1` 이 돌아왔지만 그 실행(`vm_prov_run 81`, 0.8초)은 tofu 를 돌리지
        // 않았고 아무것도 지우지 않았다. 판정과 근거는 `provrecord.classifyDestroy` 에 있다.
        const verdict = await provrecord.classifyDestroy(destroyResult, stateDir);
        // 순차 때는 여기서 바로 `results.push` 했다. 병렬이 된 뒤로는 **돌려주고 모아서
        // seq 순으로 넣는다** — 끝나는 순서가 seq 순서가 아니기 때문이다.
        const row = { target_id: t.nID, seq: t.nSeq, ...verdict };
        if (!verdict.reclaimed) {
          await pool.execute('UPDATE migration_target SET sError = ? WHERE nID = ?', [
            `정리 확인 불가: ${verdict.why ?? '사유 미기록'}`.slice(0, 512),
            t.nID,
          ]);
          log.warn(
            `migration ${id}`,
            `target ${t.nID} 정리가 아무것도 지우지 않았다 — 마커를 그대로 둔다: ` +
              (verdict.why ?? ''),
            { migrationId: id, targetId: t.nID },
          );
          return row;
        }
        await pool.execute('UPDATE migration_target SET bProvPending = 0 WHERE nID = ?', [t.nID]);
        cleaned++;
        return row;
      } catch (err) {
        // 보상에 실패하면 bProvPending 을 **그대로 둔다** — 그것이 "아직 지울 것이
        // 남아 있다" 는 유일한 표시다. 끄면 과금되는 VM 이 기록에서 사라진다.
        await pool.execute('UPDATE migration_target SET sError = ? WHERE nID = ?', [
          `보상 실패: ${(err as Error).message}`.slice(0, 512),
          t.nID,
        ]);
        return null;
      }
    });
    for (const row of settled) if (row) results.push(row);
  }

  // **끝난 것은 덮지 않는다** (2026-10-12).
  //
  // 이 `UPDATE` 에 조건이 없어서 **완주 기록을 네 번 잃었다.** `settleMigration` 이
  // `completed` 를 썼는데(그 함수의 로그는 `affectedRows > 0` 일 때만 찍히므로 그 줄이
  // 있다는 것이 쓰였다는 증거다) 나중에 정리를 걸자 `stopped` 로 덮였다 — DB 에 보관된
  // api 로그 사본에서 확인했다:
  //
  //     [migration 56] 종료 — completed (target 1건 중 실패 0)   → 지금 stopped
  //     [migration 57] 종료 — completed … 2026-10-06 06:33:24    → 지금 stopped
  //     [migration 58] 종료 — completed … 2026-10-06 06:55:08    → 지금 stopped
  //     [migration 61] 종료 — completed … 2026-10-12 05:52:44    → 지금 stopped
  //     [migration 62] 종료 — completed … 2026-10-12 07:27:57    → 아직 completed
  //
  // 62 만 남은 이유는 정리를 **보류했기** 때문이다. 즉 가설이 아니라 대조군이다.
  //
  // `dtEndedAt` 도 같이 밀렸다. migration 58 은 10-06 06:54:52 에 마지막 명령이 끝났는데
  // `dtEndedAt` 이 **10-12 06:16:40**(=그 VM 을 지운 `vm_prov_run 67·68` 의 시각)으로
  // 적혀 있었다 — **143시간**. `sPhase='done'` 인 17건 전부 정지가 작업보다 나중이었고
  // (최소 70초) 그래서 "정지가 먼저 와서 가드가 정당하게 거절한 것" 은 아니다(실측).
  //
  // ## 정리는 자원 회수이고 결과 기록이 아니다
  //
  // 그 둘이 한 칼럼을 쓰고 있던 것이 원인이다. **정리했다는 사실은 다른 곳에 남는다** —
  // `migration_target.bProvPending`·`sStateDir` 과 `vm_prov_run` 의 destroy 행이 그것이다.
  // 그래서 `migration.sStatus` 에 정리 여부를 싣지 않는다. 호출자는 같은 응답에 실려 가는
  // `view()` 의 `status` 로 결과 기록이 그대로인지 바로 본다.
  //
  // 조건은 `settleMigration`(`:815`)·위의 `stopping` 전환(`:845`)과 **같은 모양**이다.
  // 그쪽은 "지연 보고가 사람의 정지를 되살리지 않는다" 를 지키고 여기는 그 반대 방향을
  // 지킨다. 한쪽만 있으면 비대칭이고, 비대칭인 동안 잃은 것이 위 네 건이다.
  await pool.execute(
    `UPDATE migration SET sStatus = 'stopped', dtEndedAt = UTC_TIMESTAMP(3)
      WHERE nID = ? AND sStatus IN ('preparing','running','stopping')`,
    [id],
  );
  // `cleanup` 을 안 켰으면 `results` 는 빈 배열이다 — 키를 아예 빼지 않는 이유는 받는
  // 쪽이 "없다" 와 "0건" 을 구별할 필요가 없고, 빈 배열이 항상 와야 코드가 단순하다.
  return { stopped: stopped.affectedRows, cleaned, cleanup_results: results, ...halted };
}

/**
 * **정지의 나머지 절반 — 명령을 실제로 멈춘다.**
 *
 * 2026-10-12 까지 `stop()` 은 `migration`·`migration_target` 의 상태만 바꿨다. 그래서
 * **MQ 큐에 남은 명령이 재부팅 뒤 전달돼 작업이 되살아났다** — 실측: `migration 60` 을
 * `stop?cleanup=true` 로 정지시켰는데(`stopped:1 cleaned:1`) 큐에 남은 명령이 전달돼
 * `01:28:12` 에 **백업이 새로 시작**됐다. 그 재배달은 `MAX_DELIVERIES = 10` 까지 돈다.
 *
 * 멈춰야 하는 것이 **둘이고 길이 다르다:**
 *
 * | 상태 | 길 | 누가 |
 * |---|---|---|
 * | 아직 전달 안 됨 | `POST /commands/{id}/cancel` (MQ) | 여기 |
 * | VM 이 집어가 돌고 있음 | `backup.cancel` 명령 발행 | 여기 (agent 가 실행) |
 *
 * **둘 중 하나만 하면 안 된다.** MQ 취소만 하면 돌고 있는 프로그램이 끝까지 돌고,
 * `backup.cancel` 만 하면 **하나를 멈추면 큐의 다음 것이 들어온다.**
 *
 * **던지지 않는다.** 취소에 실패해도 `stop` 은 성공해야 한다 — 상태를 내리는 것이 본래
 * 일이고, 취소는 그 위에 얹는 것이다. 실패는 로그에 남긴다.
 */
async function haltCommands(migrationId: number): Promise<{ cancelled: number; running: number }> {
  let cancelled = 0;
  let running = 0;
  try {
    // 아직 끝나지 않은 명령만. `sRunStatus` 가 종료 상태면 멈출 것이 없다.
    const [rows] = await pool.query<
      (RowDataPacket & {
        nCommandID: number | null;
        nTargetID: number | null;
        sVMID: string | null;
        sKind: string;
        sRequestID: string;
        tPayload: string | null;
        sRunStatus: string | null;
      })[]
    >(
      `SELECT nCommandID, nTargetID, sVMID, sKind, sRequestID, tPayload, sRunStatus
         FROM migration_command
        WHERE nMigrationID = ?
          AND nCommandID IS NOT NULL
          AND sKind <> ?
          AND (sRunStatus IS NULL OR sRunStatus NOT IN ('complete', 'completed', 'done', 'fail', 'failed', 'interrupt'))
        ORDER BY nID`,
      // **취소 명령 자신은 제외한다.** 없으면 `stop` 을 두 번 부를 때 두 번째 호출이
      // 첫 번째가 보낸 `backup.cancel` 을 **큐에서 빼 버린다** — 멈추려고 보낸 것을
      // 멈추는 셈이고, 그러면 프로그램은 끝까지 돈다. `stop` 은 멱등해야 하므로
      // (사용자가 두 번 누르는 것이 정상이다) 이 줄이 필요하다.
      [migrationId, config.cmdApi.backupCancelKind],
    );

    for (const c of rows) {
      // **둘은 독립이다 — 하나로 묶으면 둘 다 못 한다** (2026-10-12 실측으로 고쳤다).
      //
      // | | 하는 일 | 판정 근거 |
      // |---|---|---|
      // | MQ `cancel` | **재배달을 막는다**(큐에서 빼고 dead-letter) | MQ 의 응답 |
      // | `backup.cancel` | **도는 프로그램을 멈춘다** | 우리 `sRunStatus` |
      //
      // 전에는 `cancel()` 이 `acked`(409)일 때만 프로그램 취소를 보냈다. **그 분기는 긴
      // 작업에서 구조적으로 도달하지 않는다** — agent 는 **프로그램이 끝나야 ack** 하므로
      // 백업이 도는 동안 MQ 는 그 명령을 `delivered`·미ack 으로 보고, 미ack 명령의 취소는
      // 성공한다(409 가 아니다). 그래서 `cancelled` 로 세고 `continue` 했고 **프로그램에는
      // 아무것도 안 갔다.**
      //
      // 실측(migration 63, 2026-10-12 07:54): 백업 48% 에서 정지를 걸었더니
      // `{stopped:1, cancelled:1, running:0}` 이 돌아왔는데 **백업은 67% 까지 계속 올라갔고**
      // `backup.cancel` 은 한 건도 발행되지 않았다. MQ 행이 그 이유를 말한다 —
      // `vm_command 124`: `dtDeliveredAt=07:51:46`, **`dtAckedAt=NULL`**,
      // `dtDeadAt=07:54:38`, `sDeadReason='cancelled'`.
      //
      // **그래서 판정을 MQ 가 아니라 우리 기록으로 한다.** `sRunStatus='start'` 는 agent 가
      // "프로그램을 시작했다" 고 **직접 보고한** 사실이다(`commands.recordRun`). 그 칼럼이
      // 존재하는 이유가 바로 *"MQ 의 '전달됨' 이 '일을 끝냈다' 가 아니다"* 였다
      // (`0006` 마이그레이션 머리말) — 같은 구분이 취소에도 필요했다.
      const started = c.sRunStatus === 'start' || c.sRunStatus === 'progress';
      const outcome = await commands.cancel(c.nCommandID!);

      if (outcome === 'cancelled' || outcome === 'already_dead') cancelled++;
      else if (outcome === 'not_found') {
        log.info(`migration ${migrationId}`, `command_id=${c.nCommandID} 는 MQ 에 없다 — 이미 치워졌다`, {
          migrationId,
          commandId: c.nCommandID,
        });
      } else {
        // `acked` — VM 이 집어가 **ack 까지 했다.** 큐에서 뺄 것이 없다.
        log.warn(
          `migration ${migrationId}`,
          `command_id=${c.nCommandID}(${c.sKind}) 는 이미 VM 이 집어가 ack 했다 — 큐에서 뺄 것이 없다`,
          { migrationId, commandId: c.nCommandID, targetId: c.nTargetID, vmId: c.sVMID },
        );
      }

      // **MQ 결과와 무관하게, 프로그램이 시작됐다면 취소를 보낸다.**
      //
      // `running` 은 이제 "큐 상태" 가 아니라 **"프로그램이 돌고 있어 취소를 보냈다"** 를
      // 센다. 그 뜻이 호출자에게 더 쓸모 있다 — `running > 0` 이면 **정지가 아직 끝나지
      // 않았고** 취소가 VM 에 닿기를 기다려야 한다(agent 의 감시 주기 10초 + 벤더 1~2초).
      if (started) {
        running++;
        log.warn(
          `migration ${migrationId}`,
          `command_id=${c.nCommandID}(${c.sKind}) 의 프로그램이 돌고 있다(sRunStatus=${c.sRunStatus}) — ` +
            'target 은 failed 로 내리지만 프로그램은 취소가 닿아야 멈춘다',
          { migrationId, commandId: c.nCommandID, targetId: c.nTargetID, vmId: c.sVMID },
        );
        await requestProgramCancel(migrationId, c);
      }
    }
  } catch (err) {
    log.error(`migration ${migrationId}`, `명령 정지 실패: ${(err as Error).message}`, { migrationId });
  }
  return { cancelled, running };
}

/**
 * 돌고 있는 백업에 **`backup.cancel`** 을 보낸다. 벤더의 `backup cancel job <name>` 이다.
 *
 * `job_name` 은 **우리가 발행할 때 넣은 payload 에 이미 있다**(`tPayload` 의
 * `info[0].job_name`). 진행률 보고를 기다릴 필요가 없고 — 보고 전에 정지시켜도 비어 있지
 * 않다 — MQ 에 묻지 않아도 된다. `migration_progress_log.sJobName` 은 같은 값의 더 먼
 * 사본이다.
 *
 * `target_command_id` 를 함께 싣는다. 없으면 agent 가 **같은 `request` 의 명령 전부**로
 * 짝을 짓는데, 그러면 같은 마이그레이션의 다른 명령에도 걸린다.
 *
 * **백업이 아닌 명령에는 보내지 않는다.** 복구·준비 단계에는 벤더 취소가 없다 — 그쪽은
 * MQ 취소가 닿지 못하면 끝까지 돈다. 그 사실을 로그에 남긴다.
 */
async function requestProgramCancel(
  migrationId: number,
  c: { nCommandID: number | null; nTargetID: number | null; sVMID: string | null; sKind: string; sRequestID: string; tPayload: string | null },
): Promise<void> {
  if (c.sKind !== config.cmdApi.backupKind) {
    log.warn(
      `migration ${migrationId}`,
      `${c.sKind} 는 벤더 취소가 없다 — command_id=${c.nCommandID} 의 프로그램은 끝까지 돈다`,
      { migrationId, commandId: c.nCommandID, targetId: c.nTargetID },
    );
    return;
  }
  if (!c.sVMID) return;

  let jobName: string | null = null;
  try {
    jobName = jobNameOf(JSON.parse(c.tPayload ?? '{}') as Record<string, unknown>);
  } catch {
    jobName = null;
  }
  if (jobName === null) {
    log.warn(
      `migration ${migrationId}`,
      `command_id=${c.nCommandID} 의 payload 에 job_name 이 없어 backup.cancel 을 보내지 못한다`,
      { migrationId, commandId: c.nCommandID, vmId: c.sVMID },
    );
    return;
  }

  try {
    const r = await commands.enqueue({
      migrationId,
      targetId: c.nTargetID,
      requestId: c.sRequestID,
      vmId: c.sVMID,
      kind: config.cmdApi.backupCancelKind,
      payload: { args: [jobName], target_command_id: c.nCommandID },
    });
    log.info(
      `migration ${migrationId}`,
      `backup.cancel 발행 job_name=${jobName} target_command_id=${c.nCommandID} ` +
        `command_id=${r.commandId}${r.reused ? ' (이미 보낸 것)' : ''}`,
      { migrationId, commandId: c.nCommandID, targetId: c.nTargetID, vmId: c.sVMID },
    );
  } catch (err) {
    log.error(
      `migration ${migrationId}`,
      `backup.cancel 발행 실패 (command_id=${c.nCommandID}): ${(err as Error).message}`,
      { migrationId, commandId: c.nCommandID, vmId: c.sVMID },
    );
  }
}

/** 재개 (결정 ⑤) — 실패한 target 만 다시 돌린다. */
export async function retry(id: number): Promise<{ retried: number }> {
  const [rows] = await pool.query<MigrationRow[]>('SELECT * FROM migration WHERE nID = ?', [id]);
  const m = rows[0];
  if (!m) throw notFound('migration_not_found');
  if (m.sStatus === 'running' || m.sStatus === 'preparing') {
    throw unprocessable('migration_still_running', '진행 중인 것은 재개할 수 없다');
  }

  const [failed] = await pool.query<(RowDataPacket & { nID: number })[]>(
    "SELECT nID FROM migration_target WHERE nMigrationID = ? AND sStatus = 'failed'",
    [id],
  );
  if (failed.length === 0) throw unprocessable('nothing_to_retry', '실패한 target 이 없다');

  await pool.execute(
    "UPDATE migration_target SET sStatus = 'pending', sError = NULL, nPercent = 0 WHERE nMigrationID = ? AND sStatus = 'failed'",
    [id],
  );
  await pool.execute(
    "UPDATE migration SET sStatus = 'running', sError = NULL, dtEndedAt = NULL WHERE nID = ?",
    [id],
  );

  const raw = JSON.parse((await loadRequest(id)) ?? '{}');
  // backup 은 다시 보내지 않는다 — `migration_command` 의 UNIQUE `(request, vm, kind)`
  // 가 막기도 하지만, 애초에 재개는 **실패한 target** 을 다시 돌리는 것이지 원본
  // 백업을 다시 뜨는 것이 아니다.
  await provisionTargets(id, m.sRequestID, {
    idempotencyKey: m.sIdempotencyKey,
    sourceVmId: m.sSourceVMID ?? '',
    platformId: raw.platform_id ?? 0,
    targets: Array.isArray(raw.targets) ? raw.targets : [],
    backupSpec: {},
    createdBy: null,
    raw,
  });
  return { retried: failed.length };
}

async function loadRequest(id: number): Promise<string | null> {
  const [rows] = await pool.query<(RowDataPacket & { tRequest: string | null })[]>(
    'SELECT tRequest FROM migration WHERE nID = ?',
    [id],
  );
  return rows[0]?.tRequest ?? null;
}

export { KINDS };
