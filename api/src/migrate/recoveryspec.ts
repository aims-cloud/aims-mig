import { HttpError, badRequest, requireObject } from '../errors.js';
import * as backupspec from './backupspec.js';

/**
 * `targets[i].recovery` 검증 — **요청을 받을 때 본다**.
 *
 * backup 사양(`body.backup`)은 `POST /migrations` 에서 이미 검사한다. recovery 사양은
 * 그러지 않았다. 그래서 **VM 을 만들고 백업을 다 돌린 뒤**에야 드러났다 —
 * `recovery.dispatch()` 가 `recoverySpecOf()` 로 꺼내 보고 없으면 그 target 을
 * `failed` 로 내린다(`'요청에 recovery 사양이 없다'`). 그 시점에는 이미
 *
 *   * 대상 VM 이 만들어져 **과금되고 있고**
 *   * source VM 의 백업이 **끝까지 돌았고**(실측 수십 분)
 *   * 저장소에 백업 이미지가 쌓여 있다
 *
 * 전부 recovery 를 걸 수 없다는 것이 **요청을 받던 순간에 이미 정해져 있었는데도** 그렇다.
 * 400 으로 요청한 사람에게 즉시 돌려주는 쪽이 낫다 — `backupspec.ts` 가 같은 이유로 그렇게 한다.
 *
 * ## 무엇을 막고 무엇을 통과시키나
 *
 * rest-api 는 사양을 **만들지 않는다**(결정 ① — 작업 정의를 저장하지 않는다). 그래서
 * 여기서도 **확실히 깨지는 것만** 막는다. 기준은 셋이다:
 *
 *   1. **우리 코드가 요구하는 것** — `recoverySpecOf()` 는 객체만 받는다(배열·문자열은
 *      그대로 버린다). 그 모양을 여기서 본다.
 *   2. **벤더 문서가 열거한 것** — 벤더 spec 의 `recoveryinfo.json`.
 *   3. **지난 요청 48건에 전부 있던 것** — 아래 실측.
 *
 * ## 과거 요청으로 재어 봤다 (2026-10-12)
 *
 * `migration.tRequest` 18건(= 지금 남아 있는 전부)을 세었다:
 *
 * | | 결과 |
 * |---|---|
 * | `targets[].recovery` 가 객체인 것 | **16건** — 아래 규칙을 전부 통과한다 |
 * | 객체가 아닌 것 | **2건**(59 는 문자열, 60 은 `[{"없는필드":1}]` 배열) |
 * | `recovery[]` 항목 | 48개 — `backup_name`·`mount_point`·`recovery_device`·`filesystem_type`·`recovery_mode`·`merge_partition`·`incremental_sync_mode`·`auto_last_backup_file` 이 **48/48** |
 * | `recovery_option[]` 항목 | 16개 — `kernel_version`·`update_kernel`·`post_recovery_action` 이 **16/16** |
 *
 * 즉 **정상 요청 중 이 검사에 걸리는 것은 하나도 없고**, 걸리는 2건은 검증 장치를
 * 시험하려고 일부러 깨뜨린 요청이다(59·60, 둘 다 `failed`). `job_name` 가드를 넣을 때와
 * 같은 방식으로 재었다 — 막는 장치를 넣기 전에 **그것이 과거의 정상 요청을 거절하지
 * 않는지** 먼저 센다.
 *
 * `recovery[]` 항목에서 **존재를 요구하는 것은 `recovery_device` 하나**다. 48/48 인
 * 나머지 일곱 개는 타입만 본다 — 48건은 **한 시험 환경이 만든 요청들**이라 "항상 있다"
 * 의 근거로는 약하다. `recovery_device` 만 다른 근거가 둘 더 있다: 벤더 문서가 *"복구
 * 대상 블록 장치"* 로 적고 **기본값이 없으며**, 우리 쪽은 이 값 하나 때문에 인벤토리를
 * 최대 15분 기다린다(`MIG_RECOVERY_WAIT_SEC`, `recovery.ts` 머리말). 그것이 없으면
 * 기다릴 이유 자체가 없다.
 *
 * **정상 요청이 이 검사에 걸리면 검사를 고쳐라.** 그때는 위 표를 다시 재고, 무엇이
 * 걸렸는지와 왜 정상인지를 여기에 적는다.
 */

/** `recovery_option[0].post_recovery_action` — 벤더 문서가 열거한 셋. */
const POST_ACTIONS = ['none', 'reboot', 'shutdown'] as const;
/** `recovery_option[0].update_kernel` — 벤더 문서가 열거한 둘. */
const UPDATE_KERNEL = ['none', 'update'] as const;

/**
 * 모든 target 의 recovery 사양을 본다. 하나라도 틀리면 **그 자리에서** 던진다 —
 * 요청 하나가 통째로 거절되어야 한다. target 하나만 빼고 시작하면 사람은 나머지가
 * 왜 안 도는지 나중에 찾게 된다.
 */
export function validateAll(targets: Record<string, unknown>[]): void {
  targets.forEach((t, i) => validate(t.recovery, `targets[${i}].recovery`));
}

export function validate(raw: unknown, where: string): Record<string, unknown> {
  if (raw === undefined || raw === null) {
    throw badRequest(
      'recovery_spec_required',
      `${where} 에 복구 사양(v2)을 실어야 한다 — 없으면 VM 과 백업까지 다 만든 뒤에 ` +
        '복구만 못 하고 끝난다. rest-api 는 이 사양을 만들지 않는다',
    );
  }
  // **객체여야 한다.** 배열로 보내면 `recoverySpecOf()` 가 조용히 버린다(실측: 요청 60).
  const spec = requireObject(raw, where);

  // version·operation·info[]·repository[]·recovery[].exclude_dir 은 backup 과 같은
  // v2 검사다. 두 번 적지 않는다 — 양쪽이 갈라지면 어느 쪽이 맞는지 알 수 없다.
  prefix(where, () => backupspec.validate(spec));

  // **operation 이 recovery 여야 한다.** `backupspec` 은 backup·recovery 둘 다 받으므로
  // 여기서 좁힌다. backup 사양을 그대로 붙여 넣는 실수가 가장 흔할 것이고, 그러면
  // 명령은 VM 까지 내려간 뒤 거부된다.
  if (spec.operation !== 'recovery') {
    throw badRequest(
      'invalid_field',
      `${where}.operation 은 "recovery" 여야 한다 (받은 값: ${JSON.stringify(spec.operation)}) — ` +
        'backup 사양을 여기에 넣지 않는다',
    );
  }

  const list = spec.recovery;
  if (!Array.isArray(list) || list.length === 0) {
    throw badRequest('invalid_field', `${where}.recovery[] 가 비어 있지 않은 배열이어야 한다`);
  }
  list.forEach((item, i) => validateItem(requireObject(item, `${where}.recovery[${i}]`), `${where}.recovery[${i}]`));

  if (spec.recovery_option !== undefined) {
    if (!Array.isArray(spec.recovery_option)) {
      throw badRequest('invalid_field', `${where}.recovery_option 은 배열이어야 한다`);
    }
    spec.recovery_option.forEach((o, i) =>
      validateOption(requireObject(o, `${where}.recovery_option[${i}]`), `${where}.recovery_option[${i}]`),
    );
  }
  return spec;
}

function validateItem(item: Record<string, unknown>, where: string): void {
  // 있어야 하는 하나. 머리말의 근거 셋이 여기에만 다 모인다.
  const dev = item.recovery_device;
  if (typeof dev !== 'string' || dev.length === 0) {
    throw badRequest(
      'invalid_field',
      `${where}.recovery_device 가 필요하다 (복구 대상 블록 장치, 예: "/dev/vda1") — ` +
        '기본값이 없고, 이 값을 정하려고 인벤토리를 기다린다',
    );
  }
  for (const key of ['backup_name', 'mount_point', 'filesystem_type', 'recovery_mode', 'manual_backup_file'] as const) {
    if (item[key] !== undefined && typeof item[key] !== 'string') {
      throw badRequest('invalid_field', `${where}.${key} 는 문자열이어야 한다`);
    }
  }
  for (const key of ['merge_partition', 'incremental_sync_mode', 'auto_last_backup_file'] as const) {
    if (item[key] !== undefined && typeof item[key] !== 'boolean') {
      throw badRequest('invalid_field', `${where}.${key} 는 true · false 여야 한다`);
    }
  }
}

/**
 * `recovery_option[]` — **열거값을 본다.**
 *
 * 오타가 조용히 지나가면 가장 비싸게 끝나는 자리다. `post_recovery_action` 을
 * `"Reboot"` 로 적으면 복구는 성공하는데 기계가 복구된 디스크로 올라오지 않고,
 * `update_kernel` 오타는 커널이 갱신되지 않은 채 끝난다. 둘 다 **실패가 아니라
 * "성공했는데 쓸 수 없는 VM"** 이라 알아채는 데 오래 걸린다.
 *
 * 열거값의 근거는 벤더 spec 의 주석이다 — *"none, reboot, shutdown"* ·
 * *"none: 복구된 커널 유지, update: ..."*. **벤더가 값을 더 받는 것이 확인되면 여기를
 * 늘려라**(막혀서 정상 요청이 400 이 되는 쪽이 이 검사의 유일한 위험이다).
 */
function validateOption(opt: Record<string, unknown>, where: string): void {
  if (opt.kernel_version !== undefined && typeof opt.kernel_version !== 'string') {
    throw badRequest('invalid_field', `${where}.kernel_version 은 문자열이어야 한다 (자동 선택은 "")`);
  }
  enumOf(opt.post_recovery_action, POST_ACTIONS, `${where}.post_recovery_action`);
  enumOf(opt.update_kernel, UPDATE_KERNEL, `${where}.update_kernel`);
}

function enumOf(v: unknown, allowed: readonly string[], where: string): void {
  if (v === undefined) return;
  if (typeof v !== 'string' || !allowed.includes(v)) {
    throw badRequest(
      'invalid_field',
      `${where} 는 ${allowed.join(' | ')} 중 하나여야 한다 (받은 값: ${JSON.stringify(v)})`,
    );
  }
}

/**
 * `backupspec` 이 던지는 400 에 **어느 target 인지**를 붙인다.
 *
 * 그쪽 메시지는 `info[0].job_name ...` 처럼 사양 안의 경로만 말한다. target 이 여럿이면
 * 그것만으로는 어느 것을 고쳐야 할지 모른다.
 */
function prefix<T>(where: string, fn: () => T): T {
  try {
    return fn();
  } catch (err) {
    if (err instanceof HttpError && typeof err.detail === 'string') {
      throw new HttpError(err.status, err.reason, `${where}: ${err.detail}`);
    }
    throw err;
  }
}
