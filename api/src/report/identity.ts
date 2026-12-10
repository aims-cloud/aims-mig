import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';

/**
 * 등록 신원 — rest-api 의 독립 교차 검증 (설계서 §9.3).
 *
 * agent 쪽 복원본 방어는 1·2·3차가 **전부 agent 안에** 있다. 복원본의 agent 는
 * 자기가 복원본인 줄 모를 수 있다 — 1차 방어(부팅 시 `state/` 삭제)가 걸리지
 * 않았으면 source 의 신원을 그대로 들고 와 `reason=startup` 으로 신고한다.
 * 그 경우를 잡는 것은 여기뿐이다. 그래서 **agent 의 `reason` 은 참고값이고,
 * 판정 근거는 "이전 등록과 무엇이 달라졌는가" 다.**
 */

export type Verdict =
  | 'first_seen'
  | 'same'
  | 'restored'
  | 'disk_clone'
  | 'token_reuse'
  | 'weak_conflict'
  | 'inconclusive'
  /** 역조회가 여러 VM 을 가리켰다. **고르지 않고 거절한다** — 아래 `findByIdentity` 참고 */
  | 'ambiguous';

export interface Claim {
  instanceUuid?: string;
  machineUuid?: string;
  productUuid?: string;
  hostname?: string;
  migRequest?: string;
  migSeq?: number;
  /** 이번 부팅에 **못 읽어서** 판정에서 빼야 하는 항목. "틀렸다" 가 아니라 "모른다" 다. */
  skipped: string[];
}

interface StoredRow extends RowDataPacket {
  sInstanceUUID: string | null;
  sMachineUUID: string | null;
  sProductUUID: string | null;
  sHostname: string | null;
}

export interface Evaluation {
  verdict: Verdict;
  accepted: boolean;
  /** rest-api 가 계산한 차이. agent 가 보낸 mismatch 와 섞지 않는다. */
  diff: { field: string; stored: string; now: string }[];
}

/**
 * 복구 맥락 — **지문이 안 움직이는 복원본을 알아보기 위한 보조 기준선.**
 *
 * `evaluate` 의 본 판정은 "이전 등록과 무엇이 달라졌는가" 다. 그런데 rest-api 가
 * **디스크에서 받는 값은 `machine_uuid` 하나**이고 그것은 `/etc/machine-id` 라
 * 이미지에 구워져 복제된다(`findByIdentity` 의 표). 원본과 대상이 같은 골든
 * 이미지에서 나왔으면 복구로 디스크가 바뀌어도 그 값이 안 바뀌어 **달라진 것이
 * 하나도 없다.**
 *
 * 그래서 **디스크와 함께 움직이는 기준선**을 하나 더 쓴다 — 복원 디스크가 들고 온
 * 원본의 `vm_id` 다. `vm_id` 는 우리가 발급한 값이라 이미지에 박히지 않고 VM 마다
 * 고유해서, 원본 디스크 없이는 들고 올 수 없다.
 *
 * **`awaiting`·`sourceVmId` 는 rest-api 자기 표에서 읽는다**(`restoreContext`).
 * `previousVmId` 만 agent 가 보낸 값인데, **판단이 아니라 대조용 값**이다 — agent 는
 * 자기가 버리는 `vm_id` 를 적어 보내고, 그것이 *이 migration 의 원본*인지는 여기서
 * 우리 표로 확인한다. 「판정 근거는 agent 의 말이 아니다」(위 머리글)를 지킨다.
 */
export interface RestoreHint {
  /** 이 VM 의 target 이 복구를 마치고 **복원본의 재등록을 기다리는 중**인가. */
  awaiting: boolean;
  /** 그 migration 의 원본 `vm_id`. 없으면(`NULL`) 이 보조 기준선은 쓰지 않는다. */
  sourceVmId: string | null;
  /** agent 가 버린다고 신고한 `vm_id`. 대조만 한다. */
  previousVmId?: string;
}

/**
 * 식별자는 두 등급이다. **어긋남의 무게와 일치의 무게가 다르다.**
 *
 * 1등급(변별력 있음) — `machine_uuid`(디스크의 신원) · `instance_uuid`(클라우드의 신원).
 * 이 둘은 기계마다 다르다. **일치하면 같은 기계로 봐도 된다.**
 *
 * 2등급(뒷받침만) — `product_uuid`. DMI 에서 읽는데 환경에 따라 **기계를 구분하지
 * 못한다.** 어긋나면 다른 기계라는 뜻이지만, **일치한다고 같은 기계라는 뜻은 아니다.**
 *
 * 2026-09-22 시험에서 실제로 걸렸다: 같은 호스트의 centos:6 컨테이너 둘이
 * `machine_uuid`·`instance_uuid` 는 못 읽고 `product_uuid` 만 읽었는데 **그 값이
 * 호스트 DMI 라 서로 같았다.** 1등급을 못 봤는데도 "강한 식별자 하나가 맞았으니 same"
 * 으로 끝내서 hostname 검사로 내려가지 않았고, **두 컨테이너가 같은 vm_id 를 받았다.**
 * 그래서 등급을 나눈다 — 2등급의 일치는 hostname 대비를 **막지 못한다.**
 */
const TIER1 = [
  ['instance_uuid', 'sInstanceUUID', 'instanceUuid'],
  ['machine_uuid', 'sMachineUUID', 'machineUuid'],
] as const;
const TIER2 = [['product_uuid', 'sProductUUID', 'productUuid']] as const;
const STRONG = [...TIER1, ...TIER2];
const TIER1_FIELDS: readonly string[] = TIER1.map(([wire]) => wire);

export async function load(vmId: string): Promise<StoredRow | undefined> {
  const [rows] = await pool.query<StoredRow[]>(
    `SELECT sInstanceUUID, sMachineUUID, sProductUUID, sHostname
       FROM vm_identity WHERE sVMID = ?`,
    [vmId],
  );
  return rows[0];
}

/**
 * **이 VM 이 복구 직후의 재등록을 기다리는 target 인가**, 그렇다면 그 migration 의 원본은 누구인가.
 *
 * 전부 rest-api 자기 기록이다. 두 조건을 함께 본다:
 *
 * | | |
 * |---|---|
 * | `sStatus = 'rebooting'` | 복구 완료 보고에 `reboot_expected` 가 붙어 rest-api 가 직접 세운 상태(`report/routes.ts`) |
 * | `recovery.start` 가 `complete` | 복구 프로그램이 끝났다고 보고했다 |
 *
 * **이것이 복구 전 재등록을 구조적으로 걸러 낸다.** `rebooting` 은 복구가 끝난 뒤에만
 * 세워지므로(실측 2026-12-02 migration 3: 완료 `08:25:12` → 복원본 등록 `08:25:32`),
 * 그 앞의 재등록은 이 함수가 `awaiting: false` 로 답한다.
 *
 * `recoveryKind` 를 **인자로 받는다** — 이 파일에 `config` 를 들이지 않기 위해서다.
 * 신원 판정은 설정에 의존하지 않는 순수 비교로 남겨 둔다.
 */
export async function restoreContext(vmId: string, recoveryKind: string): Promise<RestoreHint> {
  const [rows] = await pool.query<(RowDataPacket & {
    sSourceVMID: string | null;
    nRecoveryDone: number;
  })[]>(
    `SELECT m.sSourceVMID,
            (SELECT COUNT(*) FROM migration_command c
              WHERE c.nTargetID = t.nID AND c.sKind = ? AND c.sRunStatus = 'complete')
              AS nRecoveryDone
       FROM migration_target t
       JOIN migration m ON m.nID = t.nMigrationID
      WHERE t.sVMID = ? AND t.sStatus = 'rebooting'
      ORDER BY t.nID DESC LIMIT 1`,
    [recoveryKind, vmId],
  );
  const row = rows[0];
  return {
    awaiting: !!row && Number(row.nRecoveryDone) > 0,
    sourceVmId: row?.sSourceVMID ?? null,
  };
}

/**
 * **신원값으로 vm_id 를 거꾸로 찾는다.** 토큰 없이 온 등록에만 쓴다.
 *
 * 토큰이 있으면 그것이 곧 "너는 이 vm_id 다" 이므로 이 함수가 필요 없다. 관문을 없애면
 * 그 답을 잃어버려서, 지문으로 "아까 그 VM 인가" 를 찾아야 한다. 안 그러면 같은 VM 이
 * 재부팅할 때마다 새 vm_id 를 받아 **유령 VM 이 쌓인다.**
 *
 * ## 무엇으로 찾나 — 디스크에 구워진 값은 못 쓴다
 *
 * 현장은 **하나의 이미지로 VM 을 계속 찍어 낸다**. 그래서:
 *
 * | 값 | 출처 | 복제되나 |
 * |---|---|---|
 * | `machine_uuid` (`/etc/machine-id`) | **디스크에 구워짐** | **복제된다** — systemd 는 그 파일이 비어 있을 때만 새로 만든다 |
 * | `product_uuid` (DMI/SMBIOS) | **하이퍼바이저가 붙임** | 안 된다 (VM 마다 다르다) |
 * | `instance_uuid` (클라우드 메타데이터) | **플랫폼이 붙임** | 안 된다 |
 *
 * 그래서 **`machine_uuid` 단독으로는 찾지 않는다.** 이미지에서 찍어 낸 VM 전부가 같은
 * 값을 갖고 있어 아무나 하나 고르면 남의 명령을 가져간다(2026-09-22 사고와 같은 모양).
 *
 * `product_uuid` 는 *비교*(`evaluate`)에서는 2등급이다 — 컨테이너들이 호스트의 DMI 를
 * 공유해 "같다" 를 증명하지 못하기 때문이다. **그러나 *역조회* 에서는 쓸 수 있다.**
 * 둘은 다른 질문이다:
 *
 * - 비교: "같은 기계인가?" → 값이 같다고 같은 기계라 할 수 없다 (2등급)
 * - 역조회: "이 값을 가진 VM 이 **하나뿐인가**?" → 둘 이상이면 **거절**하므로 안전하다
 *
 * 즉 아래 "둘 이상이면 거절" 규칙이 2등급 값을 역조회에 쓸 수 있게 해 주는 장치다.
 *
 * ## 순서
 *
 * 강한 것부터 본다. 한 단계에서 **정확히 하나**가 나오면 그것이 답이고, **둘 이상**이면
 * 거기서 멈추고 `ambiguous` 다 — 다음 단계로 내려가지 않는다. 이미 그 단계에서 신원이
 * 겹쳤다는 뜻이라, 더 약한 값으로 갈라 봐야 근거가 더 나빠질 뿐이다.
 *
 * 1. `instance_uuid`
 * 2. `product_uuid`
 * 3. `machine_uuid` **+** `hostname` (둘 다 일치할 때만)
 *
 * 3번에 `hostname` 을 묶은 이유: 골든 이미지 사고에서도 hostname 은 보통 다르다
 * (cloud-init 이나 설치 때 정한다). `machine_uuid` 만으로는 이미지에서 나온 VM 이 전부
 * 걸리지만, hostname 까지 같아야 하면 실제로 같은 VM 일 가능성이 크게 오른다.
 *
 * 아무 단계도 맞지 않으면 `undefined` — **처음 보는 VM** 이므로 새 vm_id 를 준다.
 */
export async function findByIdentity(
  claim: Claim,
): Promise<{ vmId: string } | { ambiguous: string[]; by: string } | undefined> {
  const steps: { by: string; where: string; args: string[] }[] = [];
  if (claim.instanceUuid) {
    steps.push({ by: 'instance_uuid', where: 'sInstanceUUID = ?', args: [claim.instanceUuid] });
  }
  if (claim.productUuid) {
    steps.push({ by: 'product_uuid', where: 'sProductUUID = ?', args: [claim.productUuid] });
  }
  if (claim.machineUuid && claim.hostname) {
    steps.push({
      by: 'machine_uuid+hostname',
      where: 'sMachineUUID = ? AND sHostname = ?',
      args: [claim.machineUuid, claim.hostname],
    });
  }

  for (const step of steps) {
    const [rows] = await pool.query<(RowDataPacket & { sVMID: string })[]>(
      `SELECT sVMID FROM vm_identity WHERE ${step.where}`,
      step.args,
    );
    if (rows.length === 1) return { vmId: rows[0]!.sVMID };
    if (rows.length > 1) {
      // 고르지 않는다. 조용히 하나를 고르면 A 에게 갈 명령을 B 가 가져가 ack 하고
      // 화면에는 정상 완료로 보인다 — 되돌릴 수 없는 종류의 실수다.
      return { ambiguous: rows.map((r) => r.sVMID), by: step.by };
    }
  }
  return undefined;
}

/**
 * 역조회가 갈리는 바람에 **vm_id 를 정하지도 못한 채** 거절한 등록을 남긴다.
 *
 * 보통의 `record()` 는 vm_id 가 정해진 뒤에 부른다. 이 경우는 그 전에 막히는데,
 * **그래도 남겨야 한다** — 남기지 않으면 관리자 눈에는 "VM 이 안 붙는다" 만 보이고
 * 원인(이미지에서 machine-id 를 안 비웠다)은 아무 데도 안 나타난다.
 *
 * `sVMID` 에는 **후보들을 적는다**(`ambiguous:` 접두사). 실재하는 vm_id 가 아니므로
 * 그것으로 조회하면 안 되고, 화면에서 "이 둘 사이에서 갈렸다" 를 보여 주기 위한 것이다.
 * 칼럼이 128자라 넘치면 자른다 — 잘려도 몇 개였는지는 `tDiff` 에 남는다.
 */
export async function recordAmbiguous(
  found: { ambiguous: string[]; by: string },
  ctx: { reason: string; mismatch: unknown[]; claim: Claim },
): Promise<void> {
  const label = `ambiguous:${found.ambiguous.join(',')}`.slice(0, 128);
  await pool.execute<ResultSetHeader>(
    `INSERT INTO vm_identity_event
       (sVMID, sVerdict, bAccepted, sReason, sTokenKind, nTokenID, sPreviousVMID,
        tDiff, tMismatch, tSkipped, sHostname)
     VALUES (?, 'ambiguous', 0, ?, 'none', NULL, NULL, ?, ?, ?, ?)`,
    [
      label,
      ctx.reason,
      JSON.stringify({ matched_by: found.by, candidates: found.ambiguous }),
      JSON.stringify(ctx.mismatch),
      JSON.stringify(ctx.claim.skipped),
      ctx.claim.hostname ?? null,
    ],
  );
}

/**
 * 판정.
 *
 * **양쪽이 다 아는 항목만 비교한다.** 저장된 값이 NULL 이거나, 이번에 안 왔거나,
 * `skipped` 에 있으면 비교하지 않는다 — NULL 은 "틀렸다" 가 아니라 "아직 모른다" 다.
 *
 * 충돌이면 **거절한다.** 등록을 거절하는 것은 되돌릴 수 있다(VM 이 제 enroll 토큰으로
 * 다시 붙으면 된다). 잘못 받아 주는 것은 되돌릴 수 없다 — 두 VM 이 한 vm_id 를 갖게
 * 되면 먼저 long-poll 한 쪽이 남의 명령을 가져가고 화면에는 정상으로 보인다.
 */
export function evaluate(
  stored: StoredRow | undefined,
  claim: Claim,
  hint?: RestoreHint,
): Evaluation {
  if (!stored) return { verdict: 'first_seen', accepted: true, diff: [] };

  const skipped = new Set(claim.skipped);
  const diff: Evaluation['diff'] = [];
  // **1등급을 몇 개 비교했는지**만 센다. 2등급의 일치는 판단 근거가 아니다.
  let comparedTier1 = 0;
  const changed = new Set<string>();
  // **무엇을 실제로 비교했는지**도 남긴다. `changed` 에 없다는 것은 "같았다" 일 수도
  // "비교할 수 없었다" 일 수도 있어서, 둘을 구분하지 못하면 판정이 뒤집힌다.
  const compared = new Set<string>();

  for (const [wire, col, key] of STRONG) {
    const before = stored[col];
    const now = claim[key];
    // 양쪽이 다 알 때만 본다. 값이 없는 것은 "틀렸다" 가 아니라 "모른다" 다 —
    // agent 는 못 읽은 필드를 skipped 에 넣기도 하고 그냥 빼고 보내기도 한다.
    if (!before || !now || skipped.has(wire)) continue;
    if (TIER1_FIELDS.includes(wire)) comparedTier1++;
    compared.add(wire);
    if (before !== now) {
      diff.push({ field: wire, stored: before, now });
      changed.add(wire);
    }
  }

  if (changed.size > 0) {
    // 지문 읽기 (§3.3):
    //   instance 는 새 값인데 machine 은 그대로 → 디스크가 **다른 인스턴스로** 옮겨갔다
    //   machine 만 바뀜 → 같은 인스턴스에 **디스크가 바뀌었다**
    //   둘 다 바뀜 → 애초에 다른 기계가 같은 토큰을 들고 온 것
    const inst = changed.has('instance_uuid');
    const mach = changed.has('machine_uuid');

    // ── 마이그레이션이 성공하면 **바로 이 모양**이 된다 (2026-09-30 실측) ──────
    //
    // 복구용 VM 은 같은 Nova 인스턴스로 남은 채 **원본의 디스크를 얻는다.** 그래서
    // `instance_uuid` 는 그대로이고 `machine_uuid` 가 원본 것으로 바뀐다. 실측:
    //
    //   저장된 machine_uuid  acf2474603a140be98b570b7d2d2b7e2  ← 인스턴스 UUID 에서 하이픈 뺀 값
    //   복구 뒤              e910357506604d4fac69810851e0e96e  ← 원본 VM 의 것과 정확히 일치
    //   instance_uuid        안 바뀜
    //
    // 이것을 `disk_clone` 으로 거절하던 동안 **복구를 마친 VM 이 제어 평면에 돌아오지
    // 못하고 등록을 105회 재시도했다.** 지문 규칙이 이 제품의 주 경로를 "의심스러운
    // 복제" 로 분류하고 있었던 것이다.
    //
    // **`instance_uuid` 를 실제로 비교해서 같았다는 것이 근거다.** 그것이 "같은 Nova
    // 인스턴스" 의 증거이고, 진짜 디스크 복제는 인스턴스도 다르다(그때는 둘 다 바뀌어
    // `token_reuse` 가 된다). 비교하지 못했으면 근거가 없으므로 `disk_clone` 으로 남긴다.
    //
    // **vm_id 를 새로 내지 않는다.** 이 VM 은 그 target 자신이고 그 `vm_id` 의 주인이다.
    // 원본은 자기 `vm_id` 를 따로 갖고 있어 충돌하지 않는다 — 두 VM 이 한 `vm_id` 를
    // 갖는 위험(`routes.ts` 주석)은 여기에 해당하지 않는다.
    //
    // 판정 이름은 `restored` 를 쓴다. 새 값을 넣으려면 DB CHECK 제약을 고쳐야 하고
    // (`sVerdict in (...)` 여덟 값) 그것은 `db/` 영역이다. 같은 `restored` 가
    // `bAccepted` 로 갈리므로 **이력을 읽을 때 `bAccepted` 를 함께 봐야 한다.**
    if (mach && !inst && compared.has('instance_uuid')) {
      return { verdict: 'restored', accepted: true, diff };
    }

    const verdict: Verdict =
      inst && !mach ? 'restored' : mach && !inst ? 'disk_clone' : 'token_reuse';
    return { verdict, accepted: false, diff };
  }

  // ── 달라진 것이 하나도 없는 복원본 ────────────────────────────────────────
  //
  // 위 델타 규칙은 **`machine_uuid` 가 바뀌는 것**만 본다. 그런데 그 값은
  // `/etc/machine-id` 이고 systemd 는 그 파일이 **비어 있을 때만** 새로 만든다 —
  // 즉 이미지에 값이 박혀 있으면 그 이미지로 찍어 낸 VM 전부가 같은 값을 갖는다
  // (`findByIdentity` 의 표). 원본과 대상이 그 이미지를 공유하면 복구로 디스크가
  // 바뀌어도 **값이 원래부터 원본 것**이라 변화가 없다. rest-api 가 디스크에서
  // 받는 값은 이것뿐이므로, 그때 델타는 아무것도 못 본다.
  //
  // 실측 2026-12-02 migration 3 — 원본 `vm-2404791111f4` · 대상 `vm-c53ce44789e3` 의
  // `machine_uuid` 가 둘 다 `95e942b8ac0905fcc6dacd245afb2e47`(랩 VM 세 대가 한
  // 이미지에서 복제됐다):
  //
  // | 시각 | 일 |
  // |---|---|
  // | 08:25:12 | `recovery.start` complete → target `rebooting` |
  // | 08:25:18 | **복원본이 정상 부팅**(agent active, 데이터 일치) |
  // | 08:25:32 | 등록 도착. `tDiff: []` → `same` 판정 |
  // | 08:35:14 | `MIG_REBOOT_WAIT_SEC` 602초 초과로 **실패 처리** |
  //
  // agent 쪽은 같은 부팅에서 제대로 알아봤다 — 그쪽 기준선은
  // `state/identity.json` 이고 **그 파일이 복원 디스크를 타고 함께 온다**
  // (`instance_uuid` cb2cc951→a02e9e82). rest-api 의 기준선(`vm_identity[대상]`)은
  // 같은 클라우드 인스턴스의 기록이라 움직이지 않는다. **두 쪽이 다른 기준선을
  // 쓰는 것이 이 결함의 뿌리다.**
  //
  // 그래서 디스크와 함께 움직이는 기준선을 하나 더 본다 — **복원 디스크가 들고 온
  // 원본의 `vm_id`**. 셋이 다 맞아야 한다:
  //
  //   ① 우리가 그 target 에 복구 후 재부팅을 지시해 놓고 기다리는 중이다 (`hint.awaiting`)
  //   ② 같은 클라우드 인스턴스다 (`instance_uuid` 를 **실제로 비교해서** 같았다)
  //   ③ 그 디스크가 **이 migration 의 원본** `vm_id` 를 들고 있다
  //
  // **②를 뺄 수 없다.** 그것이 "디스크만 바뀌었고 기계는 그대로" 의 증거다. 비교하지
  // 못했으면 근거가 없다(위 델타 규칙도 같은 조건을 요구한다).
  //
  // **③이 복구 실패를 걸러 낸다.** 복원 루트가 뜨지 못해 **옛 루트(복구 환경)가
  // 되살아나면** 그 디스크의 state 는 대상 자신의 `vm_id` 이므로 ③이 성립하지 않고,
  // `settleStuckReboots` 의 상한에서 정상 실패한다. 이미지가 같을 때 델타 규칙은
  // 이 둘을 **원리적으로** 구분할 수 없다 — `machine_uuid` 에 정보가 없기 때문이다.
  //
  // **이 분기는 `same` 을 `restored` 로 바꿀 수만 있다.** 위 `changed.size > 0`
  // 블록이 먼저 return 하므로 `restored`·`disk_clone`·`token_reuse` 판정은 건드리지
  // 못하고, `compared.has('instance_uuid')` 를 요구하므로 `comparedTier1 >= 1` 이라
  // 아래 hostname 경로(`weak_conflict`)로도 내려가던 자리가 아니다. 이미지가 다른
  // 기존 경로(실측 31건)는 코드 경로가 그대로다.
  //
  // **유효기간이 있다.** ③은 복원 디스크의 `state/` 가 부팅 때까지 남아 있는 데
  // 기댄다 — agent 의 1차 방어(부팅 전 purge)가 돌면 그 값이 안 온다. 2026-12-03
  // 실측으로 1차 방어는 아직 돌지 않는다(복원본에 `state.orphan.<ts>` 가 생겼다 =
  // 부팅 후 3차 방어가 처리했다. `mig_agent/internal/identity/purge.go` 의
  // "31 recoveries, zero no_vm_id, 15 days" 와 같은 상태다). **1차 방어를 살리는
  // 작업과 반드시 함께 다뤄야 한다** — 한계는
  // `docs/복원본-판정-한계-2026-12-03.md` 에 적어 두었다.
  if (
    hint?.awaiting &&
    hint.sourceVmId &&
    hint.previousVmId === hint.sourceVmId &&
    compared.has('instance_uuid') &&
    !changed.has('instance_uuid')
  ) {
    return { verdict: 'restored', accepted: true, diff };
  }

  if (comparedTier1 > 0) return { verdict: 'same', accepted: true, diff: [] };

  // 1등급을 하나도 비교할 수 없었다(CentOS 6 은 /etc/machine-id 가 없고, 클라우드
  // 메타데이터가 없는 환경은 instance_uuid 도 못 읽는다). `product_uuid` 가 맞았더라도
  // 여기로 내려온다 — 그것은 기계를 구분하지 못하는 값일 수 있다(위 주석).
  // 그럴 때만 hostname 을 본다 — 약한 단서지만, 같은 토큰에 다른 hostname 이면
  // 받아 주는 쪽이 더 위험하다.
  //
  // 대가: **hostname 을 바꾼 VM 이 한 번 막힌다.** 오판으로 확인되면 그 vm_id 의
  // vm_identity 행을 지우면 다음 등록이 "처음 본 VM" 으로 통과한다(0002 마이그레이션
  // 파일 맨 아래 운영 메모).
  if (stored.sHostname && claim.hostname && !skipped.has('hostname')) {
    if (stored.sHostname !== claim.hostname) {
      return {
        verdict: 'weak_conflict',
        accepted: false,
        diff: [{ field: 'hostname', stored: stored.sHostname, now: claim.hostname }],
      };
    }
    return { verdict: 'same', accepted: true, diff: [] };
  }

  return { verdict: 'inconclusive', accepted: true, diff: [] };
}

/**
 * 저장 — **덮어쓰기가 아니라 "알게 된 값만 갱신"** 이다.
 *
 * `skipped` 는 같은 VM 이라도 부팅마다 달라진다. 메타데이터 서비스가 늦게 뜨면 그
 * 부팅에서만 `instance_uuid` 가 안 온다. 그때 저장된 값을 지우면 **다음 등록에서
 * 비교할 근거가 사라진다.** 그래서 COALESCE(새 값, 기존 값) 로 넣는다.
 */
export async function remember(vmId: string, claim: Claim): Promise<void> {
  await pool.execute<ResultSetHeader>(
    `INSERT INTO vm_identity
       (sVMID, sInstanceUUID, sMachineUUID, sProductUUID, sHostname,
        sMigRequest, nMigSeq, nRegisterCount)
     VALUES (?, ?, ?, ?, ?, ?, ?, 1)
     ON DUPLICATE KEY UPDATE
       sInstanceUUID  = COALESCE(VALUES(sInstanceUUID), sInstanceUUID),
       sMachineUUID   = COALESCE(VALUES(sMachineUUID),  sMachineUUID),
       sProductUUID   = COALESCE(VALUES(sProductUUID),  sProductUUID),
       sHostname      = COALESCE(VALUES(sHostname),     sHostname),
       sMigRequest    = COALESCE(VALUES(sMigRequest),   sMigRequest),
       nMigSeq        = COALESCE(VALUES(nMigSeq),       nMigSeq),
       nRegisterCount = nRegisterCount + 1`,
    [
      vmId,
      claim.instanceUuid ?? null,
      claim.machineUuid ?? null,
      claim.productUuid ?? null,
      claim.hostname ?? null,
      claim.migRequest ?? null,
      claim.migSeq ?? null,
    ],
  );
}

/**
 * 등록 시도를 기록한다. **거절한 경우에도 남긴다** — 남기지 않으면 "왜 그 VM 이
 * 못 붙는가" 를 아무도 알 수 없다.
 */
export async function record(
  vmId: string,
  ev: Evaluation,
  ctx: {
    reason: string;
    tokenKind: string;
    /**
     * 어느 토큰으로 왔나 (`api_token.nID`). **없을 수 있다.**
     *
     * 한 VM 에 토큰이 여러 개 생긴다 — 401 재등록과 복원본 재등록이 겹치면 그렇다.
     * 종류(`sTokenKind`)만으로는 "그때 그 토큰" 을 짚을 수 없어서 id 를 함께 남긴다.
     *
     * FK 는 걸지 않았다(`0007` 마이그레이션). 이력은 토큰이 사라져도 남아야 하는 감사
     * 기록이고, 참조 무결성 때문에 기록이 막히면 안 된다. `NULL` 은 "토큰이 없었다" —
     * 칼럼 신설 이전 행과, 관문을 없앨 경우의 무인증 첫 등록이 여기 해당한다.
     */
    tokenId?: number | null;
    previousVmId?: string;
    mismatch: unknown[];
    claim: Claim;
  },
): Promise<void> {
  await pool.execute<ResultSetHeader>(
    `INSERT INTO vm_identity_event
       (sVMID, sVerdict, bAccepted, sReason, sTokenKind, nTokenID, sPreviousVMID,
        tDiff, tMismatch, tSkipped, sHostname)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    [
      vmId,
      ev.verdict,
      ev.accepted ? 1 : 0,
      ctx.reason,
      ctx.tokenKind,
      ctx.tokenId ?? null,
      ctx.previousVmId ?? null,
      JSON.stringify(ev.diff),
      JSON.stringify(ctx.mismatch),
      JSON.stringify(ctx.claim.skipped),
      ctx.claim.hostname ?? null,
    ],
  );
}
