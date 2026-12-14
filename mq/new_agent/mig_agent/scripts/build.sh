#!/bin/sh
# Static build of mig-agent.
#
# There is no Go toolchain on the build host, so everything runs in the
# pinned container.
#
# **Go is fixed at 1.20 because of Windows, not because of Linux.** Go 1.21+
# supports Windows 10 / Server 2016 and later, and the lower bound is Server
# 2012 R2. Linux is not what pins this: the support floor moved up to CentOS 7
# on 2026-09-28 and the pin did not move with it. So dropping an old Linux is
# never a reason to raise the toolchain - ask the client session first
# (CLAUDE.md §8).
#
#   scripts/build.sh                 -> dist/mig-agent (linux/amd64)
#   GOARCH=arm64 scripts/build.sh    -> cross build
#   scripts/build.sh --bundle        -> dist/mig-agent-<ver>-<arch>.tar.gz
#
# The bundle is what an installer, cloud-init or an operator actually gets:
# the binary, install.sh, both service templates, the two example
# configuration files, SHA256SUMS - and the portable programs under
# bin/portable/ with bin/MANIFEST.sha256 beside them (decision D-B).
#
# The programs have to travel *inside* the bundle. The manifest is what
# internal/program refuses to run without, and a provisioned VM gets nothing
# but this tarball: there is no module download in v2 (that was the v1
# `location` URL, thrown away in the restructure). A bundle without them
# installs an agent that accepts backup.start and recovery.start and then
# cannot execute either - which is exactly how the 2026-09-29 test 3 VM came
# up, so this is not hypothetical.
#
# CGO_ENABLED=0 is what makes the binary dynamic-dependency free; the check at
# the end refuses to produce anything else.
set -eu

bundle=0
[ "${1:-}" = "--bundle" ] && bundle=1

here=$(cd "$(dirname "$0")/.." && pwd)
image=${GO_IMAGE:-golang:1.20-bullseye}
goos=${GOOS:-linux}
goarch=${GOARCH:-amd64}
version=$(tr -d ' \n\r' < "$here/VERSION")
build=$(tr -d ' \n\r' < "$here/BUILD")
out=${OUT:-dist/mig-agent}

docker_run() {
	# sg docker is needed when the invoking user's docker group membership is
	# not active in the current login session.
	if docker info >/dev/null 2>&1; then
		docker "$@"
	else
		sg docker -c "docker $*"
	fi
}

mkdir -p "$here/$(dirname "$out")"
docker_run run --rm -v "$here":/src -w /src \
	-e CGO_ENABLED=0 -e GOOS="$goos" -e GOARCH="$goarch" \
	-e GOFLAGS=-buildvcs=false -e GOCACHE=/tmp/gocache -e GOPATH=/tmp/gopath \
	"$image" go build -trimpath \
	-ldflags "-s -w -X mig-agent/internal/version.Version=$version -X mig-agent/internal/version.Build=$build" \
	-o "$out" ./cmd/mig-agent

echo "built $out  ($version+b$build, $goos/$goarch)"
if [ "$goos" = linux ] && command -v ldd >/dev/null 2>&1; then
	if ldd "$here/$out" 2>&1 | grep -q "not a dynamic executable"; then
		echo "ldd: not a dynamic executable - ok"
	else
		echo "ldd: the binary has dynamic dependencies, which breaks old distributions:" >&2
		ldd "$here/$out" >&2
		exit 1
	fi
fi

if [ "$bundle" = 1 ]; then
	name="mig-agent-$version+b$build-$goos-$goarch"
	stage="$here/dist/$name"
	rm -rf "$stage"
	mkdir -p "$stage"
	cp "$here/$out" "$stage/mig-agent"
	cp "$here/install/install.sh" "$stage/install.sh"
	cp "$here/install/mig-agent.service" "$here/install/mig-agent.init" "$stage/"
	cp "$here/agent.conf.example" "$here/programs.conf.example" "$stage/"
	chmod 755 "$stage/mig-agent" "$stage/install.sh" "$stage/mig-agent.init"

	# Portable programs. The layout under bin/ is the one the installed tree
	# uses, so install.sh copies it across without rewriting any path, and the
	# manifest paths stay valid on both sides.
	#
	# `programs.conf.example` decides which names have to be here: it maps
	# backup.start and recovery.start to zcon/ZConLinuxCloudAgent. If that file
	# names a program the bundle does not carry, the bundle is broken, so the
	# build stops rather than shipping an agent that fails at command time.
	portable_src=$here/../ZConLinuxCloudAgent
	mkdir -p "$stage/bin/portable/zcon"
	if [ -f "$portable_src" ]; then
		cp "$portable_src" "$stage/bin/portable/zcon/ZConLinuxCloudAgent"
		chmod 755 "$stage/bin/portable/zcon/ZConLinuxCloudAgent"
	else
		echo "$portable_src not found: the bundle would install an agent that cannot run" >&2
		echo "backup.start or recovery.start (see programs.conf.example)" >&2
		exit 1
	fi
	# sha256sum's own format, paths relative to bin/ - that is what
	# internal/program.LoadManifest reads.
	( cd "$stage/bin" && find portable -type f | LC_ALL=C sort | xargs sha256sum > MANIFEST.sha256 )

	# The sums are what install.sh checks before it puts anything in place,
	# and what cloud-init compares after downloading the bundle.
	( cd "$stage" && sha256sum mig-agent install.sh mig-agent.service mig-agent.init \
		agent.conf.example programs.conf.example bin/MANIFEST.sha256 \
		$(cd "$stage" && find bin/portable -type f | LC_ALL=C sort) > SHA256SUMS )
	# **Reproducible: same content, same hash.** Plain `tar -czf` stamps every
	# entry with its mtime and gzip stamps the member header, so building the
	# same source twice produced two different hashes - and the provisioning
	# pin carries the hash, so the second build silently broke it. compose.yaml
	# recorded that this went wrong three times in one day on 2026-09-29; it
	# went wrong a fourth time on 2026-10-16 when this build was re-run to test
	# an unrelated change, and the pin pointed at a file that no longer existed
	# byte for byte.
	#
	#   --sort=name            directory order is filesystem order otherwise
	#   --mtime                a fixed stamp; the version is in the name
	#   --owner/--group/--numeric-owner   the build user must not leak in
	#   gzip -n                no name and no timestamp in the member header
	#
	# The hash now changes when, and only when, the contents change.
	tar --sort=name --mtime="2026-01-01 00:00:00 UTC" \
		--owner=0 --group=0 --numeric-owner \
		-cf - -C "$here/dist" "$name" | gzip -n -9 > "$here/dist/$name.tar.gz"
	( cd "$here/dist" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256" )

	# `latest` moves here, with the build, because **a pointer nobody updates
	# is worse than no pointer.**
	#
	# AGENT_INSTALL.md §4.1 downloads `mig-agent-latest-...` on purpose: that
	# procedure deliberately hardcodes neither the hash nor the version,
	# because a number written into a document goes quietly false the next
	# time a bundle is built. `latest` is what lets the document stay true.
	#
	# It was moved by hand until 2026-10-16 and that failed exactly as you
	# would expect: it was pointed at b23 in the morning and left there
	# through b24 and b25, so the documented upgrade procedure would have
	# installed a two-build-old agent **and said nothing**. Provisioning used
	# to read this link too (54 of 54 historical runs in `vm_prov_run` fetched
	# `mig-agent-latest`); it reads a pinned URL now, so the remaining
	# consumer is the by-hand procedure for long-lived VMs - which is the one
	# place a silently stale agent is hardest to notice.
	#
	# The sidecar is copied rather than linked, and it still names the real
	# file inside it: `sha256sum -c` would look for `mig-agent-latest-...`
	# otherwise, and §4.1 rewrites that name before checking anyway.
	latest=mig-agent-latest-$goos-$goarch
	( cd "$here/dist" && ln -sfn "$name.tar.gz" "$latest.tar.gz" \
		&& cp "$name.tar.gz.sha256" "$latest.tar.gz.sha256" )

	echo "bundle dist/$name.tar.gz"
	echo "       $(cut -d" " -f1 "$here/dist/$name.tar.gz.sha256")"
	echo "latest dist/$latest.tar.gz -> $name.tar.gz"
fi
