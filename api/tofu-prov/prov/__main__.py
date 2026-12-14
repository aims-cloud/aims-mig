"""``python -m prov [preflight] [--spec ...]``.

With ``preflight`` as the first argument it runs the start-up check on its own and
exits (the image's health check). Otherwise it is one provisioning run: the wiring
comes from the environment, the VM specification from argv.
"""

from __future__ import annotations

import sys

from . import preflight, run

if __name__ == "__main__":
    argv = sys.argv[1:]
    if argv and argv[0] == "preflight":
        sys.exit(preflight.main(argv[1:]))
    sys.exit(run.main(argv))
