import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { log } from '../log.js';
import { decrypt } from './secret.js';

/**
 * `cloud_auth_openstack` 읽기. 정의는 `db/init/15-prov-schema.sql`.
 *
 * 시크릿은 이 모듈을 나갈 때 반드시 `decrypt` 를 거친다 — 지금은 통과지만, 통로를 하나로
 * 묶어 둬야 암호화를 켤 때 호출부를 찾아다니지 않는다.
 *
 * **비밀은 절대 API 응답으로 나가지 않는다.**
 * 그래서 목록용 `listPublic()` 과 실제로 접속할 때 쓰는 `loadForUse()` 를 나눠 두었다.
 */

export interface OpenstackCredential {
  id: number;
  displayName: string | null;
  authUrl: string;
  /** `v3applicationcredential` 또는 `v3password`. 어느 쪽인지로 아래 필드가 갈린다. */
  authType: 'v3applicationcredential' | 'v3password';
  /** app credential 방식에서만 채워진다. */
  appCredentialId: string | null;
  appCredentialSecret: string | null;
  /** 비밀번호 방식에서만 채워진다. */
  username: string | null;
  password: string | null;
  projectId: string | null;
  projectName: string | null;
  userDomainName: string | null;
  projectDomainName: string | null;
  projectDomainId: string | null;
  region: string | null;
  /** public | internal | admin. 관리 VM 이 OpenStack 안에 있으면 internal 이 맞다. */
  osInterface: string | null;
  caCert: string | null;
  insecure: boolean;
  /** 카탈로그 주소가 안 닿는 배치에서만. 보통 비어 있다. */
  endpointOverrides: Record<string, string>;
  expiresAt: Date | null;
}

interface CredentialRow extends RowDataPacket {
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
  sOS_EndpointOverrides: string | null;
  sOS_ExpiresAt: Date | null;
}

const COLUMNS = `nID, sDisplayName, sOS_AuthURL, sOS_AuthType, sOS_AppCredentialID,
                 sOS_AppCredentialSecret, sOS_Username, sOS_Password, sOS_ProjectID,
                 sOS_ProjectName, sOS_UserDomainName, sOS_ProjectDomainName,
                 sOS_ProjectDomainID, sOS_Region, sOS_Interface, sOS_CACert,
                 nOS_Insecure, sOS_EndpointOverrides, sOS_ExpiresAt`;

/**
 * 동기화할 수 있는 것만. 주소가 없거나 **어느 방식으로도 신원을 못 대면** 부를 수 없다.
 *
 * 2026-09-28 까지 이 조건이 `sOS_AppCredentialID IS NOT NULL` 이었다. 그래서 현장처럼
 * **ID/비밀번호만 있는 행은 조용히 빠졌다** — 에러도 로그도 없이 "동기화할 것 없음" 으로
 * 끝나서, 자격증명을 넣어도 왜 인벤토리가 안 차는지 알 수 없었다. 걸러 내는 조건은
 * 넓게 잡고, 실제로 못 쓰는 행은 `toCredential` 이 이유를 찍고 버린다.
 */
export async function listSyncable(): Promise<OpenstackCredential[]> {
  const [rows] = await pool.query<CredentialRow[]>(
    `SELECT ${COLUMNS} FROM cloud_auth_openstack
      WHERE sOS_AuthURL IS NOT NULL
        AND (sOS_AppCredentialID IS NOT NULL OR sOS_Username IS NOT NULL)
      ORDER BY nID`,
  );
  return rows.map(toCredential).filter((c): c is OpenstackCredential => c !== null);
}

export async function loadForUse(id: number): Promise<OpenstackCredential | null> {
  const [rows] = await pool.query<CredentialRow[]>(
    `SELECT ${COLUMNS} FROM cloud_auth_openstack WHERE nID = ?`,
    [id],
  );
  return rows[0] ? toCredential(rows[0]) : null;
}

/**
 * 행 하나를 쓸 수 있는 자격증명으로 바꾼다. **못 쓰면 이유를 찍고 `null`.**
 *
 * 조용히 버리면 "자격증명을 넣었는데 인벤토리가 안 찬다" 가 된다 — 실제로 그랬다.
 */
function toCredential(row: CredentialRow): OpenstackCredential | null {
  const skip = (why: string): null => {
    log.error('openstack', `자격증명 ${row.nID} 건너뜀 — ${why}`);
    return null;
  };
  if (!row.sOS_AuthURL) return skip('sOS_AuthURL 이 없다');

  // 방식은 `sOS_AuthType` 이 정한다. 값이 없으면 채워진 필드로 짐작하지 않고
  // 기본값(app credential)을 쓴다 — 짐작하면 두 방식이 섞이는 길이 열린다.
  const authType: OpenstackCredential['authType'] =
    row.sOS_AuthType === 'v3password' ? 'v3password' : 'v3applicationcredential';

  let appSecret: string | null = null;
  let password: string | null = null;
  if (authType === 'v3applicationcredential') {
    if (!row.sOS_AppCredentialID) return skip('app credential 방식인데 ID 가 없다');
    appSecret = decrypt(row.sOS_AppCredentialSecret);
    if (!appSecret) return skip('app credential 방식인데 secret 이 없다');
  } else {
    if (!row.sOS_Username) return skip('비밀번호 방식인데 username 이 없다');
    password = decrypt(row.sOS_Password);
    if (!password) return skip('비밀번호 방식인데 password 가 없다');
    // 범위가 없으면 Keystone 이 범위 없는 토큰을 주고, 그 토큰으로는 아무 자원도 못 본다.
    if (!row.sOS_ProjectID && !row.sOS_ProjectName) {
      return skip('비밀번호 방식인데 project_id · project_name 이 둘 다 없다');
    }
  }

  return {
    id: row.nID,
    displayName: row.sDisplayName,
    authUrl: normalizeAuthUrl(row.sOS_AuthURL),
    authType,
    appCredentialId: row.sOS_AppCredentialID,
    appCredentialSecret: appSecret,
    username: row.sOS_Username,
    password,
    projectId: row.sOS_ProjectID,
    projectName: row.sOS_ProjectName,
    userDomainName: row.sOS_UserDomainName,
    projectDomainName: row.sOS_ProjectDomainName,
    projectDomainId: row.sOS_ProjectDomainID,
    region: row.sOS_Region,
    osInterface: row.sOS_Interface,
    caCert: row.sOS_CACert,
    insecure: row.nOS_Insecure === 1,
    endpointOverrides: parseOverrides(row.nID, row.sOS_EndpointOverrides),
    expiresAt: row.sOS_ExpiresAt,
  };
}

/**
 * `OS_AUTH_URL` 을 **버전 경로까지 갖춘 형태**로 맞춘다.
 *
 * 현장 openrc 가 주는 값은 `https://host:5000` 이다(2026-09-28 실물). 그런데 우리는
 * `authUrl + '/auth/tokens'` 로 붙이므로 그대로 두면 `/auth/tokens` 가 되고 **404** 다
 * (실측: `/auth/tokens` → 404, `/v3/auth/tokens` → 401). `openstack` CLI 는 버전을
 * 스스로 붙여서 사람이 눈치채지 못한다.
 *
 * 그래서 **이미 `/v3` 로 끝나지 않으면 붙인다.** 양쪽 형태가 다 돌아다니므로 받는 쪽에서
 * 하나로 만드는 편이 낫다 — 사람에게 "끝에 /v3 를 붙여 넣으세요" 라고 요구하면 언젠가
 * 빠지고, 그때 나오는 것은 404 하나뿐이라 원인을 찾기 어렵다.
 */
function normalizeAuthUrl(raw: string): string {
  const url = raw.trim().replace(/\/+$/, '');
  return /\/v3$/.test(url) ? url : `${url}/v3`;
}

function parseOverrides(id: number, raw: string | null): Record<string, string> {
  if (!raw) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {};
    const out: Record<string, string> = {};
    for (const [service, url] of Object.entries(parsed as Record<string, unknown>)) {
      if (typeof url === 'string' && /^https?:\/\//i.test(url)) out[service] = url;
    }
    return out;
  } catch {
    log.error('openstack', `자격증명 ${id} 의 sOS_EndpointOverrides 를 읽을 수 없다 — 무시한다`);
    return {};
  }
}
