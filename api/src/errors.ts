/**
 * 응답 코드 계약 — agent 의 재시도 규칙과 짝이다 (설계서 §3.3).
 *
 *   202  접수(중복 포함). agent 가 outbox 에서 지운다
 *   401  토큰 무효·만료·폐기 → agent 가 재등록한다
 *   400·404·422  영구 실패 → agent 가 버린다. **다시 오지 않는다**
 *   5xx  일시 장애 → agent 가 지수 백오프로 재시도한다
 *
 * 그래서 DB 가 죽었든 큐가 찼든 **일시적인 것은 전부 5xx 여야 한다.**
 * 여기에 4xx 를 쓰면 그 보고는 영원히 사라진다.
 *
 * 3xx 는 어떤 경우에도 보내지 않는다 — agent 가 리다이렉트를 따라가지 않고
 * (bearer 가 남의 호스트로 가는 것을 막으려고) 영구 실패로 분류한다.
 */
export class HttpError extends Error {
  constructor(
    readonly status: number,
    readonly reason: string,
    readonly detail?: unknown,
  ) {
    super(reason);
    if (status >= 300 && status < 400) {
      throw new Error(`3xx 는 계약 위반이다: ${status}`);
    }
  }
}

export const badRequest = (reason: string, detail?: unknown) => new HttpError(400, reason, detail);
/**
 * 401. `detail` 은 **선택**이다 — 왜 거절했는지 말해 줄 수 있을 때만 싣는다.
 *
 * 토큰 검증 실패(`tokens.verify`)는 **이유를 말하지 않는다**(없는 토큰 · 틀린 토큰 ·
 * 종류 불일치를 구별해 주면 그것이 탐색 도구가 된다). 반면 **설정 때문에 거절하는
 * 경우**는 말해 주는 쪽이 낫다 — 그쪽은 비밀이 아니고, 운영자가 "왜 갑자기 막혔나" 를
 * 로그 한 줄로 알아야 한다(`MQ_REPORT_AUTH=token` 전환).
 */
export const unauthorized = (detail?: unknown) => new HttpError(401, 'unauthorized', detail);
export const notFound = (reason: string) => new HttpError(404, reason);
/**
 * 409 — **본문은 맞는데 지금 상태와 충돌한다.**
 *
 * `422` 와 갈라 쓴다: `422` 는 "본문이 의미상 틀렸다"(고쳐 보내면 된다)이고 `409` 는
 * "본문은 멀쩡한데 이미 있는 것과 부딪친다"(상태가 바뀌거나 값을 바꿔야 한다)다.
 */
export const conflict = (reason: string, detail?: unknown) => new HttpError(409, reason, detail);
export const unprocessable = (reason: string, detail?: unknown) => new HttpError(422, reason, detail);

/** 본문이 JSON 객체인지. 배열·null·원시값은 객체가 아니다. */
export function requireObject(value: unknown, what: string): Record<string, unknown> {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) {
    throw badRequest('invalid_body', `${what} 는 JSON 객체여야 한다`);
  }
  return value as Record<string, unknown>;
}

export function requireString(
  body: Record<string, unknown>,
  field: string,
  opts: { max?: number; pattern?: RegExp; optional?: boolean } = {},
): string | undefined {
  const raw = body[field];
  if (raw === undefined || raw === null) {
    if (opts.optional) return undefined;
    throw badRequest('missing_field', field);
  }
  if (typeof raw !== 'string') throw badRequest('invalid_field', `${field} 는 문자열이어야 한다`);
  if (opts.max && raw.length > opts.max) {
    throw badRequest('invalid_field', `${field} 가 ${opts.max}자를 넘는다`);
  }
  if (opts.pattern && !opts.pattern.test(raw)) {
    throw badRequest('invalid_field', `${field} 형식이 맞지 않는다`);
  }
  return raw;
}

/**
 * RFC3339 UTC 시각을 DATETIME(3) 에 넣을 문자열로.
 * agent 는 순서를 보장하지 않으므로 이 값으로 정렬한다.
 */
export function parseAt(raw: unknown, field = 'at'): Date {
  if (raw === undefined || raw === null) return new Date();
  if (typeof raw !== 'string') throw badRequest('invalid_field', `${field} 는 문자열이어야 한다`);
  const at = new Date(raw);
  if (Number.isNaN(at.getTime())) throw badRequest('invalid_field', `${field} 가 RFC3339 가 아니다`);
  return at;
}

/** DATETIME(3) 바인딩용. mysql2 의 Date 변환에 기대지 않고 UTC 로 직접 만든다. */
export function toSqlDateTime(d: Date): string {
  return d.toISOString().slice(0, 23).replace('T', ' ');
}
