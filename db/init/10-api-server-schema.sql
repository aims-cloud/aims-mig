-- --------------------------------------------------------
-- Host:                         192.168.0.90
-- Server version:               10.6.22-MariaDB-0ubuntu0.22.04.1-log - Ubuntu 22.04
-- Server OS:                    debian-linux-gnu
-- HeidiSQL Version:             11.3.0.6295
-- --------------------------------------------------------

/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET NAMES utf8 */;
/*!50503 SET NAMES utf8mb4 */;
/*!40014 SET @OLD_FOREIGN_KEY_CHECKS=@@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS=0 */;
/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;
/*!40111 SET @OLD_SQL_NOTES=@@SQL_NOTES, SQL_NOTES=0 */;


-- Dumping database structure for cloud_dr_manager
CREATE DATABASE IF NOT EXISTS `cloud_dr_manager` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci */;
USE `cloud_dr_manager`;

-- Dumping structure for table cloud_dr_manager.active_backup
CREATE TABLE IF NOT EXISTS `active_backup` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nProcessType` int(11) DEFAULT NULL COMMENT '작업 진행 단계',
  `sStep` varchar(64) DEFAULT NULL COMMENT '작업 단계',
  `nPercent` int(11) DEFAULT NULL COMMENT '작업 세부진행 퍼센트',
  `sProcessMsg` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(64) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(64) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(64) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nHistoryID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=411 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.active_os_replication
CREATE TABLE IF NOT EXISTS `active_os_replication` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nProcessType` int(11) DEFAULT NULL COMMENT '작업 진행 단계',
  `sStep` varchar(64) DEFAULT NULL COMMENT '작업 단계',
  `nPercent` int(11) DEFAULT NULL COMMENT '작업 세부진행 퍼센트',
  `sProcessMsg` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(64) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(64) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(64) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nHistoryID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB AUTO_INCREMENT=10 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.active_recovery
CREATE TABLE IF NOT EXISTS `active_recovery` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `sBackupName` varchar(128) DEFAULT NULL,
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nProcessType` int(11) DEFAULT NULL COMMENT '작업 진행 단계',
  `sStep` varchar(64) DEFAULT NULL COMMENT '작업 단계',
  `nPercent` int(11) DEFAULT NULL COMMENT '작업 세부진행 퍼센트',
  `sProcessMsg` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(64) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(64) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(64) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nTotalRecoverySize` bigint(20) DEFAULT NULL COMMENT '전체 복구 데이터',
  `nDataRecoverySize` bigint(20) DEFAULT NULL COMMENT '복구한 데이터',
  `nHistoryID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=1143 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.active_replication
CREATE TABLE IF NOT EXISTS `active_replication` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nProcessType` int(11) DEFAULT NULL COMMENT '작업 진행 단계',
  `sStep` varchar(64) DEFAULT NULL COMMENT '작업 단계',
  `nPercent` int(11) DEFAULT NULL COMMENT '작업 세부진행 퍼센트',
  `sProcessMsg` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(64) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(64) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(64) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nHistoryID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.backup_imageinfo
CREATE TABLE IF NOT EXISTS `backup_imageinfo` (
  `nID` int(11) NOT NULL,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `sSystemName` varchar(256) DEFAULT NULL,
  `sJobName` varchar(128) DEFAULT NULL,
  `sBackupName` varchar(256) DEFAULT NULL,
  `sRepositoryPath` varchar(128) DEFAULT NULL COMMENT '백업 이미지 저장된 저장소 경로',
  `nBackupType` int(11) DEFAULT NULL COMMENT '백업이미지 타입(300: Full, 301: Update, 302: Incremental, 303: Different)',
  `nDiskNum` int(11) DEFAULT NULL COMMENT '백업받은 이미지의 디스크번호',
  `nPartitionNum` int(11) DEFAULT NULL COMMENT '백업받은 이미지의 파티션번호',
  `nCompression` int(11) DEFAULT NULL COMMENT '압축레벨(0: 없음, 1:기본, 2:최대)',
  `nCompressionRate` int(11) DEFAULT NULL COMMENT '압축율(%)',
  `nBackupCount` int(11) DEFAULT NULL COMMENT '하위백업이미지 개수',
  `sBackupTime` varchar(30) DEFAULT NULL COMMENT '백업 받은 시간',
  `sDrive` varchar(50) DEFAULT NULL COMMENT '백업 받은 이미지의 드라이브레터',
  `sDevice` varchar(50) DEFAULT NULL COMMENT '백업 받은 이미지의 디바이스이름(리눅스전용)',
  `sImageSize` varchar(20) DEFAULT NULL COMMENT '백업 이미지 크기(단위:Byte)',
  `sDataSize` varchar(20) DEFAULT NULL COMMENT '백업 이미지 원본데이터 크기(단위:Byte)',
  `sComment` varchar(128) DEFAULT NULL COMMENT '백업 이미지 설명',
  `sOSVersion` varchar(128) DEFAULT NULL COMMENT '백업 이미지 받은 서버의 운영체제 버전',
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=6195 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.center_info
CREATE TABLE IF NOT EXISTS `center_info` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterInfo` int(11) DEFAULT NULL COMMENT '1: 보조센터 , 2: 단일주센터, 3: 슈퍼주센터',
  `sCenterName` varchar(128) NOT NULL COMMENT 'Center 이름',
  `sHostName` varchar(128) DEFAULT NULL COMMENT 'Center 호스트네임',
  `sCenterStatus` varchar(64) DEFAULT NULL COMMENT 'Center connect 상태',
  `sCenterVersion` varchar(64) DEFAULT NULL COMMENT 'Center 버전',
  `sOSVersion` varchar(128) DEFAULT NULL COMMENT '운영체제 버전',
  `sIPAddress` varchar(128) DEFAULT NULL COMMENT 'Center IP(public)',
  `sModel` varchar(64) NOT NULL COMMENT '모델명',
  `sPrivateIPAddress` varchar(128) DEFAULT NULL COMMENT 'Center IP(private)',
  `sOrganization` varchar(64) DEFAULT NULL COMMENT '기관',
  `sManufacturer` varchar(64) DEFAULT NULL COMMENT '제조사',
  `sSystemType` varchar(64) DEFAULT NULL COMMENT '시스템 타입',
  `sCPUName` varchar(64) DEFAULT NULL COMMENT 'CPU 이름',
  `sNumberOfProcessors` varchar(64) DEFAULT NULL COMMENT '프로세스수',
  `sTotalPhysicalMemory` varchar(64) DEFAULT NULL COMMENT '물리메모리',
  `sMachineID` varchar(512) DEFAULT NULL COMMENT 'OS고유 ID값',
  `sLastUpdateTime` varchar(20) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nMain` int(11) DEFAULT NULL COMMENT '메인 ZCM 센터(자기자신)',
  `sInstallID` varchar(128) DEFAULT NULL COMMENT '설치 시 생성되는 자동ID값(최초 1회 생성)',
  `sActivation` varchar(20) DEFAULT NULL COMMENT 'Activation 여부 확인(VM복제 등 했을 때 재사용 막기 위함, ok/fail로 표시)',
  `nAutoLicense` int(11) DEFAULT NULL,
  `sKernalVersion` varchar(50) DEFAULT NULL,
  `sInstallPath` varchar(512) DEFAULT NULL COMMENT '설치경로',
  `sLogPath` varchar(512) DEFAULT NULL,
  `sDescription` varchar(512) DEFAULT NULL,
  PRIMARY KEY (`nID`,`sCenterName`)
) ENGINE=InnoDB AUTO_INCREMENT=8 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.center_info_disk
CREATE TABLE IF NOT EXISTS `center_info_disk` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `nDiskType` int(11) DEFAULT NULL COMMENT '디스크 타입',
  `nDiskNum` int(11) DEFAULT NULL COMMENT '디스크 번호',
  `sDiskSize` varchar(64) DEFAULT NULL COMMENT '디스크 크기',
  `sDiskCaption` varchar(128) DEFAULT NULL COMMENT '디스크 모델 이름',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=397 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=COMPACT;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.center_info_network
CREATE TABLE IF NOT EXISTS `center_info_network` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `sNetworkName` varchar(128) DEFAULT NULL COMMENT 'NIC 이름',
  `sIPAddress` varchar(32) DEFAULT NULL COMMENT 'IP 주소',
  `sSubnet` varchar(32) DEFAULT NULL COMMENT '서브넷 마스크',
  `sGateway` varchar(32) DEFAULT NULL COMMENT '게이트웨이 주소',
  `sMacaddress` varchar(32) DEFAULT NULL COMMENT '맥 주소',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=190 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=COMPACT;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.center_info_partition
CREATE TABLE IF NOT EXISTS `center_info_partition` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `nDiskNum` int(11) DEFAULT NULL COMMENT '디스크 번호',
  `nPartitionNum` int(11) DEFAULT NULL COMMENT '파티션 번호',
  `nPartSize` bigint(20) DEFAULT NULL COMMENT '전체크기(단위:byte)',
  `nPartUsed` bigint(20) DEFAULT NULL COMMENT '사용크기(단위:byte)',
  `nPartFree` bigint(20) DEFAULT NULL COMMENT '남은크기(단위:byte)',
  `sLetter` varchar(64) DEFAULT NULL COMMENT '드라이브 레터',
  `sCaption` varchar(64) DEFAULT NULL COMMENT '드라이브 설명(윈도우전용)',
  `sDevice` varchar(64) DEFAULT NULL COMMENT '디바이스 이름(리눅스전용)',
  `sFileSystem` varchar(64) DEFAULT NULL,
  `sFlag` varchar(64) DEFAULT NULL,
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=397 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=COMPACT;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.center_repository
CREATE TABLE IF NOT EXISTS `center_repository` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `nOS` int(11) DEFAULT NULL COMMENT '	운영체제 종류(1: Windows, 2:Linux)',
  `nType` int(11) DEFAULT NULL COMMENT '저장소 타입(1: 자기자신, 20: Network(SMB), 21: Network(NFS))',
  `nUsedSize` double DEFAULT NULL COMMENT '	사용크기(단위:byte)',
  `nFreeSize` double DEFAULT NULL COMMENT '	남은크기(단위:byte)',
  `sLocalPath` varchar(128) DEFAULT NULL COMMENT '	로컬 경로',
  `sRemotePath` varchar(128) DEFAULT NULL COMMENT '원격 공유 이름',
  `sRemoteUser` varchar(64) DEFAULT NULL COMMENT '	원격 접속 계정',
  `sRemotePwd` varchar(64) DEFAULT NULL COMMENT '원격 접속 패스워드',
  `sRemoteDomain` varchar(64) DEFAULT NULL COMMENT '	원격 접속 도메인',
  `sIPAddress` varchar(128) DEFAULT NULL COMMENT '	저장소 IP 주소',
  `sZConverterIPAddress` varchar(32) DEFAULT NULL COMMENT '	ZConverter 연결IP',
  `nZConverterPort` int(11) DEFAULT NULL COMMENT '	ZConverter 연결포트',
  `sCloudConnectInfo` varchar(256) DEFAULT NULL COMMENT '	클라우드 저장정보',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '	마지막 업데이트 시간',
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=21 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.center_zos_repository
CREATE TABLE IF NOT EXISTS `center_zos_repository` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT 'interactive id값',
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `sSystemName` varchar(256) DEFAULT NULL,
  `nCloudKeyID` int(11) DEFAULT NULL,
  `sBucketName` varchar(128) DEFAULT NULL,
  `nCloudPlatform` int(11) DEFAULT NULL,
  `sCloudPlatform` varchar(128) DEFAULT NULL,
  `nObjectNumber` int(11) DEFAULT NULL,
  `sSize` varchar(64) DEFAULT NULL,
  `sCreatedTime` datetime DEFAULT NULL,
  `sUpdateTime` datetime DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=17 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.ci_sessions
CREATE TABLE IF NOT EXISTS `ci_sessions` (
  `id` varchar(128) NOT NULL,
  `ip_address` varchar(45) NOT NULL,
  `timestamp` int(10) unsigned NOT NULL DEFAULT 0,
  `data` blob NOT NULL,
  PRIMARY KEY (`id`),
  KEY `ci_sessions_timestamp` (`timestamp`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.cloud_auth_aws
CREATE TABLE IF NOT EXISTS `cloud_auth_aws` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nCloudType` varchar(50) DEFAULT '1',
  `sDisplayName` varchar(256) DEFAULT NULL,
  `sAWS_Accesskey` varchar(256) DEFAULT NULL,
  `sAWS_Secretkey` varchar(256) DEFAULT NULL,
  `sAWS_Region` varchar(256) DEFAULT NULL,
  `sAWS_DisplayRegion` varchar(50) DEFAULT NULL,
  `sUpdateDate` datetime DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.cloud_auth_gcp
CREATE TABLE IF NOT EXISTS `cloud_auth_gcp` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nCloudType` varchar(50) DEFAULT '2',
  `sDisplayName` varchar(256) DEFAULT NULL,
  `sGCP_Serviceaccount` varchar(256) DEFAULT NULL,
  `sGCP_Project` varchar(256) DEFAULT NULL,
  `sGCP_ServicekeyfileContents` text DEFAULT NULL COMMENT '암호화 상태로 저장',
  `sGCP_Region` varchar(256) DEFAULT NULL,
  `sGCP_Region_sub` varchar(256) DEFAULT NULL,
  `sGCP_DisplayRegion` varchar(256) DEFAULT NULL,
  `sUpdateDate` datetime DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.cloud_auth_oci
CREATE TABLE IF NOT EXISTS `cloud_auth_oci` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nCloudType` varchar(50) DEFAULT '2',
  `sDisplayName` varchar(256) DEFAULT NULL,
  `sOCI_Tenancy_ocid` varchar(256) DEFAULT NULL,
  `sOCI_User_ocid` varchar(256) DEFAULT NULL,
  `sOCI_Compartment_ocid` varchar(256) DEFAULT NULL,
  `sOCI_Fingerprint` varchar(256) DEFAULT NULL,
  `sOCI_Region` varchar(256) DEFAULT NULL,
  `sOCI_PemKeyFileContents` text DEFAULT NULL COMMENT '암호화 상태로 저장',
  `sUpdateDate` datetime DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.cloud_info_recovery
CREATE TABLE IF NOT EXISTS `cloud_info_recovery` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nCloudType` varchar(50) DEFAULT NULL COMMENT '1:AWS , 2:GCP',
  `sDisplayName` varchar(256) DEFAULT NULL,
  `sAWS_Accesskey` varchar(256) DEFAULT NULL,
  `sAWS_Secretkey` varchar(256) DEFAULT NULL,
  `sAWS_Region` varchar(256) DEFAULT NULL,
  `sAWS_DisplayRegion` varchar(50) DEFAULT NULL,
  `sGCP_Serviceaccount` varchar(256) DEFAULT NULL,
  `sGCP_Project` varchar(256) DEFAULT NULL,
  `sGCP_Servicekeyfile` varchar(256) DEFAULT NULL,
  `sGCP_Servicekeyfilepath` varchar(256) DEFAULT NULL,
  `sGCP_Region` varchar(256) DEFAULT NULL,
  `sGCP_Region_sub` varchar(256) DEFAULT NULL,
  `sGCP_DisplayRegion` varchar(256) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=6 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.cloud_info_zos
CREATE TABLE IF NOT EXISTS `cloud_info_zos` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `sDisplayName` varchar(256) DEFAULT NULL,
  `sCloudPlatform` varchar(256) DEFAULT NULL,
  `nCloudPlatform` int(11) DEFAULT NULL COMMENT '1:OCI, 2:NHN, 3:NCP, 4:AWS, 5:Azure, 6:MinIO',
  `sFileName` varchar(256) DEFAULT NULL,
  `sFilePath` varchar(512) DEFAULT NULL,
  `sCreateDate` datetime DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=4 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.history_backup
CREATE TABLE IF NOT EXISTS `history_backup` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nBackupType` int(11) DEFAULT NULL,
  `sDrive` varchar(128) DEFAULT NULL,
  `sRepositoryPath` varchar(128) DEFAULT NULL,
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(32) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=482 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.history_recovery
CREATE TABLE IF NOT EXISTS `history_recovery` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `sRecoverySystemName` varchar(128) DEFAULT NULL COMMENT '복구서버 이름',
  `sRecoverDrive` varchar(256) DEFAULT NULL COMMENT '복구드라이브',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(32) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=11301 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.history_replication
CREATE TABLE IF NOT EXISTS `history_replication` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `sSourcePath` varchar(256) DEFAULT NULL COMMENT '소스저장소 경로',
  `sTargetPath` varchar(256) DEFAULT NULL COMMENT '타겟저장소 경로',
  `nTargetRepositoryType` int(11) DEFAULT NULL COMMENT '타겟 저장소 타입(1: 로컬, 2:네트워크(SMB), 3:(NFS), 4:(ssh))',
  `nReplicationMode` int(11) DEFAULT NULL COMMENT '복제모드(1:full, 2:incremental)',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(32) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nTotalSize` bigint(20) DEFAULT NULL,
  `nReplicateSize` bigint(20) DEFAULT NULL,
  `nTotalCount` bigint(20) DEFAULT NULL,
  `nReplicateCount` bigint(20) DEFAULT NULL,
  `nReplicationType` int(11) DEFAULT NULL,
  `sReplicationTarget` varchar(128) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.history_replication_os
CREATE TABLE IF NOT EXISTS `history_replication_os` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업ID(job_os_replication의 id)',
  `nReplicationType` int(11) DEFAULT NULL COMMENT '복제 방식(1:upload, 2:download)',
  `sSourcePath` varchar(256) DEFAULT NULL COMMENT '소스저장소 경로',
  `sTargetPath` varchar(256) DEFAULT NULL COMMENT '타겟저장소 경로',
  `nZosRepositoryID` int(11) DEFAULT NULL COMMENT 'Object Storage 저장소 id',
  `nRepositoryID` int(11) DEFAULT NULL COMMENT '복제모드(1:full, 2:incremental)',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(32) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_backup
CREATE TABLE IF NOT EXISTS `job_backup` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nJobStatus` int(11) DEFAULT NULL COMMENT '작업 진행상태(1:실행중, 2:완료, 3:작업시작(서버), 4:작업실행대기(에이전트), 10:작업취소, 99:스케줄)',
  `nScheduleID` int(11) DEFAULT NULL COMMENT '작업 스케줄ID',
  `nScheduleID_advanced` int(11) DEFAULT NULL,
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(50) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(50) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(50) DEFAULT NULL COMMENT '진행 시간',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=670 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_backup_info
CREATE TABLE IF NOT EXISTS `job_backup_info` (
  `nID` int(11) unsigned DEFAULT NULL COMMENT '작업의 고유번호',
  `nUserID` int(11) unsigned DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) unsigned DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) unsigned DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(100) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(100) DEFAULT NULL COMMENT '작업 이름',
  `nBackupType` int(11) unsigned DEFAULT NULL COMMENT '백업타입(300:전체백업, 301:업데이트백업, 302:증가분백업, 303:변경분백업 , 400:스마트스케쥴)',
  `nRotation` int(11) unsigned DEFAULT NULL,
  `nCompression` int(11) unsigned DEFAULT 1 COMMENT '압축옵션(0:압축없음, 1:기본압축, 2:최대압축) --> 0 안함 1 압축',
  `nEncryption` int(11) unsigned DEFAULT 0 COMMENT '암호화 유무(0:암호화 안함, 1:암호화) --> 0 안함 1 암호화',
  `sDrive` varchar(50) DEFAULT NULL COMMENT '백업할 드라이브 레터(백업 대상, C:, / , /boot)',
  `sExcludeDir` varchar(256) DEFAULT NULL COMMENT '	제외할 디렉토리 정보(다중디렉토리일 경우 |로 구분)',
  `sBeforeScript` varchar(100) DEFAULT NULL COMMENT '백업 전 실행할 스크립트 경로',
  `sAfterScript` varchar(100) DEFAULT NULL COMMENT '백업 후 실행할 스크립트 경로',
  `nEmailEvent` int(11) unsigned DEFAULT 0 COMMENT '이메일 전송 유무(0:이메일 전송안함, 다른값은 이메일정보테이블의 nID값)',
  `sComment` varchar(100) DEFAULT NULL COMMENT '백업 설명',
  `nRepositoryID` int(11) unsigned DEFAULT NULL COMMENT '저장소 ID',
  `nRepositoryType` int(11) unsigned DEFAULT NULL COMMENT '저장소 연결 타입(0:로컬,1: SMB, 2:NFS, 3:네크워크(ZConverter)',
  `sRepositoryPath` varchar(100) DEFAULT NULL COMMENT '저장소 경로',
  `nReplicate` int(11) unsigned DEFAULT NULL COMMENT '백업이미지 자동복제 옵션(0:복제 안함, 1:이미지 생성 이후 자동복제)',
  `nReplicateRepositoryID` int(11) unsigned DEFAULT NULL COMMENT '복제할 Repository ID',
  `sReplicateRepositoryIP` varchar(20) DEFAULT NULL COMMENT '복제할 대상 IP',
  `nReplicateRepositoryPort` int(11) unsigned DEFAULT NULL COMMENT '복제할 대상 Port',
  `nAutoRecoveryJobID` int(11) unsigned DEFAULT NULL COMMENT '자동복구 ID(job_recovery :nJobStatus 2 )',
  `nNetworkLimit` bigint(20) unsigned DEFAULT 0 COMMENT '네트워크 제한(0: 제한없음)',
  `sOSVersion` varchar(50) DEFAULT NULL COMMENT '운영체재 버전',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) unsigned DEFAULT NULL,
  `idx` int(11) unsigned NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=387 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_interactive
CREATE TABLE IF NOT EXISTS `job_interactive` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `nJobStatus` int(11) DEFAULT NULL COMMENT '작업 진행상태(1:진행, 2:완료, 3:대기)',
  `nJobType` int(11) DEFAULT NULL COMMENT '작업 타입',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `sJobData` varchar(512) DEFAULT NULL COMMENT '작업데이터',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(512) DEFAULT NULL COMMENT '작업 세부 내용',
  `nJobResultID` int(11) DEFAULT NULL COMMENT '작업 결과 참고 테이블ID',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nRequestID` int(11) DEFAULT NULL COMMENT '해당 작업 참고값',
  `nServerID` int(11) DEFAULT NULL COMMENT '작업 대상 서버 nID',
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=12906 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_interactive_folder
CREATE TABLE IF NOT EXISTS `job_interactive_folder` (
  `nID` int(11) DEFAULT NULL,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `sSystemName` varchar(128) DEFAULT NULL,
  `sFolderName` varchar(256) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=18 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_os_replication
CREATE TABLE IF NOT EXISTS `job_os_replication` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nJobStatus` int(11) DEFAULT NULL COMMENT '작업 진행상태',
  `nScheduleID` int(11) DEFAULT NULL COMMENT '작업 스케줄ID',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(50) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB AUTO_INCREMENT=5 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_os_replication_info
CREATE TABLE IF NOT EXISTS `job_os_replication_info` (
  `nID` int(11) NOT NULL COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '복제 작업 이름',
  `nReplicationType` int(11) DEFAULT NULL COMMENT '복제 타입(1: upload, 2: download)',
  `nCloudKeyID` int(11) DEFAULT NULL COMMENT 'cloud_info_zos 키 ID',
  `nZosRepositoryID` int(11) DEFAULT NULL COMMENT 'zos 저장소 ID',
  `nSourceRepositoryID` int(11) DEFAULT NULL COMMENT '업로드할 zdm 저장소 ID',
  `sSourceRepositoryPath` varchar(64) DEFAULT NULL COMMENT '업로드할 zdm 저장소 경로',
  `sUploadFolderName` varchar(64) DEFAULT NULL COMMENT 'bucket 에 생성될 폴더명 혹은 기존에 존재하는 폴더명',
  `nUploadMode` int(11) DEFAULT NULL COMMENT '1. full, 2. incremental',
  `nUploadNewly` int(11) DEFAULT NULL COMMENT '1. 비활성화, 2. 새로생성된 파일만 업로드, ',
  `nUploadThreads` int(11) DEFAULT NULL COMMENT '업로드할때 사용할 쓰레드 개수',
  `nUploadNetworkLimit` int(11) DEFAULT NULL COMMENT '네트워크 제한속도 (Mb/s)',
  `sUploadFileFilter` varchar(512) DEFAULT NULL,
  `nDownloadRepositoryID` int(11) DEFAULT NULL COMMENT '다운로드할 zdm 저장소 ID',
  `sDownloadRepositoryPath` varchar(64) DEFAULT NULL COMMENT '다운로드할 zdm 저장소 경로',
  `nDownloadType` int(11) DEFAULT NULL COMMENT '1. bucket 전체 다운로드, 2. 특정폴더 다운로드',
  `sDownloadFolderName` varchar(64) DEFAULT NULL COMMENT '특정 폴더 다운로드할때 해당 폴더 다운로드 이름',
  `nDownloadMode` int(11) DEFAULT NULL COMMENT '1. full, 2. incremental',
  `nDownloadThreads` int(11) DEFAULT NULL COMMENT '다운로드할때 사용할 쓰레드 개수',
  `nDownloadNetworkLimit` int(11) DEFAULT NULL COMMENT '네트워크 제한속도 (Mb/s)',
  `sDownloadFileFilter` varchar(512) DEFAULT NULL,
  `nEmailEvent` int(11) unsigned DEFAULT 0 COMMENT '이메일 전송 유무(0:이메일 전송안함, 다른값은 이메일정보테이블의 nID값)',
  `sCommand` varchar(512) DEFAULT NULL COMMENT '명령어',
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_recovery
CREATE TABLE IF NOT EXISTS `job_recovery` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nJobStatus` int(11) DEFAULT NULL COMMENT '작업 진행상태',
  `nScheduleID` int(11) DEFAULT NULL COMMENT '작업 스케줄ID',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(50) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=594 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_recovery_info
CREATE TABLE IF NOT EXISTS `job_recovery_info` (
  `nID` int(11) NOT NULL COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nVSMCenterID` int(11) DEFAULT NULL COMMENT 'VSM 센터 ID',
  `sVSMSystemName` varchar(128) DEFAULT NULL COMMENT 'VSM 시스템 이름(DIRECT = 직접복구)',
  `sRecoverySystemName` varchar(128) DEFAULT NULL COMMENT '	복구할 클라우드 VM이름',
  `nCloudInfoID` int(11) DEFAULT NULL COMMENT 'VM생성에 필요한 Cloud 인증정보 ID(cloud_info id값)',
  `nRecoverySystemCreationID` int(11) DEFAULT NULL COMMENT 'VM(Instance) 생성 정보 ID',
  `nJobInfoID` int(11) DEFAULT NULL COMMENT '하위 복구 작업 정보 ID',
  `nRecoveryTotalCount` int(11) DEFAULT NULL COMMENT '전체 복구 개수',
  `nRecoveryCount` int(11) DEFAULT NULL COMMENT '현재 복구완료된 개수',
  `sScript` varchar(128) DEFAULT NULL COMMENT '복구 완료 후 실행할 스크립트',
  `sKernalVersion` varchar(128) DEFAULT NULL COMMENT '활성화된 커널 버전(리눅스전용)',
  `sUpdateKernel` varchar(20) DEFAULT NULL COMMENT '리눅스 커널 업데이트 유무(value: update)',
  `nEmailEvent` int(11) DEFAULT NULL COMMENT '이메일 전송 유무(0:이메일 전송안함, 다른값은 이메일정보테이블의 nID값)',
  `nAfterReboot` int(11) DEFAULT NULL COMMENT '복구후 시스템 작업 1 : 재부팅 , 2 : 종료 , 3 : 유지',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nCloud_Recovery_key` int(11) DEFAULT NULL,
  `nScriptRun` int(11) DEFAULT NULL COMMENT '1:복구 완료 후 재부팅 전, 2: 복구 완료 후 재부팅 후',
  `sCloudPlatform` varchar(128) DEFAULT NULL COMMENT '클라우드 플랫폼',
  `nNetworkSpeed` int(11) DEFAULT 0 COMMENT '네트워크 속도',
  `nCloudPlatform` int(11) DEFAULT NULL COMMENT '1: OCI, 2: NCP, 3:GCP, 4:AWS, 5:Azure, 6:VMware, 7:SCP',
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=143 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_recovery_info_detail
CREATE TABLE IF NOT EXISTS `job_recovery_info_detail` (
  `nID` int(11) DEFAULT NULL COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nRepositoryID` int(11) DEFAULT NULL COMMENT '저장소 ID',
  `nRepositoryType` int(11) DEFAULT NULL COMMENT '저장소 연결 타입(0:로컬,1: SMB, 2:NFS, 3:네크워크(ZConverter)',
  `sRepositoryPath` varchar(128) DEFAULT NULL COMMENT '저장소 경로',
  `sBackupName` varchar(128) DEFAULT NULL COMMENT '복구할 백업정책이름',
  `nLastBackupUse` int(128) DEFAULT NULL COMMENT '마지막 백업본을 이용한 복구유무 0:시점, 1:LAST',
  `sRecoveryBackupName` varchar(128) DEFAULT NULL COMMENT '실제 복구할 백업이름(마지막 백업본이 아닌경우 특정 백업이름, Backup.ZIA, Backup_0001.ZIA)',
  `sRecoveryDisk` varchar(128) DEFAULT NULL COMMENT '복구할 디스크 경로나 ID값(VSM복구전용)',
  `nRecoveryDiskSize` int(11) DEFAULT NULL COMMENT '복구할 디스크 크기(VSM복구전용, 신규디스크생성 시 사용)',
  `sPDDPath` varchar(128) DEFAULT NULL COMMENT 'PDD 경로',
  `sOSVersion` varchar(128) DEFAULT NULL COMMENT '운영체제 버전',
  `nOverwrite` int(11) DEFAULT NULL COMMENT '파티션 중복 복구 유무(리눅스 전용)',
  `sDrive` varchar(50) DEFAULT NULL COMMENT '파티션 , 드라이브',
  `nRecoveryMode` varchar(50) DEFAULT NULL COMMENT '1: full , 2 : incremental',
  `nDiskNum` int(11) DEFAULT NULL COMMENT '복구할 디스크번호(윈도우전용)',
  `nPartitionNum` int(11) DEFAULT NULL COMMENT '복구할 파티션번호(윈도우전용)',
  `sRecoveryDevice` varchar(128) DEFAULT NULL COMMENT '복구할 디바이스이름(리눅스전용, ex>/dev/xvda1)',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `sAdvance_Parameter` varchar(32) DEFAULT NULL COMMENT '--availability-zone nova2 --volume-type san',
  `nFlags` int(11) DEFAULT NULL,
  `sFileSystem` varchar(50) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=264 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_replication
CREATE TABLE IF NOT EXISTS `job_replication` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `nJobID` int(11) DEFAULT NULL COMMENT '작업 정보 ID',
  `nJobStatus` int(11) DEFAULT NULL COMMENT '작업 진행상태',
  `nScheduleID` int(11) DEFAULT NULL COMMENT '작업 스케줄ID',
  `sJobResult` varchar(32) DEFAULT NULL COMMENT '작업 결과',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `sStartTime` varchar(50) DEFAULT NULL COMMENT '시작 시간',
  `sEndTime` varchar(32) DEFAULT NULL COMMENT '종료 시간',
  `sElapsedTime` varchar(32) DEFAULT NULL COMMENT '진행 시간',
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.job_replication_info
CREATE TABLE IF NOT EXISTS `job_replication_info` (
  `nID` int(11) NOT NULL COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '복제 작업 이름',
  `nReplicationType` int(11) DEFAULT NULL COMMENT '복제 타입(1: 이미지파일 단위, 2: 저장소 단위)',
  `nSourceRepositoryID` int(11) DEFAULT NULL COMMENT '소스 저장소 ID',
  `nSourceRepositoryType` int(11) DEFAULT NULL COMMENT '소스 저장소 타입 (필요없음)',
  `sSourceRepositoryPath` varchar(128) DEFAULT NULL COMMENT '소스 저장소 경로',
  `nTargetRepositoryID` int(11) DEFAULT NULL COMMENT '타겟 저장소 ID',
  `nTargetRepositoryType` int(11) DEFAULT NULL COMMENT '타겟 저장소 타입(2:네트워크(SMB), 3:(NFS), 4:(ssh))',
  `sTargetRepositoryPath` varchar(128) DEFAULT NULL COMMENT '타겟 저장소 경로',
  `sTargetRepositoryIP` varchar(20) DEFAULT NULL COMMENT '타겟 저장소 IP',
  `nTargetRepositoryPort` int(128) DEFAULT NULL COMMENT '타겟 저장소 포트',
  `sBackupName` varchar(128) DEFAULT NULL COMMENT '백업 잡 이름',
  `sTransferBackupName` varchar(128) DEFAULT NULL COMMENT '전송할 실제백업이름(백업이름 or LAST)',
  `nReplicationMode` int(11) DEFAULT 1 COMMENT '복제모드(1:full, 2:incremental)',
  `nTransferType` int(11) DEFAULT NULL COMMENT '전송모드(1:단뱡향, 2:양방향)',
  `nCompression` int(11) DEFAULT 1 COMMENT '압축레벨(0:비활성, 1:활성)',
  `nNetworklimit` bigint(20) NOT NULL DEFAULT 0 COMMENT '네트워크 제한( 0:none or speed_size )',
  `nEncryption` int(11) DEFAULT 0 COMMENT '암호화 유무 (0: 비활성, 1:활성)',
  `nEmailEvent` int(11) DEFAULT 0 COMMENT '이메일 전송 유무(0:이메일 전송안함, 다른값은 이메일정보테이블의 nID값)',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.kafka_test
CREATE TABLE IF NOT EXISTS `kafka_test` (
  `nid` int(11) NOT NULL AUTO_INCREMENT,
  `sData` varchar(50) DEFAULT NULL,
  PRIMARY KEY (`nid`)
) ENGINE=InnoDB AUTO_INCREMENT=6 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_backup_compression
CREATE TABLE IF NOT EXISTS `log_backup_compression` (
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sJobName` varchar(128) NOT NULL COMMENT '작업 이름',
  `nCompressionRate` float DEFAULT NULL,
  PRIMARY KEY (`sJobName`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=COMPACT;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event
CREATE TABLE IF NOT EXISTS `log_event` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `nEventType` int(11) DEFAULT NULL COMMENT '0:info, 1:warning, 2:ok, 3:error',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 시간',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=13051 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event_backup
CREATE TABLE IF NOT EXISTS `log_event_backup` (
  `nID` int(11) DEFAULT NULL COMMENT '로그 번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `nEventType` int(11) DEFAULT NULL COMMENT '0:info, 1:warning, 2:ok, 3:error',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 시간',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=11330 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event_recovery
CREATE TABLE IF NOT EXISTS `log_event_recovery` (
  `nID` int(11) DEFAULT NULL COMMENT '로그 번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `nEventType` int(11) DEFAULT NULL COMMENT '0:info, 1:warning, 2:ok, 3:error',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 시간',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=319115 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event_replication
CREATE TABLE IF NOT EXISTS `log_event_replication` (
  `nID` int(11) DEFAULT NULL COMMENT '로그 번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `nEventType` int(11) DEFAULT NULL COMMENT '0:info, 1:warning, 2:ok, 3:error',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 시간',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event_replication_os
CREATE TABLE IF NOT EXISTS `log_event_replication_os` (
  `nID` int(11) DEFAULT NULL COMMENT '로그 번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `nEventType` int(11) DEFAULT NULL COMMENT '0:info, 1:warning, 2:ok, 3:error',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 시간',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sJobName` varchar(128) DEFAULT NULL COMMENT '작업 이름',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event_system
CREATE TABLE IF NOT EXISTS `log_event_system` (
  `nID` int(11) DEFAULT NULL COMMENT '로그 번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `nEventType` int(11) DEFAULT NULL COMMENT '0:info, 1:warning, 2:ok, 3:error',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 시간',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '작업 대상 서버',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '작업 세부 내용',
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=24074 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.log_event_vm
CREATE TABLE IF NOT EXISTS `log_event_vm` (
  `nID` int(11) DEFAULT NULL COMMENT '로그 번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `sJobType` varchar(128) DEFAULT NULL,
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '대상 서버',
  `sDescription` text DEFAULT NULL COMMENT '이벤트 세부 내용',
  `sEventTime` datetime DEFAULT NULL COMMENT '이벤트 발생 시간',
  `nLogLevel` int(11) DEFAULT 0 COMMENT '0: 일반 유저, 1: 관리자 ( 상세로그 까지 )',
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.schedule_info
CREATE TABLE IF NOT EXISTS `schedule_info` (
  `nID` int(11) DEFAULT NULL,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nScheduleType` int(11) DEFAULT NULL COMMENT '스케쥴 타입(0:한번, 1:매분, 2:매시, 3:매일, 4:매주, 5:매월(특정주), 6:매월(특정일)',
  `nStatus` int(11) DEFAULT NULL COMMENT '0: 비활성화, 1: 스케줄 활성화',
  `sYear` varchar(32) DEFAULT NULL COMMENT '한번 실행할 날짜(년)',
  `sMonth` varchar(32) DEFAULT NULL COMMENT '한번 실행할 날짜(월)',
  `sDay` varchar(32) DEFAULT NULL COMMENT '한번 실행할 날짜(일)',
  `nPeriodHour` int(11) DEFAULT NULL COMMENT '반복실행하는 시간 정보 중 시간',
  `nPeriodMinute` int(11) DEFAULT NULL COMMENT '반복실행하는 시간 정보 중 분',
  `sTime` varchar(32) DEFAULT NULL COMMENT '시작시간(hh:mm)',
  `sDayweek` varchar(128) DEFAULT NULL COMMENT '요일',
  `sWeek` varchar(128) DEFAULT NULL COMMENT '주( 첫번쨰주, 두번째주...)',
  `sDate` varchar(128) DEFAULT NULL COMMENT '일',
  `sMonths` varchar(128) DEFAULT NULL COMMENT '월',
  `sLastRunTime` datetime DEFAULT NULL COMMENT '마지막에 실행된 시간(2016-12-12 00:00)',
  `nOffset` int(11) DEFAULT NULL COMMENT '시차(hour, 한국기준)',
  `sJobName` varchar(128) DEFAULT NULL,
  `nRun` int(11) DEFAULT NULL,
  `nFlags` int(11) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=66 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.script_contents
CREATE TABLE IF NOT EXISTS `script_contents` (
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  `nCenterID` int(11) DEFAULT NULL,
  `sSystemName` varchar(128) DEFAULT NULL,
  `sFileName` varchar(128) DEFAULT NULL,
  `sLine` varchar(256) DEFAULT NULL,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=latin1 COLLATE=latin1_swedish_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.server_basic
CREATE TABLE IF NOT EXISTS `server_basic` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `sSystemNameDisplay` varchar(128) DEFAULT NULL COMMENT '	시스템 표기 이름',
  `nSystemMode` int(11) DEFAULT NULL COMMENT '시스템 등록 모드(1:source, 2:target, 3:recovery, 10:vsm)',
  `nCSMType` int(11) DEFAULT NULL COMMENT 'CSM서버 타입(0:Onpremise, 1:AWS, 2:Azure, 3:OpenStack, 4:CloudStack, 5:VMware, 6:HyperV, 7:KVM)',
  `sAgentVersion` varchar(64) DEFAULT NULL COMMENT '에이전트 버전',
  `nOS` int(11) DEFAULT NULL COMMENT '운영체제 종류',
  `sOSVersion` varchar(128) DEFAULT NULL COMMENT '운영체제 버전',
  `sIPAddress` varchar(64) DEFAULT NULL COMMENT 'IP주소(접속된 Public IP)',
  `sPrivateIPAddress` varchar(128) DEFAULT NULL COMMENT 'IP주소(서버내 모든IP, |로 구분)',
  `sModel` varchar(64) DEFAULT NULL COMMENT '하드웨어 모델',
  `sOrganization` varchar(64) DEFAULT NULL COMMENT '기관',
  `sManufacturer` varchar(64) DEFAULT NULL COMMENT '제조사',
  `sSystemType` varchar(64) DEFAULT NULL COMMENT '시스템 타입',
  `sCPUName` varchar(64) DEFAULT NULL COMMENT 'CPU 이름',
  `sNumberOfProcessors` varchar(64) DEFAULT NULL COMMENT '프로세스 수',
  `sTotalPhysicalMemory` varchar(64) DEFAULT NULL COMMENT '메모리 정보',
  `nNetworkID` int(11) DEFAULT NULL COMMENT '네트워크 정보 ID',
  `sKernelVersion` varchar(64) DEFAULT NULL COMMENT '커널 버전',
  `sStatus` varchar(32) DEFAULT NULL COMMENT '서버 연결상태',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `sOriginSystemName` varchar(256) DEFAULT NULL COMMENT '최초 System 이름 (복구전)',
  `nLicenseID` int(11) DEFAULT NULL COMMENT 'License ID',
  `sHostName` varchar(128) DEFAULT NULL COMMENT '호스트이름',
  `sAgentID` varchar(128) DEFAULT NULL COMMENT '에이전트ID',
  `sProductID` varchar(128) DEFAULT NULL COMMENT '하드웨어ID',
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=1229 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.server_disk
CREATE TABLE IF NOT EXISTS `server_disk` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `nDiskType` int(11) DEFAULT NULL COMMENT '디스크 타입(0:bios, 1:gpt)',
  `nDiskNum` int(11) DEFAULT NULL COMMENT '디스크 번호',
  `sDiskSize` varchar(64) DEFAULT NULL COMMENT '디스크 크기',
  `sDiskCaption` varchar(128) DEFAULT NULL COMMENT '디스크 모델 이름',
  `sDevice` varchar(128) DEFAULT NULL,
  `sProduct` varchar(128) DEFAULT NULL,
  `sVender` varchar(128) DEFAULT NULL,
  `sLastUpdateTime` datetime DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nServerID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=24529 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.server_network
CREATE TABLE IF NOT EXISTS `server_network` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `sNetworkName` varchar(128) DEFAULT NULL COMMENT 'NIC 이름',
  `sIPAddress` varchar(32) DEFAULT NULL COMMENT 'IP 주소',
  `sSubnet` varchar(32) DEFAULT NULL COMMENT '서브넷 마스크',
  `sGateway` varchar(32) DEFAULT NULL COMMENT '게이트웨이 주소',
  `sMacaddress` varchar(32) DEFAULT NULL COMMENT '맥 주소',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nServerID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=12549 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.server_partition
CREATE TABLE IF NOT EXISTS `server_partition` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(256) DEFAULT NULL COMMENT '시스템 이름',
  `nDiskNum` int(11) DEFAULT NULL COMMENT '디스크 번호',
  `nPartitionNum` int(11) DEFAULT NULL COMMENT '파티션 번호',
  `nPartSize` bigint(20) DEFAULT NULL COMMENT '전체크기(단위:byte)',
  `nPartUsed` bigint(20) DEFAULT NULL COMMENT '사용크기(단위:byte)',
  `nPartFree` bigint(20) DEFAULT NULL COMMENT '남은크기(단위:byte)',
  `sLetter` varchar(64) DEFAULT NULL COMMENT '드라이브 레터',
  `sCaption` varchar(64) DEFAULT NULL COMMENT '드라이브 설명(윈도우전용)',
  `sDevice` varchar(64) DEFAULT NULL COMMENT '디바이스 이름(리눅스전용)',
  `sFileSystem` varchar(64) DEFAULT NULL,
  `sFlag` varchar(64) DEFAULT NULL,
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  `nServerID` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=46681 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.server_repository
CREATE TABLE IF NOT EXISTS `server_repository` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) DEFAULT NULL COMMENT '작업 등록 유저',
  `nGroupID` int(11) DEFAULT NULL COMMENT '작업 등록 그룹',
  `nCenterID` int(11) DEFAULT NULL COMMENT '작업 센터 ID',
  `sSystemName` varchar(128) DEFAULT NULL COMMENT '시스템 이름',
  `nOS` int(11) DEFAULT NULL COMMENT '	운영체제 종류(1: Windows, 2:Linux, 3:cloud)',
  `nType` int(11) DEFAULT NULL COMMENT '	저장소 타입(1: 소스서버, 2:타겟서버, 10:VSM서버, 20: Network, 30: Cloud Storage, 99: 알수없음)',
  `nUsedSize` double DEFAULT NULL COMMENT '	사용크기(단위:byte)',
  `nFreeSize` double DEFAULT NULL COMMENT '	남은크기(단위:byte)',
  `sLocalPath` varchar(128) DEFAULT NULL COMMENT '	로컬 경로',
  `sRemotePath` varchar(128) DEFAULT NULL COMMENT '원격 공유 이름',
  `sRemoteUser` varchar(50) DEFAULT NULL COMMENT '	원격 접속 계정',
  `sRemotePwd` varchar(50) DEFAULT NULL COMMENT '원격 접속 패스워드',
  `sRemoteDomain` varchar(50) DEFAULT NULL COMMENT '	원격 접속 도메인',
  `sIPAddress` varchar(128) DEFAULT NULL COMMENT '	저장소 IP 주소',
  `sZConverterIPAddress` varchar(20) DEFAULT NULL COMMENT '	ZConverter 연결IP',
  `nZConverterPort` int(11) DEFAULT NULL COMMENT '	ZConverter 연결포트',
  `sCloudConnectInfo` varchar(254) DEFAULT NULL COMMENT '	클라우드 저장정보',
  `sLastUpdateTime` varchar(32) DEFAULT NULL COMMENT '	마지막 업데이트 시간',
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=142 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.temp_objectlist
CREATE TABLE IF NOT EXISTS `temp_objectlist` (
  `nID` int(11) DEFAULT NULL COMMENT 'interactive id값',
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `sBucketName` varchar(128) DEFAULT NULL,
  `sObjectName` varchar(256) DEFAULT NULL,
  `sSize` varchar(64) DEFAULT NULL,
  `sCreatedTime` varchar(50) DEFAULT NULL,
  `sModifyTime` varchar(50) DEFAULT NULL,
  `sStorageTier` varchar(50) DEFAULT NULL,
  `idx` int(11) NOT NULL AUTO_INCREMENT,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci ROW_FORMAT=DYNAMIC;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.user_email_notification
CREATE TABLE IF NOT EXISTS `user_email_notification` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `sDisplayName` varchar(50) DEFAULT NULL,
  `sMailserver` varchar(50) DEFAULT NULL,
  `nPort` int(11) DEFAULT NULL,
  `nSSL` int(11) DEFAULT NULL COMMENT 'SSL 사용유무',
  `sID` varchar(64) DEFAULT NULL,
  `sPassword` varchar(64) DEFAULT NULL,
  `sSendTo` varchar(64) DEFAULT NULL,
  `sSendFromList` varchar(256) DEFAULT NULL,
  `sSubject` varchar(50) DEFAULT NULL,
  `sFilter` varchar(50) DEFAULT NULL COMMENT '1:success, 2:warning, 3:failed',
  `nEmailType` int(11) DEFAULT NULL COMMENT '0 : smtp, 1 : anonymous',
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=latin1 COLLATE=latin1_swedish_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.user_info
CREATE TABLE IF NOT EXISTS `user_info` (
  `idx` int(11) unsigned NOT NULL AUTO_INCREMENT,
  `GroupID` int(11) unsigned NOT NULL DEFAULT 0,
  `email` varchar(128) NOT NULL,
  `password` varchar(128) DEFAULT NULL,
  `confirm_date` datetime DEFAULT NULL,
  `create_date` datetime DEFAULT NULL,
  `last_login_date` datetime DEFAULT NULL,
  `popup_block_duedate` datetime DEFAULT NULL,
  `migration_count` int(11) NOT NULL DEFAULT 0,
  `login_count` int(11) NOT NULL DEFAULT 0,
  `username` varchar(128) DEFAULT NULL,
  `email_notice` varchar(16) NOT NULL DEFAULT 'N',
  `log_period` tinyint(3) unsigned NOT NULL DEFAULT 1,
  `data_period` tinyint(3) unsigned NOT NULL DEFAULT 1,
  `company` varchar(128) DEFAULT NULL,
  `company_addr` varchar(128) DEFAULT NULL,
  `company_size` varchar(16) DEFAULT NULL,
  `organization` varchar(128) DEFAULT NULL,
  `phone` varchar(128) DEFAULT NULL,
  `position` varchar(128) DEFAULT NULL,
  `country` varchar(128) DEFAULT NULL,
  `timezone` varchar(128) DEFAULT NULL,
  `language` varchar(16) DEFAULT NULL,
  `login_failed_cnt` int(11) NOT NULL DEFAULT 0,
  `login_lock` int(11) DEFAULT 1 COMMENT '1 : unlock , 2 : lock',
  `guide_val` int(11) NOT NULL DEFAULT 0,
  `pw_data` varchar(50) DEFAULT NULL,
  PRIMARY KEY (`idx`)
) ENGINE=InnoDB AUTO_INCREMENT=120 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.user_permission
CREATE TABLE IF NOT EXISTS `user_permission` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) NOT NULL DEFAULT 0 COMMENT 'Permission 부여할 UserID',
  `nBackup` int(11) NOT NULL DEFAULT 0 COMMENT 'Backup (0 : 비활성화, 1:요청, 2:활성화)',
  `nDR` int(11) NOT NULL DEFAULT 0 COMMENT 'DR (0 : 비활성화, 1:요청, 2:활성화)',
  `nMigration` int(11) NOT NULL DEFAULT 0 COMMENT '마이그레이션 (0 : 비활성화, 1:요청, 2:활성화)',
  `nGuestMode` int(11) NOT NULL DEFAULT 1 COMMENT 'Only View',
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=115 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci COMMENT='User 권한 관리';

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.user_token
CREATE TABLE IF NOT EXISTS `user_token` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `sToken` text NOT NULL,
  `sMail` varchar(128) NOT NULL,
  `sIssue_Date` varchar(50) NOT NULL,
  `sLast_Use_Date` varchar(50) NOT NULL,
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB AUTO_INCREMENT=327 DEFAULT CHARSET=latin1 COLLATE=latin1_swedish_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.vm_create_info
CREATE TABLE IF NOT EXISTS `vm_create_info` (
  `nID` int(11) NOT NULL AUTO_INCREMENT COMMENT '작업의 고유번호',
  `nUserID` int(11) NOT NULL COMMENT '작업 등록 유저',
  `sSystemName` varchar(256) NOT NULL COMMENT '기준 시스템 이름',
  `sSystemFullName` text NOT NULL COMMENT '기준 시스템 이름 ( IP 까지 )',
  `sDirFullPath` text NOT NULL COMMENT '파일 저장 전체 경로',
  `sOS` varchar(256) NOT NULL COMMENT '운영체제 종류',
  `sNumberOfProcessors` varchar(64) NOT NULL COMMENT '프로세스(CPU) 수',
  `sTotalPhysicalMemory` varchar(64) NOT NULL COMMENT '메모리 사이즈(KB)',
  `sDirName` varchar(32) NOT NULL COMMENT '파일 저장 디렉토리 이름',
  `sRegistTime` varchar(32) NOT NULL COMMENT '최초 등록 시간',
  `sLastCreateTime` varchar(32) DEFAULT NULL COMMENT '마지막 생성 시간',
  `sLastDestroyTime` varchar(32) DEFAULT NULL COMMENT '마지막 삭제 시간',
  `sLastUpdateTime` varchar(32) NOT NULL COMMENT '마지막 업데이트 시간',
  `sPlatform` varchar(32) NOT NULL COMMENT 'VM 생성하는 플랫폼 이름',
  `nCreateCount` mediumint(8) unsigned NOT NULL COMMENT '생성 횟수',
  `nDestroyCount` mediumint(8) unsigned NOT NULL COMMENT '삭제 횟수',
  PRIMARY KEY (`nID`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.zcon_license
CREATE TABLE IF NOT EXISTS `zcon_license` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL COMMENT '유저 ID',
  `nGroupID` int(11) unsigned DEFAULT 0 COMMENT '그룹 ID',
  `nCenterID` int(11) unsigned DEFAULT 0 COMMENT 'ZCM ID',
  `nLicenseCopyNumber` int(11) DEFAULT NULL COMMENT '라이센스 카피 갯수',
  `nLicenseUseCopyNumber` int(11) DEFAULT NULL COMMENT '라이센스 사용중인 카피 갯수',
  `sLicenseKey` varchar(256) DEFAULT '0' COMMENT '라이센스 키',
  `sLicenseKeySecond` varchar(256) DEFAULT '0' COMMENT '바뀐 라이센스키',
  `sLicenseExpirationDate` varchar(36) DEFAULT 'unlimit' COMMENT '라이센스 만료날',
  `sLicenseCreateDate` varchar(36) DEFAULT '0' COMMENT '라이센스 생성날',
  `nLicenseCategory` int(11) DEFAULT 0 COMMENT '라이센스 종류',
  `sActivationKey` varchar(256) DEFAULT NULL COMMENT '라이센스 활성화키',
  `sLicenseName` varchar(128) DEFAULT NULL COMMENT '라이센스 이름',
  `sDescription` varchar(256) DEFAULT NULL COMMENT '라이센스 설명',
  `nLicenseReference` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=79 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

-- Dumping structure for table cloud_dr_manager.zcon_license_history
CREATE TABLE IF NOT EXISTS `zcon_license_history` (
  `nID` int(11) NOT NULL AUTO_INCREMENT,
  `nUserID` int(11) DEFAULT NULL,
  `nGroupID` int(11) DEFAULT NULL,
  `nCenterID` int(11) DEFAULT NULL,
  `nLicenseID` int(11) NOT NULL DEFAULT 0,
  `nLicenseType` int(11) NOT NULL DEFAULT 0 COMMENT '1: backup, 2:draas',
  `sSystemName` varchar(256) DEFAULT NULL,
  `sUpdateTime` datetime DEFAULT NULL,
  `nFlags` int(11) DEFAULT NULL,
  PRIMARY KEY (`nID`)
) ENGINE=InnoDB AUTO_INCREMENT=867 DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_general_ci;

-- Data exporting was unselected.

/*!40101 SET SQL_MODE=IFNULL(@OLD_SQL_MODE, '') */;
/*!40014 SET FOREIGN_KEY_CHECKS=IFNULL(@OLD_FOREIGN_KEY_CHECKS, 1) */;
/*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
/*!40111 SET SQL_NOTES=IFNULL(@OLD_SQL_NOTES, 1) */;
