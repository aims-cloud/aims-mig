import { Router, type Request, type Response, type NextFunction } from 'express';
import { KINDS, type Kind } from '../openstack/client.js';
import * as inventory from '../openstack/inventory.js';
import { listSyncable } from '../openstack/credentials.js';
import { badRequest, notFound } from '../errors.js';
import { requireRole } from './auth.js';

/**
 * 정책 카탈로그 — "우리가 지정한 것만 쓸 수 있게 강제" 의 조회 쪽.
 *
 * **자동 추론용이 아니다.** 사용자가 적어 둔 현장 제약이 근거다 —
 * *"openstack 은 설치에 따라 모든게 천차만별로 다름. 고로 대부분의 정보는 사용자가
 * 입력하는것으로 사용"*, 그리고 이미지는 *"uuid 로 구분 >> 사용자 입장에서 uuid 조회
 * 필요"* (`api/tofu-prov/OPENSTACK/docs/고려사항.ini`). 즉 이 엔드포인트는 **사람이
 * UUID 를 골라 넣기 위한 목록**이다.
 *
 * 값은 `cloud_inventory_openstack` 캐시에서 읽는다(하루 1회 동기화, 15-prov-schema.sql).
 * 캐시를 읽기만 하므로 OpenStack 을 두드리지 않는다 — 화면이 목록을 자주 열어도 안전하다.
 *
 * **카탈로그를 보여 주는 것과 값을 강제하는 것은 별개다.** 목록을 안 보고 바로
 * `POST /migrations` 하는 호출자가 있으므로, 강제는 거기서 `inventory.resolveAll()` 로
 * 한 번 더 한다.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

export const policyRoutes = Router();

/** 프로비저닝 대상이 될 수 있는 곳. 지금은 등록된 OpenStack 자격증명이 곧 목록이다. */
policyRoutes.get(
  '/platforms',
  requireRole('readonly'),
  wrap(async (_req, res) => {
    const creds = await listSyncable();
    res.json({
      items: creds.map((c) => ({
        id: c.id,
        name: c.displayName,
        type: 'openstack',
        auth_url: c.authUrl,
        region: c.region,
        interface: c.osInterface,
        // 비밀은 절대 내보내지 않는다 — appCredentialSecret 은 여기 없다(설계서 §3.2).
        expires_at: c.expiresAt,
      })),
    });
  }),
);

/**
 * `GET /policies/{종류}?platform=<자격증명 id>`
 *
 * 종류는 인벤토리가 캐시하는 것과 같다 — image · flavor · network · security_group ·
 * volume_type · availability_zone · floating_ip_pool.
 */
policyRoutes.get(
  '/policies/:kind',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const kind = req.params.kind as Kind;
    if (!(KINDS as readonly string[]).includes(kind)) {
      throw notFound('unknown_policy_kind');
    }
    const platform = Number(req.query.platform);
    if (!Number.isSafeInteger(platform) || platform <= 0) {
      throw badRequest('invalid_query', 'platform 은 /platforms 의 id 여야 한다');
    }
    // 은퇴한 항목도 볼 수 있게 한다 — "없음" 과 "예전엔 있었는데 사라짐" 은 다른 사실이고,
    // 옛 사양으로 만들어진 VM 을 설명할 때 필요하다.
    const includeRetired = req.query.include_retired === 'true';
    const rows = await inventory.listCached(platform, kind, includeRetired);
    res.json({
      platform,
      kind,
      items: rows.map((r) => ({
        uuid: r.sUUID,
        name: r.sName,
        available: r.nAvailable === 1,
        synced_at: r.sSyncedAt,
        attributes: parse(r.sAttributes),
      })),
    });
  }),
);

/** 캐시에 든 JSON 이 깨져 있어도 목록 전체를 못 쓰게 만들지는 않는다. */
function parse(raw: string | null): unknown {
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}
