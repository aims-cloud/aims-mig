#!/usr/bin/env bash
set -euo pipefail

# Builds with a CentOS 6 userspace so the output remains compatible with CentOS 6.
# Docker is only used as a build environment; the resulting files are written locally.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-${CLIENT_ROOT}/build}"
IMAGE_TAG="${IMAGE_TAG:-mq-client-centos6-builder:2.4.0}"
RDKAFKA_VERSION="2.4.0"

command -v docker >/dev/null 2>&1 || {
  echo "[build] docker command not found" >&2
  exit 1
}

# Some modern Linux kernels disable the vsyscall compatibility mode required by
# CentOS 6 glibc. Check before spending time building the image so the failure
# is actionable instead of appearing as a yum/build error (usually exit 139).
if ! docker run --rm centos:6 yum --version >/dev/null 2>&1; then
  cat >&2 <<'EOF'
[build] this Docker host cannot execute the CentOS 6 userspace.
[build] CentOS 6 glibc requires kernel vsyscall compatibility (a failing
[build] container commonly exits with code 139). Run this script on a Docker
[build] host with vsyscall emulation enabled, or on a compatible Linux VM.
EOF
  exit 1
fi

mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

echo "[build] build builder image: ${IMAGE_TAG}"
docker build \
  --build-arg "RDKAFKA_VERSION=${RDKAFKA_VERSION}" \
  -t "${IMAGE_TAG}" \
  -f "${SCRIPT_DIR}/Dockerfile.centos6" \
  "${SCRIPT_DIR}"

echo "[build] compile mq_client in CentOS 6 container"
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -v "${CLIENT_ROOT}:/src:ro" \
  -v "${OUTPUT_DIR}:/output" \
  "${IMAGE_TAG}" \
  bash -ceu '
    source /opt/rh/devtoolset-7/enable
    build_dir=/tmp/mq-client-build
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    cd "$build_dir"
    cmake /src -DRDKAFKA_ROOT=/opt/librdkafka-2.4.0
    make -j"$(getconf _NPROCESSORS_ONLN)"
    install -m 0755 "$build_dir/agent_consumer" /output/agent_consumer
    install -m 0644 /opt/librdkafka-2.4.0/lib/librdkafka.so.1 /output/librdkafka.so.1
  '

"${SCRIPT_DIR}/generate_linux_run_sh.sh" "${OUTPUT_DIR}"

echo "[build] done: ${OUTPUT_DIR}/agent_consumer"
echo "[build] done: ${OUTPUT_DIR}/librdkafka.so.1"
echo "[build] done: ${OUTPUT_DIR}/run.sh"
