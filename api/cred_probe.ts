import * as creds from '/app/src/openstack/credentials.js';
import * as client from '/app/src/openstack/client.js';

const list = await creds.listSyncable();
const mine = list.find((x) => x.displayName === 'zzprobe-cred');
console.log('  listSyncable 에 잡힘:', !!mine, '| 동기화 대상 총', list.length, '건');
if (!mine) process.exit(0);
console.log('  authType:', mine.authType, '| username:', mine.username, '| insecure:', mine.insecure);
console.log('  복호화 == 원문:', mine.password === 'zzPROBE-secret-1234');
console.log('  projectId:', mine.projectId, '| region:', mine.region);

// 실제 현장 Keystone 에 붙여 본다 — 가짜 자격증명이라 401 이 나와야 정상(경로가 다 이어졌다는 뜻)
try {
  await client.authenticate(mine);
  console.log('  실접속 → 인증 성공?! (가짜인데)');
} catch (e) {
  const m = (e as Error).message;
  console.log('  실접속 →', /HTTP 401/.test(m) ? 'TLS·요청 전부 통과, 인증만 실패 ✔ 경로 완성'
    : m.slice(0, 120));
}
