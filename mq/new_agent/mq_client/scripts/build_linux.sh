#!/bin/bash
set -euo pipefail

RDKAFKA_VERSION="2.4.0"
RDKAFKA_PREFIX="/opt/librdkafka-${RDKAFKA_VERSION}"

export MANPATH="${MANPATH:-}"
source /opt/rh/devtoolset-7/enable

if [[ ! -f "${RDKAFKA_PREFIX}/lib/librdkafka.so.1" ]]; then
  echo "[build] missing ${RDKAFKA_PREFIX}/lib/librdkafka.so.1"
  echo "[build] run scripts/setup_linux_centos6.sh first"
  exit 1
fi

CLIENT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${CLIENT_ROOT}"

rm -rf build
mkdir -p build
cd build

cmake .. -DRDKAFKA_ROOT="${RDKAFKA_PREFIX}"
make -j"$(getconf _NPROCESSORS_ONLN)"

cp -f "${RDKAFKA_PREFIX}/lib/librdkafka.so.1" "${CLIENT_ROOT}/build/librdkafka.so.1"

"${CLIENT_ROOT}/scripts/generate_linux_run_sh.sh" "${CLIENT_ROOT}/build"

echo "[build] done: ${CLIENT_ROOT}/build/agent_consumer"
echo "[build] generated: ${CLIENT_ROOT}/build/run.sh"
echo "[build] run with:"
echo "${CLIENT_ROOT}/build/run.sh <kafka-bootstrap-server>"
