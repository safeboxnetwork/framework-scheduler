#!/bin/sh
# The life of the system services on a real scheduler in a throwaway
# Docker-in-Docker container. Everything is asked the way the web UI asks it: a
# JSON file in /var/tmp/shared/input, with the variables of a service base64
# encoded in PAYLOAD. The host's containers, networks and volumes are not touched.
#
#   TAG=tmpl sh test/system-services.sh
#
# The host needs Docker with privileged containers and these images of REG:
# framework-scheduler:$TAG (built from this folder), network-go:$NETWORK_GO_TAG,
# web-installer, core-dns, cron, local-proxy, local-backend, backup-client; and
# traefik:v3.8.2, busybox:stable.
#
# What happened at each step is written to $LOG_DIR:
#   summary.log                 every step and its checks
#   NN-<step>/input-*.json      the task files as they were placed
#   NN-<step>/payload-*.json    the variables before encoding
#   NN-<step>/output-*.json     the answers of the scheduler
#   NN-<step>/scheduler.log     what the scheduler printed during the step
#   NN-<step>/services/         the stored service files after the step
#   NN-<step>/containers.txt, networks.json, hosts.local
# KEEP=1 leaves the Docker-in-Docker container running for inspection.
set -u

TAG=${TAG:-tmpl}
NETWORK_GO_TAG=${NETWORK_GO_TAG:-dev}
NAME=${NAME:-safebox-systest}
REG=${REG:-registry.dev.format.hu}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LOG_DIR=${LOG_DIR:-${TMPDIR:-/tmp}/safebox-test-logs/$(date +%Y%m%d-%H%M%S)}
passed=0
failed=0
number=0
mkdir -p "$LOG_DIR" || exit 1

cleanup() { [ "${KEEP:-}" = 1 ] || docker rm -f -v "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT
trap 'exit 130' INT TERM

say() { echo "$*" | tee -a "$LOG_DIR/summary.log"; }
ok() {
	passed=$((passed + 1))
	say "  ok    $1"
}
bad() {
	failed=$((failed + 1))
	say "  FAIL  $1"
}
check() {
	desc=$1
	shift
	if "$@" >>"$STEP/checks.log" 2>&1; then ok "$desc"; else bad "$desc"; fi
}
refute() {
	desc=$1
	shift
	if "$@" >>"$STEP/checks.log" 2>&1; then bad "$desc"; else ok "$desc"; fi
}
wait_for() {
	limit=$1
	shift
	i=0
	until "$@" >/dev/null 2>&1; do
		i=$((i + 2))
		[ "$i" -ge "$limit" ] && return 1
		sleep 2
	done
}

d() { docker exec "$NAME" "$@"; }
scheduler() { d docker ps --filter name=framework-scheduler- --filter status=running --format '{{.Names}}' | head -1; }
sx() { d docker exec "$(scheduler)" "$@"; }
id_of() { d docker ps --no-trunc --format '{{.Names}} {{.ID}}' | grep -E "^$1(-[0-9a-f]{8})? " | awk '{print $2}'; }
name_of() { d docker ps -a --format '{{.Names}}' | grep -E "^$1(-[0-9a-f]{8})?\$" | head -1; }
# a container which restarts in a loop is listed by "ps", but does not run
is_running() { d docker ps --filter status=running --format '{{.Names}}' | grep -qE "^$1(-[0-9a-f]{8})?\$"; }
file() { sx jq -e "$2" "/etc/user/config/services/$1.json"; }
serves() { d curl -s -m 5 -H "Host: $1" http://127.0.0.1/ | grep -q "$2"; }
serves_tls() { d curl -sk -m 5 --resolve "$1:443:127.0.0.1" "https://$1/" | grep -q "$2"; }
ssh_answers() { d sh -c "echo | nc -w 3 127.0.0.1 $1" | grep -q SSH-2.0; }
variables() { cat "$ROOT/test/variables/$1.json"; }

# step ID TITLE - the folder which collects what happens now
step() {
	number=$((number + 1))
	STEP=$LOG_DIR/$(printf '%02d' "$number")-$1
	mkdir -p "$STEP"
	SINCE=$(d date +%s)
	say "== $number $2"
}
# the state after a step
snapshot() {
	d docker logs --since "$SINCE" "$(scheduler)" >"$STEP/scheduler.log" 2>&1
	d docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' >"$STEP/containers.txt" 2>&1
	mkdir -p "$STEP/services"
	for f in $(sx sh -c 'ls /etc/user/config/services/*.json'); do
		sx cat "$f" >"$STEP/services/$(basename "$f")"
	done
	sx cat /etc/user/config/networks.json >"$STEP/networks.json" 2>/dev/null
	sx cat /etc/system/data/dns/hosts.local >"$STEP/hosts.local" 2>/dev/null
}

# place TASK CONTENT LABEL - writes input/TASK.json and waits until the
# scheduler has taken it
place() {
	printf '%s\n' "$2" >"$STEP/input-$3.json"
	printf '%s' "$2" | docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c "cat > /var/tmp/shared/input/$1.json"
	wait_for 300 sx test ! -e "/var/tmp/shared/input/$1.json" || say "  the task $1 was not taken"
}
# answer OUTPUT LABEL - keeps the answer of the scheduler
answer() {
	wait_for 120 sx test -s "/var/tmp/shared/output/$1.json"
	sx cat "/var/tmp/shared/output/$1.json" >"$STEP/output-$2.json" 2>&1
}
# service NAME ACTION [VARIABLES] - the create_service task
service() {
	sx rm -f /var/tmp/shared/output/create_service.json
	if [ -n "${3:-}" ]; then
		printf '%s\n' "$3" >"$STEP/payload-$1.json"
		body=$(printf '{"NAME":"%s","ACTION":"%s","PAYLOAD":"%s"}' "$1" "$2" "$(printf '%s' "$3" | base64 -w0)")
	else
		body=$(printf '{"NAME":"%s","ACTION":"%s"}' "$1" "$2")
	fi
	place create_service "$body" "create_service-$1"
	answer create_service "create_service-$1"
}
result() { sx jq -r .RESULT /var/tmp/shared/output/create_service.json; }
succeeded() { [ "$(result)" = ok ]; }
message_has() { sx jq -e --arg text "$1" '.MESSAGE | contains($text)' /var/tmp/shared/output/create_service.json; }
# ask TASK [CONTENT] - another task of the scheduler, answered in TASK.json
ask() {
	sx rm -f "/var/tmp/shared/output/$1.json"
	place "$1" "${2:-{\"STATUS\": 0\}}" "$1"
	answer "$1" "$1"
}
# the service files inside a status answer are base64 too
decode_status() {
	sx jq '.INSTALLED_SERVICES |= with_entries(.value.content |= (@base64d | fromjson))' \
		"/var/tmp/shared/output/$1.json" >"$STEP/output-$1.decoded.json" 2>&1
}
listed() { sx jq -e --arg s "$2" '.INSTALLED_SERVICES | has($s)' "/var/tmp/shared/output/$1.json"; }
watching() { d docker logs --since "$1" "$(scheduler)" 2>&1 | grep -q 'Watches established'; }

say "logs: $LOG_DIR"

step bootstrap "start Docker-in-Docker and the scheduler"
docker rm -f -v "$NAME" >/dev/null 2>&1
docker run -d --privileged --name "$NAME" -e DOCKER_TLS_CERTDIR= docker:dind \
	--bip=10.213.0.1/24 --default-address-pool base=10.214.0.0/16,size=24 >/dev/null || exit 1
wait_for 60 d docker info || exit 1
SINCE=$(d date +%s)
d apk add -q --no-cache curl || exit 1
for image in "$REG/framework-scheduler:$TAG" "$REG/network-go:$NETWORK_GO_TAG" "$REG/web-installer:latest" \
	"$REG/core-dns:latest" "$REG/cron:latest" "$REG/local-proxy:latest" "$REG/local-backend:latest" \
	"$REG/backup-client:latest" traefik:v3.8.2 busybox:stable; do
	docker save "$image" | docker exec -i "$NAME" docker load -q >>"$STEP/images.log" || exit 1
done
d docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -e DOCKER_REGISTRY_URL="$REG" \
	-e FRAMEWORK_SCHEDULER_VERSION="$TAG" -e NETWORK_GO_VERSION="$NETWORK_GO_TAG" \
	"$REG/framework-scheduler:$TAG" >"$STEP/bootstrap.log" 2>&1
wait_for 180 sh -c "docker exec $NAME docker ps --format '{{.Names}}' | grep -q framework-scheduler-" || exit 1
check "the scheduler watches for tasks" wait_for 180 watching "$SINCE"
check "network-go runs" wait_for 120 is_running network-go
snapshot

step empty-state "status before any system service"
ask system
decode_status system
check "the status answers" sx jq -e '.INSTALL_STATUS == "2"' /var/tmp/shared/output/system.json
check "only the framework is listed" sx jq -e '.INSTALLED_SERVICES | keys == ["framework"]' /var/tmp/shared/output/system.json
snapshot

step core-dns "deploy core-dns"
service core-dns deploy "$(variables core-dns)"
check "the task succeeds" succeeded
check "core_dns runs" is_running core_dns
check "the service file is stored" file core-dns ".containers[0].IMAGE == \"$REG/core-dns:latest\""
check "its config file is written" sx grep -q 'server=1.1.1.1' /etc/system/data/dns/dns.conf
check "coredns is in hosts.local" sx grep -q ' coredns ' /etc/system/data/dns/hosts.local
snapshot

step cron "deploy cron with a job"
cron_job=$(variables cron | sed 's#"CONTENT": ""#"CONTENT": "* * * * * date >> /opt/cron/ran\\n"#; s#"KEEP": true,#"KEEP": false,#')
service cron deploy "$cron_job"
check "the task succeeds" succeeded
check "cron runs" is_running cron
check "the job is in the crontab" sx grep -q /opt/cron/ran /etc/user/data/cron/crontab.txt
snapshot

step application "deploy an application behind the proxy"
app='{"IMAGE":"busybox:stable","SELECTOR":"demoapp","NETWORK":"demoapp-net","DNS":["coredns"],
"ENTRYPOINT":"sh -c","CMD":"mkdir -p /www && echo this-is-demoapp > /www/index.html && httpd -f -p 80 -h /www"}'
service demoapp deploy "$app"
check "the task succeeds" succeeded
check "demoapp runs" is_running demoapp
snapshot

for s in central-proxy local-backend local-loadbalancer backup-client-alice; do
	step "$s" "deploy $s"
	v=$s
	[ "$s" = backup-client-alice ] && v=backup-client
	service "$s" deploy "$(variables "$v")"
	check "the task succeeds" succeeded
	check "$s runs" is_running "$s"
	check "the service file is stored" file "$s" '.containers | length == 1'
	snapshot
done

step access "the services work together"
check "HTTPS reaches the application through load balancer and proxy" wait_for 60 serves_tls demo.test this-is-demoapp
check "the diagnostic backend answers" wait_for 30 serves diag.safebox.local '<html'
check "the firewall rule of the service file is applied" sx jq -e '.policies[] | select(.from == "central-proxy" and .to == "demoapp")' /etc/user/config/networks.json
check "the application resolves names through core-dns" d docker exec "$(name_of demoapp)" nslookup central-proxy.central-proxy.svc.cluster.local
check "the backup target answers SSH" wait_for 60 ssh_answers 20022
snapshot

step status "status of the deployed services"
ask system
decode_status system
for s in core-dns cron central-proxy local-backend local-loadbalancer backup-client-alice; do
	check "system lists $s" listed system "$s"
done
refute "the application is not listed as a system service" listed system demoapp
ask services
decode_status services
check "services lists the application" listed services demoapp
refute "services does not list a system service" listed services central-proxy
ask containers
sx sh -c 'jq -r .RESULT /var/tmp/shared/output/containers.json | base64 -d' >"$STEP/output-containers.decoded.txt" 2>&1
check "containers lists them" grep -q '^central-proxy ' "$STEP/output-containers.decoded.txt"
ask updates
check "updates answers for them" listed updates central-proxy
snapshot

step unchanged "deploy the same again"
before=$(id_of central-proxy)
service central-proxy redeploy "$(variables central-proxy)"
check "the task succeeds" succeeded
check "it is reported unchanged" message_has "unchanged and running"
check "the container stays" test "$before" = "$(id_of central-proxy)"
snapshot

step change "change a variable"
before=$(id_of local-backend)
service local-backend redeploy "$(variables local-backend | sed 's/"64M"/"96M"/')"
check "the task succeeds" succeeded
refute "the container is replaced" test "$before" = "$(id_of local-backend)"
check "with the new memory limit" test "$(d docker inspect -f '{{.HostConfig.Memory}}' "$(id_of local-backend)")" = 100663296
check "the proxy still reaches it" wait_for 30 serves diag.safebox.local '<html'
snapshot

step new-route "publish a second application"
second=$(echo "$app" | sed 's/demoapp/otherapp/g')
service otherapp deploy "$second"
check "otherapp is deployed" succeeded
# the same variables, with one more route and its rule
proxy=$(variables central-proxy | docker exec -i "$NAME" docker exec -i "$(scheduler)" jq '
	.NETWORK_POLICY += [{FROM: ["central-proxy"], TO: ["otherapp"], PORT: 80, PROTO: "tcp"}]
	| .FILES += [{PATH: "/etc/user/config/central-proxy/domains/other.test.yml", CONTENT: {http: {
	    routers: {other: {entryPoints: ["https"], rule: "Host(`other.test`)", service: "other", tls: {}}},
	    services: {other: {loadBalancer: {servers: [{url: "http://otherapp:80"}]}}}}}}]')
service central-proxy redeploy "$proxy"
check "the task succeeds" succeeded
check "the new domain is served" wait_for 60 serves_tls other.test this-is-otherapp
check "the first one still is" wait_for 30 serves_tls demo.test this-is-demoapp
snapshot

step stopped "a stopped service is deployed again"
d docker stop "$(name_of cron)" >/dev/null
refute "cron is down" is_running cron
service cron redeploy "$cron_job"
check "the task succeeds" succeeded
check "cron runs again" is_running cron
snapshot

step upgrade "the upgrade task on a system service"
before=$(id_of core_dns)
ask_upgrade='{"NAME":"core-dns"}'
sx rm -f /var/tmp/shared/output/upgrade-core-dns.json
place upgrade "$ask_upgrade" upgrade
check "the upgrade finishes" wait_for 180 sx jq -e '.STATUS == "2"' /var/tmp/shared/output/upgrade-core-dns.json
answer upgrade-core-dns upgrade-core-dns
check "core_dns runs" wait_for 60 is_running core_dns
refute "as a new container" test "$before" = "$(id_of core_dns)"
snapshot

step restart "restart of the whole host"
SINCE=$(d date +%s)
docker restart "$NAME" >/dev/null
wait_for 90 d docker info
check "the scheduler watches for tasks again" wait_for 180 watching "$SINCE"
for s in network-go core_dns cron central-proxy local-backend local-loadbalancer backup-client-alice demoapp; do
	check "$s is back" wait_for 120 is_running "$s"
done
check "HTTPS works after the restart" wait_for 90 serves_tls demo.test this-is-demoapp
ask system
check "the status still lists the services" listed system central-proxy
snapshot

step errors "wrong tasks change nothing"
before=$(sx sh -c 'cat /etc/user/config/services/*.json | md5sum')
sx rm -f /var/tmp/shared/output/create_service.json
place create_service '{"NAME":"broken","ACTION":"deploy","PAYLOAD":"%%% not base64 %%%"}' create_service-broken
answer create_service create_service-broken
check "a payload which is not base64 is refused" test "$(result)" = error
service broken deploy '{"CMD":"sleep 1"}'
check "variables without an image are refused" test "$(result)" = error
service core-dns destroy
check "an unknown action is refused" test "$(result)" = error
service nosuch uninstall
check "removing an unknown service is refused" test "$(result)" = error
service service-framework uninstall
check "the framework cannot be removed" test "$(result)" = error
check "no service file changed" test "$before" = "$(sx sh -c 'cat /etc/user/config/services/*.json | md5sum')"
check "the scheduler still runs" sh -c "docker exec $NAME docker ps | grep -q framework-scheduler-"
snapshot

step cron-job "the cron job ran"
check "cron has run the job" wait_for 150 sx test -s /etc/user/data/cron/ran
sx cat /etc/user/data/cron/ran >"$STEP/cron-ran.log" 2>&1
snapshot

for s in backup-client-alice local-loadbalancer local-backend central-proxy otherapp demoapp cron core-dns; do
	step "uninstall-$s" "uninstall $s"
	container=$s
	[ "$s" = core-dns ] && container=core_dns
	service "$s" uninstall
	check "the task succeeds" succeeded
	refute "no container is left" sh -c "docker exec $NAME docker ps -a --format '{{.Names}}' | grep -qE '^$container(-[0-9a-f]{8})?\$'"
	refute "no service file is left" sx test -e "/etc/user/config/services/$s.json"
	snapshot
done

step final-state "status after everything is removed"
ask system
decode_status system
check "only the framework is listed" sx jq -e '.INSTALLED_SERVICES | keys == ["framework"]' /var/tmp/shared/output/system.json
check "no address of a removed service is left" sh -c "! docker exec $NAME docker exec $(scheduler) grep -qE ' (coredns|central-proxy|local-backend|local-loadbalancer|demoapp|otherapp)( |\$)' /etc/system/data/dns/hosts.local"
check "no rule is left" sx jq -e '(.policies // []) | length == 0' /etc/user/config/networks.json
check "the data of the backup is kept" sx test -d /etc/user/data/backup/clients/alice/ssh
snapshot
d docker logs "$(scheduler)" >"$LOG_DIR/scheduler-full.log" 2>&1
d docker logs network-go >"$LOG_DIR/network-go-full.log" 2>&1

say ""
say "passed $passed, failed $failed"
say "logs: $LOG_DIR"
[ "$failed" = 0 ]
