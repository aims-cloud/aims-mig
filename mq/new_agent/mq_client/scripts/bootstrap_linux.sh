#!/bin/bash
set -euo pipefail

CLIENT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

"${CLIENT_ROOT}/scripts/setup_linux_centos6.sh"
"${CLIENT_ROOT}/scripts/build_linux.sh"
