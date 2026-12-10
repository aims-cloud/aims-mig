-- MQ server schema (2026-09-18 설계 변경, RESTRUCTURE_PLAN_2026-09-21 §0, §1.3, §3).
--
-- Applied by mig_mq_server/migrations/migrate.py to the database named in the
-- configuration. No USE statement on purpose.
--
-- What is left of the MQ server is **one command queue**. Everything that used
-- to live here - jobs, stages, agents, modules, attachments, OpenTofu state,
-- job events - is owned by rest-api now. This file replaces the former
-- 0001_v2_schema.sql / 0002_provisioning.sql, which are deleted: the database
-- name changes with the redesign, so there is no in-place upgrade path.
--
-- Fresh install only: tables are created with plain CREATE TABLE (no IF NOT
-- EXISTS) so applying this to a database that still holds tables with the same
-- names fails loudly instead of silently keeping the old definitions.
--
-- Conventions (carried over unchanged): nID BIGINT PK, s=string, n=integer,
-- b=TINYINT(1), dt=time, t=TEXT/JSON. InnoDB, utf8mb4. All dt* columns are UTC
-- (DATETIME(3); the application pool sets time_zone='+00:00').
-- Identifiers, hashes and opaque ids use ascii_bin (case-sensitive, byte
-- comparison). Every column that references vm_command.sVMID must keep the
-- identical type/charset/collation.
-- Status CHECK constraints must stay in sync with mig_mq_server/core/states.py.
-- Foreign keys use ON UPDATE RESTRICT: nID is immutable, and MariaDB forbids
-- CHECK constraints on columns of ON UPDATE CASCADE FKs.
--
-- Five tables: vm_command, vm_command_seq, command_report, api_key,
-- security_event. There is no VM table: the VM inventory is rest-api's, so
-- sVMID carries no foreign key and is whatever rest-api hands us.

-- ---------------------------------------------------------------------------
-- vm_command: one row = one command for one VM.
--
-- rest-api enqueues through POST /api/v1/commands, the VM pulls it from
-- GET /agent/v1/inbox. Delivery is at-least-once with a lease: fetch stamps
-- dtDeliveredAt and bumps nDeliveryCount, and the row becomes deliverable
-- again LEASE_SEC later unless it was acknowledged. After MAX_DELIVERIES
-- attempts the row is dead-lettered instead of delivered again
-- (core/commands.py holds both constants).
--
-- tPayload stores the payload exactly as serialized once at enqueue time: the
-- envelope is rendered around those raw bytes so a payload that came from
-- rest-api reaches the VM byte-for-byte, without a JSON round trip.
--
-- tVM keeps the whole `vm` object of the enqueue request (id plus whatever
-- identity fields rest-api sends). VM authentication is a header only now
-- (X-MIG-VM-ID, decided by the user, internal network only); this column is the
-- place where identity evidence can be compared again later without a
-- migration - see RESTRUCTURE_PLAN_2026-09-21 §8 and AGENT_IDENTITY_VECTORS.md.
-- ---------------------------------------------------------------------------
CREATE TABLE `vm_command` (
  `nID` BIGINT NOT NULL AUTO_INCREMENT,
  `sVMID` VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `nSeq` BIGINT NOT NULL COMMENT 'per-VM, allocated from vm_command_seq.nLastSeq',
  `sRequestID` VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL
    COMMENT 'rest-api request this command belongs to; rest-api de-duplicates on (request, vm, kind)',
  `sKind` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL
    COMMENT 'command kind. The MQ only checks the format: the allow list is rest-api policy (plan §7)',
  `sMessageID` CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL COMMENT 'uuid4, for tracing',
  `tPayload` JSON NOT NULL COMMENT 'exact serialized bytes handed to the VM (§2.1 carried over)',
  `tVM` JSON DEFAULT NULL COMMENT 'the vm object of the enqueue request: {id, ...}',
  `sCreatedBy` VARCHAR(128) DEFAULT NULL COMMENT 'apikey:<name>',
  `dtIssuedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtExpiresAt` DATETIME(3) DEFAULT NULL COMMENT 'ttl_sec of the enqueue request; NULL = no expiry',
  `dtDeliveredAt` DATETIME(3) DEFAULT NULL COMMENT 'last delivery; the lease runs from here',
  `dtAckedAt` DATETIME(3) DEFAULT NULL,
  `sAckMode` VARCHAR(16) DEFAULT NULL COMMENT 'explicit = POST inbox/ack, implicit = covered by inbox?after=',
  `nDeliveryCount` INT NOT NULL DEFAULT 0,
  `dtDeadAt` DATETIME(3) DEFAULT NULL COMMENT 'no longer delivered',
  `sDeadReason` VARCHAR(64) DEFAULT NULL COMMENT 'undeliverable | expired | cancelled',
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_vm_command_vm_seq` (`sVMID`, `nSeq`),
  UNIQUE KEY `uk_vm_command_message` (`sMessageID`),
  KEY `idx_vm_command_pending` (`sVMID`, `dtAckedAt`, `nSeq`),
  KEY `idx_vm_command_request` (`sRequestID`, `nID`),
  KEY `idx_vm_command_expires` (`dtExpiresAt`),
  KEY `idx_vm_command_issued` (`dtIssuedAt`),
  CONSTRAINT `chk_vm_command_seq` CHECK (`nSeq` >= 1 AND `nDeliveryCount` >= 0),
  CONSTRAINT `chk_vm_command_kind` CHECK (`sKind` REGEXP '^[a-z][a-z0-9_.-]{0,31}$'),
  CONSTRAINT `chk_vm_command_request` CHECK (`sRequestID` REGEXP '^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$'),
  CONSTRAINT `chk_vm_command_vm` CHECK (`sVMID` REGEXP '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'),
  CONSTRAINT `chk_vm_command_dead` CHECK ((`dtDeadAt` IS NULL) = (`sDeadReason` IS NULL)),
  CONSTRAINT `chk_vm_command_dead_reason` CHECK (
    `sDeadReason` IS NULL OR `sDeadReason` IN ('undeliverable','expired','cancelled')),
  -- Written as two NULL-safe halves on purpose: `dtAckedAt IS NOT NULL AND sAckMode IN (...)`
  -- evaluates to NULL when sAckMode is NULL, and a CHECK that evaluates to NULL passes.
  CONSTRAINT `chk_vm_command_ack` CHECK (
    (`dtAckedAt` IS NULL) = (`sAckMode` IS NULL) AND
    (`sAckMode` IS NULL OR `sAckMode` IN ('explicit','implicit')))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- vm_command_seq: per-VM sequence counter.
--
-- Kept in its own table so allocating a seq (row lock held until the enqueue
-- transaction commits) never contends with anything else about that VM.
-- Lock order: vm_command_seq -> vm_command.
-- ---------------------------------------------------------------------------
CREATE TABLE `vm_command_seq` (
  `sVMID` VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `nLastSeq` BIGINT NOT NULL DEFAULT 0 COMMENT 'last vm_command.nSeq allocated for this VM',
  PRIMARY KEY (`sVMID`),
  CONSTRAINT `chk_vm_command_seq_last` CHECK (`nLastSeq` >= 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- command_report: what the MQ owes rest-api.
--
-- The only facts the MQ knows are "delivered" and "not deliverable", and it
-- reports them over HTTP (core/report.py) rather than through an outbox +
-- CDC - that was dropped with the redesign (plan §0). This table is the retry
-- queue for those POSTs: a row is created when a command is acknowledged
-- (sEvent='delivered') or dead-lettered (sEvent='dead'), and the sweeper's
-- report_retry item drains it.
--
-- It is also the backstop for rest-api not existing yet: rows simply pile up
-- as 'pending' and the cleanup item's retention puts an upper bound on that
-- (plan §8).
--
-- UNIQUE (nCommandID, sEvent) makes report creation idempotent: a repeated ack
-- or a second dead-letter attempt cannot enqueue the same report twice.
-- ---------------------------------------------------------------------------
CREATE TABLE `command_report` (
  `nID` BIGINT NOT NULL AUTO_INCREMENT,
  `nCommandID` BIGINT NOT NULL,
  `sVMID` VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `nSeq` BIGINT NOT NULL,
  `sRequestID` VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sEvent` VARCHAR(16) NOT NULL COMMENT 'delivered | dead',
  `sStatus` VARCHAR(16) NOT NULL DEFAULT 'pending' COMMENT 'pending | sent | dead',
  `tBody` JSON NOT NULL COMMENT 'exact body POSTed to rest-api',
  `nAttemptCount` INT NOT NULL DEFAULT 0,
  `dtNextAttemptAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `nLastStatus` INT DEFAULT NULL COMMENT 'last HTTP status, NULL for a network error',
  `sLastError` VARCHAR(512) DEFAULT NULL COMMENT 'never contains the token',
  `dtSentAt` DATETIME(3) DEFAULT NULL,
  `dtCreatedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtUpdatedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_command_report_command_event` (`nCommandID`, `sEvent`),
  KEY `idx_command_report_due` (`sStatus`, `dtNextAttemptAt`, `nID`),
  KEY `idx_command_report_request` (`sRequestID`, `nID`),
  KEY `idx_command_report_created` (`dtCreatedAt`),
  CONSTRAINT `fk_command_report_command`
    FOREIGN KEY (`nCommandID`) REFERENCES `vm_command` (`nID`) ON DELETE CASCADE ON UPDATE RESTRICT,
  CONSTRAINT `chk_command_report_event` CHECK (`sEvent` IN ('delivered','dead')),
  CONSTRAINT `chk_command_report_status` CHECK (`sStatus` IN ('pending','sent','dead')),
  CONSTRAINT `chk_command_report_attempt` CHECK (`nAttemptCount` >= 0),
  CONSTRAINT `chk_command_report_sent` CHECK (`sStatus` <> 'sent' OR `dtSentAt` IS NOT NULL)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- api_key: how rest-api authenticates to the MQ (X-API-Key).
-- Only the sha256 of the key is stored; the plaintext is shown once.
-- Unchanged from the previous schema apart from losing nothing.
-- ---------------------------------------------------------------------------
CREATE TABLE `api_key` (
  `nID` BIGINT NOT NULL AUTO_INCREMENT,
  `sName` VARCHAR(128) NOT NULL,
  `sKeyHash` CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL COMMENT 'sha256 hex of the mgt_ key',
  `sKeyHint` VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sRole` VARCHAR(16) NOT NULL,
  `dtExpiresAt` DATETIME(3) DEFAULT NULL,
  `dtRevokedAt` DATETIME(3) DEFAULT NULL,
  `dtLastUsedAt` DATETIME(3) DEFAULT NULL,
  `sCreatedBy` VARCHAR(128) DEFAULT NULL,
  `dtCreatedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtUpdatedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_api_key_hash` (`sKeyHash`),
  UNIQUE KEY `uk_api_key_name` (`sName`),
  CONSTRAINT `chk_api_key_role` CHECK (`sRole` IN ('admin','operator','readonly'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ---------------------------------------------------------------------------
-- security_event: API-key authentication failures and VM id mismatches.
--
-- Written in its own transaction so it survives the rejected request's
-- rollback. Repeats of (sType, sSourceIP, sReason) within a short window are
-- folded into one row (nCount, dtLastAt) - see core/security_events.py.
-- sVMID is the *claimed* id (X-MIG-VM-ID is not authenticated): no FK.
--
-- The enrollment / HMAC / fingerprint event types are gone with the features
-- that produced them; the surviving three are the whole vocabulary.
-- ---------------------------------------------------------------------------
CREATE TABLE `security_event` (
  `nID` BIGINT NOT NULL AUTO_INCREMENT,
  `dtCreatedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtLastAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `nCount` INT NOT NULL DEFAULT 1,
  `sType` VARCHAR(32) NOT NULL,
  `sVMID` VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin DEFAULT NULL,
  `sSourceIP` VARCHAR(64) DEFAULT NULL,
  `sReason` VARCHAR(64) NOT NULL,
  `tDetail` JSON DEFAULT NULL,
  PRIMARY KEY (`nID`),
  KEY `idx_security_event_fold` (`sType`, `sSourceIP`, `sReason`, `dtCreatedAt`),
  KEY `idx_security_event_created` (`dtCreatedAt`),
  KEY `idx_security_event_vm` (`sVMID`),
  CONSTRAINT `chk_security_event_type` CHECK (`sType` IN
    ('api_auth_failed','api_forbidden','vm_id_mismatch')),
  CONSTRAINT `chk_security_event_count` CHECK (`nCount` >= 1)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
