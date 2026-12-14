import type { NextFunction, Request, Response } from 'express';
import { bearerFrom, verify, type TokenRow } from '../tokens.js';
import { HttpError } from '../errors.js';

/**
 * 외부 제어면(`/api/v1`) 인증 — 사용자 토큰만 받는다.
 *
 * VM 토큰이 이 면에 통해서는 안 된다. VM 은 자기 진행률만 보고하면 되고 repository 를
 * 지울 이유가 없다(설계서 §3.1). 반대로 사용자 토큰이 보고면에 통해서도 안 된다.
 *
 * 권한은 MQ 서버와 같은 오름차순이다 — `readonly < operator < admin`
 * (`MQ_COMMAND_API.md` §2). 같은 플랫폼에서 두 서비스가 다른 규칙을 쓸 이유가 없다.
 */
export const ROLES = ['readonly', 'operator', 'admin'] as const;
export type Role = (typeof ROLES)[number];

export interface AuthedRequest extends Request {
  user?: TokenRow;
}

/** 모자라면 403 + 필요한 권한을 알려 준다(MQ 서버의 응답 형태와 같다). */
export function requireRole(min: Role) {
  const need = ROLES.indexOf(min);
  return (req: AuthedRequest, _res: Response, next: NextFunction) => {
    verify(bearerFrom(req.header('authorization')), ['user'])
      .then((token) => {
        const have = ROLES.indexOf((token.sRole ?? 'readonly') as Role);
        if (have < 0 || have < need) {
          throw new HttpError(403, 'forbidden', { required_role: min });
        }
        req.user = token;
        next();
      })
      .catch(next);
  };
}
