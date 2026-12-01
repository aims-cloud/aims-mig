-- rest-api — 단계 어휘 통일 **1단계(넓히기)**: `preparing_vm` 과 `provisioning` 을 **둘 다** 받는다. 2026-10-15
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.check_constraints
--   WHERE constraint_schema = DATABASE() AND constraint_name = 'chk_target_phase'
--     AND check_clause LIKE '%provisioning%'
--
-- 방침(2026-10-15): 화면·문서·DB 의 단계 어휘를 넷으로 통일한다.
--
--     imaging · provisioning · converting · done
--
-- 바뀌는 값은 **하나**다 — `preparing_vm` → `provisioning`. 나머지 셋은 이미 그 이름이다.
-- 그리고 **`deploy` 를 뺀다**(아래 ②).
--
-- ---------------------------------------------------------------------------
-- 왜 이 파일이 "넓히기" 만 하는가 — **코드와 제약을 같은 순간에 바꿀 수 없다**
-- ---------------------------------------------------------------------------
-- `sPhase` 를 쓰는 주체는 rest-api 하나이고(`service.ts` · `recovery.ts` · `report/routes.ts`),
-- 그 코드는 컨테이너 재생성으로 바뀐다. 제약을 **바로 새 값만 받도록** 좁히면 그 사이에
-- 들어온 요청의 쓰기가 **CHECK 위반으로 실패**한다 — 2026-10-14 에 `chk_target_phase` 로
-- 10건이 그렇게 실패한 적이 있다.
--
-- 그래서 세 걸음으로 간다.
--
--   ① (이 파일)  제약을 넓혀 **옛 값과 새 값을 둘 다** 받는다 — 코드는 그대로여도 안전하다
--   ② rest-api   코드를 새 값으로 바꾼다 (배포 포함)
--   ③ 0019       남은 행을 옮기고 DEFAULT 를 바꾸고 제약을 **좁힌다**
--
-- **이 파일만 적용한 상태로 멈춰도 아무것도 깨지지 않는다.** 그것이 이 순서의 목적이다.
--
-- ---------------------------------------------------------------------------
-- ② `deploy` 는 뺀다 — 다만 이 단계에서는 아직 남겨 둔다
-- ---------------------------------------------------------------------------
-- `deploy` 는 `migration.sPhase` 의 DEFAULT 이고 뜻은 「요청은 받았고 첫 명령을 아직 안 냈다」
-- 다. `service.ts` 가 INSERT 직후 같은 함수에서 `imaging` 으로 올리므로 **1초도 머물지
-- 않는다 — 실측으로 그 값인 행이 한 건도 없다**(33건 중 0).
--
-- **`agent_install` 로 개명하는 안은 버렸다**: 그 시점에 에이전트는
-- **이미 깔려 있다**. 등록되지 않은 VM 은 `source_vm_id` 검증을 통과하지 못해 요청 자체가
-- 거절되므로, 설치는 이 행이 생기기 전에 끝난 일이다. 구조도의 「Deploy」는 **사람이 하는
-- 준비 단계**를 가리키는 다른 말이고, 한 단어가 두 뜻으로 쓰이고 있던 것이다.
--
-- ③ 에서 DEFAULT 를 `imaging` 으로 바꾸고 `deploy` 를 제약에서 뺀다. **지금 빼면 rest-api 의
-- INSERT 가 바로 실패하므로** 이 파일에서는 남긴다.
--
-- ---------------------------------------------------------------------------
-- status 와 phase 는 다른 축이다 — 글자가 겹치는 것은 알고 받아들인 것이다
-- ---------------------------------------------------------------------------
-- `migration_target.sStatus` 에 **이미 `provisioning` 이 있다**(pending · provisioning ·
-- provisioned · registered · recovering · rebooting · completed · failed). 그래서 이 변경 뒤에는
-- **같은 기계에서 `sStatus='provisioning'` 과 `sPhase='provisioning'` 이 동시에** 나온다.
--
-- **뜻이 충돌하는 것이 아니다 — 축이 다르다.**
--
--     sStatus   「살아 있나 / 어떻게 끝났나」   판정에 쓴다 (정지 가능 여부, 완주 기록 보호)
--     sPhase    「어디까지 갔나」              표시·집계에 쓴다 (화면의 단계 칸, 롤업)
--
-- `migration.sPhase` 는 한 술 더 떠 **집합을 하나로 줄인 값**이다 — 칼럼 COMMENT 가 적어 둔
-- 「대표 단계 = target 중 가장 뒤처진 것」이고, 백업과 프로비저닝이 **동시에** 돌기 때문에
-- 단일 값이 될 수 없어서 그렇게 정했다(`migrations.ts` 의 `PHASE_ORDER` 가 그 순서다).
--
-- 판단(2026-10-15): **글자가 겹쳐도 축이 다르다는 것을 문서에 적는 쪽**이 어휘를
-- 비트는 것보다 낫다. 화면에서는 「상태」와 「단계」 칸이 이미 따로 있다.
-- ---------------------------------------------------------------------------

ALTER TABLE `migration`
  DROP CONSTRAINT `chk_migration_phase`,
  ADD CONSTRAINT `chk_migration_phase` CHECK (`sPhase` IN
    ('deploy', 'imaging', 'preparing_vm', 'provisioning', 'converting', 'done'));

ALTER TABLE `migration_target`
  DROP CONSTRAINT `chk_target_phase`,
  ADD CONSTRAINT `chk_target_phase` CHECK (`sPhase` IN
    ('preparing_vm', 'provisioning', 'converting', 'done'));
