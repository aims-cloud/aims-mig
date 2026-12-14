import { mkdir, chmod, writeFile, readFile } from 'node:fs/promises';
import path from 'node:path';
import { config } from '../config.js';
import { log } from '../log.js';
import * as docker from './docker.js';
import * as creds from '../openstack/credentials.js';

/**
 * 프로비저닝 실행기 — tofu-prov 컨테이너를 띄우는 자리.
 *
 * 소켓 마운트(①)가 들어왔다 — `api` 컨테이너가 비-root
 * (uid 1000)로 돌면서 `group_add` 로 docker 그룹만 갖는다. **그것이 소켓 위험의 해결은
 * 아니다**(소켓을 쥔 쪽은 호스트 root 로 올라갈 수 있고 uid 는 막지 못한다). Docker
 * 호출을 `migrate/docker.ts` 한 파일에 가둔 것은 나중에 소켓 프록시로 좁힐 때 허용
 * 목록이 이미 나와 있게 하려는 것이다.
 *
 * ## 컨테이너와의 계약 (`api/tofu-prov/prov/run.py` 머리말)
 *
 * **env 는 배선이고, `/state/spec.json` 이 VM 사양이다.** 토큰과 클라우드 자격증명은
 * env 로만 간다 — `Cmd` 에 넣으면 `docker inspect` 와 프로세스 목록에 그대로 남는다.
 * 사양은 rest-api 가 **컨테이너를 띄우기 전에** state 디렉토리에 써 둔다. 그래서
 * 컨테이너는 rest-api 를 부르지 않고, "무엇을 요청했고 무엇이 됐는가" 가 한 디렉토리에
 * 모인다(`spec.json` · `result.json` · `resources.json` · tfstate).
 *
 * `/state` 는 **요청이 아니라 VM 하나의 상태**다. 같은 VM 의 destroy · update 는 create
 * 가 쓴 디렉토리를 그대로 마운트한다. 두 컨테이너가 한 `/state` 를 쓰면 깨지므로
 * 컨테이너가 `/state/.prov.lock` 을 먼저 잡고, 못 잡으면 종료 4 로 끝난다.
 *
 * | 종료 | 뜻 |
 * |---|---|
 * | 0 | 됨 |
 * | 2 | 인자 · 환경 · 템플릿 · 자격증명 문제 — **아무것도 실행되지 않았다** |
 * | 3 | update 가 VM 을 파괴 · 교체하게 된다 (거부) |
 * | 4 | 다른 실행이 state 를 잠갔다 |
 * | 5 | OpenTofu 실패 |
 * | 6 | 클라우드 API 가 거절했거나 닿지 않았다 — 재시도가 도움이 될 수 있다 |
 *
 * **기본값은 여전히 `disabled` 다.** 프로비저닝을 못 하는데 할 수 있는 척하면 migration 이
 * "시작됨" 으로 남고 VM 은 영원히 안 생긴다 — 조용히 틀리는 쪽보다 거절이 낫다.
 */

export interface LaunchSpec {
  /** 요청 id. VM 메타데이터 `mig_request` 로 들어간다 */
  request: string;
  /** 요청 안의 순번. 메타데이터 `mig_seq` */
  seq: number;
  op: 'create' | 'destroy' | 'update';
  cloudType: 'openstack' | 'local';
  /** 새 VM 에 심을 등록 토큰(1회용 enroll). rest-api 가 발급한다 */
  token: string;
  /**
   * VM 안 agent 가 **MQ 에서 명령을 가져갈** 주소 → `MIG_SERVER`.
   *
   * **`reportUrl` 과 헷갈리지 마라.** `install.sh` 의 매핑이 이름의 근거다:
   * `MIG_SERVER` → 메타데이터 `mig_server` → conf `command_url`.
   */
  mqUrl: string;
  /**
   * VM 안 agent 가 **rest-api 에 등록·보고할** 주소 → `MIG_REPORT`.
   *
   * `MIG_REPORT` → 메타데이터 `mig_report` → conf `report_url`. cloud-init 이 없는
   * 게스트에서는 메타데이터가 이 값이 들어가는 **유일한 경로**다.
   *
   * `create` 는 `mqUrl` 과 이 값 **둘 다** 필수다(`run.py` 가 각각 검사하고 없으면
   * 종료 2). `destroy` 는 둘 다 안 본다.
   */
  reportUrl: string;
  /** 호스트 쪽 `/state` 디렉토리. uid/gid 10001 소유, 0700 이어야 한다 */
  stateDir: string;
  /** 클라우드 자격증명 id (openstack 일 때) */
  cloudAuthId?: number;
  /**
   * **컨테이너가 실제로 시작된 순간** 불린다. `docker.start()` 가 성공한 직후다.
   *
   * 이것이 "프로비저닝 시작" 이다. 호출자는 여기서 실행 행을
   * **먼저** 남긴다 — 그러지 않으면 행이 끝날 때 한 번에 쓰여서, 참값인 시작 시각이
   * **작업이 다 끝난 뒤에** 도착한다(실측 64초, `vm_prov_run` 66).
   *
   * **왜 `launch()` 안에서 부르나**: 호출자 쪽에서 `launch()` 앞에 찍으면 그것은 디렉토리를
   * 만들고 `spec.json` 을 쓰고 남은 컨테이너를 지우는 시간까지 포함한 **더 이른 시각**이고,
   * `dry_run`·`disabled` 에서는 **컨테이너가 없는데도** 찍힌다. 실제로 뜬 것만 세야 한다.
   *
   * **던져도 무시된다.** 기록이 프로비저닝을 뒤집으면 안 된다(`provrecord.record` 와 같은
   * 원칙). 실패하면 호출자는 `runId` 를 못 받고, 그때는 끝에서 예전처럼 한 번에 쓴다.
   */
  onLaunched?: (info: { containerName: string; at: Date }) => Promise<void> | void;
  /**
   * VM 사양. **컨테이너를 띄우기 전에 `/state/spec.json` 으로 쓴다.**
   *
   * env 가 아니라 파일인 이유(`run.py` 머리말): 컨테이너가 rest-api 를 부르지 않게 되고,
   * 요청과 결과가 한 디렉토리에 남아 나중에 대조할 수 있다. 비어 있으면 컨테이너가
   * 인자로 사양을 받아야 하는데 우리는 주지 않으므로 종료 2 로 끝난다.
   */
  vmSpec?: Record<string, unknown>;
}

export interface LaunchResult {
  /**
   * **컨테이너를 실제로 띄웠나.**
   *
   * 실패해도 띄웠으면 `true` 다 — 이 구분이 보상(`reaper.ts`)에서 중요하다. 띄운 적이
   * 있으면 클라우드에 자원이 남아 있을 수 있어 `bProvPending` 을 함부로 지우면 안 되고,
   * 애초에 못 띄운 경우(`ProvisionerUnavailable`)만 표시를 지울 수 있다.
   */
  launched: boolean;
  /** 컨테이너 이름 — prov-<요청 id 앞 8자>-<순번 2자리> */
  containerName: string;
  detail: string;
  /** 컨테이너 종료 코드. 띄우지 못했으면 없다 */
  exitCode?: number;
  /** `/state/result.json`. 컨테이너가 쓰기 전에 죽었으면 `null` */
  result?: unknown;
  /** `/state/resources.json` — 만들어진 클라우드 자원 목록 */
  resources?: unknown;
}

export class ProvisionerUnavailable extends Error {
  readonly reason = 'provisioner_unavailable';
}

export function containerName(request: string, seq: number): string {
  return `prov-${request.slice(0, 8)}-${String(seq).padStart(2, '0')}`;
}

/**
 * 실행을 시도한다.
 *
 * `disabled` 모드에서는 **던진다.** 호출자가 그 예외를 받아 migration 을 실패로
 * 남기도록 해야 한다 — `launched: false` 를 조용히 돌려주면 호출자가 무시하기 쉽다.
 */
export async function launch(spec: LaunchSpec): Promise<LaunchResult> {
  const name = containerName(spec.request, spec.seq);
  if (config.provision.mode === 'disabled') {
    throw new ProvisionerUnavailable(
      'rest-api 가 컨테이너를 띄울 수 없다(docker 소켓 미마운트). ' +
        'MIG_PROVISION_MODE 와 배선이 정해져야 한다 — 설계서 §9.2-20',
    );
  }
  if (config.provision.mode === 'dry_run') {
    // 띄우지 않았다는 사실을 그대로 돌려준다. 호출자가 target 을 pending 으로 남기고
    // 이유를 sError 에 적는다 — "시작됨" 으로 보이게 하지 않는다.
    return {
      launched: false,
      containerName: name,
      detail: `dry_run: 컨테이너를 띄우지 않았다 (이미지 ${config.provision.image}, state ${spec.stateDir})`,
    };
  }
  return runDocker(spec, name);
}

/** 종료 코드 → 사람이 읽을 이름. `run.py` 머리말의 표와 같아야 한다. */
const EXIT_MEANING: Record<number, string> = {
  0: '성공',
  2: '인자·환경·자격증명 문제 (아무것도 실행되지 않았다)',
  3: 'update 가 VM 을 파괴·교체하게 되어 거부됨',
  4: '다른 실행이 state 를 잠갔다',
  5: 'OpenTofu 실패',
  6: '클라우드 API 거절·불통 (재시도가 도움이 될 수 있다)',
  // 128+9 = SIGKILL. **경우가 셋이고, 실측된 것은 세 번째다.**
  //
  //   1. 자원 상한을 걸었다면 메모리 상한의 OOM kill
  //   2. 사람이나 호스트가 죽였다
  //   3. **우리가 같은 이름의 컨테이너를 `force` 로 지웠다** — `launch()` 가 띄우기 전에
  //      `docker.remove(name)` 을 부르고 그것이 `DELETE /containers/{id}?force=1`(SIGKILL)
  //      이다. `containerName()` 에 `sOp` 가 없어서 **`create` 와 `destroy` 가 같은 이름**을
  //      쓰므로, `create` 가 도는 중에 `destroy` 가 들어오면 그 `remove` 가 **돌고 있는
  //      `create` 를 죽이고** 그 kill 이 `create` 의 종료 코드로 기록된다.
  //
  // **3번을 먼저 적는 이유**: 2026-10-12 01:25 의 두 건이 전부 이것이었는데(`vm_prov_run`
  // 62·64, 종료 137), 자원 상한은 설정돼 있지도 않았고 커널에 OOM 기록도 없었다
  // (`dmesg`·`journalctl` 을 뒤졌다 — 14초 동안 CPU 1.3초를 쓴 프로세스였다).
  // 같은 요청의 `destroy` 가 `create` 보다 **0.2초 먼저 시작**해 겹친 것이 DB 에 그대로
  // 남아 있다. 1·2번만 적어 두면 다음 사람이 **없는 OOM 과 없는 외부 킬러를 쫓는다.**
  //
  // **이것은 문구보다 큰 문제다.** `create` 가 `tofu apply` 중간에 SIGKILL 되면
  // **클라우드에 VM 이 있는데 `result.json`·`resources.json` 이 없어 우리가 모르는** 상태가
  // 된다 — 자원 상한 주석이 걱정하는 바로 그 상태다. 01:25 에는 `destroy` 가 1초 뒤에
  // 성공해서 덮였지만 **그 순서는 보장되지 않는다.** 고치는 자리는 둘(이름에 `sOp` 를
  // 넣기 / 도는 `create` 를 보면 `destroy` 를 미루기)이고 **아직 정해지지 않았다.**
  137: 'SIGKILL (같은 이름의 컨테이너를 우리가 force 로 지웠거나 — create 중 destroy — ' +
       '메모리 상한 OOM 이거나, 밖에서 죽였다)',
};

/**
 * 실제로 띄우고 끝날 때까지 기다린다.
 *
 * **동기적으로 기다리는 이유**: 결과(`result.json` · `resources.json`)를 읽어야 호출자가
 * target 을 갱신할 수 있고, 컨테이너를 지워야 이름이 비어 재시도가 가능하다. 오래
 * 걸리는 작업이지만 요청 하나가 VM 하나이므로 병렬성은 요청 수가 만든다.
 */
async function runDocker(spec: LaunchSpec, name: string): Promise<LaunchResult> {
  // 1) state 디렉토리와 spec.json — **컨테이너보다 먼저**. 컨테이너는 이 파일이 없으면
  //    인자로 사양을 받아야 하는데 우리는 주지 않으므로 종료 2 로 끝난다.
  // **`0o2770` 이다. `0o700` 이면 tofu-prov 가 읽지 못한다.**
  //
  // 두 컨테이너가 이 디렉토리를 나눠 쓴다 — rest-api 는 uid 1000, tofu-prov 는 uid 10001.
  // 부모(`/var/lib/mig/prov`)가 `1000:10001` setgid 라 **그룹은** 물려받지만, 권한 비트는
  // 이 `mode` 가 정한다. `0o700` 으로 만들면 `drwx------` 이 되어 그룹이 맞아도 비트가
  // 0 이라 uid 10001 이 `spec.json` 을 **읽지도 못한다**.
  //
  // 앞의 `2`(setgid)를 유지하는 이유: 하위에 디렉토리가 더 생겨도 그룹이 이어진다.
  // 설계서의 "0700" 은 rest-api 가 호스트에서 돌 때를 전제한 값이다 — 컨테이너로 도는
  // 지금은 uid 가 갈려 맞지 않는다. `0o777` 은 쓰지 않는다: state 에 등록 토큰이
  // 평문으로 남아, 그 호스트의 누구나 읽을 수 있게 된다.
  await mkdir(spec.stateDir, { recursive: true, mode: 0o2770 });
  // **`mkdir` 의 `mode` 만으로는 안 된다 — umask 가 깎는다.**
  //
  // 컨테이너의 umask 가 `0022` 라 `mkdir(0o2770)` 이 실제로는 `0750` 이 되고, 그룹
  // 쓰기 비트가 사라져 uid 10001 이 `/state/result.json` 을 못 쓴다. 첫 실기동이
  // 정확히 그 오류로 끝났다 — `state_dir_missing: /state is not writable by uid 10001`
  // (2026-09-28). `chmod` 는 umask 를 타지 않으므로 여기서 못박는다.
  await chmod(spec.stateDir, 0o2770);
  // **`0o640` 이다. `0o600` 이면 컨테이너가 이 파일을 읽지 못한다.**
  //
  // 바로 위 디렉토리 주석이 "`0o700` 이면 uid 10001 이 `spec.json` 을 읽지도 못한다" 고
  // 적어 두었는데, **디렉토리만 그 근거로 고쳐지고 파일은 `0o600` 으로 남아 있었다.**
  // 디렉토리를 통과해도 파일 비트에서 막히니 증상은 똑같다 — 2026-09-29 첫 실제
  // 프로비저닝(테스트 3)이 이것으로 끝났다:
  //
  //     종료 2 — spec.json cannot be read: Permission denied
  //     -rw------- 1000  10001  spec.json     ← 그룹 읽기 비트가 없다
  //     -rw-r----- 10001 10001  result.json   ← 컨테이너가 쓴 것. 쓰기는 됐다
  //
  // 그룹이 이미 10001(부모의 setgid)이라 **그룹 읽기만 열면 된다.** 더 넓히지 않는다:
  // `spec.json` 에 자격증명은 없지만 배선 정보가 들어 있고, `0o644` 로 하면 그 호스트의
  // 누구나 읽는다.
  //
  // `chmod` 를 따로 거는 이유는 디렉토리와 같다 — **`writeFile` 의 `mode` 도 umask 가
  // 깎는다.** umask `0022` 에서는 `0o640` 이 그대로 남지만, 그 값에 기대지 않는다.
  const specPath = path.join(spec.stateDir, 'spec.json');
  await writeFile(specPath, JSON.stringify(spec.vmSpec ?? {}, null, 2), { mode: 0o640 });
  await chmod(specPath, 0o640);

  const env = await buildEnv(spec);
  // **키 이름만 남긴다. 값은 절대 찍지 않는다** — `OS_PASSWORD` · `MIG_TOKEN` 이 들어 있다.
  //
  // 이 줄이 있는 이유: 컨테이너는 끝나면 지워지므로(`finally` 의 `docker.remove`)
  // 나중에 `docker inspect` 로 무엇을 넘겼는지 되짚을 수 없다. 프로비저닝이 실패했을 때
  // "rest-api 가 그 값을 넘겼는가" 를 가리는 데 이 한 줄이면 충분하고, 그것을 못 가리면
  // 남의 구간을 뒤지게 된다 — 2026-09-29 테스트 3 에서 실제로 그 질문이 나왔다
  // (`OS_INSECURE` 가 컨테이너까지 갔는지).
  log.info('prov', `${name} env 키: ${Object.keys(env).sort().join(' ')}`);
  // **자원 상한은 걸었을 때만 적는다.** 컨테이너는 끝나면 지워지므로 나중에
  // `docker inspect` 로 되짚을 수 없고(env 키 줄과 같은 이유), 상한이 걸린 실행과
  // 안 걸린 실행을 로그에서 갈라야 "자원 때문이었나" 를 가릴 수 있다.
  if (config.provision.cpuLimit > 0 || config.provision.memLimitMb > 0) {
    const parts = [
      config.provision.cpuLimit > 0 ? `cpu ${config.provision.cpuLimit} 코어` : null,
      config.provision.memLimitMb > 0 ? `mem ${config.provision.memLimitMb}MiB` : null,
    ].filter(Boolean);
    log.info('prov', `${name} 자원 상한: ${parts.join(' · ')}`);
  }

  // 2) 같은 이름이 남아 있으면 먼저 지운다. 앞선 실행이 지우지 못하고 죽었을 수 있고,
  //    그대로 두면 409 로 영영 막힌다.
  await docker.remove(name).catch(() => undefined);

  let id: string;
  try {
    id = await docker.create({
      name,
      image: config.provision.image,
      env,
      binds: [
        { host: spec.stateDir, container: '/state' },
        // provider 미러는 읽기 전용. 폐쇄망에서 tofu 가 레지스트리에 못 나가므로 필요하다.
        ...(config.provision.pluginDir
          ? [{ host: config.provision.pluginDir, container: '/opt/mig/tofu/plugins', ro: true }]
          : []),
      ],
      // **기본값은 "안 걸기" 다.** 재 보지 않은 수치를 박으면 `tofu apply` 중간에
      // OOM 으로 죽어 **클라우드에는 VM 이 생겼는데 우리는 모르는** 상태가 된다.
      // 수치를 넣는 기준과 재는 방법은 `config.provision.cpuLimit` 주석에 있다.
      cpus: config.provision.cpuLimit,
      memoryMb: config.provision.memLimitMb,
    });
  } catch (err) {
    throw new ProvisionerUnavailable(`컨테이너를 만들지 못했다 (${name}): ${(err as Error).message}`);
  }

  try {
    await docker.start(id);
    // **여기가 "프로비저닝 시작" 이다.** 아래 `wait` 가 길게 잡아먹으므로, 시작을
    // 알리는 것은 그 전에 끝나야 한다. 실패해도 프로비저닝을 멈추지 않는다.
    if (spec.onLaunched) {
      try {
        await spec.onLaunched({ containerName: name, at: new Date() });
      } catch (err) {
        log.error('prov', `${name} 시작 기록 실패 — 프로비저닝은 계속한다: ${(err as Error).message}`);
      }
    }
    const code = await docker.wait(id, config.provision.runTimeoutSec * 1000);
    const meaning = EXIT_MEANING[code] ?? `알 수 없는 종료 코드 ${code}`;

    // 3) 결과를 읽는다. **종료 코드와 무관하게** — run.py 는 모든 종료에
    //    result.json 을 쓴다고 약속하고, 실패했을 때야말로 그 내용이 필요하다.
    const result = await readJson(path.join(spec.stateDir, 'result.json'));
    const resources = await readJson(path.join(spec.stateDir, 'resources.json'));

    if (code !== 0) {
      // 로그는 진단용이다. 못 읽어도 결과를 뒤집지 않는다.
      const tail = await docker.logs(id);
      const why = reason(result) || tail.slice(-500);
      return {
        launched: true, // **띄우기는 했다.** 이 구분이 보상(reaper)에서 중요하다 — 아래 주석
        containerName: name,
        detail: `종료 ${code} — ${meaning}${why ? `: ${why}` : ''}`,
        exitCode: code,
        result,
        resources,
      };
    }
    return {
      launched: true,
      containerName: name,
      detail: `종료 0 — ${meaning}`,
      exitCode: 0,
      result,
      resources,
    };
  } finally {
    // 4) 항상 지운다. 안 지우면 같은 이름으로 다시 못 띄운다.
    //    결과는 이미 /state 에 파일로 남아 있으므로 컨테이너를 남길 이유가 없다.
    await docker.remove(id).catch(() => undefined);
  }
}

/**
 * `result.json` 에서 **사람이 읽을 실패 이유**를 뽑는다.
 *
 * `error` 는 **객체다** — `{code, detail, retryable}`. 실측 (b7, 빈 `MIG_REPORT`):
 *
 * ```json
 * { "exit_code": 2, "status": "error",
 *   "error": { "code": "usage", "detail": "MIG_REPORT must be ...", "retryable": false } }
 * ```
 *
 * 처음에 이것을 문자열로 다뤘다. `result.detail` 은 없고 `result.error` 는 객체라서
 * `sError` 에 **`[object Object]`** 가 들어갔다 — 실패를 읽히게 하려고 넣은 코드가 실패
 * 이유를 지우고 있었다. 타입 검사는 통과했다(`readJson` 이 `unknown` 을 준다).
 *
 * 그래서 **모양을 가리지 않고** 본다: 문자열이면 그대로, 객체면 `detail` → `code` 순.
 * `run.py` 가 형식을 바꿔도 조용히 빈 문자열이 되지 않는다.
 */
function reason(result: unknown): string {
  if (!result || typeof result !== 'object') return '';
  const r = result as { error?: unknown; detail?: unknown };
  if (typeof r.detail === 'string' && r.detail) return r.detail;
  if (typeof r.error === 'string' && r.error) return r.error;
  if (r.error && typeof r.error === 'object') {
    const e = r.error as { detail?: unknown; code?: unknown };
    if (typeof e.detail === 'string' && e.detail) return e.detail;
    if (typeof e.code === 'string' && e.code) return e.code;
  }
  return '';
}

/**
 * 파일을 JSON 으로 읽는다. **없거나 깨져도 던지지 않되, 왜 못 읽었는지는 남긴다.**
 *
 * 컨테이너가 `result.json` 을 쓰기 전에 죽었을 수 있다. 그때 읽기 실패로 예외를 내면
 * 정작 "왜 죽었나" 를 담은 종료 코드와 로그를 호출자에게 못 준다. 그래서 던지지 않는다.
 *
 * **그런데 조용히 `null` 만 돌려주면 안 된다.** 2026-09-29 첫 실기동에서 이것이 사고를
 * 숨겼다 — tofu-prov 가 `result.json` 을 `10001:10001 mode 0600` 으로 쓰는데 rest-api 는
 * uid 1000 이라 **읽을 수 없었다.** 파일은 멀쩡히 있는데 `null` 이 와서 "컨테이너가 안
 * 썼다" 로 보였다. 그래서 `ENOENT`(정말 없음)와 `EACCES`(못 읽음)를 갈라 찍는다 —
 * 후자는 **설정 문제**이고 조용히 넘어가면 프로비저닝이 성공한 것처럼 보이면서
 * `vm_prov_run` · `vm_prov_resource` 에 아무것도 안 남는다.
 */
async function readJson(file: string): Promise<unknown | null> {
  try {
    return JSON.parse(await readFile(file, 'utf8'));
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === 'ENOENT') {
      log.warn('prov', `${file} 이 없다 — 컨테이너가 쓰기 전에 죽었을 수 있다`);
    } else if (code === 'EACCES' || code === 'EPERM') {
      log.error(
        'prov',
        `${file} 을 읽을 권한이 없다 — tofu-prov 는 uid 10001 로 쓰고 rest-api 는 ` +
          `uid 1000 이다. 결과를 못 읽으면 프로비저닝이 성공해도 DB 에 아무것도 남지 않는다`,
      );
    } else {
      log.error('prov', `${file} 을 JSON 으로 읽을 수 없다: ${(err as Error).message}`);
    }
    return null;
  }
}

/**
 * 컨테이너에 줄 환경 변수.
 *
 * **자격증명은 여기서만 만들어진다.** `cloud_auth_openstack` 에서 복호화해 env 로 넘기고,
 * 그 값은 로그에도 `docker inspect` 의 `Cmd` 에도 남지 않는다(`Env` 에는 남지만 그것은
 * 소켓을 쥔 쪽만 볼 수 있고, 그 쪽은 이미 호스트 root 와 같다).
 *
 * 형태는 `prov/cloud.py` 가 검사하는 그대로 맞춘다 — **두 인증 방식은 섞이지 않는다.**
 * 비밀번호 방식은 `OS_AUTH_TYPE=v3password` 를 **명시해야** 하고(환경에서 흘러든
 * 비밀번호가 실수로 쓰이는 것을 막는 장치), 사용자 도메인과 프로젝트 범위가 있어야 한다.
 */
async function buildEnv(spec: LaunchSpec): Promise<Record<string, string>> {
  const env: Record<string, string> = {
    MIG_REQUEST: spec.request,
    MIG_SEQ: String(spec.seq),
    MIG_OP: spec.op,
    MIG_TOKEN: spec.token,
    // **두 주소는 서로 다른 것을 가리킨다.** 같은 값을 넣으면 한쪽이 조용히 틀린다 —
    // 그것이 2026-09-29 에 고친 결함이다. `run.py`(b7 부터)가 둘을 각각 검사한다.
    MIG_SERVER: spec.mqUrl,
    MIG_REPORT: spec.reportUrl,
    MIG_CLOUD_TYPE: spec.cloudType,
  };
  if (spec.cloudType !== 'openstack') return env;

  if (spec.cloudAuthId === undefined) {
    throw new ProvisionerUnavailable('openstack 인데 cloudAuthId 가 없다');
  }
  const c = await creds.loadForUse(spec.cloudAuthId);
  if (!c) throw new ProvisionerUnavailable(`자격증명 ${spec.cloudAuthId} 을 쓸 수 없다`);

  // 컨테이너는 `/v3` 가 붙은 주소를 그대로 받는다 — credentials.ts 가 정규화해 둔다.
  env.OS_AUTH_URL = c.authUrl;
  if (c.region) env.OS_REGION_NAME = c.region;
  if (c.osInterface) env.OS_INTERFACE = c.osInterface;
  if (c.insecure) env.OS_INSECURE = 'true';

  if (c.authType === 'v3applicationcredential') {
    env.OS_APPLICATION_CREDENTIAL_ID = c.appCredentialId ?? '';
    env.OS_APPLICATION_CREDENTIAL_SECRET = c.appCredentialSecret ?? '';
    return env;
  }

  // v3password. cloud.py 는 이 이름을 **명시적으로** 요구한다.
  env.OS_AUTH_TYPE = 'v3password';
  env.OS_USERNAME = c.username ?? '';
  env.OS_PASSWORD = c.password ?? '';
  if (c.userDomainName) env.OS_USER_DOMAIN_NAME = c.userDomainName;
  if (c.projectId) env.OS_PROJECT_ID = c.projectId;
  if (c.projectName) env.OS_PROJECT_NAME = c.projectName;
  if (c.projectDomainName) env.OS_PROJECT_DOMAIN_NAME = c.projectDomainName;
  if (c.projectDomainId) env.OS_PROJECT_DOMAIN_ID = c.projectDomainId;
  return env;
}
