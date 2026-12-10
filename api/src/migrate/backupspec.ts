import { badRequest, requireObject } from '../errors.js';
import { config } from '../config.js';

/**
 * 포터블 프로그램 spec 검증 — **v2 만 받는다**.
 *
 * rest-api 는 spec 을 **만들지 않는다**(결정 ① — 작업 정의를 저장하지 않는다).
 * 요청이 실어 온 것을 MQ 로 그대로 통과시키고 MQ 가 바이트를 보존한다. 그래서
 * 여기서는 **프로그램이 확실히 깨지는 것만** 막는다.
 *
 * **존재 검사보다 타입 검사가 중요하다.** 프로그램은 모르는 키를 무시하지만
 * **아는 키의 타입이 틀리면 깨진다.**
 *
 * ## v1 을 받지 않되, v1 을 알아보고 말해 준다
 *
 * v1 과 v2 는 네 군데가 **정반대**여서 실수로 섞어 보내기 쉽다.
 *
 * | | v1 (폐기) | v2 |
 * |---|---|---|
 * | 표시 | `version` 없음 | `"version": 2` |
 * | 구조 | 평면형(최상위 `job_name` · `job_id`) | `info[]` 중첩 |
 * | `exclude_dir` | 문자열(세로줄 구분) | **배열** |
 * | `repository_id` | `backup[]` 에 필수 | **없다** |
 *
 * 그래서 v1 모양이 들어오면 **"이건 v1 양식이다" 라고 짚어 주는 400** 을 낸다.
 * 받아 준다는 뜻이 아니라 400 의 이유를 알려 주는 것이다 — 이 둘이 섞이는 실수가
 * 가장 흔할 것이고, 그때 "invalid_field" 만 보면 원인을 찾기 어렵다.
 *
 * ## 지금 저장소 바이너리와 어긋난다 — 의도된 상태다
 *
 * `module_repository/backup/v1.0/ZConLinuxCloudAgent`(v7.1 b1003)는
 * **`backup` 하위 명령이 v1 파서**다. 그래서 당분간 요청은 통과하는데 실행 단계에서
 * backup 이 파싱 실패한다. 사용자가 그것을 알고 v2 로 정했고 v2 바이너리가 올
 * 예정이다 — **그 사이에 나는 실패의 원인이 "바이너리 세대" 라는 것이 로그에
 * 보여야 한다.** `api/src/api/migrations.ts` 의 경고가 그 자리다. 지우지 말 것.
 *
 * (같은 바이너리의 **`recovery` 하위 명령은 이미 v2 를 읽는다** — 인자를 무시하고
 * `/recoveryinfo_v2` 절대 경로로 고정이다. 한 바이너리 안에서 세대가 갈려 있다.)
 *
 * 근거: 벤더 spec 의 `backupinfo.json` · `recoveryinfo.json` 절.
 */
export type SpecVersion = 2;

export function detectVersion(spec: Record<string, unknown>): SpecVersion {
  const v = spec.version;
  if (v === 2) return 2;
  if (v === undefined) {
    // v1 은 version 키가 없다. 그 모양이면 무엇이 v1 인지 짚어 준다.
    throw badRequest('unsupported_spec_version', legacyHint(spec));
  }
  throw badRequest('unsupported_spec_version', `version ${JSON.stringify(v)} 은 모른다 (2 만 받는다)`);
}

/** v1 의 어느 특징 때문에 그렇게 보이는지 알려 준다 — "invalid_field" 만으로는 못 찾는다. */
function legacyHint(spec: Record<string, unknown>): string {
  const marks: string[] = [];
  if (typeof spec.job_id === 'number') marks.push('최상위 job_id');
  if (typeof spec.source_system_name === 'string') marks.push('source_system_name');
  if (typeof spec.exclude_dir === 'string') marks.push('문자열 exclude_dir');
  if (Array.isArray(spec.backup) && spec.backup.some((b) => isObj(b) && 'repository_id' in b)) {
    marks.push('backup[].repository_id');
  }
  const why = marks.length > 0 ? ` (${marks.join(' · ')} 는 v1 양식이다)` : '';
  return `"version": 2 가 필요하다${why}. v1 은 더 이상 받지 않는다`;
}

function isObj(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

export function validate(raw: unknown): { spec: Record<string, unknown>; version: SpecVersion } {
  const spec = requireObject(raw, 'portable spec');
  const version = detectVersion(spec);
  validateV2(spec);
  return { spec, version };
}

// --- v1 (저장소에 있는 바이너리가 읽는 양식) ---------------------------------

// --- v2 (backup · recovery 통합 양식) ----------------------------------------

const OPERATIONS = ['backup', 'recovery'] as const;

function validateV2(spec: Record<string, unknown>): void {
  const op = spec.operation;
  if (typeof op !== 'string' || !(OPERATIONS as readonly string[]).includes(op)) {
    throw badRequest('invalid_field', `operation 은 ${OPERATIONS.join(' | ')} 여야 한다 (v2)`);
  }

  if (!Array.isArray(spec.info) || spec.info.length === 0) {
    throw badRequest('invalid_field', 'info[] 가 필요하다 (v2)');
  }
  const info = requireObject(spec.info[0], 'info[0]');
  for (const key of ['job_name', 'system_name'] as const) {
    if (typeof info[key] !== 'string' || (info[key] as string).length === 0) {
      throw badRequest('invalid_field', `info[0].${key} 는 비어 있지 않은 문자열이어야 한다 (v2)`);
    }
  }

  if (spec.repository !== undefined) {
    forEachItem(spec.repository, 'repository', (repo, i) => {
      // credentials 는 중첩되고 type 을 갖는다. local·인증 없는 NFS 에서는 생략 가능하다.
      if (repo.credentials !== undefined) {
        const c = requireObject(repo.credentials, `repository[${i}].credentials`);
        if (typeof c.type !== 'string' || c.type.length === 0) {
          throw badRequest('invalid_field', `repository[${i}].credentials.type 이 필요하다 (v2)`);
        }
      }
      for (const [key, kind] of [
        ['repository_mount_path', 'string'],
        ['repository_path', 'string'],
        ['repository_type', 'string'],
      ] as const) {
        if (repo[key] !== undefined && typeof repo[key] !== kind) {
          throw badRequest('invalid_field', `repository[${i}].${key} 는 ${kind} 여야 한다 (v2)`);
        }
      }
      if (repo.repository_port !== undefined && !isInt(repo.repository_port)) {
        throw badRequest('invalid_field', `repository[${i}].repository_port 는 정수여야 한다 (v2)`);
      }
    });
  }

  // v2 의 exclude_dir 은 **배열**이다. v1 과 정반대다.
  const listKey = op === 'recovery' ? 'recovery' : 'backup';
  if (spec[listKey] !== undefined) {
    forEachItem(spec[listKey], listKey, (item, i) => {
      requireExclude(item.exclude_dir, `${listKey}[${i}].exclude_dir`);
      // **양쪽에 건다.** 절단은 필드를 읽는 시점에 일어나므로 recovery 도 탄다 —
      // 근거는 `config.mountPointMaxBytes` 주석에 있다.
      requireMountPoint(item.mount_point, `${listKey}[${i}].mount_point`);
      // **backup 에만 건다.** 실측 근거가 backup 뿐이다(아래 주석). recovery 도 같은
      // 규칙일 가능성이 높지만 확인하지 않았고, 확인 안 된 규칙으로 막으면 정상
      // recovery 요청이 400 으로 죽는다 — 막아서 얻는 것보다 잃는 것이 크다.
      if (listKey === 'backup') requireJobLabel(item, `backup[${i}]`);
    });
  }
}

/**
 * `backup[]` · `recovery[]` 의 각 항목은 **이름을 하나 가져야 한다.**
 *
 * 2026-09-28 에 실제 VM 에서 필드를 하나씩 빼며 확인한 결과다. 벤더 포터블
 * 프로그램은 이것이 없으면 `invalid portable backup JSON` 으로 **9ms 만에 exit 1** 이다.
 * 반면 `backup_option` · `repository_mount_path` · `system_directory` · `job_directory`
 * 는 없어도 통과한다 — 즉 **필수인 것은 이 하나**다.
 *
 * `job_name` 도 받는다(같은 시험에서 별칭이 실제로 통하는 것을 확인했다).
 *
 * **`recovery[]` 에는 걸지 않았다.** 시험은 backup 으로만 했다. 같은 규칙일 가능성이
 * 높지만, 확인 안 된 규칙으로 막으면 정상 recovery 가 400 으로 죽는다. recovery 실행을
 * 실제로 돌려 본 뒤 같은 방식으로 확인하고 넣는다.
 *
 * **왜 여기서 막나**: 없으면 명령이 MQ 를 거쳐 VM 까지 내려간 뒤에야 실패한다. 그때는
 * 이미 봉투가 나갔고, agent 는 실패 보고를 올리고, 사람은 "왜 실패했나" 를 VM 로그에서
 * 찾아야 한다. 400 으로 **요청한 사람에게 즉시** 돌려주는 편이 낫다.
 */
function requireJobLabel(item: Record<string, unknown>, where: string): void {
  const name = item.backup_name ?? item.job_name;
  if (typeof name !== 'string' || name.length === 0) {
    throw badRequest(
      'invalid_field',
      `${where}.backup_name 이 필요하다 (job_name 도 받는다). ` +
        '없으면 포터블 프로그램이 invalid portable backup JSON 으로 거부한다',
    );
  }
}

/**
 * `mount_point` 길이 — **벤더가 29바이트에서 잘라 읽는다**(`config.mountPointMaxBytes`).
 *
 * 넘으면 **종료 0 · "완료" 로 보고하면서 요청하지 않은 디렉토리를 백업한다.** 그래서
 * 400 이 아니라 통과시키는 쪽이 훨씬 비싸다 — 복구 때 그 아카이브가 그대로 풀리므로
 * **요청 범위 밖의 파일이 대상 시스템에 쓰인다.**
 *
 * **없을 때는 막지 않는다.** 이 함수는 길이만 본다 — 존재를 요구하는 것은 별개 판단이고
 * (`recoveryspec.ts` 가 `recovery_device` 하나만 요구하는 것과 같은 기준) 그 실측이 없다.
 *
 * 메시지에 **실제 바이트 수와 상한을 함께** 넣는다. "너무 길다" 만 주면 보낸 쪽이 몇
 * 글자를 줄여야 하는지 모르고, 한글 경로에서는 글자 수로 세다가 다시 걸린다.
 */
function requireMountPoint(v: unknown, where: string): void {
  if (v === undefined || v === null) return;
  if (typeof v !== 'string') {
    throw badRequest('invalid_field', `${where} 는 문자열이어야 한다`);
  }
  const max = config.mountPointMaxBytes;
  if (max <= 0) return; // 0 은 검사를 끈 것이다(기본값이 아니다)
  const bytes = Buffer.byteLength(v, 'utf8');
  if (bytes > max) {
    throw badRequest(
      'mount_point_too_long',
      `${where} 가 ${bytes}바이트다 (상한 ${max}). 벤더 프로그램이 ${max}바이트에서 ` +
        '**잘라 읽고**, 잘린 경로가 존재하면 **종료 0 · "완료" 로 보고하면서 요청하지 않은 ' +
        '디렉토리를 백업한다. 더 짧은 마운트 지점을 쓰거나 MIG_MOUNT_POINT_MAX 로 상한을 바꿔라',
    );
  }
}

// --- 공통 --------------------------------------------------------------------

function requireExclude(v: unknown, where: string): void {
  if (v === undefined) return;
  if (Array.isArray(v)) return;
  throw badRequest(
    'invalid_field',
    typeof v === 'string'
      ? `${where} 는 배열이어야 한다. 문자열은 v1 양식이다 — 여러 개는 ["/a", "/b"] 로 적는다`
      : `${where} 는 배열이어야 한다`,
  );
}

function forEachItem(
  raw: unknown,
  name: string,
  fn: (item: Record<string, unknown>, i: number) => void,
): void {
  if (!Array.isArray(raw)) throw badRequest('invalid_field', `${name} 은 배열이어야 한다`);
  raw.forEach((x, i) => fn(requireObject(x, `${name}[${i}]`), i));
}

function isInt(v: unknown): boolean {
  return typeof v === 'number' && Number.isSafeInteger(v);
}
