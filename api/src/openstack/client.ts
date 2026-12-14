import type { OpenstackCredential } from './credentials.js';
import { log } from '../log.js';

/**
 * OpenStack 읽기 전용 호출 — 인벤토리 캐시를 채우는 용도뿐이다.
 * 자원을 만들거나 지우는 것은 tofu-prov 컨테이너의 몫이고, 여기서는 하지 않는다.
 *
 * 의존성을 늘리지 않고 Node 내장 `fetch` 를 쓴다.
 *
 * **TLS**: 내장 fetch 는 요청별 CA 주입도, 검증 끄기도 못 한다. 사설 CA 는 Node 표준
 * `NODE_EXTRA_CA_CERTS` 로 넣어야 한다. 자격증명에 그런 설정이 들어 있으면 조용히
 * 무시하지 않고 **분명히 끊는다** — 무시하면 인증서 오류로 실패하면서 원인은
 * "설정했는데 왜 안 되지" 로 남는다.
 */

/** 캐시가 담는 자원 종류. DB 의 sKind 값과 1:1 이다. */
export const KINDS = [
  'image',
  'flavor',
  'network',
  'security_group',
  'volume_type',
  'availability_zone',
  'floating_ip_pool',
] as const;

export type Kind = (typeof KINDS)[number];

export interface Item {
  /** availability_zone · floating_ip_pool 은 이름이 곧 식별자다. */
  uuid: string;
  name: string | null;
  attributes: Record<string, unknown>;
}

export interface Session {
  token: string;
  expiresAt: Date;
  projectId: string;
  /** 이 자격증명이 TLS 검증을 끄기로 했나. 인증 이후 목록 조회에도 그대로 이어져야 한다. */
  insecure: boolean;
  /** 서비스 타입(compute · image · network · volumev3) → 엔드포인트 URL */
  endpoints: Record<string, string>;
}

/**
 * Keystone `POST /auth/tokens` 의 `auth` 블록을 만든다.
 *
 * **범위(scope)를 붙이는 쪽이 갈린다.** app credential 은 발급 시점에 범위가 박혀 있어
 * 요청에 scope 를 넣으면 오히려 거절당한다. 비밀번호는 범위가 없어서 **우리가 붙여야**
 * 하고, 안 붙이면 Keystone 이 범위 없는 토큰을 주는데 그 토큰으로는 카탈로그도
 * 자원 목록도 못 본다 — 인증은 성공했는데 아무것도 안 보이는 상태가 된다.
 */
function authBody(c: OpenstackCredential): Record<string, unknown> {
  if (c.authType === 'v3applicationcredential') {
    return {
      identity: {
        methods: ['application_credential'],
        application_credential: { id: c.appCredentialId, secret: c.appCredentialSecret },
      },
    };
  }

  // 도메인은 이름이 없으면 `Default` 다. OpenStack 기본 도메인 이름이고, openrc 에
  // `OS_USER_DOMAIN_NAME` 이 없는 배치가 흔하다.
  const userDomain = { name: c.userDomainName ?? 'Default' };
  // 프로젝트는 id 가 있으면 그것만으로 유일하다 — 도메인을 함께 주면 거절당한다.
  // 이름으로 가리킬 때만 도메인이 필요하다(이름은 도메인 안에서만 유일하다).
  const project = c.projectId
    ? { id: c.projectId }
    : {
        name: c.projectName,
        domain: c.projectDomainId
          ? { id: c.projectDomainId }
          : { name: c.projectDomainName ?? 'Default' },
      };

  return {
    identity: {
      methods: ['password'],
      password: { user: { name: c.username, domain: userDomain, password: c.password } },
    },
    scope: { project },
  };
}

/** 한 번의 호출 상한. 동기화는 급하지 않지만 매달려 있어서도 안 된다. */
const TIMEOUT_MS = 30_000;
const PAGE_LIMIT = 500;
/** 서버가 같은 쪽을 되돌려 주는 경우를 끊는다. */
const MAX_PAGES = 100;

/**
 * Keystone 토큰을 받는다. **두 방식을 다룬다.**
 *
 * `v3applicationcredential` 이 낫다 — 만료가 있고 권한을 좁힐 수 있다. 그러나 현장이
 * 주는 것은 **ID/비밀번호**라(2026-09-22 `/root/aims-migration-openrc.sh` 실물 확인),
 * 그것만 받으면 현장에서 아무것도 안 돈다. 2026-09-28 까지 이 함수는 app credential 만
 * 말했고, `credentials.ts` 의 조건이 비밀번호 행을 **에러 없이 걸러 내서** "자격증명을
 * 넣었는데 인벤토리가 안 찬다" 가 됐다.
 *
 * `prov/cloud.py` 도 같은 날 같은 이유로 비밀번호를 받도록 바뀌었다. **두 곳의 정책이
 * 어긋나면 한쪽에서만 되는 상태가 된다** — 그래서 규칙도 맞춘다: 방식은 `authType` 이
 * 정하고, 두 방식은 **절대 섞이지 않는다.**
 */
export async function authenticate(credential: OpenstackCredential): Promise<Session> {
  assertSupportedTls(credential);

  const { body, headers } = await call({
    url: `${credential.authUrl}/auth/tokens`,
    init: {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ auth: authBody(credential) }),
    },
    what: 'Keystone 인증',
    insecure: credential.insecure,
  });

  const token = headers.get('X-Subject-Token');
  if (!token) {
    throw new Error(`Keystone 이 X-Subject-Token 을 주지 않았다 (자격증명 ${credential.id})`);
  }

  const payload = (body as { token?: Record<string, unknown> }).token ?? {};
  const catalog = (payload.catalog as CatalogEntry[] | undefined) ?? [];

  return {
    token,
    expiresAt: new Date(String(payload.expires_at ?? Date.now() + 3_600_000)),
    projectId: String((payload.project as { id?: string } | undefined)?.id ?? ''),
    insecure: credential.insecure,
    endpoints: pickEndpoints(catalog, credential),
  };
}

/**
 * 한 종류를 전부 읽어 온다.
 * floating_ip_pool 은 별도 자원이 아니라 **외부 네트워크**다 — Neutron 에 그렇게 물어본다.
 */
export async function list(session: Session, kind: Kind): Promise<Item[]> {
  switch (kind) {
    case 'image':
      return collect(session, 'image', `/v2/images?limit=${PAGE_LIMIT}`, 'images', (r) =>
        item(r.id, r.name, {
          status: r.status,
          disk_format: r.disk_format,
          size: r.size,
          min_disk: r.min_disk,
          min_ram: r.min_ram,
          os_type: r.os_type ?? r.os_distro,
        }),
      );
    case 'flavor':
      return collect(session, 'compute', `/flavors/detail?limit=${PAGE_LIMIT}`, 'flavors', (r) =>
        item(r.id, r.name, {
          vcpus: r.vcpus,
          ram: r.ram,
          disk: r.disk,
          ephemeral: r['OS-FLV-EXT-DATA:ephemeral'],
        }),
      );
    case 'network':
      return collect(session, 'network', `/v2.0/networks?limit=${PAGE_LIMIT}`, 'networks', (r) =>
        item(r.id, r.name, {
          status: r.status,
          shared: r.shared,
          external: r['router:external'],
          subnets: r.subnets,
        }),
      );
    case 'floating_ip_pool':
      // 외부 네트워크의 **이름**이 곧 tofu 템플릿의 floating_ip_pool 값이다.
      return collect(
        session,
        'network',
        `/v2.0/networks?router:external=true&limit=${PAGE_LIMIT}`,
        'networks',
        (r) => item(r.name ?? r.id, r.name, { network_id: r.id, status: r.status }),
      );
    case 'security_group':
      return collect(
        session,
        'network',
        `/v2.0/security-groups?limit=${PAGE_LIMIT}`,
        'security_groups',
        (r) => item(r.id, r.name, { description: r.description, project_id: r.project_id }),
      );
    case 'volume_type':
      return collect(session, 'volumev3', `/types`, 'volume_types', (r) =>
        item(r.id, r.name, { is_public: r.is_public, description: r.description }),
      );
    case 'availability_zone':
      // 이름이 곧 식별자다. 켜진 것만 담는다 — 꺼진 AZ 에 VM 을 만들면 그대로 실패한다.
      return collect(session, 'compute', `/os-availability-zone`, 'availabilityZoneInfo', (r) =>
        r.zoneState?.available ? item(r.zoneName, r.zoneName, { available: true }) : null,
      );
  }
}

// -- 내부 -------------------------------------------------------------------

interface CatalogEndpoint {
  interface: string;
  url: string;
}
interface CatalogEntry {
  type: string;
  endpoints: CatalogEndpoint[];
}

function item(uuid: unknown, name: unknown, attributes: Record<string, unknown>): Item | null {
  if (uuid === null || uuid === undefined || uuid === '') return null;
  return {
    uuid: String(uuid),
    name: name === null || name === undefined ? null : String(name),
    attributes,
  };
}

async function collect(
  session: Session,
  service: string,
  path: string,
  key: string,
  // eslint 없는 프로젝트라 any 를 쓰되 경계를 여기 하나로 좁힌다.
  map: (raw: any) => Item | null, // eslint-disable-line @typescript-eslint/no-explicit-any
): Promise<Item[]> {
  const base = session.endpoints[service];
  if (!base) {
    throw new Error(`서비스 카탈로그에 '${service}' 엔드포인트가 없다`);
  }

  const items: Item[] = [];
  const seen = new Set<string>();
  let url: string | null = joinUrl(base, path);

  for (let page = 0; url && page < MAX_PAGES; page += 1) {
    if (seen.has(url)) break;
    seen.add(url);

    const { body } = await call({
      url,
      init: { method: 'GET', headers: { 'X-Auth-Token': session.token } },
      what: `${key} 조회`,
      insecure: session.insecure,
    });
    const rows = (body as Record<string, unknown>)[key];
    if (!Array.isArray(rows)) break;
    for (const raw of rows) {
      const mapped = map(raw);
      if (mapped) items.push(mapped);
    }
    url = nextPage(body as Record<string, unknown>, key, base);
  }

  return items;
}

/**
 * 다음 쪽. Glance 는 `next`(경로만), Nova · Neutron 은 `<key>_links` 에 rel=next 를 준다.
 * 둘 다 없으면 한 쪽으로 끝난 것이다.
 */
function nextPage(body: Record<string, unknown>, key: string, base: string): string | null {
  const next = body.next;
  if (typeof next === 'string' && next) return joinUrl(base, next);

  const links = body[`${key}_links`];
  if (Array.isArray(links)) {
    const found = links.find((l) => (l as { rel?: string }).rel === 'next') as
      | { href?: string }
      | undefined;
    if (found?.href) return found.href;
  }
  return null;
}

function joinUrl(base: string, path: string): string {
  if (/^https?:\/\//i.test(path)) return path;
  return `${base.replace(/\/+$/, '')}/${path.replace(/^\/+/, '')}`;
}

/** 카탈로그에서 쓸 서비스만 뽑는다. 원하는 interface 가 없으면 public 으로 물러선다. */
function pickEndpoints(catalog: CatalogEntry[], credential: OpenstackCredential): Record<string, string> {
  const wanted = credential.osInterface || 'public';
  const endpoints: Record<string, string> = {};

  for (const entry of catalog) {
    if (!entry?.type || !Array.isArray(entry.endpoints)) continue;
    const chosen =
      entry.endpoints.find((e) => e.interface === wanted) ??
      entry.endpoints.find((e) => e.interface === 'public');
    if (chosen?.url) endpoints[entry.type] = chosen.url;
  }

  // 관리 VM 이 OpenStack 내부에 있으면 카탈로그 주소가 그대로 닿는다. 그래서 기본은 비어 있다.
  for (const [service, url] of Object.entries(credential.endpointOverrides)) {
    endpoints[service] = url;
  }
  return endpoints;
}

/**
 * TLS 설정을 확인하고, 검증을 끄는 경우 **매번 시끄럽게 알린다.**
 *
 * 2026-09-28 까지 `insecure` 는 아예 거부했다. 원칙은 옳았지만 현장에서 쓸 수 없었다 —
 * 현장 Keystone(Kolla)은 **인증서를 한 장만 보내고 발급자 `CN=KollaTestCA` 를 함께 보내지
 * 않는다.** 그래서 `openssl s_client -showcerts` 로 뽑아도 잎 하나뿐이고, 검증에 필요한
 * CA 는 OpenStack 호스트 안에 있다(`/etc/kolla/certificates/ca/root.crt` 계열). 잎을
 * 신뢰 기준으로 넣어 보는 우회도 안 된다 — **자기 서명이 아니면 스스로 기준이 될 수
 * 없다**(2026-09-28 실측: `unable to verify the first certificate`). 그래서 사용자는
 * `openstack --insecure` 로 운영하고 있다.
 *
 * 우리가 거부해도 현장이 안전해지지 않는다. **프로비저닝만 못 하게 된다.** 그래서 받되,
 * 무엇을 포기했는지 매번 로그에 남긴다.
 *
 * **범위를 좁혀 둔다**: `NODE_TLS_REJECT_UNAUTHORIZED` 같은 프로세스 전역 스위치를 쓰지
 * 않는다. 그것을 켜면 MQ · agent 보고 등 **관계없는 통신까지** 검증이 풀린다. 검증을
 * 끄는 것은 이 자격증명의 OpenStack 호출에만 적용된다(`call()` 의 `insecure`).
 */
function assertSupportedTls(credential: OpenstackCredential): void {
  if (credential.insecure) {
    log.warn(
      'openstack',
      `자격증명 ${credential.id} — **TLS 검증을 끈 채로** 접속한다. ` +
        `중간자 공격을 막지 못한다. 배포처 CA 를 구해 NODE_EXTRA_CA_CERTS 에 넣으면 끌 수 있다`,
    );
  }
  if (credential.caCert && !credential.insecure) {
    throw new Error(
      `자격증명 ${credential.id} 에 CA 인증서가 들어 있는데 요청별로 설치할 수 없다. ` +
        `파일로 쓰고 NODE_EXTRA_CA_CERTS 가 그것을 가리키게 하라.`,
    );
  }
}

/** HTTP 한 번. 주소 · DNS · TLS · 타임아웃 · 상태코드를 전부 여기서 에러로 바꾼다. */
async function call({
  url,
  init,
  what,
  insecure = false,
}: {
  url: string;
  init: RequestInit;
  what: string;
  /** 이 호출에만 TLS 검증을 끈다. 전역 스위치를 쓰지 않는 이유는 `assertSupportedTls` 참고. */
  insecure?: boolean;
}): Promise<{ body: unknown; headers: Headers }> {
  let response: { ok: boolean; status: number; text: string; headers: Headers };
  try {
    response = insecure
      ? await rawRequest(url, init)
      : await fetch(url, { ...init, signal: AbortSignal.timeout(TIMEOUT_MS) }).then(async (r) => ({
          ok: r.ok,
          status: r.status,
          text: await r.text(),
          headers: r.headers,
        }));
  } catch (err) {
    throw new Error(`${what} 실패 — ${safeUrl(url)} 에 닿지 못했다: ${(err as Error).message}`);
  }

  if (!response.ok) {
    throw new Error(`${what} 실패 — ${safeUrl(url)} 가 HTTP ${response.status}`);
  }

  const text = response.text;
  let body: unknown = {};
  if (text) {
    try {
      body = JSON.parse(text);
    } catch {
      throw new Error(`${what} 실패 — 응답이 JSON 이 아니다`);
    }
  }
  return { body, headers: response.headers };
}

/**
 * TLS 검증을 끈 요청. **`node:https` 를 직접 쓴다.**
 *
 * 전역 `fetch` 는 요청별 TLS 옵션을 받지 않고(그러려면 `undici` 를 의존성으로 들여야
 * 한다), `NODE_TLS_REJECT_UNAUTHORIZED=0` 은 **프로세스 전체**를 푼다 — MQ 호출도,
 * agent 가 보는 것도 같이 풀린다. 그래서 이 한 함수 안에만 가둔다.
 *
 * http 주소면 검증할 것이 없으므로 그대로 `fetch` 로 보낸다.
 */
async function rawRequest(
  url: string,
  init: RequestInit,
): Promise<{ ok: boolean; status: number; text: string; headers: Headers }> {
  if (!url.toLowerCase().startsWith('https:')) {
    const r = await fetch(url, { ...init, signal: AbortSignal.timeout(TIMEOUT_MS) });
    return { ok: r.ok, status: r.status, text: await r.text(), headers: r.headers };
  }

  const https = await import('node:https');
  const target = new URL(url);
  // `fetch` 는 본문 길이를 알아서 붙이지만 `https.request` 는 안 붙인다. 없으면 Keystone 이
  // **411 Length Required** 로 거절한다(2026-09-28 실측 — TLS 는 뚫렸는데 여기서 막혔다).
  const payload = typeof init.body === 'string' ? Buffer.from(init.body, 'utf8') : null;
  const headers: Record<string, string> = { ...((init.headers as Record<string, string>) ?? {}) };
  if (payload) headers['Content-Length'] = String(payload.byteLength);

  return new Promise((resolve, reject) => {
    const req = https.request(
      {
        protocol: target.protocol,
        hostname: target.hostname,
        port: target.port || 443,
        path: `${target.pathname}${target.search}`,
        method: init.method ?? 'GET',
        headers,
        // **여기 한 줄이 검증을 끄는 전부다.** 다른 어디에도 퍼지지 않는다.
        rejectUnauthorized: false,
        timeout: TIMEOUT_MS,
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (c: Buffer) => chunks.push(c));
        res.on('end', () => {
          const headers = new Headers();
          for (const [k, v] of Object.entries(res.headers)) {
            if (typeof v === 'string') headers.set(k, v);
            else if (Array.isArray(v)) headers.set(k, v.join(', '));
          }
          const status = res.statusCode ?? 0;
          resolve({
            ok: status >= 200 && status < 300,
            status,
            text: Buffer.concat(chunks).toString('utf8'),
            headers,
          });
        });
      },
    );
    req.on('error', reject);
    // 타임아웃은 스스로 끊지 않는다 — 명시적으로 destroy 해야 걸린다.
    req.on('timeout', () => req.destroy(new Error(`${TIMEOUT_MS}ms 안에 응답이 없다`)));
    if (payload) req.write(payload);
    req.end();
  });
}

/** 질의 문자열에 토큰이 실리는 배치가 있으므로 경로까지만 남긴다. */
function safeUrl(url: string): string {
  try {
    const parsed = new URL(url);
    return `${parsed.origin}${parsed.pathname}`;
  } catch {
    return '(주소를 읽을 수 없음)';
  }
}
