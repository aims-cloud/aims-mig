"""Host-side administration CLI: the first API key is created at install time.

Usage (from ``mq_server/``, with the ``MIG_DB_*`` environment of the API)::

    python -m mig_mq_server.cli create-api-key --role admin --name ops-admin --bootstrap
    python -m mig_mq_server.cli create-api-key --role operator --name rest-api --expires-in-days 90

``create-api-key`` prints the ``mgt_...`` key once on stdout (only its sha256
is stored) and the key id / hint on stderr.

``--bootstrap``: create the key only if the ``api_key`` table has **no active
key at all** (not revoked, not expired); otherwise refuse with exit code 3.
Install scripts use it so re-running the installer never mints another admin
key. The check and the insert run in one transaction that locks the whole
table index, so two concurrent bootstraps cannot both succeed.

Without ``--bootstrap`` a key is created unconditionally: whoever can run this
on the host with the DB credentials already has full control. There is no
HTTP route that creates keys without an admin key.

``create-runner-credential`` is gone with the runners (plan §1.3).

Exit codes: 0 ok, 2 usage/configuration error, 3 refused (bootstrap with
existing keys, duplicate name).
"""

from __future__ import annotations

import argparse
import sys
import time
from typing import Any, Mapping, Sequence, TextIO

from .core import auth
from .core import db as dbmod
from .core.config import ConfigError, DBConfig, load_db_config
from .core.states import API_ROLES

EXIT_OK, EXIT_USAGE, EXIT_REFUSED = 0, 2, 3


class Refused(Exception):
    pass


def create_api_key(pool: Any, *, name: str, role: str, expires_in_days: int | None = None,
                   bootstrap: bool = False, created_by: str = "cli") -> tuple[str, int]:
    """Returns ``(key, id)``. Raises :class:`Refused`."""
    now = time.time()
    expires_at = auth.utc_datetime(now + expires_in_days * 86400) if expires_in_days else None

    def work(cur: Any) -> tuple[str, int]:
        if bootstrap:
            # next-key locks over the whole PK index: a concurrent bootstrap blocks here
            cur.execute("SELECT nID, dtRevokedAt, dtExpiresAt FROM api_key FOR UPDATE")
            now_dt = auth.utc_datetime(now)
            active = [r for r in cur.fetchall() if r["dtRevokedAt"] is None
                      and (r["dtExpiresAt"] is None or r["dtExpiresAt"] > now_dt)]
            if active:
                raise Refused(f"--bootstrap refused: {len(active)} active API key(s) already exist")
        try:
            return auth.issue_api_key(cur, name=name, role=role, expires_at=expires_at, created_by=created_by)
        except Exception as exc:
            if dbmod.is_duplicate_key(exc):
                raise Refused(f"an API key named {name!r} already exists") from None
            raise

    return pool.run_in_transaction(work, retries=3)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python -m mig_mq_server.cli", description="mig_mq_server administration")
    sub = parser.add_subparsers(dest="command", required=True)
    key = sub.add_parser("create-api-key", help="create an API key (printed once)")
    key.add_argument("--name", required=True)
    key.add_argument("--role", required=True, choices=API_ROLES)
    key.add_argument("--expires-in-days", type=int, default=None)
    key.add_argument("--bootstrap", action="store_true",
                     help="only if no active API key exists (idempotent install step)")
    return parser


def main(argv: Sequence[str] | None = None, *, environ: Mapping[str, str] | None = None,
         db_config: DBConfig | None = None, stdout: TextIO | None = None, stderr: TextIO | None = None) -> int:
    out, err = stdout or sys.stdout, stderr or sys.stderr
    try:
        args = _parser().parse_args(argv)
    except SystemExit as exc:
        return EXIT_USAGE if exc.code else EXIT_OK
    if args.command == "create-api-key":
        if not auth.API_KEY_NAME_RE.match(args.name):
            print("error: --name must match [A-Za-z0-9][A-Za-z0-9._@-]{0,127}", file=err)
            return EXIT_USAGE
        if args.expires_in_days is not None and not 0 < args.expires_in_days <= 3650:
            print("error: --expires-in-days must be 1..3650", file=err)
            return EXIT_USAGE
        try:
            cfg = db_config or load_db_config(environ)
        except ConfigError as exc:
            print(f"error: {exc}", file=err)
            return EXIT_USAGE
        pool = dbmod.create_pool(cfg, max_size=1)
        try:
            key, key_id = create_api_key(pool, name=args.name, role=args.role,
                                         expires_in_days=args.expires_in_days, bootstrap=args.bootstrap)
        except Refused as exc:
            print(f"refused: {exc}", file=err)
            return EXIT_REFUSED
        finally:
            pool.close()
        print(key, file=out)
        print(f"created API key id={key_id} name={args.name} role={args.role} "
              f"hint={auth.token_hint(key, auth.API_KEY_PREFIX)} (the key above is shown only once)", file=err)
        return EXIT_OK
    return EXIT_USAGE  # pragma: no cover


if __name__ == "__main__":
    sys.exit(main())
