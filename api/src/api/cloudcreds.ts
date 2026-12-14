import { Router, type Request, type Response, type NextFunction } from 'express';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, notFound, requireObject, requireString } from '../errors.js';
import { requireRole } from './auth.js';
import { encrypt, isEnabled as secretsEnabled } from '../openstack/secret.js';

/**
 * 클라우드 자격증명 등록 — `cloud_auth_openstack`.
 *
 * **왜 다시 생겼나.** 결정 ⑨(2026-09-22)가 이 엔드포인트를 없앴다. 현장이 주는 물건은
 * openrc 파일이고 그것을 화면에 옮겨 적게 만들 이유가 없다는 것이었다. 그 판단은 지금도
 * 맞지만, **파일 방식은 디렉토리 마운트를 기다리고 있고**
 * 그동안 자격증명이 하나도 못 들어간다. 그래서 API 를 먼저 둔다.
 *
 * ⑨ 의 취지는 버리지 않는다 — **openrc 파서를 나중에 더해 같은 저장 경로로 흘려보내면**
 * 사람이 옮겨 적을 필요가 없어진다. 둘은 배타적이지 않다. 이 파일의 `insert()` 가 그
 * 공통 지점이 된다.
 *
 * ## 비밀은 응답에 절대 싣지 않는다
 *
 * 비밀번호 · app credential secret 은 **어느 응답에도 나오지 않는다.** 등록 직후에도
 * 마찬가지다. 되읽을 방법이 없어야 "이 API 로 유출됐다" 는 경로가 아예 없다. 값이
 * 들어 있는지는 `has_password` · `has_app_credential_secret` 로만 알려 준다.
 *
 * ## 두 인증 방식은 절대 섞이지 않는다
 *
 * `auth_type` 이 방식을 고르고, 반대편 필드가 함께 오면 **거절한다.** `tofu-prov` 의
 * `prov/cloud.py` 가 같은 규칙이라 맞춘다 — 환경에서 흘러든 `OS_PASSWORD` 가 실수로
 * 쓰이는 것을 막는 장치이고, 어느 쪽이 이겼는지가 구현에 따라 달라지면 안 된다.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

export const cloudCredRoutes = Router();

const AUTH_TYPES = ['v3password', 'v3applicationcredential'] as const;
type AuthType = (typeof AUTH_TYPES)[number];
const INTERFACES = ['public', 'internal', 'admin'] as const;

/** 비밀번호 방식일 때 와서는 안 되는 필드 — 그 반대도 마찬가지다. */
const APPCRED_FIELDS = ['app_credential_id', 'app_credential_secret'] as const;
const PASSWORD_FIELDS = ['username', 'password'] as const;

interface CredRow extends RowDataPacket {
  nID: number;
  sDisplayName: string | null;
  sOS_AuthURL: string | null;
  sOS_AuthType: string | null;
  sOS_AppCredentialID: string | null;
  sOS_AppCredentialSecret: string | null;
  sOS_Username: string | null;
  sOS_Password: string | null;
  sOS_ProjectID: string | null;
  sOS_ProjectName: string | null;
  sOS_UserDomainName: string | null;
  sOS_ProjectDomainName: string | null;
  sOS_ProjectDomainID: string | null;
  sOS_Region: string | null;
  sOS_Interface: string | null;
  sOS_CACert: string | null;
  nOS_Insecure: number | null;
  sOS_FloatingIPPool: string | null;
  nOS_BootVolumePrecreate: number | null;
  sUpdateDate: Date | null;
}

const COLUMNS = `nID, sDisplayName, sOS_AuthURL, sOS_AuthType, sOS_AppCredentialID,
                 sOS_AppCredentialSecret, sOS_Username, sOS_Password, sOS_ProjectID,
                 sOS_ProjectName, sOS_UserDomainName, sOS_ProjectDomainName,
                 sOS_ProjectDomainID, sOS_Region, sOS_Interface, sOS_CACert,
                 nOS_Insecure, sOS_FloatingIPPool, nOS_BootVolumePrecreate, sUpdateDate`;

/** 밖으로 나가는 모양. **비밀은 여기 없다** — 있는지 없는지만 알린다. */
function shape(r: CredRow) {
  return {
    id: r.nID,
    display_name: r.sDisplayName,
    auth_type: r.sOS_AuthType,
    auth_url: r.sOS_AuthURL,
    app_credential_id: r.sOS_AppCredentialID,
    has_app_credential_secret: !!r.sOS_AppCredentialSecret,
    username: r.sOS_Username,
    has_password: !!r.sOS_Password,
    project_id: r.sOS_ProjectID,
    project_name: r.sOS_ProjectName,
    user_domain_name: r.sOS_UserDomainName,
    project_domain_name: r.sOS_ProjectDomainName,
    project_domain_id: r.sOS_ProjectDomainID,
    region: r.sOS_Region,
    interface: r.sOS_Interface,
    has_ca_cert: !!r.sOS_CACert,
    insecure: r.nOS_Insecure === 1,
    floating_ip_pool: r.sOS_FloatingIPPool,
    boot_volume_precreate: r.nOS_BootVolumePrecreate === 1,
    updated_at: r.sUpdateDate,
  };
}

/**
 * 주소 검사. **평문 http 는 막지 않되 경고한다.**
 *
 * 막아 버리면 http 로만 열린 내부 Keystone 을 쓰는 곳이 등록 자체를 못 한다. 대신
 * 비밀번호가 평문으로 흐른다는 사실은 분명히 돌려준다 — 조용히 지나가는 것이 제일 나쁘다.
 */
function checkAuthUrl(url: string, warnings: string[]): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw badRequest('invalid_field', 'auth_url 이 주소 형식이 아니다');
  }
  if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
    throw badRequest('invalid_field', 'auth_url 은 http 또는 https 여야 한다');
  }
  if (parsed.protocol === 'http:') {
    warnings.push('auth_url 이 평문 http 다 — 비밀번호가 그대로 흐른다. https 를 권한다');
  }
  // 뒤 슬래시를 떼어 저장한다. 붙은 채로 두면 경로를 이어 붙일 때 `//` 가 된다.
  return url.replace(/\/+$/, '');
}

/** 상호 배타 검사. 어느 한쪽 방식을 고르면 반대편 필드는 아예 오면 안 된다. */
function rejectMixed(body: Record<string, unknown>, authType: AuthType): void {
  const forbidden = authType === 'v3password' ? APPCRED_FIELDS : PASSWORD_FIELDS;
  const present = forbidden.filter((f) => body[f] !== undefined && body[f] !== null);
  if (present.length > 0) {
    throw badRequest(
      'invalid_field',
      `auth_type=${authType} 인데 ${present.join(' · ')} 가 함께 왔다. ` +
        '두 인증 방식은 섞을 수 없다',
    );
  }
}

cloudCredRoutes.post(
  '/cloud-credentials',
  requireRole('admin'),
  wrap(async (req, res) => {
    const body = requireObject(req.body, 'cloud-credential 본문');
    const warnings: string[] = [];

    const authType = (requireString(body, 'auth_type', { max: 64, optional: true }) ??
      'v3applicationcredential') as AuthType;
    if (!(AUTH_TYPES as readonly string[]).includes(authType)) {
      throw badRequest('invalid_field', `auth_type 은 ${AUTH_TYPES.join(' | ')} 중 하나여야 한다`);
    }
    rejectMixed(body, authType);

    const authUrl = checkAuthUrl(requireString(body, 'auth_url', { max: 512 })!, warnings);
    const iface = requireString(body, 'interface', { max: 16, optional: true });
    if (iface !== undefined && !(INTERFACES as readonly string[]).includes(iface)) {
      throw badRequest('invalid_field', `interface 는 ${INTERFACES.join(' | ')} 중 하나여야 한다`);
    }
    const caCert = requireString(body, 'ca_cert', { optional: true });
    if (caCert !== undefined && !caCert.includes('-----BEGIN CERTIFICATE-----')) {
      throw badRequest('invalid_field', 'ca_cert 가 PEM 형식이 아니다');
    }

    let appId: string | undefined;
    let appSecret: string | undefined;
    let username: string | undefined;
    let password: string | undefined;
    if (authType === 'v3applicationcredential') {
      appId = requireString(body, 'app_credential_id', { max: 256 });
      appSecret = requireString(body, 'app_credential_secret');
    } else {
      username = requireString(body, 'username', { max: 256 });
      password = requireString(body, 'password');
      // 비밀번호 방식은 프로젝트 범위를 스스로 말해야 한다 — app credential 은 발급
      // 시점에 범위가 박히지만 비밀번호는 그렇지 않다. 둘 다 없으면 Keystone 이
      // "범위 없는 토큰" 을 주고, 그 토큰으로는 아무 자원도 못 본다.
      if (!body.project_id && !body.project_name) {
        throw badRequest('missing_field', 'auth_type=v3password 는 project_id 또는 project_name 이 필요하다');
      }
    }

    // 키 검사는 **구조 검사를 다 통과한 뒤**에 한다. 앞에 두면 본문이 잘못된 요청까지
    // 전부 "키가 없다" 로 돌아가서, 정작 무엇이 틀렸는지 알 수 없다(2026-09-28 시험에서
    // 실제로 그랬다). 비밀이 프로세스에 들어오는 시점은 어차피 요청 파싱이라 이 순서가
    // 노출을 늘리지도 않는다. `encrypt` 도 스스로 던지지만, 여기서 막아야 메시지가 곱다.
    if (!secretsEnabled()) {
      throw badRequest(
        'secrets_disabled',
        'OPENSTACK_SECRET_KEY 가 없어 자격증명을 저장할 수 없다. ' +
          '평문으로 저장하지 않는다 — openssl rand -base64 32 로 만들어 넣어라',
      );
    }

    const [r] = await pool.execute<ResultSetHeader>(
      `INSERT INTO cloud_auth_openstack
         (sDisplayName, sOS_AuthURL, sOS_AuthType, sOS_AppCredentialID, sOS_AppCredentialSecret,
          sOS_Username, sOS_Password, sOS_ProjectID, sOS_ProjectName, sOS_UserDomainName,
          sOS_ProjectDomainName, sOS_ProjectDomainID, sOS_Region, sOS_Interface, sOS_CACert,
          nOS_Insecure, sOS_FloatingIPPool, nOS_BootVolumePrecreate, sUpdateDate)
       VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?, UTC_TIMESTAMP(3))`,
      [
        requireString(body, 'display_name', { max: 256, optional: true }) ?? null,
        authUrl,
        authType,
        appId ?? null,
        // 비밀 둘은 **반드시** 이 통로를 지난다. 직접 넣지 마라.
        encrypt(appSecret),
        username ?? null,
        encrypt(password),
        requireString(body, 'project_id', { max: 256, optional: true }) ?? null,
        requireString(body, 'project_name', { max: 256, optional: true }) ?? null,
        requireString(body, 'user_domain_name', { max: 256, optional: true }) ?? null,
        requireString(body, 'project_domain_name', { max: 256, optional: true }) ?? null,
        requireString(body, 'project_domain_id', { max: 256, optional: true }) ?? null,
        requireString(body, 'region', { max: 256, optional: true }) ?? null,
        iface ?? null,
        caCert ?? null,
        body.insecure === true ? 1 : 0,
        requireString(body, 'floating_ip_pool', { max: 256, optional: true }) ?? null,
        body.boot_volume_precreate === true ? 1 : 0,
      ],
    );

    const [rows] = await pool.query<CredRow[]>(
      `SELECT ${COLUMNS} FROM cloud_auth_openstack WHERE nID = ?`,
      [r.insertId],
    );
    res.status(201).json({ ...shape(rows[0]!), warnings });
  }),
);

cloudCredRoutes.get(
  '/cloud-credentials',
  requireRole('readonly'),
  wrap(async (_req, res) => {
    const [rows] = await pool.query<CredRow[]>(
      `SELECT ${COLUMNS} FROM cloud_auth_openstack ORDER BY nID DESC LIMIT 500`,
    );
    res.json({ items: rows.map(shape), total: rows.length });
  }),
);

cloudCredRoutes.get(
  '/cloud-credentials/:id',
  requireRole('readonly'),
  wrap(async (req, res) => {
    const n = Number(req.params.id);
    if (!Number.isSafeInteger(n) || n <= 0) throw badRequest('invalid_field', 'id');
    const [rows] = await pool.query<CredRow[]>(
      `SELECT ${COLUMNS} FROM cloud_auth_openstack WHERE nID = ?`,
      [n],
    );
    if (rows.length === 0) throw notFound('credential_not_found');
    res.json(shape(rows[0]!));
  }),
);

cloudCredRoutes.delete(
  '/cloud-credentials/:id',
  requireRole('admin'),
  wrap(async (req, res) => {
    const n = Number(req.params.id);
    if (!Number.isSafeInteger(n) || n <= 0) throw badRequest('invalid_field', 'id');
    const [r] = await pool.execute<ResultSetHeader>(
      'DELETE FROM cloud_auth_openstack WHERE nID = ?',
      [n],
    );
    if (r.affectedRows === 0) throw notFound('credential_not_found');
    // 이 자격증명으로 캐시한 인벤토리는 남는다 — 지우는 것은 별개 판단이고,
    // 진행 중인 프로비저닝이 그 UUID 를 보고 있을 수 있다.
    res.status(204).end();
  }),
);
