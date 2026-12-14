"""``tofu-prov`` - the provisioning container rest-api runs, one per request.

* :mod:`prov.run` - the program itself (``python -m prov``)
* :mod:`prov.preflight` - the start-up check of lock file vs. mounted provider mirror
  (``python -m prov preflight``)
* :mod:`prov.cloud` - what a cloud credential on this container may be (§5.7)

The contract with rest-api covers environment, mounts, result files and exit
codes. Standard library only.
"""

__all__ = ["cloud", "preflight", "run"]
