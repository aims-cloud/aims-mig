#!/bin/sh
# gofmt + go vet + the whole test suite, in the pinned container.
#   scripts/test.sh            -> fmt check, vet, tests
#   scripts/test.sh -race      -> same, with the race detector (needs cgo)
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
image=${GO_IMAGE:-golang:1.20-bullseye}
race=${1:-}

docker_run() {
	if docker info >/dev/null 2>&1; then
		docker "$@"
	else
		sg docker -c "docker $*"
	fi
}

cgo=0
flags=""
if [ "$race" = "-race" ]; then
	cgo=1
	flags="-race"
fi

docker_run run --rm -v "$here":/src -w /src \
	-e CGO_ENABLED=$cgo -e GOFLAGS=-buildvcs=false -e GOCACHE=/tmp/gocache -e GOPATH=/tmp/gopath \
	"$image" sh -c "
		unformatted=\$(gofmt -l .);
		if [ -n \"\$unformatted\" ]; then echo 'gofmt needed:'; echo \"\$unformatted\"; exit 1; fi;
		go vet ./... &&
		go test $flags ./..."
