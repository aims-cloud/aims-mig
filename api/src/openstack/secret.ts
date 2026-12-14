import { createCipheriv, createDecipheriv, randomBytes, timingSafeEqual } from 'node:crypto';
import { config } from '../config.js';

/**
 * 자격증명 시크릿이 DB 를 드나드는 **단 하나의 통로**.
 *
 * **암호화를 켰다.** 그 전까지 이 파일은 값을 그대로
 * 통과시키는 자리표시자였다 — openrc 를 그대로 넣었으면 비밀번호가 **평문으로**
 * `cloud_auth_openstack` 에 남았다.
 *
 * ## 저장 형식
 *
 * ```
 * v1:<iv(12B)>:<tag(16B)>:<ciphertext>      — 셋 다 base64url
 * ```
 *
 * AES-256-GCM. `v1:` 접두사가 있어야 암호문으로 본다.
 *
 * ## 평문 행을 어떻게 다루나
 *
 * `decrypt` 는 **접두사가 없으면 평문으로 보고 그대로 돌려준다.** 암호화를 켜기 전에
 * 저장된 행이 계속 읽히고, 그 행을 다음에 저장할 때 자연히 암호문이 된다 — 한 번에
 * 옮기지 않아도 된다. (2026-09-28 기준 `cloud_auth_openstack` 은 0행이라 옮길 것도 없다.)
 *
 * ## 키
 *
 * `OPENSTACK_SECRET_KEY` — 32바이트를 base64 또는 hex 로. 만드는 법:
 *
 * ```
 * openssl rand -base64 32
 * ```
 *
 * **키를 잃으면 저장된 자격증명을 되살릴 수 없다.** openrc 파일을 다시 넣어야 한다.
 * 그래서 키가 없을 때 조용히 평문으로 돌아가지 않는다 — `encrypt` 가 던진다. 읽기는
 * 계속 되므로(평문 행) 키가 빠진 채 기동해도 조회는 살아 있고, **쓰려고 할 때** 막힌다.
 *
 * 키를 바꾸려면: 새 키로 바꿔 기동하면 옛 암호문은 `복호화 실패` 로 막힌다. 되돌리거나
 * openrc 를 다시 넣어라. **키 교체 자동화는 없다** — 자격증명이 몇 건뿐이라 다시 넣는
 * 편이 빠르고, 어설픈 이중 키 경로는 "어느 키로 풀렸는지" 를 흐린다.
 */

const ENCRYPTED_PREFIX = 'v1:';
const IV_BYTES = 12; // GCM 권장 길이. 이 값을 바꾸면 접두사도 v2 로 올려야 한다
const TAG_BYTES = 16;
const KEY_BYTES = 32; // AES-256

/**
 * 설정된 키. 없으면 `null` 이고 `encrypt` 가 그때 던진다.
 *
 * 기동 시점에 던지지 않는 이유: OpenStack 자격증명을 아직 안 쓰는 배포(프로비저닝을
 * 켜지 않은 곳)가 이 키 하나 때문에 통째로 못 뜨면 곤란하다. 쓰는 순간에 막는 것으로
 * 충분하고, 그 편이 어디서 필요한지도 분명하다.
 */
const key: Buffer | null = (() => {
  const raw = config.openstack.secretKey;
  if (!raw) return null;
  // base64 · base64url · hex 를 모두 받는다 — openssl 이 뱉는 형식이 셋 다 돌아다닌다.
  const buf = /^[0-9a-fA-F]{64}$/.test(raw) ? Buffer.from(raw, 'hex') : Buffer.from(raw, 'base64');
  if (buf.length !== KEY_BYTES) {
    throw new Error(
      `OPENSTACK_SECRET_KEY 는 ${KEY_BYTES} 바이트여야 한다 (읽은 길이 ${buf.length}). ` +
        `openssl rand -base64 32 로 만들어라`,
    );
  }
  return buf;
})();

/** 암호화가 켜져 있나. 진단 · 기동 로그용. */
export function isEnabled(): boolean {
  return key !== null;
}

/**
 * DB 에 넣기 직전.
 *
 * 키가 없으면 **던진다.** 평문으로 떨어뜨리면 비밀번호가 DB 에 남고, 그 사실은
 * 아무 데도 안 보인다.
 */
export function encrypt(plain: string | null | undefined): string | null {
  if (plain === null || plain === undefined || plain === '') return null;
  if (!key) {
    throw new Error(
      'OPENSTACK_SECRET_KEY 가 없어 자격증명을 저장할 수 없다. ' +
        '평문으로 저장하지 않는다 — openssl rand -base64 32 로 만들어 넣어라',
    );
  }
  const iv = randomBytes(IV_BYTES);
  const cipher = createCipheriv('aes-256-gcm', key, iv);
  const body = Buffer.concat([cipher.update(plain, 'utf8'), cipher.final()]);
  const tag = cipher.getAuthTag();
  return [
    ENCRYPTED_PREFIX.slice(0, -1),
    iv.toString('base64url'),
    tag.toString('base64url'),
    body.toString('base64url'),
  ].join(':');
}

/**
 * DB 에서 읽은 직후.
 *
 * 접두사가 없으면 평문으로 보고 그대로 돌려준다(암호화를 켜기 전 행).
 */
export function decrypt(stored: string | null | undefined): string | null {
  if (stored === null || stored === undefined || stored === '') return null;
  if (!stored.startsWith(ENCRYPTED_PREFIX)) return stored;

  if (!key) {
    // 평문으로 착각해 OpenStack 에 보내면 인증만 실패하고 원인은 안 보인다. 여기서 끊는다.
    throw new Error('암호화된 자격증명인데 OPENSTACK_SECRET_KEY 가 없다');
  }
  const parts = stored.split(':');
  if (parts.length !== 4) {
    throw new Error(`자격증명 형식이 v1:<iv>:<tag>:<ct> 가 아니다 (조각 ${parts.length}개)`);
  }
  const iv = Buffer.from(parts[1]!, 'base64url');
  const tag = Buffer.from(parts[2]!, 'base64url');
  const body = Buffer.from(parts[3]!, 'base64url');
  if (iv.length !== IV_BYTES || tag.length !== TAG_BYTES) {
    throw new Error(`자격증명의 iv · tag 길이가 맞지 않다 (iv ${iv.length}, tag ${tag.length})`);
  }
  const decipher = createDecipheriv('aes-256-gcm', key, iv);
  decipher.setAuthTag(tag);
  try {
    return Buffer.concat([decipher.update(body), decipher.final()]).toString('utf8');
  } catch {
    // GCM 의 인증 실패. 키가 바뀌었거나 저장값이 손상됐다. 원문을 로그에 흘리지 않는다.
    throw new Error(
      '자격증명 복호화 실패 — 키가 바뀌었거나 저장값이 손상됐다. ' +
        'openrc 파일을 다시 넣어 재저장해야 한다',
    );
  }
}

/** 저장 시점에 암호화돼 있었는지. 진단용. */
export function isEncrypted(stored: string | null | undefined): boolean {
  return typeof stored === 'string' && stored.startsWith(ENCRYPTED_PREFIX);
}

/**
 * 같은 평문인지 **시간 일정하게** 비교한다.
 *
 * GCM 은 매번 다른 iv 를 쓰므로 같은 평문이라도 암호문이 다르다. 그래서 "값이 안 바뀌었으면
 * 다시 쓰지 않는다" 같은 판단은 암호문끼리 비교해서는 할 수 없다 — 복호화한 뒤 이 함수로
 * 비교한다.
 */
export function sameSecret(a: string | null, b: string | null): boolean {
  if (a === null || b === null) return a === b;
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ba.length !== bb.length) return false;
  return timingSafeEqual(ba, bb);
}
