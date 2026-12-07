-- --------------------------------------------------------
-- 프로비저닝 관련 테이블 — `cloud_dr_manager` 에 덧붙인다
--
-- **왜 10-api-server-schema.sql 에 넣지 않았나**
-- 그 파일은 운영 호스트에서 뜬 mysqldump 다. 제품 쪽에서 다시 덤프하면 거기에 끼워 넣은
-- 것은 전부 사라진다. 이 파일은 우리가 손으로 관리하는 몫이고, 10 번 다음 20 번 앞에
-- 실행되어 같은 DB 에 테이블만 추가한다.
--
-- 담는 것
--   cloud_auth_openstack      OpenStack 접속 자격증명 (기존 cloud_auth_* 와 같은 자리)
--   cloud_inventory_openstack image/flavor/network UUID 캐시 (하루 1회 동기화)
--   vm_prov_run               tofu-prov 컨테이너 실행 1건 = /state/result.json
--   vm_prov_resource          그 실행이 만든 자원 = /state/resources.json
--
-- 컬럼 이름은 기존 스키마 관례를 따른다: n=정수, s=문자열, PK 는 nID AUTO_INCREMENT.
-- 시각 컬럼은 전부 **DATETIME(3) · UTC** 다. api/src/db.ts 가 커넥션마다 time_zone 을 +00:00 으로
-- 고정하고 UTC_TIMESTAMP(3) 을 쓰기 때문이다. 초 단위(DATETIME)로 두면 밀리초 값을 넣을 때
-- 반올림되어, "방금 넣은 행" 과 "그 직전 시각" 의 대소 비교가 뒤집힌다 — 인벤토리 동기화에서
-- 방금 확인한 항목이 통째로 은퇴하는 형태로 나타난다(2026-09-22 실측).
-- --------------------------------------------------------

USE `cloud_dr_manager`;

-- --------------------------------------------------------
-- OpenStack 자격증명
--
-- 기본은 application credential 이다(만료가 있고 프로젝트·역할이 묶여 있어, 유출돼도
-- 피해가 한정된다). 현장 Keystone 이 그것을 발급하지 못하는 것으로 밝혀지면
-- sOS_AuthType 을 바꾸고 비밀번호 컬럼을 추가하게 된다 — 그래서 인증 방식을 값으로
-- 들고 있다. 그 전까지 비밀번호 컬럼은 만들지 않는다.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS `cloud_auth_openstack` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nCloudType` varchar(50) DEFAULT '3' COMMENT 'server_basic.nCSMType 과 같은 체계 (3:OpenStack)',
  `sDisplayName` varchar(256) DEFAULT NULL,
  `sOS_AuthURL` varchar(512) DEFAULT NULL COMMENT 'OS_AUTH_URL (Keystone v3)',
  `sOS_AuthType` varchar(64) DEFAULT 'v3applicationcredential' COMMENT 'OS_AUTH_TYPE. 현재 이 값만 지원',
  `sOS_AppCredentialID` varchar(256) DEFAULT NULL COMMENT 'OS_APPLICATION_CREDENTIAL_ID',
  `sOS_AppCredentialSecret` text DEFAULT NULL COMMENT 'OS_APPLICATION_CREDENTIAL_SECRET, 암호화 상태로 저장',
  -- v3password 용. 2026-09-22 현장 자격증명이 사용자 이름·비밀번호뿐인 것으로 확인돼 추가했다
  -- (0005_openstack_password_auth.sql 이 기존 DB 에 같은 칼럼을 넣는다).
  -- 비밀번호는 만료되지 않고 그 사용자의 모든 역할을 갖는다 — 그래서 sOS_AuthType 을
  -- 명시적으로 v3password 로 바꿔야만 쓰인다. 기본값은 여전히 application credential 이다.
  `sOS_Username` varchar(256) DEFAULT NULL COMMENT 'OS_USERNAME. sOS_AuthType=v3password 일 때만',
  `sOS_Password` text DEFAULT NULL COMMENT 'OS_PASSWORD, 암호화 상태로 저장. 만료가 없다',
  `sOS_ProjectID` varchar(256) DEFAULT NULL COMMENT 'OS_PROJECT_ID. 이름보다 모호하지 않다',
  `sOS_ProjectName` varchar(256) DEFAULT NULL COMMENT 'OS_PROJECT_NAME. 도메인 안에서만 유일하다',
  `sOS_UserDomainName` varchar(256) DEFAULT NULL COMMENT 'OS_USER_DOMAIN_NAME. 틀리면 동명이인으로 인증된다',
  `sOS_ProjectDomainName` varchar(256) DEFAULT NULL COMMENT 'OS_PROJECT_DOMAIN_NAME',
  `sOS_ProjectDomainID` varchar(256) DEFAULT NULL COMMENT 'OS_PROJECT_DOMAIN_ID. 현장 openrc 는 이쪽',
  `sOS_Region` varchar(256) DEFAULT NULL COMMENT 'OS_REGION_NAME',
  `sOS_Interface` varchar(16) DEFAULT NULL COMMENT 'OS_INTERFACE: public|internal|admin. 관리 VM 이 OpenStack 내부에 있으면 internal',
  `sOS_CACert` text DEFAULT NULL COMMENT 'PEM 본문. rest-api 가 파일로 써서 컨테이너에 :ro 로 물린다',
  `nOS_Insecure` tinyint(1) DEFAULT 0 COMMENT 'OS_INSECURE',
  `sOS_ExpiresAt` datetime(3) DEFAULT NULL COMMENT 'application credential 만료. 지나면 프로비저닝이 전부 실패한다',
  `sOS_EndpointOverrides` text DEFAULT NULL COMMENT 'JSON {service: url}. 카탈로그 주소가 안 닿을 때만. 보통 NULL',
  `sOS_FloatingIPPool` varchar(256) DEFAULT NULL COMMENT '이 사이트의 기본 외부 네트워크 이름 (선택)',
  `nOS_BootVolumePrecreate` tinyint(1) DEFAULT 0 COMMENT '이 사이트 기본: 부팅 볼륨을 Cinder 에서 먼저 만들지',
  `sUpdateDate` datetime(3) DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- --------------------------------------------------------
-- OpenStack 인벤토리 캐시
--
-- 왜 있나: 프로비저닝 템플릿은 image/flavor/network 를 **UUID 로만** 받는다. tofu 안에서
-- 이름으로 조회(data source)하지 않는 이유는, `tofu destroy` 가 삭제 전 refresh 때 그
-- 조회를 같이 돌려서 이미지가 은퇴하면 VM 을 지우지도 못하기 때문이다. 그래서 조회를
-- rest-api 로 뺐고, 그 결과를 여기에 둔다.
--
-- 채우는 방법 (2단)
--   1. 하루 1회 전체 동기화 — 사용자 화면이 보여 줄 목록
--   2. 프로비저닝 직전에 쓸 UUID 하나만 재확인 — 없으면 즉시 재동기화, 그래도 없으면
--      컨테이너를 띄우기 전에 분명한 에러로 끝낸다
--   2 번이 없으면 "어제 캐시한 이미지가 삭제됨" 이 apply 실패로만 나타나 원인을 못 찾는다.
--
-- 사라진 항목은 **행을 지우지 않고** nAvailable=0 으로 둔다. 그 UUID 로 만들어진 기존 VM 의
-- 이력이 무엇을 가리켰는지 남아야 한다.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS `cloud_inventory_openstack` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nCloudAuthID` int(11) NOT NULL COMMENT 'cloud_auth_openstack.nID',
  `sKind` varchar(32) NOT NULL COMMENT 'image|flavor|network|security_group|volume_type|availability_zone|floating_ip_pool',
  `sUUID` varchar(128) NOT NULL COMMENT 'availability_zone·floating_ip_pool 은 이름이 곧 식별자',
  `sName` varchar(256) DEFAULT NULL,
  `sAttributes` text DEFAULT NULL COMMENT 'JSON. flavor 면 vcpus/ram/disk, image 면 size/os_type/min_disk 등',
  `nAvailable` tinyint(1) DEFAULT 1 COMMENT '0 = 마지막 동기화에서 보이지 않음(은퇴). 행은 남긴다',
  `sSyncedAt` datetime(3) NOT NULL COMMENT '마지막으로 확인된 시각',
  PRIMARY KEY (`nID`) USING BTREE,
  UNIQUE KEY `uk_auth_kind_uuid` (`nCloudAuthID`, `sKind`, `sUUID`),
  KEY `idx_auth_kind_available` (`nCloudAuthID`, `sKind`, `nAvailable`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- --------------------------------------------------------
-- tofu-prov 컨테이너 실행 1건
--
-- /state/result.json 이 담는 것을 그대로 받는다. /state 디렉토리는 **VM 1대당 하나**이고
-- create/update/destroy 가 같은 디렉토리를 다시 쓰므로, sStateDir 이 VM 을 가리키는 키다.
--
-- sStatus='orphan' : 컨테이너가 result.json 을 남기지 못하고 죽었는데 resources.json 에
--                    pending 이 있는 상태. 자원이 남아 있을 수 있으니 destroy 를 돌려야 한다.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS `vm_prov_run` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '컨테이너 실행 1건',
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nCloudAuthID` int(11) DEFAULT NULL COMMENT 'cloud_auth_openstack.nID',
  `nServerID` int(11) DEFAULT NULL COMMENT 'server_basic.nID — 미배선: 채우는 코드 없음(실측 0행), 읽는 코드도 없음',
  `nVMCreateInfoID` int(11) DEFAULT NULL COMMENT 'vm_create_info.nID — 미배선: 채우는 코드 없음(실측 0행)',
  `sRequestID` varchar(64) NOT NULL COMMENT 'MIG_REQUEST',
  `nSeq` int(11) NOT NULL COMMENT 'MIG_SEQ',
  `sOp` varchar(16) NOT NULL COMMENT 'create|destroy|update',
  `sInitiatedBy` varchar(16) DEFAULT NULL COMMENT '이 실행을 띄운 주체 (user: stop(cleanup)·DELETE /migrations/:id, reaper: 고아 자원 보상). 채우는 쪽 provrecord.ts',
  `sTarget` varchar(32) NOT NULL COMMENT 'MIG_CLOUD_TYPE',
  `sContainer` varchar(64) DEFAULT NULL COMMENT 'prov-<request 8>-<seq 2>',
  `sStateDir` varchar(512) NOT NULL COMMENT '호스트의 /state 경로. VM 1대당 하나',
  `sSpecJSON` text DEFAULT NULL COMMENT 'rest-api 가 쓴 spec.json 사본 — 무엇을 요청했는지',
  `sStatus` varchar(16) NOT NULL COMMENT 'queued|running|ok|error|orphan',
  `nExitCode` int(11) DEFAULT NULL COMMENT '0 성공 / 2 요청 잘못 / 3 교체 거부 / 4 잠김 / 5 tofu 실패 / 6 클라우드 API',
  `sErrorCode` varchar(64) DEFAULT NULL COMMENT 'result.json error.code',
  `sErrorDetail` text DEFAULT NULL COMMENT '마스킹된 detail',
  `nRetryable` tinyint(1) DEFAULT NULL COMMENT '그대로 다시 돌려도 되는 실패인지',
  `sResultJSON` text DEFAULT NULL COMMENT 'result.json 원문 (비밀 없음)',
  `sVMID` varchar(128) DEFAULT NULL COMMENT 'OpenStack 인스턴스 UUID',
  `sAccessIP` varchar(64) DEFAULT NULL,
  `sFloatingIP` varchar(64) DEFAULT NULL,
  `sStartedAt` datetime(3) DEFAULT NULL,
  `sFinishedAt` datetime(3) DEFAULT NULL,
  `sRegistTime` datetime(3) NOT NULL,
  PRIMARY KEY (`nID`) USING BTREE,
  KEY `idx_request_seq` (`sRequestID`, `nSeq`),
  KEY `idx_state_dir` (`sStateDir`(255)),
  KEY `idx_status` (`sStatus`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- --------------------------------------------------------
-- 그 실행이 만든 자원
--
-- /state/resources.json 은 실행마다 덮어써지므로 이력은 여기가 갖는다. VM 말고도 부팅
-- 볼륨·Floating IP 가 들어온다 — 이 행이 없으면 실패한 실행이 남긴 볼륨을 아무도 식별하지
-- 못해 계속 비용이 나간다.
--
-- sStatus='pending' 은 apply **전에** 먼저 기록된 표식이다. 컨테이너가 중간에 죽어도
-- rest-api 가 "이 /state 에 자원이 있을 수 있다" 를 알 수 있게 한다.
-- 같은 자원은 실행이 바뀌어도 한 행으로 유지한다(UNIQUE).
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS `vm_prov_resource` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nRunID` int(11) NOT NULL COMMENT 'vm_prov_run.nID. 이 행을 마지막으로 갱신한 실행',
  `sStateDir` varchar(512) NOT NULL COMMENT 'VM 키. vm_prov_run.sStateDir 과 같다',
  `sProvider` varchar(32) NOT NULL,
  `sResourceType` varchar(64) NOT NULL COMMENT 'tofu_state | openstack_compute_instance_v2 | openstack_blockstorage_volume_v3 | openstack_networking_floatingip_v2',
  `sAddress` varchar(128) DEFAULT NULL COMMENT 'tofu 주소. 예: openstack_networking_floatingip_v2.vm[0]',
  `sResourceID` varchar(512) NOT NULL,
  `sStatus` varchar(16) NOT NULL COMMENT 'pending|active|destroyed|destroy_failed',
  `sAttributes` text DEFAULT NULL COMMENT 'JSON',
  `sUpdatedAt` datetime(3) NOT NULL,
  PRIMARY KEY (`nID`) USING BTREE,
  UNIQUE KEY `uk_state_resource` (`sStateDir`(255), `sResourceType`, `sResourceID`(255)),
  KEY `idx_run` (`nRunID`),
  KEY `idx_status` (`sStatus`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;
