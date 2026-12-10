import { Router, type Request, type Response, type NextFunction } from 'express';
import type { ResultSetHeader, RowDataPacket } from 'mysql2';
import { pool } from '../db.js';
import { badRequest, notFound, requireObject, requireString } from '../errors.js';
import { requireRole } from './auth.js';

/**
 * repository — backup 이미지가 쌓이는 곳 (`center_repository`).
 *
 * 관리 VM 쪽 저장소다. VM 별 저장소(`server_repository`)와는 다른 표이고, `POST
 * /migrations` 의 `repository_id` 가 가리키는 것은 이쪽이다.
 *
 * **비밀(`sRemotePwd`)은 어떤 응답에도 넣지 않는다.** 저장은 하되 되돌려주지 않는다 —
 * 목록 화면 한 번에 전 저장소의 비밀번호가 새는 일을 막는다.
 *
 * `verify` 를 두는 이유: 자격증명이 틀린 저장소를 저장해 두면 **backup 이 시작한
 * 뒤에야** 실패한다. 그때는 이미 명령이 VM 까지 갔고 사람은 "백업이 왜 실패하지" 부터
 * 본다. 저장 전에 한 번 붙어 보는 편이 싸다.
 */

type Handler = (req: Request, res: Response) => Promise<void>;
const wrap = (fn: Handler) => (req: Request, res: Response, next: NextFunction) =>
  fn(req, res).catch(next);

/**
 * `center_repository.nType` ↔ v2 스펙의 `repository_type`.
 *
 * **제품에는 nType 체계가 둘이고 값이 겹친다.** 정본은
 * `api/ZDM-API-V2/src/utils/repository/repository.utils.ts` 에 있다.
 *
 * | 체계 | 값 | 쓰는 곳 |
 * |---|---|---|
 * | `Common.Enum` | SMB=20 · NFS=21 · SMB_V2=22 · NFS_V2=23 | **`center_repository.nType`** |
 * | `Replication.Enum` | LOCAL=1 · SMB=2 · NFS=3 · SSH=4 | 복제 계열 표 |
 *
 * 제품은 `Replication.fromCommonType()` 으로 둘을 변환해 쓴다. **여기서 읽는 것은
 * `center_repository` 이므로 `Common.Enum` 이 맞다.**
 *
 * 처음에는 `{local:1, smb:2, nfs:3, cloud:4}`(= Replication 체계)로 짰는데 틀렸다.
 * 증상이 조용하다 — `nType=20` 은 이름을 못 찾아 `type: "20"` 문자열로 새어 나가고,
 * `nType=2` 는 `center_repository` 에서 아무 의미가 없는 값인데 `smb` 로 읽힌다.
 * 그리고 **22·23(V2 방식으로 등록된 저장소)은 어느 쪽에도 없어 전부 인식되지 않는다.**
 * 스키마 주석(`10-api-server-schema.sql`)도 20·21 까지만 적혀 있어 불완전하다.
 *
 * 미해결: **`SMB_V2`(22)와 `SMB`(20)의 차이를 모른다.** v2 스펙의 `repository_type`
 * 은 `local`·`cifs`·`nfs` 셋뿐이라 두 세대가 한 값으로 접힌다. 프로토콜 버전 차이라면
 * `repository_port` 등으로 구분해야 할 수 있다 — 벤더 확인 항목이다.
 */
const NTYPE = { LOCAL: 1, SMB: 20, NFS: 21, SMB_V2: 22, NFS_V2: 23 } as const;

/** 쓰기(등록·수정)에서 받는 이름 → nType. 새로 만드는 것은 V2 방식으로 넣는다. */
const TYPES: Record<string, number> = {
  local: NTYPE.LOCAL,
  cifs: NTYPE.SMB_V2,
  nfs: NTYPE.NFS_V2,
};

/** 읽기: 두 세대를 같은 이름으로 접는다. */
const TYPE_NAMES: Record<number, string> = {
  [NTYPE.LOCAL]: 'local',
  [NTYPE.SMB]: 'cifs',
  [NTYPE.SMB_V2]: 'cifs',
  [NTYPE.NFS]: 'nfs',
  [NTYPE.NFS_V2]: 'nfs',
};

/** 원격(마운트가 필요한) 종류인가 */
const isRemote = (t: number | null | undefined) =>
  t === NTYPE.SMB || t === NTYPE.SMB_V2 || t === NTYPE.NFS || t === NTYPE.NFS_V2;
const isCifs = (t: number | null | undefined) => t === NTYPE.SMB || t === NTYPE.SMB_V2;

interface RepoRow extends RowDataPacket {
  nID: number;
  sSystemName: string | null;
  nType: number | null;
  nOS: number | null;
  nUsedSize: number | null;
  nFreeSize: number | null;
  sLocalPath: string | null;
  sRemotePath: string | null;
  sRemoteUser: string | null;
  sRemoteDomain: string | null;
  sIPAddress: string | null;
  sLastUpdateTime: string | null;
}

const COLUMNS = `nID, sSystemName, nType, nOS, nUsedSize, nFreeSize, sLocalPath,
                 sRemotePath, sRemoteUser, sRemoteDomain, sIPAddress, sLastUpdateTime`;

const view = (r: RepoRow) => ({
  id: r.nID,
  system_name: r.sSystemName,
  type: r.nType !== null ? (TYPE_NAMES[r.nType] ?? String(r.nType)) : null,
  os: r.nOS,
  used_bytes: r.nUsedSize,
  free_bytes: r.nFreeSize,
  local_path: r.sLocalPath,
  remote_path: r.sRemotePath,
  remote_user: r.sRemoteUser,
  remote_domain: r.sRemoteDomain,
  ip: r.sIPAddress,
  // sRemotePwd 는 일부러 없다. 저장은 하되 되돌려주지 않는다.
  last_update: r.sLastUpdateTime,
});

export const repositoryRoutes = Router();

repositoryRoutes.get(
  '/repositories',
  requireRole('readonly'),
  wrap(async (_req, res) => {
    const [rows] = await pool.query<RepoRow[]>(
      `SELECT ${COLUMNS} FROM center_repository ORDER BY nID DESC LIMIT 500`,
      [],
    );
    res.json({ items: rows.map(view) });
  }),
);

repositoryRoutes.get(
  '/repositories/:id',
  requireRole('readonly'),
  wrap(async (req, res) => {
    res.json(view(await load(id(req))));
  }),
);

repositoryRoutes.post(
  '/repositories',
  requireRole('operator'),
  wrap(async (req, res) => {
    const f = fields(req.body, true);
    const [ins] = await pool.execute<ResultSetHeader>(
      `INSERT INTO center_repository
         (sSystemName, nType, sLocalPath, sRemotePath, sRemoteUser, sRemotePwd,
          sRemoteDomain, sIPAddress, sLastUpdateTime)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      // **undefined 를 그대로 넘기면 안 된다** — mysql2 가 "Bind parameters must not
      // contain undefined" 로 터진다. 안 준 필드는 NULL 이다.
      [nz(f.name), nz(f.type), nz(f.localPath), nz(f.remotePath), nz(f.remoteUser),
       nz(f.remotePwd), nz(f.remoteDomain), nz(f.ip), stamp()],
    );
    res.status(201).json(view(await load(ins.insertId)));
  }),
);

/**
 * 수정. **주지 않은 필드는 건드리지 않는다**(부분 수정).
 *
 * 비밀번호도 마찬가지다 — 다른 값을 고치려고 PUT 을 보낼 때마다 비밀번호를 같이
 * 실어야 한다면, 그 값이 화면과 로그를 계속 돌아다니게 된다.
 */
repositoryRoutes.put(
  '/repositories/:id',
  requireRole('operator'),
  wrap(async (req, res) => {
    const n = id(req);
    await load(n); // 없으면 404
    const f = fields(req.body, false);
    const sets: string[] = [];
    const args: (string | number | null)[] = [];
    const put = (col: string, val: string | number | null | undefined) => {
      if (val !== undefined) {
        sets.push(`${col} = ?`);
        args.push(val);
      }
    };
    put('sSystemName', f.name);
    put('nType', f.type);
    put('sLocalPath', f.localPath);
    put('sRemotePath', f.remotePath);
    put('sRemoteUser', f.remoteUser);
    put('sRemotePwd', f.remotePwd);
    put('sRemoteDomain', f.remoteDomain);
    put('sIPAddress', f.ip);
    if (sets.length === 0) throw badRequest('nothing_to_update', '고칠 필드가 없다');
    sets.push('sLastUpdateTime = ?');
    args.push(stamp(), n);
    await pool.execute(`UPDATE center_repository SET ${sets.join(', ')} WHERE nID = ?`, args);
    res.json(view(await load(n)));
  }),
);

repositoryRoutes.delete(
  '/repositories/:id',
  requireRole('operator'),
  wrap(async (req, res) => {
    const n = id(req);
    await load(n);
    // 쓰고 있는 migration 이 있으면 막는다 — 지워 버리면 그 작업의 이미지가 어디
    // 있었는지 알 방법이 없어진다.
    const [used] = await pool.query<RowDataPacket[]>(
      `SELECT nID FROM migration WHERE nRepositoryID = ? AND sStatus IN ('preparing','running') LIMIT 1`,
      [n],
    );
    if (used.length > 0) {
      throw badRequest('repository_in_use', `migration ${used[0]!.nID} 이 쓰는 중이다`);
    }
    await pool.execute('DELETE FROM center_repository WHERE nID = ?', [n]);
    res.json({ id: n, deleted: true });
  }),
);

/**
 * 연결 검증 — **저장 전에** 붙는지 본다.
 *
 * 실제 마운트 시도는 아직 하지 않는다. 저장소에 붙는 주체는 VM 안의 agent 이고
 * rest-api 는 그 경로를 갖고 있지 않다. 지금은 **형식과 필수 항목만** 본다.
 */
repositoryRoutes.post(
  '/repositories/verify',
  requireRole('operator'),
  wrap(async (req, res) => {
    const f = fields(req.body, true);
    const problems: string[] = [];
    if (isRemote(f.type)) {
      if (!f.ip) problems.push('원격 저장소인데 ip 가 없다');
      if (!f.remotePath) problems.push('원격 저장소인데 remote_path 가 없다');
      if (isCifs(f.type) && !f.remoteUser) problems.push('cifs 인데 remote_user 가 없다');
    }
    if (f.type === NTYPE.LOCAL && !f.localPath) problems.push('local 인데 local_path 가 없다');
    res.json({
      ok: problems.length === 0,
      problems,
      // 실제 마운트를 못 해 봤다는 사실을 숨기지 않는다.
      note: '형식 검사만 했다. 실제 마운트는 VM 의 agent 가 backup 시작 때 한다',
    });
  }),
);

// --- 도우미 ------------------------------------------------------------------

function id(req: Request): number {
  const n = Number(req.params.id);
  if (!Number.isSafeInteger(n) || n <= 0) throw badRequest('invalid_field', 'id');
  return n;
}

async function load(n: number): Promise<RepoRow> {
  const [rows] = await pool.query<RepoRow[]>(
    `SELECT ${COLUMNS} FROM center_repository WHERE nID = ?`,
    [n],
  );
  const r = rows[0];
  if (!r) throw notFound('repository_not_found');
  return r;
}

const stamp = () => new Date().toISOString().slice(0, 19).replace('T', ' ');

/** 안 준 필드는 NULL 로. mysql2 는 바인드 값에 undefined 를 받지 않는다. */
const nz = <T>(v: T | undefined): T | null => (v === undefined ? null : v);

function fields(body: unknown, requireAll: boolean) {
  const b = requireObject(body, 'repository 본문');
  const typeName = requireString(b, 'type', { max: 16, optional: !requireAll });
  let type: number | undefined;
  if (typeName !== undefined) {
    if (!(typeName in TYPES)) {
      throw badRequest('invalid_field', `type 은 ${Object.keys(TYPES).join(' · ')} 중 하나여야 한다`);
    }
    type = TYPES[typeName];
  }
  return {
    name: requireString(b, 'system_name', { max: 256, optional: !requireAll }),
    type,
    localPath: requireString(b, 'local_path', { max: 128, optional: true }),
    remotePath: requireString(b, 'remote_path', { max: 128, optional: true }),
    remoteUser: requireString(b, 'remote_user', { max: 64, optional: true }),
    remotePwd: requireString(b, 'remote_password', { max: 64, optional: true }),
    remoteDomain: requireString(b, 'remote_domain', { max: 64, optional: true }),
    ip: requireString(b, 'ip', { max: 128, optional: true }),
  };
}
