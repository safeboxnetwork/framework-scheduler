#!/bin/sh
# Which images run after "docker run", in Docker-in-Docker on a Linux host with
# privileged containers. The host needs these images:
#
#   framework-scheduler:$TAG (built from this folder), network-go:$NETWORK_GO_TAG,
#   web-installer:latest and docker:dind
set -u

TAG=${TAG:-tmpl}
NETWORK_GO_TAG=${NETWORK_GO_TAG:-dev}
NAME=${NAME:-safebox-versions}
REG=${REG:-registry.dev.format.hu}
LOG=${LOG:-${TMPDIR:-/tmp}/safebox-versions.log}
passed=0
failed=0

cleanup() { [ "${KEEP:-}" = 1 ] || docker rm -f -v "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT
trap 'exit 130' INT TERM

d() { docker exec "$NAME" "$@"; }
scheduler() { d docker ps --format '{{.Names}}' | grep '^framework-scheduler-' | head -1; }
image_of() { d docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null; }
id_of() { d docker inspect -f '{{.Id}}' "$1" 2>/dev/null; }
expect() {
	if [ "$2" = "$3" ]; then
		passed=$((passed + 1))
		echo "  ok    $1"
	else
		failed=$((failed + 1))
		echo "  FAIL  $1: got '$2', wanted '$3'"
	fi
}
# start TAG [docker run options]: what a user does, replacing the scheduler
start() {
	tag=$1
	shift
	d sh -c 'docker ps -aq --filter name=framework-scheduler | xargs -r docker rm -f' >/dev/null
	echo "== docker run framework-scheduler:$tag $*" | tee -a "$LOG"
	d docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -e DOCKER_REGISTRY_URL="$REG" "$@" \
		"$REG/framework-scheduler:$tag" >>"$LOG" 2>&1
	i=0
	until s=$(scheduler) && [ -n "$s" ] && d docker logs "$s" 2>&1 | grep -q 'Watches established'; do
		i=$((i + 1))
		[ $i -lt 90 ] || break
		sleep 2
	done
	s=$(scheduler)
	d docker logs "$s" >>"$LOG" 2>&1
}

: >"$LOG"
echo "log: $LOG"
docker rm -f -v "$NAME" >/dev/null 2>&1
docker run -d --privileged --name "$NAME" -e DOCKER_TLS_CERTDIR= docker:dind \
	--bip=10.213.0.1/24 --default-address-pool base=10.214.0.0/16,size=24 >/dev/null || exit 1
i=0
until d docker info >/dev/null 2>&1; do
	i=$((i + 1))
	[ $i -lt 60 ] || exit 1
	sleep 1
done
for image in "$REG/framework-scheduler:$TAG" "$REG/network-go:$NETWORK_GO_TAG" "$REG/web-installer:latest"; do
	docker save "$image" | docker exec -i "$NAME" docker load -q >>"$LOG" || exit 1
done
for v in one two; do
	d docker tag "$REG/framework-scheduler:$TAG" "$REG/framework-scheduler:$v"
	d docker tag "$REG/network-go:$NETWORK_GO_TAG" "$REG/network-go:$v"
done
d docker tag "$REG/network-go:$NETWORK_GO_TAG" "$REG/network-go-other:one"

start one -e NETWORK_GO_VERSION=one
expect "the started scheduler version stays" "$(image_of "$(scheduler)")" "$REG/framework-scheduler:one"
expect "the chosen network-go version runs" "$(image_of network-go)" "$REG/network-go:one"
before=$(id_of network-go)

start one -e NETWORK_GO_VERSION=one
expect "the same network-go is not replaced" "$(id_of network-go)" "$before"

start one -e FRAMEWORK_SCHEDULER_VERSION=two -e NETWORK_GO_VERSION=two
expect "FRAMEWORK_SCHEDULER_VERSION wins over the started tag" "$(image_of "$(scheduler)")" "$REG/framework-scheduler:two"
expect "a running network-go gets the new version" "$(image_of network-go)" "$REG/network-go:two"

start one -e NETWORK_GO_IMAGE=network-go-other -e NETWORK_GO_VERSION=one
expect "a running network-go gets the new image name" "$(image_of network-go)" "$REG/network-go-other:one"
before=$(id_of network-go)

start one -e NETWORK_GO_VERSION=missing
expect "a missing version keeps the running network-go" "$(id_of network-go)" "$before"
expect "which still runs" "$(d docker inspect -f '{{.State.Status}}' network-go)" running

start two -e GLOBAL_VERSION=one
expect "GLOBAL_VERSION chooses network-go" "$(image_of network-go)" "$REG/network-go:one"
expect "and not the scheduler" "$(image_of "$(scheduler)")" "$REG/framework-scheduler:two"

echo
echo "passed $passed, failed $failed"
[ "$failed" -eq 0 ]
