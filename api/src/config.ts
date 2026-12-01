function required(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`Missing required env: ${name}`);
  return value;
}

/**
 * 환경변수를 읽는다. **빈 문자열은 "미설정" 으로 본다.**
 *
 * `process.env.X ?? 기본값` 은 함정이다 — `??` 는 `undefined`·`null` 만 걸러서
 * **빈 문자열이 그대로 통과**하고, `Number('')` 는 `0` 이다. compose 에서
 * `MY_VAR: ${MY_VAR:-}` 처럼 비워 넘기는 순간 `REPORT_VM_TOKEN_TTL_SEC=0`(토큰이
 * 즉시 만료) · `REPORT_DEDUP_SWEEP_INTERVAL_SEC=0`(스위퍼 정지)이 **아무 경고 없이**
 * 된다.
 *
 * 그래서 기본값을 **코드 한 곳에만** 둔다 — compose 는 변수를 비워 넘겨도 된다.
 */
function envStr(name: string, fallback: string): string {
  const v = process.env[name];
  return v === undefined || v.trim() === '' ? fallback : v;
}

/** 숫자로 못 읽히면 기동을 거부한다 — 조용히 0 이 되는 것보다 낫다. */
function envNum(name: string, fallback: number): number {
  const v = process.env[name];
  if (v === undefined || v.trim() === '') return fallback;
  const n = Number(v);
  if (!Number.isFinite(n)) throw new Error(`환경변수 ${name} 이 숫자가 아니다: ${JSON.stringify(v)}`);
  return n;
}

/** 허용 목록 밖이면 기동을 거부한다 — 오타가 조용히 기본값으로 떨어지지 않게. */
function envEnum<T extends string>(name: string, allowed: readonly T[], fallback: T): T {
  const v = process.env[name];
  if (v === undefined || v.trim() === '') return fallback;
  if (!(allowed as readonly string[]).includes(v)) {
    throw new Error(`환경변수 ${name} 은 ${allowed.join(' | ')} 중 하나여야 한다: ${JSON.stringify(v)}`);
  }
  return v as T;
}

export const config = {
  port: envNum('PORT', 3000),
  db: {
    host: required('DB_HOST'),
    port: envNum('DB_PORT', 3306),
    user: required('DB_USER'),
    password: required('DB_PASSWORD'),
    database: required('DB_NAME'),
  },
  amqpUrl: required('AMQP_URL'),
  queueName: envStr('QUEUE_NAME', 'ping'),

  /**
   * 프로비저닝 실행 방식 (migrate/provisioner.ts).
   *
   * `disabled` — 컨테이너를 띄우지 않고 요청을 거절한다. **현재 기본값**이다.
   *   api 컨테이너에 docker 소켓이 없어서 실제로 못 띄운다(2026-09-22 확인).
   *   할 수 있는 척하면 migration 이 "시작됨" 으로 남고 VM 은 영원히 안 생긴다.
   * `dry_run` — 행 · 토큰 · spec.json 까지 다 만들고 **컨테이너만 띄우지 않는다.**
   *   target 은 `pending` 으로 남고 `sError` 에 이유가 박힌다. 오케스트레이션을
   *   검증하려고 둔 모드이지, 프로비저닝이 된 것처럼 보이지는 않는다.
   * `docker` — /var/run/docker.sock 으로 Docker Engine API 를 직접 부른다(미구현).
   */
  provision: {
    mode: envEnum('MIG_PROVISION_MODE', ['disabled', 'dry_run', 'docker'] as const, 'disabled'),
    /** 호스트 쪽 /state 뿌리. 컨테이너에 마운트할 디렉토리를 여기 아래 만든다 */
    stateRoot: envStr('MIG_PROVISION_STATE_ROOT', '/var/lib/mig/prov'),
    /**
     * 새 VM 안 agent 가 **rest-api 에 보고할** 주소 → 컨테이너의 `MIG_REPORT`.
     * 관리 VM 의 내부 IP 다 — 내부 통신만 되면 성공으로 본다.
     */
    reportUrl: envStr('MIG_PROVISION_REPORT_URL', ''),
    /**
     * 새 VM 안 agent 가 **MQ 에서 명령을 long-poll 할** 주소 → 컨테이너의 `MIG_SERVER`.
     *
     * **`reportUrl` 과 다른 값이다.** 2026-09-29 까지 이 값이 없어서 `reportUrl` 하나를
     * `MIG_SERVER` 로 넘겼는데, `run.py` 가 그것을 `command_url` 과 `report_url` 두 곳에
     * 심었다. 그래서 어느 한쪽 포트만 맞았다 — 3000 을 넣으면 등록은 되지만 명령이 영영
     * 안 내려가고(복구 실패), 8000 을 넣으면 등록이 안 된다(완료 신호 없음). 앞쪽 증상이
     * 특히 나쁘다: 프로비저닝은 깨끗하게 성공해 보이고 복구 단계에서야 드러난다.
     * 실제 VM 의 `agent.conf` 에서 두 키가 갈려 있는 것을 보고 찾았다.
     */
    mqUrl: envStr('MIG_PROVISION_MQ_URL', ''),
    image: envStr('MIG_PROVISION_IMAGE', 'tofu-prov:2.0.0-b0'),
    /**
     * 한 migration 이 만들 수 있는 VM 수 상한 (§9.2-14).
     * `TOFU_PROV.md` §5.2 · §11.5 가 "rest-api 가 정한다 — 미정" 으로 넘긴 값이다.
     * 컨테이너 계약은 동시 실행 수와 무관하므로 호스트 자원과 클라우드 API 한도를
     * 여기서 막는다. 기본값은 보수적으로 잡았다 — 실수로 큰 수를 넣었을 때
     * 되돌릴 수 없는 쪽(VM 대량 생성)을 막는 것이 목적이다.
     */
    maxTargets: envNum('MIG_PROVISION_MAX_TARGETS', 20),
    /**
     * 새 VM 에 심는 enroll 토큰의 수명.
     * 프로비저닝 → 부팅 → agent 설치 → 등록까지 걸리는 시간보다 넉넉해야 하고,
     * 그 이상 오래 살아 있을 이유는 없다(새어 나가면 재등록 자격이 된다).
     */
    enrollTtlSec: envNum('MIG_PROVISION_ENROLL_TTL_SEC', 24 * 3600),
    /**
     * 고아 자원 보상(migrate/reaper.ts) 주기(초). 0 이면 돌지 않는다.
     *
     * **끄지 마라.** 이것이 돌지 않으면 tofu-prov 가 apply 도중 죽여 놓고 간 VM 이
     * 클라우드에 과금되며 남고 아무 기록에도 안 잡힌다.
     */
    reapIntervalSec: envNum('MIG_REAP_INTERVAL_SEC', 600),
    /**
     * 진행 중인 migration 의 target 을 "멈췄다" 로 볼 때까지 기다리는 시간(초).
     * 끝난 migration 은 이 시간과 무관하게 바로 대상이 된다.
     * 프로비저닝이 실제로 오래 걸리는 경우를 죽이지 않도록 넉넉해야 한다.
     */
    reapAfterSec: envNum('MIG_REAP_AFTER_SEC', 3600),
    /**
     * target 이 등록한 뒤 **인벤토리를 기다리는 상한**(초).
     *
     * recovery 사양의 `recovery_device` 를 정하려면 인벤토리가 있어야 한다. VM 이
     * 인벤토리 전에 죽으면 조건이 **영영 차지 않으므로** 상한을 두고 포기한다 —
     * 막연히 "진행 중" 으로 두면 아무도 원인을 모른 채 기다린다.
     */
    recoveryWaitSec: envNum('MIG_RECOVERY_WAIT_SEC', 900),
    /**
     * 복구 뒤 재부팅을 기다리는 상한(초). 넘기면 target 을 실패로 내린다. 기본 10분.
     *
     * **왜 필요한가**: `reboot_expected` 인 `complete` 는 target 을 `rebooting` 으로
     * 두고 `/ready` 를 기다린다(2026-09-30). 그런데 **`/ready` 가 영영 안 올 수 있다** —
     * agent 의 `ReportReadyAfterReboot()` 는 재기동에 성공해야 부르고, 실제로 systemd
     * 순환으로 재기동이 막힌 사례가 있었다. 상한이 없으면
     * target 이 `rebooting` 에 영구히 머물고 `settleMigration` 이 그 migration 을 영영
     * 닫지 못한다 — **오늘 고친 "끝나지 않는 작업" 과 똑같은 모양을 내가 새로 만드는 것.**
     *
     * 기본 10분의 근거: 정상 경로는 재부팅부터 `/ready` 까지 **9초**였다(migration 38,
     * 01:04:48 → 01:04:57). 부팅이 느린 이미지와 재시도 여유를 보아 넉넉히 잡았다.
     */
    rebootWaitSec: envNum('MIG_REBOOT_WAIT_SEC', 600),
    /**
     * provider 미러 디렉토리(호스트 경로). 컨테이너의 `/opt/mig/tofu/plugins` 에
     * **읽기 전용**으로 붙는다.
     *
     * **비우면 프로비저닝이 안 된다.** 처음에는 "이미지에 이미 들어 있는 배포도 있다"
     * 고 적었는데 틀렸다 — 이미지의 `/opt/mig/tofu/plugins` 는 **파일 0개인 빈 마운트
     * 지점**이고 `/etc/mig/tofu.rc` 의 `direct` 블록이 모든 provider 를 제외해 레지스트리
     * 내려받기를 막아 둔다. 사이트마다 필요한 provider 가
     * 달라 일부러 이미지에 넣지 않은 구조다. 비우면 `tofu init` 에서 즉시 실패한다.
     */
    pluginDir: envStr('MIG_PROVISION_PLUGIN_DIR', ''),
    /**
     * 컨테이너 하나가 끝나기를 기다리는 상한(초).
     *
     * OpenTofu 가 VM 을 만들고 부팅을 기다리는 시간이라 넉넉해야 한다. 넘으면 기다리기를
     * 포기하는데, **컨테이너는 계속 돌고 있을 수 있다** — 그래서 `bProvPending` 이 남고
     * reaper 가 뒤처리한다. 짧게 잡아 잘라 내는 쪽이 더 위험하다.
     */
    runTimeoutSec: envNum('MIG_PROVISION_RUN_TIMEOUT_SEC', 1800),
    /**
     * `stop?cleanup=true` 가 **동시에 돌리는 destroy 컨테이너 수.**
     *
     * **왜 생겼나**: 정리가 target 마다 순차였고 destroy 한 건이 24~33초다(실측 44회
     * 평균 22초·최대 86초). 그래서 **대상 수에 비례해 길어졌고**, 2026-10-14 에 target
     * 3대 정리가 **84.2초**(33+24+24) 걸려 `control.sh` 의 60초 타임아웃에 걸렸다 —
     * **VM 셋은 실제로 다 지워졌는데 호출자에게는 "정리 실패" 로 보였다.** 같은 함정이
     * `POST /migrations` 머리말(`service.ts`)에 이미 적혀 있었다("타임아웃에 걸리면
     * 클라이언트는 실패로 보는데 VM 은 만들어진다"). 생성은 비동기로 바꿔 피했고
     * 정리는 동기로 남아 있어 그대로 터졌다.
     *
     * **기본값 4의 근거**: 2026-10-14 에 컨테이너 1대를 `docker stats` 로 쟀다 —
     * 최대 **149 MiB · 0.70 코어**, 평균 CPU 2%(대부분 OpenStack API 대기), 쓰기 26MB.
     * 호스트가 4 vCPU · 7GB 이므로 4대 동시는 최악 2.8코어 · 600MB 다. **이 값은 호스트
     * 자원에서 나온 안전장치이고, 디스크 I/O 결론에서 나온 값이 아니다** — 진행률 보고
     * 지연의 원인(저장소 I/O 와 DB fsync 가 같은 장치)이 가려지면
     * 그때 다시 정할 값이다. 올리기 전에 재라.
     *
     * **이것은 타임아웃 면역이 아니다.** `N / 이 값` 번의 파동이 되므로 20대(`maxTargets`)
     * 면 5파동 ≈ 150초로 다시 60초를 넘는다. 근본 해결(정리 자체를 비동기로)은
     * 따로 계획으로 남겼다.
     */
    destroyConcurrency: Math.max(1, envNum('MIG_PROVISION_DESTROY_CONCURRENCY', 4)),
    /**
     * 프로비저닝 컨테이너 **하나**에 걸 자원 상한. **2026-10-15 부터 기본값이 있다
     * (CPU 1코어 · 메모리 512MiB).** 실측 뒤에 넣은 값이다.
     *
     * **재 보지 않은 수치를 박으면 그 수치가 사고가 된다** — 그래서 2026-10-14 까지
     * 둘 다 0(= 걸지 않음)이었다. 메모리를 짧게 잡으면 컨테이너가 `tofu apply` 중간에
     * **OOM 으로 죽고**, 그때는 클라우드에 VM 이 이미 만들어져 있는데 `result.json` ·
     * `resources.json` 이 없어 우리가 그것을 모른다 — 고아 자원이 되고 과금된다
     * (reaper 가 뒤처리하지만 그 전까지는 남는다). CPU 를 짧게 잡으면 죽지는 않고
     * **느려지다가 `runTimeoutSec` 에 걸린다**, 즉 같은 자리로 온다.
     *
     * ## 기본값의 근거 (2026-10-14 실측, migration 70 의 3대 · `docker stats` 1초 간격)
     *
     * | | 최대 | 평균 |
     * |---|---|---|
     * | 메모리 | **149 MiB** (다음 두 대는 95 · 71) | — |
     * | CPU | **0.70 코어** (38.4% · 44.9% · 70.3%) | **2%** (대부분 OpenStack API 대기) |
     * | 쓰기 | 26 MB (세 번 동일 — state + 로그) | — |
     *
     * 그래서 **용량 계획이 아니라 OOM 안전장치**다. 메모리 512 는 실측 최대의 **3.4배**,
     * CPU 1코어는 **1.4배**다. 여유를 크게 둔 이유는 위에 적은 대로 **짧게 잡는 쪽이
     * 비싸기** 때문이다 — 넉넉하면 아무 일도 안 일어나고, 짧으면 고아 VM 이 과금된다.
     *
     * **동시 실행 수의 상한은 이 값이 아니다.** 149 MiB 이면 7GB 호스트에서 20대를
     * 동시에 띄워도 약 3GB 라 메모리는 제약이 아니다. 실제로 막는 선은 **진행률 보고
     * 지연**이고 그것은 호스트 스토리지 쪽 문제다.
     *
     * 다시 재는 방법: 다중 target 요청을 한 번 돌리고 `docker stats --no-stream` 의
     * 최대값을 본다. **올리기 전에 재라.**
     *
     * | | 값 | 뜻 |
     * |---|---|---|
     * | `MIG_PROVISION_CPU_LIMIT` | 코어 수(소수 가능, 예: `1.5`) | `HostConfig.NanoCpus` |
     * | `MIG_PROVISION_MEM_LIMIT_MB` | MiB | `HostConfig.Memory` |
     *
     * **메모리만 걸면 스왑은 그 2배까지 허용된다** — 도커 기본값이 그렇다
     * (`MemorySwap` 미지정 = `Memory` 의 2배). 즉 이 값은 "RSS 상한" 이지 "총
     * 사용량 상한" 이 아니다. 스왑까지 묶는 설정은 두지 않았다 — 묶으면 여유가
     * 사라져 위에 적은 OOM 쪽으로 더 쉽게 간다.
     *
     * 걸면 `prov` 로그에 적힌다(`provisioner.ts`). 안 걸면 그 줄이 없다 — 나중에
     * "자원 때문이었나" 를 가릴 때 로그만 보고 알 수 있어야 한다.
     */
    cpuLimit: envNum('MIG_PROVISION_CPU_LIMIT', 1),
    memLimitMb: envNum('MIG_PROVISION_MEM_LIMIT_MB', 512),
    /**
     * 새 VM 의 user-data 가 agent 를 내려받을 주소와 그 sha256.
     *
     * **둘 다 있어야 쓴다** — `run.py` 가 url 과 해시를 함께 요구한다(해시 없이 받으면
     * 무엇을 설치했는지 모른다). 비어 있으면 VM 은 **맨 OS 로 뜨고 등록은 사람이 한다**.
     * 배포 위치가 정해지지 않은 상태(㉡)라 기본값을 두지 않는다 — 틀린 주소를 기본값으로
     * 박으면 조용히 설치 실패로 간다.
     */
    agentBundleUrl: envStr('MIG_AGENT_BUNDLE_URL', ''),
    agentBundleSha256: envStr('MIG_AGENT_BUNDLE_SHA256', ''),
  },

  /**
   * `mount_point` 가 **몇 바이트까지 허용되나**. 넘으면 `POST /migrations` 가 400 이다.
   *
   * ## 왜 발행 쪽에서 막나 — 유일한 방어선이다
   *
   * 벤더 포터블 프로그램(`ZConLinuxCloudAgent v5.0 build 5005`)이 `mount_point` 를
   * **29바이트에서 잘라 읽는다**(Ubuntu·CentOS 6.10 두 환경에서 독립 재현).
   * 잘린 경로가 **존재하면**:
   *
   *   종료 코드 **0** · `backup command completed` · **요청하지 않은 디렉토리를 백업한다**
   *
   * 운영자가 알아챌 단서가 없다. 그리고 agent 는 이것을 잡을 수 없다 — 프로그램이
   * 성공이라고 말하고, agent 는 payload 를 해석하지 않고 그대로 넘긴다(그 원칙은
   * 유지해야 한다). **막을 수 있는 자리가 명령을 발행하는 여기뿐이다.**
   *
   * `PAYLOADS.md` 미결 12 의 결정이 바로 이것이다 — *"400 으로 막는다,
   * `MIG_MOUNT_POINT_MAX` 로 풀 수 있게"*. 담당이 **벤더 + rest-api** 로 적혀 있었고
   * 벤더 수정 전까지는 rest-api 몫이다.
   *
   * ## 절단은 **필드를 읽는 시점**에 일어난다 — 그래서 recovery 도 막는다
   *
   * 처음에는 *"내부에서 `sh -c "cd <mount_point> && tar …"` 를 만드는데 그 경로가
   * 잘린다"* 로 알려져 있었고, 그 설명대로면 장치에 쓰는 recovery 는 무관해 보였다.
   * **증거가 그것을 반증한다** — 프로그램 **자신의 로그**와 **`.ZIA` 헤더**에도 이미 잘린
   * 값이 들어 있다:
   *
   *     요청  /tmp/zbug/ppppppppppppppppppp/src                      (33자)
   *     로그  [Backup-bugdemo]Image mount device : /tmp/zbug/ppppppppppppppppppp
   *     .ZIA  Linux … x86_64 - /tmp/zbug/ppppppppppppppppppp
   *
   * 그 둘은 셸이 만들지 않는다. **값이 구조체에 담기는 순간 이미 29자**(29 + NUL =
   * 30바이트 버퍼로 보인다)이고 `cd` 는 그 결과일 뿐이다. `repository_path` 가 82자로도
   * 멀쩡한 것도 "`cd` 에 안 쓰여서" 가 아니라 **그 필드의 버퍼가 충분해서**다 —
   * **필드마다 버퍼가 다른 것이 이 결함의 모양이다.**
   *
   * 그래서 `backup[]` 과 `recovery[]` **양쪽**에 건다. recovery 쪽은 아직 실측이 없지만,
   * 같은 필드를 읽으면 같은 버퍼를 탄다는 쪽이 지금 증거와 맞다. **recovery 에서는 증상이
   * 다를 수 있다** — 벤더 문서가 `mount_point` 를 *"원본 파티션 마운트 위치"* 로 적으니
   * 쓰는 대상이 아니라 **짝짓기 열쇠**일 수 있고, 그러면 *"엉뚱한 백업을 엉뚱한 장치에
   * 복원"* 이 되어 더 조용하다.
   *
   * ## 바이트로 센다
   *
   * `Buffer.byteLength` 다. `String.length` 로 세면 한글 경로에서 **통과시켜 놓고 벤더가
   * 자른다** — UTF-8 한 글자가 3바이트다. 결함은 바이트 버퍼에서 나므로 바이트로 센다.
   *
   * ## 늘려야 할 때
   *
   * **벤더가 고치면 이 값을 올린다.** 그때까지 29 다. 올릴 때는 고쳐진 바이너리 버전을
   * `BUG_portable_mountpoint_truncation.md` 에 적고 함께 올린다 — 값만 올리면 다음 사람이
   * "왜 29였나" 를 모른다. `0` 을 주면 검사를 끈다(막는 장치를 끄는 것이므로 기본값이
   * 아니다).
   */
  mountPointMaxBytes: envNum('MIG_MOUNT_POINT_MAX', 29),

  /**
   * MQ 에 넣을 수 있는 명령 종류 (§9.5).
   *
   * MQ 는 형식(`^[a-z][a-z0-9_.-]{0,31}$`)만 검사하고 **목록은 rest-api 의 정책**이다.
   * agent 도 고정 목록이 없다 — `programs.conf` 에 적힌 것이 곧 어휘다. 그래서 양쪽이
   * 어휘를 코드 밖에 두고, 목록 밖은 애초에 발행하지 않는다.
   *
   * 2026-09-22 확정: 포터블 프로그램이 backup · recovery 둘이므로 **프로그램 단위**다.
   * imaging/preparing/converting 은 kind 가 아니라 진행률의 단계다.
   */
  allowedKinds: envStr(
    'MIG_ALLOWED_KINDS',
    'backup.start,recovery.start,recoveryready.start,setupbootdisk.start,backup.cancel',
  )
    .split(',')
    .map((k) => k.trim())
    .filter((k) => k.length > 0),

  /**
   * MQ 서버 제어면 — backup · recovery 실행 명령을 넣는 곳 (`POST /api/v1/commands`).
   *
   * 54000 은 rest-api 전용 면이고 호스트에 게시되지 않는다. VM 이 쓰는 면은
   * 8000(`/agent/v1`)이라 서로 다르다.
   *
   * **키가 비어 있어도 기동은 막지 않는다.** 명령 발행은 rest-api 가 하는 일의
   * 일부일 뿐이고, 보고면(`/report/v1`)은 키 없이도 정상으로 돌아야 한다 — 거기서
   * 기동을 거부하면 **잘 도는 기능까지 같이 죽고**, VM 들의 진행률 보고가 끊긴다.
   * 대신 **쓰는 자리에서** 분명히 실패한다(`requireCmdApiKey`).
   */
  cmdApi: {
    url: envStr('MIG_CMD_API_URL', 'http://mig-mq-rest-api:54000'),
    key: envStr('MIG_CMD_API_KEY', ''),
    /**
     * 명령의 `kind` — VM 의 `programs.conf` 가 "kind → 실행할 프로그램" 을 정하므로
     * **그 파일과 바이트 단위로 같아야 한다.** 아직 실제 프로그램이 정해지지 않아
     * 기본값은 자리표시다. 정해지면 env 만 바꾸면 되고 코드는 건드릴 것이 없다.
     */
    backupKind: envStr('MIG_CMD_KIND_BACKUP', 'backup.start'),
    /**
     * 돌고 있는 백업을 **VM 안에서** 멈추는 명령.
     *
     * MQ 큐의 명령을 취소하는 것(`POST /commands/{id}/cancel`)과 **다른 일**이다. 그쪽은
     * "아직 전달되지 않은 것" 을 막고, 이쪽은 "이미 VM 이 집어가 돌고 있는 프로그램" 을
     * 멈춘다. `stop` 이 끝에서 끝까지 되려면 둘 다 필요하다.
     *
     * agent 는 명령을 **엄격히 직렬로** 돌리므로, 백업이 도는 30분 동안은 다음 명령을
     * 집어가지 않는다. 그래서 읽기 전용 `GET /agent/v1/inbox/peek` 와
     * 취소 감시(10초 주기)를 따로 넣었다 — 그것이 깔린 번들이어야 이 명령이 즉시 먹는다.
     */
    backupCancelKind: envStr('MIG_CMD_KIND_BACKUP_CANCEL', 'backup.cancel'),
    recoveryKind: envStr('MIG_CMD_KIND_RECOVERY', 'recovery.start'),
    /**
     * 복구 **준비 2단계**. 벤더 프로그램의 서브커맨드이고 둘 다 **문서를 받지 않는다**
     * (payload 는 봉투용이라 `{}` 여도 된다).
     *
     * 왜 agent 명령인가: 준비가 5분 넘게 걸리고 실패할 수 있다. 그런 단계는 **진행률과
     * 실패 보고가 있는 경로**에 있어야 한다 — `user_data` 는 첫 부팅에 한 번 돌고
     * 재시도·진행률·실패 보고가 없다.
     */
    recoveryReadyKind: envStr('MIG_CMD_KIND_RECOVERY_READY', 'recoveryready.start'),
    setupBootDiskKind: envStr('MIG_CMD_KIND_SETUP_BOOT_DISK', 'setupbootdisk.start'),
    /**
     * 명령이 이 시간 안에 **시작**되지 못하면 의미가 없다고 보는 값(초).
     * 모르는 kind 를 받은 agent 는 실패 보고 후 ack 하므로 큐를 막지 않는다 —
     * 그래서 짧게 잡을 이유가 없다.
     */
    defaultTtlSec: envNum('MIG_CMD_TTL_SEC', 3600),
  },

  // VM 보고면 (/report/v1).
  report: {
    /** VM 전용 장기 토큰의 수명. 만료되면 agent 가 401 을 받고 재등록한다. */
    vmTokenTtlSec: envNum('REPORT_VM_TOKEN_TTL_SEC', 30 * 24 * 3600),
    /**
     * 진행률 배치 한 번에 받을 최대 건수.
     * VM 1대는 명령을 직렬로 처리하므로 평소 배열 길이는 1이다. 상한은 끊겼다
     * 복구된 agent 가 밀린 것을 한꺼번에 밀어 넣는 경우를 막기 위한 것이다.
     */
    progressBatchMax: envNum('REPORT_PROGRESS_BATCH_MAX', 500),
    /**
     * 진행률 이력(`migration_progress_log`)을 며칠 보관하나. `0` 이면 정리하지 않는다.
     *
     * 7일은 client VM 쪽 `work_retention_days` 와 맞춘 값이다 — 양쪽이 같은 날
     * 사라지므로 "DB 에는 있는데 VM 에는 없다"(또는 그 반대)가 생기지 않는다.
     * 5초마다 한 행이라 10시간 백업 하나가 7,200행이다. 기간 만료 + rest-api 주기
     * 작업으로 지운다.
     */
    /**
     * 진행률 요청이 이 시간(ms)을 넘으면 로그를 `warn` 으로 올린다.
     *
     * agent 의 `report_timeout_sec` 기본값이 **15초**이고, 그것을 넘기면 agent 가 배치를
     * 버리고 다시 보낸다 — 서버는 둘 다 처리하므로 역순 적용이 난다(2026-10-02 실측).
     * 그 절반에서 미리 보이게 한다.
     */
    progressSlowMs: envNum('REPORT_PROGRESS_SLOW_MS', 7500),
    /**
     * 진행률 요청 한 줄 로그를 **어디까지 찍나** — `off` | `slow`(기본) | `all`.
     *
     * **이름이 `_LOG_` 계열과 갈라져 있는 것이 의도다.** 이 변수는 **콘솔 출력 수준**이고,
     * `REPORT_PROGRESS_LOG_RETENTION_DAYS`·`_SWEEP_*` 는 **`migration_progress_log` 표의
     * 보관**이다. 처음 이름은 `REPORT_PROGRESS_LOG` 였는데 접두어를 공유해 `_LOG_` 가 두
     * 뜻을 갖게 됐고, 그러면 다음 사람이 `=off` 를 보고 "이력이 안 쌓이나" 로 읽는다
     * (태어난 지 몇 분일 때 바꾸는 것이 가장 쌌다).
     *
     * **기본이 `slow` 인 이유는 실측에서 나왔다.** 2026-10-06 `migration 55` 한 실행에
     * 56줄이 찍혔고 그중 **54줄이 "정상" 이라고 말하는 줄**이었다. 운영 화면에서는 벤더
     * 문장과 섞여 절반을 차지했고, 보는 사람에게 뜻이 없었다 —
     * *"사용자 입장에서 저게 무엇을 의미하는지를 알 수가 없음"*.
     *
     * 그 줄이 필요했던 진단은 끝났다 — 항목 수와 `ms` 가 무관해진 것(항목 40 → 148ms,
     * 항목 2 → 7097ms)이 그 56줄로 확인됐고, 느린 두 건이 가장 작은 배치였다는 사실이
     * 원인을 프로비저닝 경합으로 좁혔다. **답이 나온 계측은 끄는 것이 맞다.**
     *
     * `all` 로 올리면 다시 전부 찍는다 — 또 쫓을 일이 생기면 env 한 줄이다.
     * `off` 는 느린 요청 경고까지 끈다. 끄겠다고 명시한 경우만 쓴다.
     */
    progressVerbosity: envEnum(
      'REPORT_PROGRESS_VERBOSITY',
      ['off', 'slow', 'all'] as const,
      'slow',
    ),
    /**
     * 진행률 이력(`migration_progress_log`)을 며칠 보관하나. **`0` 이면 지우지 않는다.**
     *
     * **기본이 `0`(영구) 다.** "한 마이그레이션에 관여한 모든
     * 로그를 DB 에 모으고 보관은 무제한" 에 이 표도 포함된다. 2026-10-02 결정은 `7`
     * (기간 만료 + rest-api 주기 작업)이었고 client VM 의 `work_retention_days` 와 맞춘
     * 값이었다. 10-06 에 뒤집혔다.
     *
     * **그래서 `sampled: true` 가 전보다 중요해졌다.** 이 표는 설계상 줄을 잃는다 —
     * agent 큐가 명령당 512줄에서 **오래된 것부터** 버리고, 수집 1초 / 전송 5초라 그 사이
     * 줄은 전송되지 않고(실측 한 실행 210줄 중 표본 약 100틱), 끊긴 배치는 메모리 큐라
     * 사라진다(10-06 에 `context deadline exceeded` 로 2줄 잃었다).
     *
     * 7일 뒤 사라지는 동안은 그 사실이 "이건 기록이 아니다" 를 말해 줬다. 영구가 되면 그
     * 신호가 없어지고 읽는 사람이 이것을 "그 실행의 로그" 로 읽기 쉽다. **그래서
     * `GET …/progress-log` 가 응답마다 박는 `sampled: true` 가 유일한 방어다 — 빼지 마라.**
     * 완전성이 보장되는 기록은 `migration_log_file`(파일 통째, `bComplete`·바이트 수)이다.
     *
     * 용량은 제약이 아니다 — 실측 688행·마이그레이션 5건에 496 KB, 평균 원문 213바이트.
     * 1,000건을 쌓아도 100 MB 안쪽이다. 되돌리려면 이 값을 일수로 주면 된다.
     */
    /**
     * rest-api 자기 로그를 몇 초마다 DB 에 모아 쓰나. `0` 이면 끈다(콘솔만 남는다).
     *
     * 로그 한 줄마다 DB 왕복을 걸면 **진행률 핸들러에서 방금 없앤 지연을 다시 들여온다.**
     * 그래서 메모리에 쌓고 주기적으로 쓴다. 주기가 길면 프로세스가 죽을 때 잃는 창이
     * 커지고, 짧으면 행이 잘게 쪼개진다 — 30초는 그 사이다(`report/apilog.ts`).
     */
    apiLogFlushSec: envNum('REPORT_API_LOG_FLUSH_SEC', 30),
    progressLogRetentionDays: envNum('REPORT_PROGRESS_LOG_RETENTION_DAYS', 0),
    /** 정리 한 번에 지우는 최대 행수. 밀린 행이 많을 때 표를 길게 잠그지 않기 위한 것이다. */
    progressLogSweepMax: envNum('REPORT_PROGRESS_LOG_SWEEP_MAX', 5000),
    /** 정리 주기(초). `0` 이면 주기 실행을 걸지 않는다. */
    progressLogSweepIntervalSec: envNum('REPORT_PROGRESS_LOG_SWEEP_INTERVAL_SEC', 3600),
    /**
     * MQ 서버의 명령 전달 보고에 토큰을 요구하나 — `open`(기본) | `token`.
     *
     * 기본이 `open` 인 이유는 실측에서 나왔다(2026-09-29): MQ 의 `MIG_RESTAPI_TOKEN` 이
     * **설정돼 있으나 빈 값**이라 Authorization 헤더가 아예 붙지 않고, 우리 `api_token`
     * 에 `service` 종류는 **0개**였다. 이 상태에서 강제하면 401 이 나가는데,
     * **MQ 는 4xx 를 영구 폐기로 취급**하므로 라우트가 없던 때(404)와 똑같이 보고가
     * 사라진다 — 고치려다 같은 손실을 유지하게 된다.
     *
     * 잠그는 순서: service 토큰 발급 → MQ 의 `MIG_RESTAPI_TOKEN` 에 넣기 → 여기를
     * `token` 으로. `open` 이어도 토큰이 오면 검사하므로 틀린 토큰은 통과하지 못한다.
     */
    mqReportAuth: envEnum('MQ_REPORT_AUTH', ['open', 'token'] as const, 'open'),
    /**
     * VM 이 "연락이 뜸하다"(`stale`)로 넘어가는 시각. 기본 25시간.
     *
     * **agent 는 내용이 바뀌지 않아도 24시간에 한 번은 인벤토리를 보낸다.** 그래서
     * 24시간이 판정의 바닥이고, 시계 차이와 재시도 여유로 1시간을 더했다. 이보다 짧게
     * 잡으면 **정상 VM 이 주기적으로 `stale` 로 깜빡인다.**
     *
     * 이 값이 거칠다는 것을 숨기지 않는다 — 인벤토리 보고만으로는 이보다 정밀한
     * 생사 판정을 할 수 없다. 더 빠른 신호는 MQ long-poll 인데 그것은 `mig_manager`
     * DB 에 있고 rest-api 는 그 DB 를 보지 않는다.
     */
    staleAfterSec: envNum('REPORT_STALE_AFTER_SEC', 25 * 3600),
    /** 여기를 넘으면 `offline`. 기본 72시간 — 주말을 낀 정상 정지와 구분하려는 값이다. */
    offlineAfterSec: envNum('REPORT_OFFLINE_AFTER_SEC', 72 * 3600),
    /**
     * 폐기·만료된 VM 토큰으로 **재등록만** 허용하는 유예 기간(초).
     *
     * 왜 필요한가: 등록에 성공하면 agent 의 state/token 이 장기 토큰으로 덮여
     * enroll 토큰이 사라진다. 그래서 토큰이 폐기된 VM 의 재등록은 "폐기된 장기
     * 토큰을 Bearer 로 실은 /register" 로 온다. 이것을 막으면 수동 설치 VM 은
     * 영영 복구할 수 없다(프로비저닝 VM 은 메타데이터의 mig_token 이 살아 있다).
     *
     * 무한정 열어 두지는 않는다 — 오래전에 새어 나간 토큰이 언제까지나 재등록
     * 자격이 되면 안 된다.
     */
    reregisterGraceSec: envNum('REPORT_REREGISTER_GRACE_SEC', 90 * 24 * 3600),

    /**
     * 등록에 토큰을 요구하나. **기본은 `open` 이다.**
     *
     * `token` — 1회용 enroll 토큰을 미리 VM 에 심어 둬야 등록된다(옛 동작).
     * `open`  — 토큰 없이 온 등록도 받고 **그 자리에서 VM 토큰을 발급한다.**
     *
     * 사용자 표현: *"승인된 환경 내에서만 사용할 목적이므로 누가 발급허용했는지는
     * 중요하지 않음. 클라이언트 설치 성공하면 자동으로 개별 인식토큰 발급해주고 그대로
     * 동작하게 하고 관리자는 토큰별 로그 확인."* — **사전 통제를 없애고 사후 추적으로
     * 대신한다**는 맞바꿈이다. 그 사후 추적이 `GET /api/v1/vm-identity-events` 다.
     *
     * 되돌릴 수 있게 값으로 남겨 둔다. `token` 으로 바꾸면 옛 동작 그대로다 —
     * 이 선택은 보안 태세를 바꾸는 것이라 코드를 고쳐야 되돌아가는 모양이면 안 된다.
     */
    registration: envEnum('REPORT_REGISTRATION', ['open', 'token'] as const, 'open'),
    /** report_dedup 보관 기간(일). 지우지 않으면 무한정 자란다. */
    dedupRetentionDays: envNum('REPORT_DEDUP_RETENTION_DAYS', 7),
    /** 보관 기간 청소 주기(초). 0 이면 청소하지 않는다. */
    dedupSweepIntervalSec: envNum('REPORT_DEDUP_SWEEP_INTERVAL_SEC', 3600),
  },

  // OpenStack 인벤토리 캐시.
  // `/policies/*` 가 읽을 image·flavor UUID 를 미리 받아 둔다.
  openstack: {
    /**
     * 전체 동기화 주기(시간). 0 이면 정기 실행을 하지 않는다.
     *
     * 이것만으로는 구멍이 둘 있다 — 오늘 만든 flavor 를 다음 주기까지 못 쓰고, 캐시한
     * 이미지가 그 사이 삭제될 수 있다. 그래서 프로비저닝 **직전에** 쓸 UUID 하나를 다시
     * 확인한다(inventory.resolve). 주기를 짧게 잡아 메우려 하지 않아도 된다.
     */
    syncIntervalHours: envNum('OPENSTACK_SYNC_INTERVAL_HOURS', 24),

    /**
     * 자격증명 시크릿 암호화 키 — 32바이트를 base64 또는 hex 로
     * (`openssl rand -base64 32`). **DB 에 암호화해 저장한다.**
     *
     * 비워 두면 조회는 되지만(평문 행) **저장이 막힌다**(`openstack/secret.ts` 의
     * `encrypt` 가 던진다). 조용히 평문으로 떨어뜨리지 않기 위해서다 — 비밀번호가
     * DB 에 남는데 그 사실이 아무 데도 안 보이는 쪽이 훨씬 나쁘다.
     *
     * **키를 잃으면 저장된 자격증명을 되살릴 수 없다.** openrc 를 다시 넣어야 한다.
     */
    secretKey: envStr('OPENSTACK_SECRET_KEY', ''),
  },
};

/**
 * 명령 발행 직전에 부른다. 키가 없으면 여기서 막는다 — 기동 시점이 아니라 쓰는
 * 시점에 막는 이유는 `cmdApi` 주석에 있다.
 */
export function requireCmdApiKey(): string {
  if (config.cmdApi.key === '') {
    throw new Error(
      'MIG_CMD_API_KEY 가 없어 MQ 서버에 명령을 넣을 수 없다. ' +
        'docker compose run --rm mig-mq-cli create-api-key --role operator --name rest-api 로 발급한다',
    );
  }
  return config.cmdApi.key;
}
