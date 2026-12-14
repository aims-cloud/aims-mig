"""Vocabularies shared by the schema (CHECK constraints) and the code.

Only the value sets and the format patterns live here.
``tests/test_schema_db.py`` asserts that the CHECK constraints in
``migrations/0001_mig_schema.sql`` accept exactly these sets.

What is *not* here any more: job / action / agent statuses, outbox message
types, action event types and resource statuses. Those belonged to the state
machine, which rest-api owns after the 2026-09-18 redesign.
"""

from __future__ import annotations

import re

# ---------------------------------------------------------------------------
# identifiers (vm_command CHECK constraints mirror these)
# ---------------------------------------------------------------------------

# vm_command.sVMID - whatever rest-api calls the VM; the MQ keeps no inventory.
VM_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")

# vm_command.sRequestID - the rest-api request a command belongs to.
REQUEST_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$")

# vm_command.sKind - format only. Which kinds are allowed is rest-api policy
# (RESTRUCTURE_PLAN_2026-09-21 §7: the allow list is still undecided and does
# not block the MQ).
COMMAND_KIND_RE = re.compile(r"^[a-z][a-z0-9_.-]{0,31}$")

# ---------------------------------------------------------------------------
# vm_command
# ---------------------------------------------------------------------------

# vm_command.sAckMode (explicit POST /inbox/ack, implicit via inbox?after=)
ACK_MODES = frozenset({"explicit", "implicit"})

# vm_command.sDeadReason
DEAD_UNDELIVERABLE = "undeliverable"   # delivered MAX_DELIVERIES times without an ack
DEAD_EXPIRED = "expired"               # ttl_sec elapsed before delivery
DEAD_CANCELLED = "cancelled"           # POST /api/v1/commands/{id}/cancel
DEAD_REASONS = frozenset({DEAD_UNDELIVERABLE, DEAD_EXPIRED, DEAD_CANCELLED})

# Derived command status reported by GET /api/v1/commands (not a column).
COMMAND_STATUSES = ("pending", "delivered", "acked", "dead")

# ---------------------------------------------------------------------------
# command_report
# ---------------------------------------------------------------------------

# command_report.sEvent - the only two facts the MQ knows about a command.
REPORT_DELIVERED = "delivered"
REPORT_DEAD = "dead"
REPORT_EVENTS = frozenset({REPORT_DELIVERED, REPORT_DEAD})

# command_report.sStatus
REPORT_STATUSES = frozenset({"pending", "sent", "dead"})

# ---------------------------------------------------------------------------
# api_key / security_event
# ---------------------------------------------------------------------------

# api_key.sRole
API_ROLES = ("readonly", "operator", "admin")  # ascending privilege

# security_event.sType
SECURITY_EVENT_TYPES = frozenset({"api_auth_failed", "api_forbidden", "vm_id_mismatch"})
