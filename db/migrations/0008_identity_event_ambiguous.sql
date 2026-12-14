-- rest-api — 등록 이력 판정에 `ambiguous` 추가 (cloud_dr_manager). 2026-09-28
--
-- migrate-applied-if: SELECT COUNT(*) FROM information_schema.CHECK_CONSTRAINTS
--   WHERE CONSTRAINT_SCHEMA = DATABASE()
--     AND CONSTRAINT_NAME = 'chk_vm_identity_event_verdict'
--     AND CHECK_CLAUSE LIKE '%ambiguous%'
--
-- (위 주석은 scripts/first_run.sh 의 migrate 단계가 읽는 판정식이다. 이 파일은 표를 만들지
--  않아 "첫 CREATE TABLE" 로는 적용 여부를 알 수 없으므로 자기 판정을 들고 있다.)
--
-- 왜 필요한가 — 무인증 등록이 들어오면서 **신원값 역조회**가
-- 생겼다. 토큰이 없으면 어느 VM 인지 신원값으로 찾아야 하는데, 그 역조회가 **후보를 둘 이상
-- 찾는 경우**가 있다. 그때의 판정이 `ambiguous` 다. 0002 의 CHECK 목록에는 없어서
-- INSERT 가 터졌다 — 탐지는 정상인데 기록만 실패했다.
--
-- 왜 조용히 한쪽을 고르지 않는가: 그것이 2026-09-22 사고의 모양이다. 서로 다른 VM 이 한
-- vm_id 로 합쳐지면 먼저 long-poll 한 쪽이 남의 명령을 가져가 ack 하고, 화면에는 정상으로
-- 보인다. **갈렸으면 거절하고 사람이 보게 한다.**
--
-- 그리고 이 규칙이 역조회에 2등급 값(`product_uuid`)을 쓸 수 있게 해 준다. 질문이 다르기
-- 때문이다 — 비교는 "같은 기계인가?"(값이 같다고 같은 기계라 할 수 없다), 역조회는 "이 값을
-- 가진 VM 이 하나뿐인가?"(둘 이상이면 거절하므로 안전).
--
-- 이 행의 `sVMID` 는 **실재하는 vm_id 가 아니다.** 역조회가 갈린 시점에는 vm_id 를 정하지도
-- 못했으므로 `ambiguous:<후보들>` 형태의 표식이 들어간다(128자에서 자름). `vm_identity` 로
-- FK 를 걸지 않은 것이 여기서도 맞았다 — 걸었으면 이 기록 자체가 불가능하다.
--
-- 되돌리기 (`ambiguous` 행이 남아 있으면 실패한다 — 먼저 지우거나 그대로 두어야 한다):
--   ALTER TABLE `vm_identity_event` DROP CONSTRAINT `chk_vm_identity_event_verdict`;
--   ALTER TABLE `vm_identity_event` ADD CONSTRAINT `chk_vm_identity_event_verdict`
--     CHECK (`sVerdict` IN ('first_seen','same','restored','disk_clone','token_reuse',
--                           'weak_conflict','inconclusive'));
-- ---------------------------------------------------------------------------

ALTER TABLE `vm_identity_event`
  DROP CONSTRAINT `chk_vm_identity_event_verdict`;

ALTER TABLE `vm_identity_event`
  ADD CONSTRAINT `chk_vm_identity_event_verdict` CHECK (`sVerdict` IN
    ('first_seen','same','restored','disk_clone','token_reuse','weak_conflict',
     'inconclusive','ambiguous'));
