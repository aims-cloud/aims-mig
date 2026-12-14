-- rest-api — 단계 어휘 통일 **3단계(좁히기)**: DEFAULT 를 바꾸고 옛 값을 제약에서 뺀다. 2026-10-15
--
-- migrate-applied-if: SELECT COUNT(*) = 0 FROM information_schema.check_constraints
--   WHERE constraint_schema = DATABASE() AND constraint_name = 'chk_target_phase'
--     AND check_clause LIKE '%preparing_vm%'
--
-- 최종 어휘:  **imaging · provisioning · converting · done**
--
-- ---------------------------------------------------------------------------
-- ★ 순서 필수 — 이 파일만은 되돌리기가 싸지 않다
-- ---------------------------------------------------------------------------
-- **rest-api 배포 뒤에만 돌린다.** 그 전에 돌리면 `'deploy'`·`'preparing_vm'` 을 쓰는
-- 코드의 INSERT 가 **CHECK 위반으로 즉시 실패**한다. 2026-10-14 에 `chk_target_phase` 로
-- 보고 10건이 그렇게 죽은 전례가 있다 — 그때는 벤더의 `backup_name`(`root`·`boot`·`efi`)이
-- 그대로 들어가서였고, 제약 위반이 UPDATE 를 깨뜨려 **같은 요청의 `nPercent` 까지 함께
-- 잃었다.** 제약을 좁히는 일은 그런 종류의 사고를 만든다.
--
-- `0019`(행 이전)와 이 파일을 **한 파일에 넣지 않은 이유**가 그것이다. `0019` 는 배포 뒤라면
-- 아무 때나 돌려도 되고 반대로 UPDATE 하면 되돌아간다. 이 파일은 **순서가 틀리면 쓰기가
-- 죽는다.** 「순서 자유」와 「순서 필수」를 한 파일에 섞으면 다음 사람이 반드시 틀린다.
--
-- 확인한 전제 (2026-10-15, 루트):
--   · rest-api 가 여섯 자리를 바꿔 배포했고 `'deploy'`·`'preparing_vm'` 을 쓰는 코드가 0건
--   · 돌고 있는 프로세스가 그 코드다 — `tsx watch` 가 재적재해 node 프로세스가 3분 46초짜리
--     (컨테이너는 28시간째지만 소스가 마운트돼 있어 프로세스만 다시 떴다. **컨테이너 가동
--     시간으로 배포를 판정하면 틀린다** — 이 환경에서 확인한 함정이다)
--   · `0019` 로 옛 값 행이 0개
--
-- ---------------------------------------------------------------------------
-- DEFAULT 를 바꾸는 방식 — `ALTER COLUMN … SET DEFAULT` 를 쓴다
-- ---------------------------------------------------------------------------
-- `MODIFY COLUMN` 으로 바꾸면 **타입과 COMMENT 를 다시 적어야 하고, 빠뜨리면 조용히
-- 사라진다.** `migration.sPhase` 의 COMMENT 는 「대표 단계 = target 중 가장 뒤처진 것」으로
-- 이 칼럼을 읽는 데 꼭 필요한 설명이다(백업과 프로비저닝이 **동시에** 돌아 단일 값이 될 수
-- 없다는 사실이 거기 들어 있다). 그래서 DEFAULT 만 건드리는 구문을 쓴다.
--
-- `migration.sPhase` 의 새 DEFAULT 는 `'imaging'` 이다. 옛 `'deploy'` 는 「요청은 받았고 첫
-- 명령을 아직 안 냈다」였는데 `service.ts` 가 INSERT 직후 같은 함수에서 `imaging` 으로
-- 올려 **1초도 머물지 않았고 실측으로 그 값인 행이 33건 중 0건**이었다. 지금은 rest-api 가
-- INSERT 에서 바로 `'imaging'` 을 넣으므로 DEFAULT 는 안전망일 뿐이다.
--
-- **`agent_install` 로 개명하는 안은 버렸다** — 그 시점에 에이전트는 **이미
-- 깔려 있다**. 등록되지 않은 VM 은 `source_vm_id` 검증을 통과하지 못해 요청 자체가 거절되므로
-- 설치는 이 행이 생기기 전에 끝난 일이다. 구조도의 「Deploy」는 **사람이 하는 준비 단계**를
-- 가리키는 다른 말이었고, 한 단어가 두 뜻으로 쓰이고 있던 것이다. 그 칸은 구조도에서 단계 띠
-- **밖**으로 옮겼다.
--
-- ---------------------------------------------------------------------------
-- `provisioning` 이 `sStatus` 와 글자가 겹치는 것은 알고 받아들인 것이다
-- ---------------------------------------------------------------------------
-- `chk_target_status` 에 **이미 `provisioning` 이 있다**. 그래서 같은 행에서
-- `sStatus='provisioning'` 과 `sPhase='provisioning'` 이 동시에 나온다. **뜻이 충돌하는
-- 것이 아니라 축이 다르다.**
--
--     sStatus   「살아 있나 / 어떻게 끝났나」   판정에 쓴다 (정지 가능 여부, 완주 기록 보호)
--     sPhase    「어디까지 갔나」              표시·집계에 쓴다 (화면의 단계 칸, 롤업)
--
-- 전수로 확인해 **두 축을 같은 집합으로 검증하는 코드가 없다**는 것을
-- 확인했다(2026-10-15). 그것을 알고 이 안을 골랐다.
--
-- **옛 이름은 코드가 계속 읽는다** — rest-api 의 `PHASE_ALIAS` 가 `preparing_vm`→
-- `provisioning`, `deploy`→`imaging` 으로 매핑한다. 이 제약이 **쓰기**를 막는 것이고
-- **읽기**는 옛 덤프·백업 복원 경로를 위해 남겨 둔 것이다. 그 별칭을 「이제 행이 없으니
-- 중복」으로 보고 지우면 안 된다.
-- ---------------------------------------------------------------------------

ALTER TABLE `migration`        ALTER COLUMN `sPhase` SET DEFAULT 'imaging';
ALTER TABLE `migration_target` ALTER COLUMN `sPhase` SET DEFAULT 'provisioning';

ALTER TABLE `migration`
  DROP CONSTRAINT `chk_migration_phase`,
  ADD CONSTRAINT `chk_migration_phase` CHECK (`sPhase` IN
    ('imaging', 'provisioning', 'converting', 'done'));

ALTER TABLE `migration_target`
  DROP CONSTRAINT `chk_target_phase`,
  ADD CONSTRAINT `chk_target_phase` CHECK (`sPhase` IN
    ('provisioning', 'converting', 'done'));
