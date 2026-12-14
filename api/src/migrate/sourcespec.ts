import type { RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, notFound } from '../errors.js';
import * as inventory from '../openstack/inventory.js';

/**
 * source VM 의 스펙에서 **복구용 VM 의 사양을 유도한다.**
 *
 * 요구 사항 (2026-09-29): *"마이그레이션 절차에서 프로비저닝되는 복구용 vm 은 기본적으로
 * source 의 cpu/mem/disk 스펙이 동일하게 생성되며 추가로 20GB 짜리 복구용 디스크가 추가되어야
 * 함"*.
 *
 * 그래서 **flavor 는 사용자가 고르는 것이 아니다.** 요청에 flavor 가 없으면 여기서 고른다
 * (요청이 명시하면 그것을 존중한다 — 현장에서 특정 flavor 를 써야 하는 사정이 있을 수 있다).
 *
 * ## 재료는 agent 가 보낸 인벤토리다
 *
 * | 필요한 것 | 어디서 |
 * |---|---|
 * | vCPU 수 | `server_basic.sNumberOfProcessors` |
 * | 메모리 | `server_basic.sTotalPhysicalMemory` (바이트) |
 * | 디스크 | `server_disk.sDiskSize` (바이트), `nDiskNum` 오름차순 |
 *
 * 인벤토리(`POST /report/v1/resources`)가 오지 않았으면 유도할 수 없다 — 그때는 던진다.
 * 짐작한 스펙으로 VM 을 만들면 **복구가 들어가지 않거나 조용히 잘린다.**
 */

/**
 * 복구용 디스크 크기(GB). **고정값**이다.
 *
 * ## 복구가 끝난 뒤에도 남아 있어야 한다
 *
 * 이것이 어떻게 보장되는지 한 번 틀리게 적었으므로 사실대로 남긴다.
 *
 * **`delete_on_termination = false` 가 아니다.** 이 속성은 인스턴스 안의 `block_device`
 * 블록에만 있고, 우리가 쓰는 `openstack_blockstorage_volume_v3` ·
 * `openstack_compute_volume_attach_v2` 에는 **존재하지 않는다**(실측).
 * 템플릿에 그렇게 적혀 있다고 내가 썼던 것은 사실이 아니었다.
 *
 * 남는 것은 **구조 때문**이다. 볼륨이 인스턴스와 별개의 리소스이므로 인스턴스를 지워도
 * 볼륨은 남는다. 위험은 하나뿐이다 — **`tofu destroy` 는 같은 state 안의 볼륨까지 지운다.**
 * 그래서 실제 보장은 "destroy 를 안 부르는 것" 이고, 그 게이트는 두 곳이다:
 *
 * | 부르는 곳 | 조건 |
 * |---|---|
 * | `service.ts` 정지 | 사용자가 `cleanup` 을 **명시**했을 때만 |
 * | `reaper.ts` 자동 보상 | `bProvPending = 1` — 즉 **미완성** target 만 |
 *
 * 2026-09-29 에 이 게이트에 실제로 구멍이 있었다: 성공 경로가 `bProvPending` 을 내리지
 * 않아서 **정상 완료된 VM 이 reaper 의 대상이 됐다.** 같은 날 `service.ts` 의 성공 경로에
 * `bProvPending = 0` 을 넣어 막았다. 그 줄이 이 디스크가 남는다는 약속의 근거다 —
 * **지우지 마라.**
 *
 * `size_gb` 만 정해져 있고 안에 무엇이 들어가는지(복구 중 임시 공간인지, 복구 결과물이
 * 남는 곳인지)는 복구 절차 쪽 이야기다 — 이 파일은 크기만 정한다.
 */
export const RECOVERY_DISK_GB = 20;

export interface SourceSpec {
  vcpus: number;
  memoryMb: number;
  /** `nDiskNum` 오름차순. 첫 번째가 루트다 */
  disksGb: number[];
}

export interface DerivedSizing {
  /** 고른 flavor 의 이름. 요청이 명시했으면 그 값 */
  flavorName: string;
  /** 루트 디스크 크기(GB) — flavor 에 디스크가 없으면 부팅 볼륨으로 만든다 */
  bootVolumeGb: number;
  /**
   * 붙일 추가 볼륨(GB).
   *
   * **source 의 두 번째 이후 디스크 + 복구용 20GB** 다. 순서가 중요하다 — 복구용이 마지막에
   * 와야 source 디스크와 장치 순서가 어긋나지 않는다.
   */
  dataVolumesGb: number[];
  /** 사람이 읽을 근거. `sError` · 로그에 남긴다 */
  why: string;
}

interface BasicRow extends RowDataPacket {
  sNumberOfProcessors: string | null;
  sTotalPhysicalMemory: string | null;
}
interface DiskRow extends RowDataPacket {
  nDiskNum: number | null;
  sDiskSize: string | null;
}

/** `sAttributes` 는 longtext 에 담긴 JSON 이다. 깨져 있으면 빈 객체 — 그 flavor 만 후보에서 빠진다. */
function parseAttrs(raw: string | null): { vcpus?: number; ram?: number; disk?: number } {
  if (!raw) return {};
  try {
    return JSON.parse(raw) as { vcpus?: number; ram?: number; disk?: number };
  } catch {
    return {};
  }
}

/** 바이트 문자열 → 정수. DB 가 문자열로 주는 칼럼들이라 한 곳에서 처리한다. */
function bytes(raw: string | null): number {
  const n = Number(raw);
  return Number.isFinite(n) && n > 0 ? n : 0;
}

/**
 * source VM 의 스펙을 읽는다. **인벤토리가 없으면 던진다.**
 *
 * `server_basic` 은 있는데 CPU·메모리가 비어 있는 경우도 있다(레거시 제품이 만든 행).
 * 그때도 던진다 — 행이 있다는 것과 스펙을 안다는 것은 다르다.
 */
export async function loadSourceSpec(vmId: string): Promise<SourceSpec> {
  const [basics] = await pool.query<BasicRow[]>(
    'SELECT sNumberOfProcessors, sTotalPhysicalMemory FROM server_basic WHERE sSystemName = ?',
    [vmId],
  );
  const b = basics[0];
  if (!b) throw notFound('source_inventory_missing');

  const vcpus = Number(b.sNumberOfProcessors);
  const memBytes = bytes(b.sTotalPhysicalMemory);
  if (!Number.isFinite(vcpus) || vcpus <= 0 || memBytes <= 0) {
    throw badRequest(
      'source_spec_incomplete',
      `source ${vmId} 의 CPU·메모리를 모른다 (vCPU=${b.sNumberOfProcessors} mem=${b.sTotalPhysicalMemory}). ` +
        'agent 가 POST /report/v1/resources 로 인벤토리를 보내야 한다',
    );
  }

  const [disks] = await pool.query<DiskRow[]>(
    'SELECT nDiskNum, sDiskSize FROM server_disk WHERE sSystemName = ? ORDER BY nDiskNum',
    [vmId],
  );
  const disksGb = disks.map((d) => Math.ceil(bytes(d.sDiskSize) / 1024 ** 3)).filter((g) => g > 0);
  if (disksGb.length === 0) throw badRequest('source_spec_incomplete', `source ${vmId} 의 디스크를 모른다`);

  return {
    vcpus,
    // 바이트 → MB. flavor 의 `ram` 이 MB 단위다.
    memoryMb: Math.ceil(memBytes / 1024 / 1024),
    disksGb,
  };
}

/**
 * source 스펙에 맞는 flavor 와 볼륨 크기를 정한다.
 *
 * ## flavor 는 **같거나 큰 것 중 가장 작은 것**을 고른다
 *
 * OpenStack flavor 는 고정 크기 집합이라 "똑같이" 가 정확히 맞지 않는다. 실제로 현장
 * source 는 `2 vCPU / 3,915 MB` 인데 flavor 는 `2-2`(2048MB) · `2-4`(4096MB) 뿐이다.
 *
 * **부족한 쪽으로 내려가지 않는다.** 메모리가 모자라면 복구가 실패하거나 복구된 OS 가
 * 부팅하지 못하고, 그것은 되돌리기 어렵다. 남는 쪽은 과금이 조금 늘어날 뿐이다.
 *
 * ## 디스크
 *
 * flavor 대부분이 `disk: 0` 이다(실측: 현장 52개 중 다수). 루트 디스크는 **부팅 볼륨**으로
 * 따로 만들어야 하므로 `bootVolumeGb` 에 source 의 첫 디스크 크기를 넣는다.
 *
 * source 에 디스크가 여럿이면 **두 번째 이후도 붙인다** — 사용자 표현이 "disk 스펙이
 * 동일하게" 이므로 첫 디스크만 맞추는 것은 요구를 반만 지키는 것이다. 그리고 그 뒤에
 * **복구용 20GB 를 마지막으로** 붙인다.
 */
export async function deriveSizing(
  credentialId: number,
  source: SourceSpec,
  requestedFlavor?: string,
): Promise<DerivedSizing> {
  const dataVolumesGb = [...source.disksGb.slice(1), RECOVERY_DISK_GB];
  const bootVolumeGb = source.disksGb[0]!;

  if (requestedFlavor) {
    // 요청이 명시한 flavor 는 존중한다. 정책 검사(`enforcePolicy`)가 이미 실재를 확인했다.
    // **크기가 source 보다 작아도 막지 않는다** — 현장에서 일부러 작게 가는 사정이 있을 수
    // 있고, 그것을 우리가 뒤집으면 명시가 명시가 아니게 된다. 대신 근거에 적어 남긴다.
    return {
      flavorName: requestedFlavor,
      bootVolumeGb,
      dataVolumesGb,
      why: `요청이 flavor '${requestedFlavor}' 를 명시했다 (source ${source.vcpus}vCPU/${source.memoryMb}MB)`,
    };
  }

  const flavors = await inventory.listCached(credentialId, 'flavor');
  const fits = flavors
    .map((f) => {
      // **칼럼 이름 그대로 읽는다.** `listCached` 는 `RowDataPacket` 을 돌려주므로
      // `f.attributes` 같은 이름을 써도 **컴파일은 되고 런타임에 `undefined`** 다
      // (인덱스 시그니처). 실제로 이 파일을 처음 쓸 때 그렇게 틀렸다 — 타입 검사는
      // 통과했고 flavor 가 하나도 안 맞는 것으로 나왔다.
      const a = parseAttrs(f.sAttributes);
      return { name: f.sName ?? f.sUUID, vcpus: a.vcpus ?? 0, ram: a.ram ?? 0 };
    })
    .filter((f) => f.vcpus >= source.vcpus && f.ram >= source.memoryMb)
    // 작은 것부터 — vCPU 를 먼저 맞추고 같으면 메모리가 적은 쪽.
    .sort((x, y) => x.vcpus - y.vcpus || x.ram - y.ram);

  const chosen = fits[0];
  if (!chosen) {
    // **짐작으로 작은 것을 고르지 않는다.** 여기서 막으면 사람이 flavor 를 만들거나
    // 요청에 명시할 수 있다. 작은 것으로 띄우면 복구까지 가서 실패한다.
    throw badRequest(
      'no_matching_flavor',
      `source 스펙(${source.vcpus}vCPU / ${source.memoryMb}MB)을 담을 flavor 가 없다. ` +
        'flavor 를 만들거나 요청에 flavor 를 명시하라',
    );
  }

  return {
    flavorName: chosen.name,
    bootVolumeGb,
    dataVolumesGb,
    why:
      `source ${source.vcpus}vCPU/${source.memoryMb}MB · 디스크 [${source.disksGb.join(', ')}]GB → ` +
      `flavor '${chosen.name}'(${chosen.vcpus}vCPU/${chosen.ram}MB) · 부팅 ${bootVolumeGb}GB · ` +
      `추가 [${dataVolumesGb.join(', ')}]GB (마지막 ${RECOVERY_DISK_GB}GB 는 복구용)`,
  };
}
