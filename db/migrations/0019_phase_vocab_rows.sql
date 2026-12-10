-- rest-api — 단계 어휘 통일 **2단계(행 이전)**: 남은 옛 값을 새 이름으로 옮긴다. 2026-10-15
--
-- migrate-applied-if: SELECT COUNT(*) = 0 FROM migration_target WHERE sPhase = 'preparing_vm'
--
-- **rest-api 배포 뒤에 돌린다.** 그 전에 돌리면 조회 값이 조용히 틀려진다 — `migrations.ts`
-- 의 롤업이 **모르는 값은 건너뛰고, 아무것도 못 알아보면 `done`** 으로 답하기 때문이다.
-- 배포 전에는 `PHASE_ORDER` 에 `provisioning` 이 없으므로, 먼저 옮기면 아래 7건이
-- `phase_rollup: done` 으로 나간다(오류도 로그도 없이).
--
-- **실측(2026-10-15, 루트): 옮길 행은 7개이고 전부 같은 모양이다.**
--
--     migration 59 stopped · 60 failed · 63 stopped · 64 stopped · 65 failed · 66 failed · 67 failed
--     일곱 건 모두 대상이 하나, 그 하나의 sPhase 가 'preparing_vm' 뿐
--
-- 그래서 그 7건이 정확히 「아무것도 못 알아보는」 경우에 해당했다. rest-api 가 배포한
-- 안전장치 둘(`PHASE_ALIAS` 로 옛 이름 읽기 + 하나도 못 알아보면 `m.sPhase` 로 떨어뜨리기)
-- 로 **행이 옛 값인 채로도 조회가 맞는 상태**가 됐고(그쪽 실기동 확인: migration 59 의
-- `phase_rollup` 이 `provisioning`), 이 파일은 그 위에서 돈다.
--
-- **이 파일은 되돌릴 수 있다** — 반대로 UPDATE 하면 된다. 아래 `0020` 과 달리 제약을
-- 건드리지 않으므로 순서 제약이 없다(배포 뒤라는 한 가지만 지키면 된다).
--
-- `migration.sPhase` 의 `'deploy'` 도 함께 치운다. **실측으로 0행**이지만(33건 중 0),
-- `0020` 이 그 값을 제약에서 빼므로 **남아 있으면 그때 ALTER 가 실패한다** — 없는 것을
-- 확인하고 지나가는 것이 아니라, 있어도 통과하도록 적어 둔다.

UPDATE `migration_target` SET `sPhase` = 'provisioning' WHERE `sPhase` = 'preparing_vm';
UPDATE `migration`        SET `sPhase` = 'imaging'      WHERE `sPhase` = 'deploy';
