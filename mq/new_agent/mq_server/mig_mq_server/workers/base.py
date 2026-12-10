"""Process helpers shared by worker entry points.

There is no queue consumer loop: the only worker is the sweeper, a periodic DB
scanner (``workers/sweeper.py``).
"""

from __future__ import annotations

import logging
import signal
from contextlib import contextmanager
from typing import Any, Iterator

log = logging.getLogger(__name__)


@contextmanager
def signal_handlers(*stoppables: Any) -> Iterator[None]:
    """Install SIGTERM/SIGINT handlers that call ``stop()`` on each object; restore on exit.

    Must be used from the main thread.
    """
    def handler(signum: int, frame: Any) -> None:
        del frame
        log.info("received signal %d; stopping after the current round", signum)
        for s in stoppables:
            s.stop()

    previous = {sig: signal.signal(sig, handler) for sig in (signal.SIGTERM, signal.SIGINT)}
    try:
        yield
    finally:
        for sig, old in previous.items():
            signal.signal(sig, old)
