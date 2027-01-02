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
status_of() { d curl -sk -m 5 -o /dev/null -w '%{http_code}' --resolve "$1:443:127.0.0.1" --resolve "$1:80:127.0.0.1" "$2://$1/"; }
answers() { [ "$(status_of "$1" "$2")" = "$3" ]; }
rules() { sx jq -e "$1" /etc/user/config/networks.json; }
route() { sx cat "/etc/user/config/central-proxy/domains/$1.yml"; }
unreachable() { ! serves_tls "$1" "$2"; }
# no certificate authority is contacted from a test
proxy_variables() {
	variables central-proxy | sed 's#"storage": "/acme/acme.json",#&"caServer": "https://127.0.0.1:1/directory",#; s#^{$#{"LETSENCRYPT_MAIL": "test@safebox.test",#'
}
ssh_answers() { d sh -c "echo | nc -w 3 127.0.0.1 $1" | grep -q SSH-2.0; }
# the variables the installer uses, or the example ones of the test
variables() { cat "$ROOT/templates/variables/$1.json" 2>/dev/null || cat "$ROOT/test/variables/$1.json"; }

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
	-e FRAMEWORK_SCHEDULER_VERSION="$TAG" -e NETWORK_GO_VERSION="$NETWORK_GO_TAG" -e PROXY_ENGINE=traefik \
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
# application NAME DOMAIN - variables of an application which publishes itself
application() {
	cat <<JSON
{"IMAGE":"busybox:stable","SELECTOR":"$1","NETWORK":"$1-net","DNS":["coredns"],
"ENTRYPOINT":"sh -c","CMD":"mkdir -p /www && echo this-is-$1 > /www/index.html && httpd -f -p 80 -h /www",
"NETWORK_POLICY":[{"FROM":["central-proxy"],"TO":["$1"],"PORT":80,"PROTO":"tcp"}],
"DOMAINS":[{"DOMAIN":"$2","PORT":80,"CERT_RESOLVER":""}]}
JSON
}
app=$(application demoapp demo.test)
service demoapp deploy "$app"
check "the task succeeds" succeeded
check "demoapp runs" is_running demoapp
check "its service file holds both arrays" file demoapp '.containers[0] | (.NETWORK_POLICY | length) == 1 and (.DOMAINS | length) == 1'
check "its rule is in networks.json before the proxy exists" rules 'any(.policies[]; .origin == "scheduler:demoapp" and .from == "central-proxy" and .to == "demoapp" and .port == 80)'
check "its route file is written" sh -c "docker exec $NAME docker exec $(scheduler) head -1 /etc/user/config/central-proxy/domains/demo.test.yml | grep -q '^# framework-scheduler: demoapp'"
snapshot

for s in central-proxy local-backend local-loadbalancer backup-client-alice; do
	step "$s" "deploy $s"
	v=$s
	[ "$s" = backup-client-alice ] && v=backup-client
	if [ "$s" = central-proxy ]; then
		service "$s" deploy "$(proxy_variables)"
	else
		service "$s" deploy "$(variables "$v")"
	fi
	check "the task succeeds" succeeded
	check "$s runs" is_running "$s"
	check "the service file is stored" file "$s" '.containers | length == 1'
	snapshot
done

step access "the services work together"
check "HTTPS reaches the application through load balancer and proxy" wait_for 60 serves_tls demo.test this-is-demoapp
check "HTTP is redirected to HTTPS" answers demo.test http 301
check "the diagnostic backend answers" wait_for 30 serves diag.safebox.local '<html'
check "also as localhost" wait_for 30 serves localhost '<html'
# on_network CONTAINER NETWORK - it is on that network and on no other
on_network() { test "$(d docker inspect -f '{{range $n, $v := .NetworkSettings.Networks}}{{$n}} {{end}}' "$(name_of "$1")")" = "$2 "; }
for s in central-proxy local-backend local-loadbalancer; do
	check "$s has a network of its own" on_network "$s" "$s"
done
check "the proxy believes the load balancer" sh -c "! docker exec $NAME docker logs central-proxy 2>&1 | grep -q '^172[.]18[.]200[.]1 .*demo[.]test'"
check "no rule is recorded twice" rules '[.policies[] | [.from, .to, .port, .proto]] | length == (unique | length)'
check "the framework file declares the rule of the web page" file service-framework 'all(.containers[]; has("NETWORK_POLICY") and has("DOMAINS"))'
check "which is in networks.json" rules 'any(.policies[]; .origin == "scheduler:service-framework" and .from == "central-proxy" and .to == "webserver" and .port == 8080)'
check "every system service file holds both arrays" sx sh -c 'for f in core-dns cron central-proxy local-backend local-loadbalancer backup-client-alice; do jq -e "all(.containers[]; has(\"NETWORK_POLICY\") and has(\"DOMAINS\"))" /etc/user/config/services/$f.json || exit 1; done'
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
service central-proxy redeploy "$(proxy_variables)"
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
proxy_before=$(id_of central-proxy)
second=$(application otherapp other.test)
service otherapp deploy "$second"
check "otherapp is deployed" succeeded
check "the new domain is served" wait_for 60 serves_tls other.test this-is-otherapp
check "the first one still is" wait_for 30 serves_tls demo.test this-is-demoapp
check "the proxy was not restarted" test "$proxy_before" = "$(id_of central-proxy)"
snapshot

step domains-only "change the domains of a running application"
before=$(id_of otherapp)
more=$(echo "$second" | sed 's#"CERT_RESOLVER":""}]#"CERT_RESOLVER":"","ALIASES":["alias.test"]},{"DOMAIN":"closed.test","CERT_RESOLVER":"","ALLOWED_NETWORK":["10.9.9.0/24"]},{"DOMAIN":"login.test","CERT_RESOLVER":"","BASIC_AUTH":["admin:$apr1$H6uskkkW$IgXLP6ewTrSuBkTrqE8wj/"]},{"DOMAIN":"acme.test"}]#')
service otherapp redeploy "$more"
check "the task succeeds" succeeded
check "the container stays" test "$before" = "$(id_of otherapp)"
check "the alias is served" wait_for 30 serves_tls alias.test this-is-otherapp
check "an allow list refuses other clients" wait_for 30 answers closed.test https 403
check "basic auth asks for a password" wait_for 30 answers login.test https 401
check "a domain without CERT_RESOLVER uses letsencrypt" sh -c "docker exec $NAME docker exec $(scheduler) grep -q '\"certResolver\": \"letsencrypt\"' /etc/user/config/central-proxy/domains/acme.test.yml"
service otherapp redeploy "$second"
check "removed domains lose their files" sx sh -c '! ls /etc/user/config/central-proxy/domains | grep -qE "closed|login|acme"'
check "and are not served" wait_for 30 answers closed.test https 404
snapshot

step rule-removed "take away the rule of a running application"
closed=$(echo "$second" | sed 's#^"NETWORK_POLICY":.*#"NETWORK_POLICY":[],#')
service otherapp redeploy "$closed"
check "the task succeeds" succeeded
check "the missing rule is reported" message_has "no NETWORK_POLICY lets central-proxy reach otherapp:80"
check "no rule of otherapp is left" rules 'all(.policies[]; (.to != "otherapp") or .from != "central-proxy")'
check "the container stays" test "$before" = "$(id_of otherapp)"
check "the proxy cannot reach it any more" wait_for 30 unreachable other.test this-is-otherapp
service otherapp redeploy "$second"
check "with the rule it is served again" wait_for 60 serves_tls other.test this-is-otherapp
snapshot

step refused "declarations which are not accepted"
thief=$(application thief demo.test)
service thief deploy "$thief"
check "the domain of another service is not taken over" message_has "demo.test is not changed"
check "it still serves its owner" wait_for 30 serves_tls demo.test this-is-demoapp
service thief redeploy "$(echo "$thief" | sed 's#demo.test","PORT":80#bad.test","ALLOWED_NETWORK":["anywhere"],"PORT":80#')"
check "an invalid entry is not published" message_has "invalid ALLOWED_NETWORK"
sx sh -c '! test -e /etc/user/config/central-proxy/domains/bad.test.yml' && ok "no file is written for it" || bad "no file is written for it"
service thief uninstall
check "removing it keeps the domain of the other" route demo.test
# a route written by hand, and what a service file which is gone left behind
route_json='{"http":{"services":{"manual":{"loadBalancer":{"servers":[{"url":"http://safebox-webserver:8080"}]}}}}}'
echo "$route_json" | docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c 'cat > /etc/user/config/central-proxy/domains/manual.test.yml'
printf '# framework-scheduler: ghost\n%s\n' "$(echo "$route_json" | sed 's/manual/ghost/')" |
	docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c 'cat > /etc/user/config/central-proxy/domains/ghost.test.yml'
sx sh -c 'f=/etc/user/config/networks.json; jq ".policies += [{from: \"central-proxy\", to: \"ghost\", port: 80, proto: \"tcp\", origin: \"scheduler:ghost\"}]" $f > $f.test && mv $f.test $f'
snapshot

step every-setting "every setting of the old proxy as DOMAINS"
sx sh -c 'mkdir -p /etc/system/config/smarthost-proxy/nginx && htpasswd -cbB /etc/system/config/smarthost-proxy/nginx/.htpasswd admin secret' 2>/dev/null
full=$(cat <<'JSON'
{"IMAGE":"busybox:stable","SELECTOR":"full","NETWORK":"full-net","DNS":["coredns"],"ENTRYPOINT":"sh -c",
"CMD":"mkdir -p /www/v1 && echo root-page > /www/index.html && echo api-page > /www/v1/index.html && echo api-x-page > /www/v1/x.html && echo own-404-page > /www/missing.html && httpd -p 81 -h /www/v1 && httpd -f -p 80 -h /www",
"NETWORK_POLICY":[{"FROM":["central-proxy"],"TO":["full"],"PORTS":[80,81],"PROTO":"tcp"}],
"DOMAINS":[
{"DOMAIN":"full.test","CERT_RESOLVER":""},
{"DOMAIN":"full.test","PATH":"/api","STRIP_PATH":true,"TARGET_PATH":"/v1","CERT_RESOLVER":""},
{"DOMAIN":"*.wild.test"},
{"DOMAIN":"moved.test","REDIRECT":"https://full.test/","REDIRECT_HTTP":"http://full.test/plain","CERT_RESOLVER":""},
{"DOMAIN":"both.test","HTTP_PORT":81,"CERT_RESOLVER":""},
{"DOMAIN":"read.test","ALLOWED_NETWORK":["10.9.9.0/24"],"ALLOW_READ":true,"CERT_RESOLVER":""},
{"DOMAIN":"auth.test","BASIC_AUTH":true,"CERT_RESOLVER":""},
{"DOMAIN":"error.test","ERROR_PAGE":"full:80/missing.html","CERT_RESOLVER":""},
{"DOMAIN":"small.test","MAX_BODY_SIZE":"1K","DEBUG":true,"CERT_RESOLVER":""},
{"DOMAIN":"names.test","ALIASES_HTTP":["h.test"],"ALIASES_HTTPS":["s.test"],"CERT_RESOLVER":""}
]}
JSON
)
# a client from outside: this host, as the test host sees it
client=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$NAME")
server=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")
full=$(printf '%s' "$full" | sed "s#^{\"DOMAIN\":\"full.test\",\"CERT_RESOLVER\":\"\"},#&\n{\"DOMAIN\":\"client.test\",\"ALLOWED_NETWORK\":[\"$client/32\"],\"CERT_RESOLVER\":\"\"},#")
service full deploy "$full"
check "the task succeeds" succeeded
from_outside() { [ "$(curl -sk -m 5 -o /dev/null -w '%{http_code}' --resolve "client.test:443:$server" https://client.test/)" = "$1" ]; }
tls_app='{"IMAGE":"traefik:v3.8.2","SELECTOR":"tlsapp","NETWORK":"tlsapp-net",
"CMD":"--entryPoints.web.address=:443 --entryPoints.web.http.tls=true --entryPoints.web.proxyProtocol.insecure=true --ping.entryPoint=web",
"NETWORK_POLICY":[{"FROM":["central-proxy"],"TO":["tlsapp"],"PORT":443,"PROTO":"tcp"}],
"DOMAINS":[{"DOMAIN":"pass.test","PORT":443,"PASSTHROUGH":true,"PROXY_PROTOCOL":true}]}'
service tlsapp deploy "$tls_app"
check "the TLS application is deployed" succeeded
# fetch URL [curl options] - through the load balancer
fetch() {
	url=$1
	shift
	host=${url#*://}
	host=${host%%/*}
	d curl -sk -m 5 --resolve "$host:443:127.0.0.1" --resolve "$host:80:127.0.0.1" "$@" "$url"
}
body() { fetch "$1" | grep -q "$2"; }
code() {
	url=$1
	want=$2
	shift 2
	[ "$(fetch "$url" -o /dev/null -w '%{http_code}' "$@")" = "$want" ]
}
location() { [ "$(fetch "$1" -o /dev/null -w '%{redirect_url}')" = "$2" ]; }
check "a domain is served" wait_for 60 body https://full.test/ root-page
check "PATH, STRIP_PATH and TARGET_PATH rewrite the request" wait_for 30 body https://full.test/api/x.html api-x-page
check "a wildcard domain" wait_for 30 body https://any.wild.test/ root-page
check "REDIRECT sends HTTPS elsewhere" location https://moved.test/ https://full.test/
check "REDIRECT_HTTP sends HTTP elsewhere" location http://moved.test/ http://full.test/plain
check "HTTP_PORT serves plain HTTP from another port" wait_for 30 body http://both.test/ api-page
check "while HTTPS uses PORT" body https://both.test/ root-page
check "ALLOW_READ lets everyone read" code https://read.test/ 200
check "but only ALLOWED_NETWORK write" code https://read.test/ 403 -X POST -d x=1
check "BASIC_AUTH asks for the password" code https://auth.test/ 401
check "BASIC_AUTH true takes the users of the password file" code https://auth.test/ 200 -u admin:secret
check "ERROR_PAGE keeps the status" code https://error.test/nothing 404
check "and serves the page" body https://error.test/nothing own-404-page
check "MAX_BODY_SIZE refuses a large upload" code https://small.test/ 413 -X POST --data-binary "$(head -c 3000 /dev/zero | tr '\0' x)"
check "ALIASES_HTTPS" body https://s.test/ root-page
check "an HTTP alias is not an HTTPS one" code https://h.test/ 404
check "ALIASES_HTTP" code http://h.test/ 301
check "PASSTHROUGH leaves TLS to the application" wait_for 60 body https://pass.test/ping OK
check "the load balancer passes the address of the client: it is allowed" wait_for 30 from_outside 200
check "another client is not" code https://client.test/ 403
check "the access log has the address of the client" sh -c "docker exec $NAME docker logs central-proxy 2>&1 | grep -q '^$client '"
d docker logs central-proxy >"$STEP/central-proxy.log" 2>&1
refute "the proxy reports no configuration error" sh -c "grep -E ' ERR ' '$STEP/central-proxy.log' | grep -viE 'acme|certificate'"
snapshot

step old-files "domain files of the old proxy"
legacy='{"main":{"SERVICE_NAME":"legacy","DOMAIN":"legacy.test"},"containers":[{"NAME":"domain_checker","ROLES":"domain_checker","IMAGE":"safebox/domain-check","ENVS":[{"PROXY":"smarthostloadbalancer"},{"TARGET":"demoapp"},{"PORT":"80"},{"DOMAIN":"legacy.test"},{"OPERATION":"CREATE"}]}]}'
echo "$legacy" | docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c 'cat > /etc/user/config/services/domain-legacy.json'
smarthost='{"DOMAIN":"old.test","LOCAL_NAME":"demoapp","HTTP_PORT":"","HTTPS_PORT":"80","REDIRECT_HTTP":"https://old.test","MAX_BODY_SIZE":"512M","ALTERNATE_LOCATION_PATH":[{"LOCAL_PATH":"other","LOCAL_NAME":"otherapp","LOCAL_PORT":"80"}]}'
sx mkdir -p /etc/user/config/smarthost-domains
echo "$smarthost" | docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c 'cat > /etc/user/config/smarthost-domains/old.test'
sx sh /scripts/service-exec.sh domain-legacy.json start >"$STEP/start.log" 2>&1
refute "no domain-check container is started" sh -c "docker exec $NAME docker ps -a --format '{{.Names}}' | grep -q domain_checker"
check "a domain-check file is published" wait_for 60 body https://legacy.test/ this-is-demoapp
check "a smarthost domain file is published" wait_for 30 body https://old.test/ this-is-demoapp
check "with its alternate location" wait_for 30 body https://old.test/other this-is-otherapp
check "their rules are recorded" rules '[.policies[] | select((.origin // "") | startswith("scheduler-domain:"))] | length >= 2'
sx rm /etc/user/config/services/domain-legacy.json /etc/user/config/smarthost-domains/old.test
sx sh /scripts/network-policy.sh sync >>"$STEP/start.log" 2>&1
check "removing the files removes the domains" wait_for 30 code https://legacy.test/ 404
check "and their rules" rules 'all(.policies[]; (.origin // "") | startswith("scheduler-domain:") | not)'
service full uninstall
check "the application with all settings is removed" succeeded
service tlsapp uninstall
check "the TLS application is removed" succeeded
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
check "what belongs to no service file is removed at start" sx sh -c '! test -e /etc/user/config/central-proxy/domains/ghost.test.yml'
check "also its rule" rules 'all(.policies[]; .origin != "scheduler:ghost")'
check "a file written by hand stays" route manual.test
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

step cron-request "a request of the cron container starts a service"
d docker rm -f "$(name_of local-backend)" >/dev/null
refute "local-backend is gone" is_running local-backend
check "the request is placed" d docker exec "$(name_of cron)" service local-backend.json
check "the scheduler starts the service" wait_for 120 is_running local-backend
check "and reports it" wait_for 60 sx jq -e '.RESULT == "ok"' /var/tmp/shared/output/start_service:local-backend.json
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
check "only the rule of the framework is left" rules 'all(.policies[]; .origin == "scheduler:service-framework")'
check "only the file written by hand is left" sx sh -c 'test "$(ls /etc/user/config/central-proxy/domains)" = manual.test.yml'
check "the data of the backup is kept" sx test -d /etc/user/data/backup/clients/alice/ssh
snapshot
d docker logs "$(scheduler)" >"$LOG_DIR/scheduler-full.log" 2>&1
d docker logs network-go >"$LOG_DIR/network-go-full.log" 2>&1

say ""
say "passed $passed, failed $failed"
say "logs: $LOG_DIR"
[ "$failed" = 0 ]
