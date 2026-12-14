"""``python -m mig_mq_server.workers <role>`` - worker entry point.

Role: ``sweeper`` (the only one). Its four items are ``redeliver``,
``expire``, ``report_retry`` and ``cleanup`` (``workers/sweeper.py``).

Configuration: ``MIG_WORKER_DB_*`` falling back to ``MIG_DB_*``, the variables of
``core.config.WorkerConfig`` and the ``MIG_RESTAPI_*`` group that
``report_retry`` needs. Nothing else - no storage volume, no queue.

Exit codes: 0 stopped by SIGTERM/SIGINT, 2 usage/configuration error.
"""

from __future__ import annotations

import argparse
import logging
import sys
from typing import Sequence

from ..core import db as dbmod
from ..core.config import ConfigError, load_db_config, load_worker_config
from .base import signal_handlers

ROLES = ("sweeper",)
EXIT_OK, EXIT_USAGE = 0, 2

log = logging.getLogger("mig_mq_server.workers")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m mig_mq_server.workers")
    parser.add_argument("role", choices=ROLES)
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    try:
        cfg = load_worker_config(role=args.role)
        pool = dbmod.create_pool(load_db_config(role="WORKER"))
    except ConfigError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return EXIT_USAGE

    from .sweeper import Sweeper, SweepSettings
    worker = Sweeper(pool, settings=SweepSettings.from_config(cfg), items=dict(cfg.sweep_items),
                     tick_sec=cfg.sweeper_tick_sec)
    log.info("worker role %s starting (env=%s)", args.role, cfg.env)
    try:
        with signal_handlers(worker):
            worker.run()
    finally:
        pool.close()
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main())
