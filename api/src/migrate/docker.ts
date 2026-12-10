import http from 'node:http';

/**
 * Docker Engine API — **유닉스 소켓으로 직접 부른다.**
 *
 * CLI 를 이미지에 넣지 않는다. 필요한 것은 네 개뿐이고, CLI 를 넣으면 셸을 통해 무엇이든
 * 부를 수 있게 되어 아래 "좁은 호출 목록" 이라는 성질이 사라진다.
 *
 * ## 이 파일이 쓰는 호출은 **넷뿐이다**
 *
 * | | 하는 일 |
 * |---|---|
 * | `POST /containers/create` | tofu-prov 컨테이너를 만든다 |
 * | `POST /containers/{id}/start` | 시작한다 |
 * | `POST /containers/{id}/wait` | 끝날 때까지 기다리고 종료 코드를 받는다 |
 * | `DELETE /containers/{id}` | 지운다 |
 *
 * 진단용으로 `GET /containers/{id}/logs` 와 `GET /version` 을 더 쓴다.
 *
 * **왜 한곳에 모았나**: 지금 구성은 `api` 컨테이너가 비-root(uid 1000)로 돌지만
 * `group_add` 로 docker 그룹을 갖는다 — **그 소켓을 쥔 쪽은 호스트 root 로 올라갈 수
 * 있고 uid 는 그것을 막지 못한다.** compose 주석에도 그렇게 적어
 * 두었다. 실제로 끊으려면 허용 호출만 통과시키는 **소켓 프록시**가 필요한데, 그때
 * 허용 목록이 이미 나와 있도록 호출을 이 파일 밖으로 내보내지 않는다.
 *
 * **여기에 호출을 더할 때는 위 표도 함께 고쳐라.** 표와 코드가 갈라지면 프록시를 짤 때
 * 무엇을 열어야 하는지 다시 코드를 뒤져야 한다.
 */

const SOCKET = '/var/run/docker.sock';
/** Docker API 버전. 고정하지 않으면 데몬이 올라갈 때 응답 모양이 조용히 바뀔 수 있다. */
const API = '/v1.44';

export class DockerError extends Error {
  constructor(
    message: string,
    readonly status: number,
  ) {
    super(message);
  }
}

interface Reply {
  status: number;
  body: string;
}

/**
 * 소켓에 한 번 요청한다.
 *
 * `timeoutMs` 를 넘기면 끊는다 — `wait` 는 컨테이너가 끝날 때까지 응답하지 않으므로
 * 호출자가 긴 값을 준다.
 */
function request(
  method: string,
  path: string,
  body?: unknown,
  timeoutMs = 30_000,
): Promise<Reply> {
  const payload = body === undefined ? null : Buffer.from(JSON.stringify(body), 'utf8');
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        socketPath: SOCKET,
        path: API + path,
        method,
        headers: payload
          ? { 'Content-Type': 'application/json', 'Content-Length': String(payload.byteLength) }
          : {},
        timeout: timeoutMs,
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (c: Buffer) => chunks.push(c));
        res.on('end', () =>
          resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString('utf8') }),
        );
      },
    );
    req.on('error', (err) => {
      // 소켓이 없거나 권한이 없을 때 여기로 온다 — 그 둘을 구분해 주는 것이 중요하다.
      // EACCES 는 "compose 의 group_add 가 틀렸다" 는 뜻이고, 그 증상은 기동은 되면서
      // 소켓만 막히는 것이라 원인을 찾기 어렵다.
      const code = (err as NodeJS.ErrnoException).code;
      reject(
        new DockerError(
          code === 'EACCES'
            ? `docker 소켓에 권한이 없다 (${SOCKET}) — compose 의 group_add 가 호스트 docker GID 와 맞는지 보라`
            : code === 'ENOENT'
              ? `docker 소켓이 없다 (${SOCKET}) — compose 에 마운트되지 않았다`
              : `docker 소켓 호출 실패: ${err.message}`,
          0,
        ),
      );
    });
    req.on('timeout', () => req.destroy(new DockerError(`docker 호출이 ${timeoutMs}ms 안에 안 끝났다`, 0)));
    if (payload) req.write(payload);
    req.end();
  });
}

function parse(reply: Reply, what: string): unknown {
  if (reply.status < 200 || reply.status >= 300) {
    // Docker 는 오류를 {"message": "..."} 로 준다. 그대로 실으면 읽을 만하다.
    let detail = reply.body.slice(0, 300);
    try {
      const j = JSON.parse(reply.body) as { message?: string };
      if (j.message) detail = j.message;
    } catch {
      /* 본문이 JSON 이 아니면 원문을 쓴다 */
    }
    throw new DockerError(`${what} 실패 (HTTP ${reply.status}): ${detail}`, reply.status);
  }
  if (!reply.body) return {};
  try {
    return JSON.parse(reply.body);
  } catch {
    return {};
  }
}

/** 데몬이 살아 있나. `/health` 의 깊은 검사와 기동 점검에 쓴다. */
export async function version(): Promise<{ version: string; apiVersion: string }> {
  const r = parse(await request('GET', '/version'), 'docker /version') as {
    Version?: string;
    ApiVersion?: string;
  };
  return { version: r.Version ?? '?', apiVersion: r.ApiVersion ?? '?' };
}

export interface CreateOptions {
  name: string;
  image: string;
  env: Record<string, string>;
  /** 호스트 경로 → 컨테이너 경로. `ro` 면 읽기 전용 */
  binds: { host: string; container: string; ro?: boolean }[];
  /**
   * 코어 수 상한. **0·미지정이면 걸지 않는다.** 소수 가능(`1.5`).
   * 왜 기본이 "안 걸기" 인지는 `config.provision.cpuLimit` 주석에 있다.
   */
  cpus?: number;
  /** 메모리 상한(MiB). **0·미지정이면 걸지 않는다.** 스왑은 도커 기본(이 값의 2배)이다. */
  memoryMb?: number;
}

/** 만든다. 같은 이름이 이미 있으면 409 — 호출자가 판단한다. */
export async function create(opts: CreateOptions): Promise<string> {
  const r = parse(
    await request('POST', `/containers/create?name=${encodeURIComponent(opts.name)}`, {
      Image: opts.image,
      // **토큰과 자격증명은 전부 env 다.** `Cmd` 에 넣으면 호스트의 **프로세스 목록**에
      // 그대로 뜬다 — `ps` 만 볼 수 있으면 누구나 읽는다(`prov/run.py` 머리말의 같은 이유).
      //
      // 다만 **`Env` 도 `docker inspect` 에는 그대로 남는다.** 도커가 가려 주지 않는다.
      // 소켓에 닿는 쪽은 어차피 호스트 root 급이라 새 위험은 아니지만, `docker inspect`
      // 출력을 로그나 이슈에 붙이면 토큰이 함께 나간다 — `run.py` 는 비밀을 마스킹하는데
      // `inspect` 는 안 한다. 붙일 때 `Env` 를 지워라.
      Env: Object.entries(opts.env).map(([k, v]) => `${k}=${v}`),
      HostConfig: {
        Binds: opts.binds.map((b) => `${b.host}:${b.container}${b.ro ? ':ro' : ''}`),
        // 스스로 지우지 않는다 — 종료 코드와 로그를 읽은 뒤에 우리가 지운다.
        // `AutoRemove: true` 면 끝나는 즉시 사라져 실패 원인을 못 본다.
        AutoRemove: false,
        NetworkMode: 'bridge',
        // **값이 있을 때만 키를 넣는다.** `NanoCpus: 0` · `Memory: 0` 은 도커가
        // "제한 없음" 으로 읽어 주지만, 키 자체가 없는 쪽이 `docker inspect` 에서
        // "우리가 안 걸었다" 와 "0 을 걸었다" 를 구분해 준다 — 나중에 자원 때문에
        // 죽었는지 가릴 때 그 구분이 필요하다.
        ...limits(opts),
      },
    }),
    `컨테이너 생성 (${opts.name})`,
  ) as { Id?: string };
  if (!r.Id) throw new DockerError(`컨테이너 생성 응답에 Id 가 없다 (${opts.name})`, 0);
  return r.Id;
}

/**
 * 자원 상한을 Docker 의 단위로 바꾼다.
 *
 * `NanoCpus` 는 **코어의 10억분의 1** 단위다(1 코어 = 1e9). `Memory` 는 **바이트**다.
 * 둘 다 정수여야 한다 — 소수를 보내면 도커가 400 으로 거절한다. 그래서 `cpus: 1.5` 는
 * `1500000000` 으로, MiB 는 `* 1024 * 1024` 로 바꿔 내림한다.
 *
 * 음수·NaN 은 "안 걸기" 로 떨어뜨린다. 환경변수 오타로 상한이 **0 에 가깝게** 걸리면
 * 컨테이너가 시작조차 못 하는데, 그 증상은 자원 설정과 전혀 안 닮아 보인다.
 */
function limits(opts: CreateOptions): Record<string, number> {
  const out: Record<string, number> = {};
  if (typeof opts.cpus === 'number' && opts.cpus > 0) {
    out.NanoCpus = Math.floor(opts.cpus * 1e9);
  }
  if (typeof opts.memoryMb === 'number' && opts.memoryMb > 0) {
    out.Memory = Math.floor(opts.memoryMb) * 1024 * 1024;
  }
  return out;
}

export async function start(id: string): Promise<void> {
  parse(await request('POST', `/containers/${id}/start`), `컨테이너 시작 (${id.slice(0, 12)})`);
}

/** 끝날 때까지 기다리고 종료 코드를 준다. */
export async function wait(id: string, timeoutMs: number): Promise<number> {
  const r = parse(
    await request('POST', `/containers/${id}/wait`, undefined, timeoutMs),
    `컨테이너 종료 대기 (${id.slice(0, 12)})`,
  ) as { StatusCode?: number };
  return r.StatusCode ?? -1;
}

/**
 * 로그를 가져온다. **진단용이고 실패해도 던지지 않는다** — 로그를 못 읽었다고
 * 프로비저닝 결과를 뒤집으면 안 된다.
 *
 * Docker 의 스트림 형식(8바이트 머리말)을 벗겨 낸다. 안 벗기면 제어문자가 섞여 나온다.
 */
export async function logs(id: string, tailBytes = 4000): Promise<string> {
  try {
    const r = await request('GET', `/containers/${id}/logs?stdout=1&stderr=1&tail=200`);
    if (r.status < 200 || r.status >= 300) return '';
    const buf = Buffer.from(r.body, 'binary');
    const out: string[] = [];
    let i = 0;
    while (i + 8 <= buf.length) {
      const len = buf.readUInt32BE(i + 4);
      out.push(buf.subarray(i + 8, i + 8 + len).toString('utf8'));
      i += 8 + len;
    }
    const text = (out.length > 0 ? out.join('') : r.body).trim();
    return text.length > tailBytes ? text.slice(-tailBytes) : text;
  } catch {
    return '';
  }
}

/** 지운다. 없으면 조용히 넘어간다 — 이미 없는 것을 지우려던 것은 오류가 아니다. */
export async function remove(id: string): Promise<void> {
  const r = await request('DELETE', `/containers/${id}?force=1`);
  if (r.status === 404) return;
  parse(r, `컨테이너 삭제 (${id.slice(0, 12)})`);
}
