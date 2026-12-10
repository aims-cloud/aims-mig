#!/bin/bash
set -euo pipefail

RDKAFKA_VERSION="2.4.0"
RDKAFKA_PREFIX="/opt/librdkafka-${RDKAFKA_VERSION}"

if [[ "${EUID}" -eq 0 ]]; then
  SUDO=""
else
  SUDO="sudo"
fi

echo "[setup] install build deps"
${SUDO} bash -c "cat > /etc/yum.repos.d/CentOS-Base.repo <<'EOF'
[base]
name=CentOS-6.9 - Base
baseurl=http://vault.centos.org/6.9/os/\$basearch/
gpgcheck=1
enabled=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-6

[updates]
name=CentOS-6.9 - Updates
baseurl=http://vault.centos.org/6.9/updates/\$basearch/
gpgcheck=1
enabled=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-6

[extras]
name=CentOS-6.9 - Extras
baseurl=http://vault.centos.org/6.9/extras/\$basearch/
gpgcheck=1
enabled=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-6
EOF"

${SUDO} yum -y install centos-release-scl-rh centos-release-scl
${SUDO} rm -f /etc/yum.repos.d/CentOS-SCLo-*.repo
${SUDO} bash -c "cat > /etc/yum.repos.d/CentOS-SCLo-scl.repo <<'EOF'
[centos-sclo-sclo]
name=CentOS-6.9 - SCLo sclo
baseurl=http://vault.centos.org/6.9/sclo/\$basearch/sclo/
enabled=1
gpgcheck=0
EOF"
${SUDO} bash -c "cat > /etc/yum.repos.d/CentOS-SCLo-scl-rh.repo <<'EOF'
[centos-sclo-rh]
name=CentOS-6.9 - SCLo rh
baseurl=http://vault.centos.org/6.9/sclo/\$basearch/rh/
enabled=1
gpgcheck=0
EOF"
${SUDO} yum -y install devtoolset-7-gcc devtoolset-7-gcc-c++ make wget tar which perl cmake

export MANPATH="${MANPATH:-}"
source /opt/rh/devtoolset-7/enable

if [[ -f "${RDKAFKA_PREFIX}/lib/librdkafka.so.1" ]]; then
  echo "[setup] librdkafka ${RDKAFKA_VERSION} already installed at ${RDKAFKA_PREFIX}, skip"
  exit 0
fi

echo "[setup] build librdkafka ${RDKAFKA_VERSION}"
WORKDIR="/tmp/librdkafka-build-${RDKAFKA_VERSION}"
rm -rf "${WORKDIR}"
mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

wget -q https://github.com/confluentinc/librdkafka/archive/refs/tags/v${RDKAFKA_VERSION}.tar.gz -O v${RDKAFKA_VERSION}.tar.gz
tar -xzf v${RDKAFKA_VERSION}.tar.gz
cd librdkafka-${RDKAFKA_VERSION}

./configure --prefix="${RDKAFKA_PREFIX}" --disable-ssl --disable-sasl --disable-lz4-ext
make -j"$(getconf _NPROCESSORS_ONLN)"
${SUDO} make install

echo "[setup] done: ${RDKAFKA_PREFIX}"
