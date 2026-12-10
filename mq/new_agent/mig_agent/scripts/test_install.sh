#!/bin/sh
# test_install.sh - run the installer against real distributions.
#
#   scripts/test_install.sh              centos:6 (SysV) + debian (systemd files)
#   scripts/test_install.sh centos:6     one image only
#
# Why containers and not a unit test: the thing being tested *is* the
# difference between distributions - CentOS 6 has /etc/init.d and no systemd,
# and that branch is only real if a CentOS 6 userland runs it.
#
# The bundle is built first (scripts/build.sh --bundle) so that what is tested
# is what is shipped.
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)

docker_run() {
	if docker info >/dev/null 2>&1; then
		docker "$@"
	else
		sg docker -c "docker $*"
	fi
}

version=$(tr -d ' \n\r' < "$here/VERSION")
build=$(tr -d ' \n\r' < "$here/BUILD")
bundle="$here/dist/mig-agent-$version+b$build-linux-amd64"
if [ ! -d "$bundle" ]; then
	echo "[test_install] 번들이 없어 빌드합니다"
	"$here/scripts/build.sh" --bundle >/dev/null
fi
[ -d "$bundle" ] || { echo "[test_install] 번들을 찾지 못했습니다: $bundle" >&2; exit 1; }

# image:init pairs. centos:6 is the SysV branch (its real init system);
# debian is the systemd branch - systemctl is absent in the image, so the
# file work is checked and the systemctl calls are skipped with a warning.
images=${*:-"centos:6:sysv debian:bullseye-slim:systemd"}

rc=0
for spec in $images; do
	init=${spec##*:}
	image=${spec%:*}
	case "$init" in
		sysv|systemd) : ;;
		*) init=sysv; image=$spec ;;
	esac
	echo
	echo "############ $image (init=$init) ############"
	if docker_run run --rm \
		-v "$bundle":/bundle:ro \
		-v "$here/scripts/install_cases.sh":/cases.sh:ro \
		-e INIT_SYSTEM="$init" \
		"$image" sh /cases.sh; then
		echo "############ $image: 통과"
	else
		echo "############ $image: 실패" >&2
		rc=1
	fi
done
exit $rc
