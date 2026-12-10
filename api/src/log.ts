/**
 * 로그 한 곳. **형식을 한 자리에서 정하고, 마이그레이션에 귀속되는 줄만 기록으로 남긴다.**
 *
 * ## 왜 있나
 *
 * 2026-10-06 까지 `api/src` 전체가 `console.*` 를 직접 불렀다 — 66곳이고 중앙 로거가
 * 없었다. 그래서 둘이 불가능했다:
 *
 * 1. **그 마이그레이션의 api 로그를 모으는 것.** 방침이 "한
 *    마이그레이션에 관여한 모든 로그를 DB 에 모은다" 인데, 찍는 자리가 흩어져 있으면
 *    붙일 자리가 없다.
 * 2. **형식을 고치는 것.** 오늘 `[report] 진행률 …` 줄이 운영 화면을 덮었을 때, 끄는
 *    스위치를 그 한 자리에만 넣을 수 있었던 것은 그것이 한 곳이었기 때문이다. 나머지
 *    65곳은 그런 스위치가 없다.
 *
 * ## `docker logs` 를 긁지 않는다
 *
 * 컨테이너 로그를 읽어 파싱하는 쪽은 **포맷·회전·중복에 다 걸린다.** 호스트 데몬이
 * `max-size 10m` · `max-file 3` 으로 회전시키므로 긴 작업의 앞부분이 사라지고, 같은 줄이
 * 재기동으로 두 번 들어오고, 포맷을 바꾸면 긁는 쪽이 조용히 깨진다. **2026-10-06 에
 * 실제로 잃었다** — api 컨테이너를 재생성하자 `migration 55` 의 api 로그가 7줄만 남았다.
 * in-process 로 잡으면 그 셋 다 없다.
 *
 * ## 귀속되지 않는 줄은 저장하지 않는다
 *
 * `[openstack] 자격증명 9003 동기화` 같은 줄은 어느 마이그레이션의 것도 아니다. 그것을
 * 마이그레이션 기록에 넣으면 **기록이 아니라 잡음**이고, 더 나쁘게는 **그 마이그레이션에
 * 속한 것처럼 보인다.** 그래서 **id 를 하나라도 든 항목만** 싱크로 간다. 찍히는 것은 전부
 * 찍힌다 — 저장만 가른다.
 *
 * `targetId`·`commandId` 만 아는 자리가 많다(`[recovery] target 46 …`). **그것으로
 * 충분하다** — 싱크는 핫 패스 밖에서 돌므로 거기서 `migrationId` 를 되짚으면 된다.
 * 로그를 찍는 자리에서 DB 를 한 번 더 때리지 않는 것이 이 분리의 이유다.
 *
 * ## 찍히는 문자열은 바꾸지 않는다
 *
 * `[migration 43] …` 처럼 **태그 안에 id 가 박힌 줄**이 있다. 그것을 `[migration]` 으로
 * 바꾸면 화면에서 어느 작업인지 사라지고, `scripts/migrate_watch.sh` 가 컨테이너 로그를
 * 패턴으로 긁고 있어 **감시 화면이 조용히 깨진다.** 그래서 `tag` 에 그 문자열을
 * 그대로 주고, 같은 id 를 `ctx` 로 **한 번 더** 넘긴다. 중복으로 보이지만 하나는 사람이
 * 읽는 줄이고 하나는 기계가 읽는 칼럼이다.
 *
 * ## 싱크는 비동기 버퍼다 — 여기서 DB 를 기다리지 않는다
 *
 * 로그 한 줄마다 DB 왕복을 걸면 **방금 진행률 핸들러에서 없앤 지연을 다시 들여온다**
 * (항목당 왕복 5회 × 200줄 = 1,000회가 agent 의 15초 제한을 넘겼다). 그래서 `emit` 은
 * 싱크를 **부르기만 하고 기다리지 않으며**, 싱크가 던져도 로그는 찍힌다. 모으고 쓰는
 * 것은 싱크의 몫이다.
 */

export type Level = 'info' | 'warn' | 'error';

/** 이 줄이 무엇에 속하는가. 하나도 모르면 빈 객체다 — 그러면 저장되지 않는다. */
export interface Ctx {
  migrationId?: number | null;
  targetId?: number | null;
  commandId?: number | null;
  vmId?: string | null;
}

export interface Entry extends Ctx {
  at: Date;
  level: Level;
  /** `report` · `prov` · `recovery` 처럼 대괄호 안에 찍히는 말. */
  tag: string;
  text: string;
}

type Sink = (e: Entry) => void;

let sink: Sink | null = null;

/**
 * 기록 싱크를 붙인다. `null` 로 떼면 콘솔만 남는다.
 *
 * **아직 아무도 붙이지 않았다** — 저장할 표(`migration_log_file`)의 DDL 을 기다린다.
 * 붙는 쪽은 모아서 주기적으로 쓰는 구현이어야 한다(위 "싱크는 비동기 버퍼다").
 */
export function setSink(s: Sink | null): void {
  sink = s;
}

function emit(level: Level, tag: string, text: string, ctx?: Ctx): void {
  const line = `[${tag}] ${text}`;
  if (level === 'error') console.error(line);
  else if (level === 'warn') console.warn(line);
  else console.log(line);

  if (sink && ctx && (ctx.migrationId != null || ctx.targetId != null || ctx.commandId != null)) {
    try {
      sink({ at: new Date(), level, tag, text, ...ctx });
    } catch {
      // **로그가 로그 때문에 죽지 않는다.** 싱크가 깨져도 콘솔 줄은 이미 나갔다.
    }
  }
}

export const log = {
  info: (tag: string, text: string, ctx?: Ctx): void => emit('info', tag, text, ctx),
  warn: (tag: string, text: string, ctx?: Ctx): void => emit('warn', tag, text, ctx),
  error: (tag: string, text: string, ctx?: Ctx): void => emit('error', tag, text, ctx),
};
