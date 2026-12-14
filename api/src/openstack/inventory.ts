import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { badRequest, notFound } from '../errors.js';
import * as client from './client.js';
import { KINDS, type Kind } from './client.js';
import { listSyncable, loadForUse, type OpenstackCredential } from './credentials.js';

/**
 * image · flavor · network UUID 캐시.
 *
 * **왜 캐시가 있나**: 프로비저닝 템플릿은 자원을 UUID 로만 받는다. tofu 안에서 이름으로
 * 조회(data source)하지 않는 이유는, `tofu destroy` 가 삭제 전 refresh 때 그 조회를 같이
 * 돌려서 이미지가 은퇴하면 **VM 을 지우지도 못하기** 때문이다. 조회를 여기로 빼면 그 문제가
 * 사라지고, 사용자는 UUID 대신 이름을 고를 수 있다(`/policies/*` 가 이 표를 읽는다).
 *
 * **2단 구조**
 *   1단 `syncAll()`  — 하루 한 번 전부 다시 읽는다. 화면이 보여 줄 목록.
 *   2단 `resolve()`  — 프로비저닝 **직전에** 쓸 UUID 하나만 확인한다.
 *
 * 1단만으로는 구멍이 둘이다. 오늘 만든 flavor 를 내일까지 못 쓰고, 어제 캐시한 이미지가 그
 * 사이 삭제됐다면 apply 가 이해하기 어려운 에러로 죽는다. 2단은 그 두 경우를 컨테이너를
 * 띄우기 전에 잡는다.
 */

export interface SyncReport {
  credentialId: number;
  startedAt: string;
  finishedAt: string;
  /** 종류별로 몇 건을 보았는지 */
  seen: Partial<Record<Kind, number>>;
  /** 이번에 안 보여서 내린 건수 */
  retired: number;
  /** 종류별 실패 사유. 일부가 실패해도 나머지 종류는 반영된다. */
  failures: Partial<Record<Kind, string>>;
}

export interface Resolved {
  kind: Kind;
  uuid: string;
  name: string | null;
  /** 캐시가 낡아 방금 다시 읽었는지 */
  refreshed: boolean;
}

interface InventoryRow extends RowDataPacket {
  sUUID: string;
  sName: string | null;
  sAttributes: string | null;
  nAvailable: number;
  sSyncedAt: Date;
}

/**
 * 인스턴스가 여러 개 떠도 전체 동기화는 한 번만 돈다.
 * 못 잡으면 다른 인스턴스가 이미 돌고 있다는 뜻이므로 **조용히 건너뛴다** — 실패가 아니다.
 */
const LOCK_NAME = 'zdm:osinv:sync';
const LOCK_WAIT_SEC = 0;

// -- 1단: 전체 동기화 --------------------------------------------------------

export async function syncAll(): Promise<SyncReport[]> {
  const credentials = await listSyncable();
  if (credentials.length === 0) return [];

  const reports: SyncReport[] = [];
  for (const credential of credentials) {
    try {
      reports.push(await syncOne(credential));
    } catch (err) {
      // 자격증명 하나가 통째로 실패해도(인증 만료 · 주소 불통) 나머지 사이트는 갱신되어야
      // 한다. 여기서 던지면 첫 실패에서 멈춰 멀쩡한 사이트의 캐시까지 하루 더 낡는다.
      log.error('openstack', `자격증명 ${credential.id} 동기화 실패: ${(err as Error).message}`);
    }
  }
  return reports;
}

export async function syncOne(credential: OpenstackCredential): Promise<SyncReport> {
  const startedAt = new Date();
  const report: SyncReport = {
    credentialId: credential.id,
    startedAt: startedAt.toISOString(),
    finishedAt: startedAt.toISOString(),
    seen: {},
    retired: 0,
    failures: {},
  };

  // 인증은 한 번만. 토큰 하나로 모든 종류를 읽는다.
  const session = await client.authenticate(credential);

  for (const kind of KINDS) {
    try {
      const { seen, retired } = await syncKind(credential, session, kind);
      report.seen[kind] = seen;
      report.retired += retired;
    } catch (err) {
      // 종류 하나가 실패해도 나머지는 반영한다. Cinder 가 잠깐 죽었다고 볼륨 타입이 전부
      // 사라지면 그날 프로비저닝이 전부 막힌다.
      report.failures[kind] = (err as Error).message;
      log.error(
        'openstack',
        `자격증명 ${credential.id} 의 '${kind}' 건너뜀: ${(err as Error).message}`,
      );
    }
  }

  report.finishedAt = new Date().toISOString();
  return report;
}

async function syncKind(
  credential: OpenstackCredential,
  session: client.Session,
  kind: Kind,
): Promise<{ seen: number; retired: number }> {
  const items = await client.list(session, kind);

  // 이번 턴의 기준 시각을 **DB 시계**에서 받는다. 이 값 하나가 모든 행의 sSyncedAt 이 되고
  // 은퇴 판정 기준도 된다. 앱 시계를 쓰면 DB 와 몇 초만 어긋나도 대소 비교가 뒤집혀,
  // 방금 본 항목이 은퇴하거나 사라진 항목이 살아남는다.
  const [nowRows] = await pool.query<RowDataPacket[]>('SELECT UTC_TIMESTAMP(3) AS syncedAt');
  const syncedAt = nowRows[0]!.syncedAt as Date;

  const conn = await pool.getConnection();
  let retired = 0;
  try {
    await conn.beginTransaction();

    for (const it of items) {
      // sSyncedAt 을 UPDATE 쪽에도 반드시 넣는다. 첫 동기화 이후는 대부분 갱신 경로라,
      // 빠뜨리면 다음 턴에 "안 보인 것" 으로 판정돼 **캐시 전체가 은퇴한다.**
      await conn.execute<ResultSetHeader>(
        `INSERT INTO cloud_inventory_openstack
           (nCloudAuthID, sKind, sUUID, sName, sAttributes, nAvailable, sSyncedAt)
         VALUES (?, ?, ?, ?, ?, 1, ?)
         ON DUPLICATE KEY UPDATE
           sName = VALUES(sName),
           sAttributes = VALUES(sAttributes),
           nAvailable = 1,
           sSyncedAt = VALUES(sSyncedAt)`,
        [credential.id, kind, it.uuid, it.name, JSON.stringify(it.attributes ?? {}), syncedAt],
      );
    }

    // 빈 목록으로는 은퇴시키지 않는다. 진짜로 하나도 없는 것과 조회가 빈 응답을 준 것을
    // 구분할 수 없어서다 — 후자에서 전부 내리면 그날 프로비저닝이 막힌다.
    if (items.length > 0) {
      const [res] = await conn.execute<ResultSetHeader>(
        `UPDATE cloud_inventory_openstack
            SET nAvailable = 0
          WHERE nCloudAuthID = ? AND sKind = ? AND nAvailable = 1 AND sSyncedAt < ?`,
        [credential.id, kind, syncedAt],
      );
      retired = res.affectedRows;
    }

    await conn.commit();
  } catch (err) {
    await conn.rollback();
    throw err;
  } finally {
    conn.release();
  }

  return { seen: items.length, retired };
}

// -- 2단: 프로비저닝 직전 확인 ------------------------------------------------

/**
 * 참조 하나를 확인한다. 성공하면 프로비저닝이 그대로 써도 되는 UUID 다.
 * 못 찾으면 404 로 끝낸다 — **컨테이너를 띄우지 않는다.** 잘못된 UUID 로 apply 를 돌려 봐야
 * 실패는 똑같고 원인만 흐려진다.
 */
export async function resolve(credentialId: number, kind: Kind, uuid: string): Promise<Resolved> {
  const cached = await findOne(credentialId, kind, uuid);
  if (cached && cached.nAvailable === 1) {
    return { kind, uuid, name: cached.sName, refreshed: false };
  }

  // 캐시에 없거나 은퇴 상태다. 낡은 것인지 정말 사라진 것인지는 물어봐야 안다.
  const credential = await loadForUse(credentialId);
  if (!credential) throw notFound('cloud_credential_not_found');
  const report = await syncOne(credential);
  const failure = report.failures[kind];
  if (failure) {
    throw new Error(`프로비저닝 전 ${kind} 재확인 실패: ${failure}`);
  }

  const fresh = await findOne(credentialId, kind, uuid);
  if (fresh && fresh.nAvailable === 1) {
    return { kind, uuid, name: fresh.sName, refreshed: true };
  }

  throw notFound('openstack_resource_not_found');
}

/** 여러 개를 한 번에. 하나라도 없으면 전체 실패 — 반쯤 맞는 사양으로 VM 을 만들 이유가 없다. */
export async function resolveAll(
  credentialId: number,
  references: Array<{ kind: Kind; uuid: string }>,
): Promise<Resolved[]> {
  const out: Resolved[] = [];
  for (const ref of references) {
    out.push(await resolve(credentialId, ref.kind, ref.uuid));
  }
  return out;
}

// -- 조회 (`/policies/*` 가 쓸 것) -------------------------------------------

/** 종류별 목록. 기본은 지금 쓸 수 있는 것만. */
export async function listCached(
  credentialId: number,
  kind: Kind,
  includeRetired = false,
): Promise<InventoryRow[]> {
  const [rows] = await pool.query<InventoryRow[]>(
    `SELECT sUUID, sName, sAttributes, nAvailable, sSyncedAt
       FROM cloud_inventory_openstack
      WHERE nCloudAuthID = ? AND sKind = ?${includeRetired ? '' : ' AND nAvailable = 1'}
      ORDER BY sName`,
    [credentialId, kind],
  );
  return rows;
}

/**
 * 은퇴한 행도 돌려준다 — 호출자가 "없음" 과 "은퇴함" 을 구분해야 한다.
 *
 * **UUID 로도 이름으로도 찾는다.** 2026-09-29 까지 `sUUID` 로만 찾았는데, 정책 검사의
 * 오류 메시지는 *"UUID 또는 이름이어야 한다"* 였고 설계 취지도 **사용자가 UUID 대신
 * 이름을 고르는 것**이다(카탈로그를 두는 이유). 이름을 주면 404 가 나서 요청이 시작조차
 * 못 했다.
 *
 * **이름이 여럿에 걸리면 고르지 않고 거절한다.** OpenStack 의 이미지 이름은 유일하지
 * 않다(`api/tofu-prov/OPENSTACK/docs/고려사항.ini` 가 그래서 UUID 조회가 필요하다고
 * 적어 두었다). 조용히 하나를 고르면 **어느 이미지로 VM 이 만들어졌는지 아무도 모른다** —
 * 신원 역조회에서 "둘 이상이면 거절" 과 같은 이유다.
 */
async function findOne(
  credentialId: number,
  kind: Kind,
  ref: string,
): Promise<InventoryRow | undefined> {
  const [rows] = await pool.query<InventoryRow[]>(
    `SELECT sUUID, sName, sAttributes, nAvailable, sSyncedAt
       FROM cloud_inventory_openstack
      WHERE nCloudAuthID = ? AND sKind = ? AND (sUUID = ? OR sName = ?)`,
    [credentialId, kind, ref, ref],
  );
  if (rows.length <= 1) return rows[0];

  // UUID 로 정확히 맞은 것이 있으면 그것이 답이다 — UUID 는 유일하다.
  const exact = rows.find((r) => r.sUUID === ref);
  if (exact) return exact;

  throw badRequest(
    'ambiguous_reference',
    `${kind} '${ref}' 이 ${rows.length}개에 걸린다 — 이름이 겹친다. UUID 로 지정하라 ` +
      `(${rows.map((r) => r.sUUID).slice(0, 3).join(', ')}…)`,
  );
}

// -- 정기 실행 ---------------------------------------------------------------

/**
 * 타이머가 부르는 진입점. 잠금을 못 잡으면 다른 인스턴스가 돌고 있다는 뜻이라 건너뛴다.
 * `report_dedup` 청소와 달리 잠금을 쓰는 이유는, 중복 실행이 DB 만 건드리는 게 아니라
 * OpenStack API 를 두 배로 두드리기 때문이다.
 */
export async function syncAllLocked(): Promise<void> {
  const conn = await pool.getConnection();
  try {
    const [got] = await conn.query<RowDataPacket[]>('SELECT GET_LOCK(?, ?) AS ok', [
      LOCK_NAME,
      LOCK_WAIT_SEC,
    ]);
    if (got[0]?.ok !== 1) return;
    try {
      const reports = await syncAll();
      for (const r of reports) {
        const failed = Object.keys(r.failures);
        log.info(
          'openstack',
          `자격증명 ${r.credentialId} 동기화: ` +
            `${Object.values(r.seen).reduce((a, b) => a + b, 0)}건 확인, ${r.retired}건 은퇴` +
            (failed.length ? `, 실패 ${failed.join('·')}` : ''),
        );
      }
    } finally {
      await conn.query('SELECT RELEASE_LOCK(?)', [LOCK_NAME]);
    }
  } finally {
    conn.release();
  }
}
