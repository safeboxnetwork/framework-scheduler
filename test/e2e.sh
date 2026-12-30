#!/bin/sh
# End-to-end test of the Go based setup in a throwaway Docker-in-Docker
# container: bootstrap, install, app deployment and removal, upgrade and
# restart. The host's own containers, networks and volumes are not touched.
#
#   TAG=go-test sh test/e2e.sh
#
# The host needs Docker with privileged containers and these local images:
#   registry.dev.format.hu/framework-scheduler:$TAG
#   registry.dev.format.hu/network-go:$TAG
#   registry.dev.format.hu/web-installer:latest
# The test pulls the service images and clones the service repositories, so it
# needs network access. DOCKER_REGISTRY_URL (default safebox), _USERNAME and
# _PASSWORD select the registry, as for an installation.
# KEEP=1 leaves the Docker-in-Docker container running for inspection.
set -u

TAG=${TAG:-go-test}
NAME=${NAME:-safebox-e2e}
REG=registry.dev.format.hu
export DOCKER_REGISTRY_URL=${DOCKER_REGISTRY_URL:-safebox}
export DOCKER_REGISTRY_USERNAME=${DOCKER_REGISTRY_USERNAME:-}
export DOCKER_REGISTRY_PASSWORD=${DOCKER_REGISTRY_PASSWORD:-}
SCHEDULER_IMAGE=$DOCKER_REGISTRY_URL/framework-scheduler:$TAG
passed=0
failed=0

cleanup() { [ "${KEEP:-}" = 1 ] || docker rm -f -v "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT
trap 'exit 130' INT TERM

ok() {
	passed=$((passed + 1))
	echo "  ok    $1"
}
bad() {
	failed=$((failed + 1))
	echo "  FAIL  $1"
}
# check DESCRIPTION COMMAND... - the command succeeds
check() {
	d=$1
	shift
	if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
refute() {
	d=$1
	shift
	if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi
}
# wait_for SECONDS COMMAND...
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

# d runs a command in the Docker-in-Docker host
d() { docker exec "$NAME" "$@"; }
dsh() { docker exec "$NAME" sh -c "$1"; }

scheduler() { d docker ps --filter name=framework-scheduler --filter status=running --format '{{.Names}}' | head -1; }
running() { d docker ps --format '{{.Names}}' | grep -E "^$1(-[0-9a-f]{8}|-[0-9]+)?\$" | head -1; }
is_running() { [ -n "$(running "$1")" ]; }
sx() { d docker exec "$(scheduler)" "$@"; }
# task NAME JSON - writes a task file as the web UI does
task() {
	printf '%s' "$2" | docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c "cat > /var/tmp/shared/input/$1.json"
}
output() { sx cat "/var/tmp/shared/output/$1.json"; }
output_has() { output "$1" | tr -d ' \n' | grep -q "$2"; }
networks_json() { sx cat /etc/user/config/networks.json; }
policies() { sx jq -c ".policies[] | select($1)" /etc/user/config/networks.json; }
rules() { d iptables -S NETGO-FORWARD; }

# tcp FROM_CONTAINER ADDRESS PORT - opens a connection from its namespace
tcp() { d docker run --rm --network "container:$1" alpine nc -z -w 3 "$2" "$3"; }
ip_of() { d docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$1" | awk '{print $1}'; }

echo "== start Docker-in-Docker"
docker rm -f -v "$NAME" >/dev/null 2>&1
# The inner Docker must stay out of the address ranges of the platform: its own
# default would be 172.18.0.0/16, where the smarthost networks are.
docker run -d --privileged --name "$NAME" -e DOCKER_TLS_CERTDIR= docker:dind \
	--bip=10.213.0.1/24 --default-address-pool base=10.214.0.0/16,size=24 >/dev/null || exit 1
wait_for 90 d docker info || {
	docker logs "$NAME" | tail -20
	exit 1
}
d docker version --format 'Docker {{.Server.Version}}'
docker save "$REG/framework-scheduler:$TAG" "$REG/network-go:$TAG" "$REG/web-installer:latest" | docker exec -i "$NAME" docker load >/dev/null
for image in framework-scheduler:$TAG network-go:$TAG web-installer:latest; do
	d docker tag "$REG/$image" "$DOCKER_REGISTRY_URL/$image"
done
d docker pull -q alpine >/dev/null

echo "== bootstrap"
docker exec -e DOCKER_REGISTRY_URL -e DOCKER_REGISTRY_USERNAME -e DOCKER_REGISTRY_PASSWORD "$NAME" \
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
	-e DOCKER_REGISTRY_URL -e DOCKER_REGISTRY_USERNAME -e DOCKER_REGISTRY_PASSWORD \
	-e "FRAMEWORK_SCHEDULER_VERSION=$TAG" -e "NETWORK_GO_VERSION=$TAG" \
	"$SCHEDULER_IMAGE" >/dev/null 2>&1
check "scheduler runs" wait_for 120 sh -c "docker exec $NAME docker ps --format '{{.Names}}' | grep -q framework-scheduler"
check "network-go runs" wait_for 120 is_running network-go
check "webserver runs" wait_for 180 is_running webserver
framework=/etc/user/config/services/service-framework.json
check "service-framework.json has three containers" sx sh -c "[ \$(jq '.containers | length' $framework) = 3 ]"
check "the scheduler of the file keeps running after an install (UPGRADE)" sx sh -c "jq -e '.containers[0].ENVS[] | select(.UPGRADE == \"true\")' $framework"
refute "the registry password is not repeated in DOCKER_REGISTRY_ENVS" sx grep -q DOCKER_REGISTRY_ENVS $framework
check "network-go has its capabilities" sh -c "docker exec $NAME docker inspect -f '{{.HostConfig.NetworkMode}} {{.HostConfig.PidMode}} {{.HostConfig.CapAdd}}' network-go | grep -q 'host host.*NET_ADMIN.*SYS_ADMIN.*SYS_PTRACE'"
check "the scheduler is not privileged" sh -c "[ \"\$(docker exec $NAME docker inspect -f '{{.HostConfig.Privileged}} {{.HostConfig.CapAdd}} {{.HostConfig.PidMode}}' $(scheduler))\" = 'false [] ' ]"
check "network-go uses the host's iptables lock" d test -f /run/xtables.lock
check "network-go writes its log" wait_for 30 sx test -s /etc/system/log/network-go/network-go.log

echo "== no docker command: the Engine API"
refute "the scheduler has no docker command" sx sh -c 'command -v docker'
# a private registry, as the scheduler and service-exec use one
d docker pull -q registry:2 >/dev/null
d docker pull -q httpd:alpine >/dev/null
dsh 'mkdir -p /auth && docker run --rm httpd:alpine htpasswd -Bbn tester s3cret >/auth/htpasswd &&
	docker run -d --name registry -p 5000:5000 -v /auth:/auth -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=e2e \
	-e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd registry:2' >/dev/null
sleep 3
dsh 'echo s3cret | docker login localhost:5000 -u tester --password-stdin && docker tag alpine localhost:5000/e2e:1 &&
	docker push -q localhost:5000/e2e:1 && docker logout localhost:5000 && docker rmi localhost:5000/e2e:1' >/dev/null 2>&1
# api COMMANDS - runs the functions of docker-api.sh with their own config.json
api() { sx sh -c "export DOCKER_CONFIG=/tmp/e2e-docker; . /scripts/docker-api.sh; $1"; }
refute "a pull without a login fails" api 'image_pull localhost:5000/e2e:1'
refute "a wrong password is refused" api 'registry_login localhost:5000 tester wrong'
check "login and pull" api 'registry_login localhost:5000 tester s3cret && image_pull localhost:5000/e2e:1'
check "the pulled image has its digest" api 'image_digest localhost:5000/e2e:1 | grep -q "^sha256:"'
check "a container is pulled and started" api 'd=$(container_run e2e-run "{\"Image\":\"localhost:5000/e2e:1\",\"Cmd\":[\"sleep\",\"60\"]}") && [ "$(container_get e2e-run .State.Status)" = running ]'
check "it is renamed and removed" api 'container_rename e2e-run e2e-old && container_remove e2e-old && [ -z "$(container_get e2e-old .Name)" ]'
check "a volume is created and removed" api '[ "$(volume_create e2e-vol)" = e2e-vol ] && volume_remove e2e-vol'
sx rm -rf /tmp/e2e-docker
d docker rm -f -v registry >/dev/null

echo "== install"
task install '{"SMARTHOST_PROXY":"yes","LOCAL_PROXY":"yes","LOCAL_BACKEND":"no","CRON":"yes","VPN_PROXY":"no","DOMAIN":"localhost","LETSENCRYPT_MAIL":"admin@example.com","LETSENCRYPT_SERVERNAME":"letsencrypt","SELF_SIGNED_CERTIFICATE":"true","USER_AUTH":"no","REMOTE_ACCESS":"no"}'
check "install finishes" wait_for 900 output_has install '"INSTALL_STATUS":"[12]"'
for c in core_dns smarthost_loadbalancer smarthost_backend-1 smarthost_backend-2 localloadbalancer cron; do
	check "$c runs" wait_for 180 is_running "$c"
done
refute "no firewall containers were started" sh -c "docker exec $NAME docker ps -a --format '{{.Image}}' | grep -q '/firewall'"
check "firewall files became policies" sh -c "[ \$(docker exec $NAME docker exec $(scheduler) jq '[.policies[] | select(.origin)] | length' /etc/user/config/networks.json) -ge 8 ]"
check "network-go wrote its rules" wait_for 90 sh -c "docker exec $NAME iptables -S NETGO-FORWARD | grep -q 'smarthost loadbalancer access smarthost backends'"

lb=$(running smarthost_loadbalancer)
be=$(running smarthost_backend-1)
web=$(running webserver)
dns=$(running core_dns)
check "loadbalancer reaches backend 80" wait_for 60 tcp "$lb" "$(ip_of "$be")" 80
check "loadbalancer resolves through core-dns" wait_for 60 d docker run --rm --network "container:$lb" alpine nslookup -type=a smarthostbackend-1 "$(ip_of "$dns")"
refute "webserver does not reach the backend" tcp "$web" "$(ip_of "$be")" 80

task system '{}'
check "the system task lists the running containers" wait_for 90 output_has system '"running":"[^"]*#Up'
task updates '{}'
check "the updates task compares images" wait_for 300 output_has updates '"\(uptodate\|update\)":"[a-z]'

echo "== deploy an application"
payload=$(printf '%s' '{"DOMAIN":"files.localhost","FILEBROWSER_USER":"tester","FILEBROWSER_PASS":"e2e-password-123456"}' | base64 | tr -d '\n')
task deployment "{\"NAME\":\"filebrowser\",\"ACTION\":\"deploy\",\"PAYLOAD\":\"$payload\"}"
check "filebrowser runs" wait_for 600 is_running filebrowser
check "deployment reports success" wait_for 120 output_has deploy-filebrowser '"STATUS":"2"'
check "its policy is recorded" wait_for 60 sh -c "docker exec $NAME docker exec $(scheduler) grep -q '\"origin\": \"firewall-filebrowser\"' /etc/user/config/networks.json"
fb=$(running filebrowser)
fbip=$(ip_of "$fb")
check "backend reaches filebrowser" wait_for 90 tcp "$be" "$fbip" 80
refute "loadbalancer does not reach filebrowser" tcp "$lb" "$fbip" 80

task services '{}'
check "the services task lists the application" wait_for 90 output_has services '"running":"filebrowser'

echo "== upgrade the framework"
old=$(scheduler)
oldweb=$(running webserver)
task upgrade '{"NAME":"framework"}'
check "a new scheduler replaces the old one" wait_for 300 sh -c "docker exec $NAME docker ps --format '{{.Names}}' | grep -qx framework-scheduler && ! docker exec $NAME docker ps -a --format '{{.Names}}' | grep -qx '$old'"
check "network-go runs after the upgrade" wait_for 90 is_running network-go
check "webserver was replaced" wait_for 120 sh -c "w=\$(docker exec $NAME docker ps --format '{{.Names}}' | grep '^webserver'); [ -n \"\$w\" ] && [ \"\$w\" != '$oldweb' ]"
check "backend still reaches filebrowser" wait_for 60 tcp "$be" "$fbip" 80
old=$(scheduler)
oldid=$(d docker inspect -f '{{.Id}}' "$old")
task upgrade '{"NAME":"framework"}'
check "a second upgrade leaves a running scheduler" wait_for 300 sh -c "id=\$(docker exec $NAME docker inspect -f '{{.Id}}' framework-scheduler 2>/dev/null); [ -n \"\$id\" ] && [ \"\$id\" != '$oldid' ]"
check "no retiring scheduler is left" wait_for 60 sh -c "! docker exec $NAME docker ps -a --format '{{.Names}}' | grep -q retiring"

echo "== restart the host's Docker"
docker restart "$NAME" >/dev/null
check "Docker is back" wait_for 120 d docker info
check "scheduler is back" wait_for 120 sh -c "docker exec $NAME docker ps --format '{{.Names}}' | grep -q framework-scheduler"
check "network-go is back" wait_for 120 is_running network-go
for c in smarthost_loadbalancer smarthost_backend-1 filebrowser; do
	check "$c is back" wait_for 180 is_running "$c"
done
be=$(running smarthost_backend-1)
lb=$(running smarthost_loadbalancer)
fbip=$(ip_of "$(running filebrowser)")
check "rules are applied again" wait_for 120 tcp "$be" "$fbip" 80
check "loadbalancer reaches backend again" wait_for 120 tcp "$lb" "$(ip_of "$be")" 80
refute "loadbalancer still does not reach filebrowser" tcp "$lb" "$fbip" 80

echo "== remove the application"
task deployment '{"NAME":"filebrowser","ACTION":"uninstall"}'
check "uninstall finishes" wait_for 300 output_has uninstall-filebrowser '"STATUS":"2"'
refute "filebrowser is gone" is_running filebrowser
check "its policies are gone" sh -c "! docker exec $NAME docker exec $(scheduler) grep -q filebrowser /etc/user/config/networks.json"
check "its rules are gone" wait_for 60 sh -c "! docker exec $NAME iptables -S NETGO-FORWARD | grep -qi filebrowser"

echo "== migration: an installation without networks.json"
be=$(running smarthost_backend-1)
lb=$(running smarthost_loadbalancer)
beip=$(ip_of "$be")
check "backend is open before" wait_for 90 tcp "$lb" "$beip" 80
d docker stop network-go >/dev/null
sx rm /etc/user/config/networks.json
d iptables -F NETGO-FORWARD
refute "without rules the backend is closed" tcp "$lb" "$beip" 80
d docker restart "$(scheduler)" >/dev/null
check "the scheduler starts network-go again" wait_for 120 is_running network-go
check "the firewall files are recorded again" wait_for 90 sh -c "[ \$(docker exec $NAME docker exec $(scheduler) jq '[.policies[] | select(.origin)] | length' /etc/user/config/networks.json) -ge 8 ]"
check "backend is open again" wait_for 90 tcp "$lb" "$beip" 80
tcp "$lb" "$beip" 80 || {
	echo "  --- diagnostics: $lb -> $be ($beip)"
	d docker ps --format '{{.Names}} {{.Status}}'
	for c in "$lb" "$be"; do d docker inspect -f '{{.Name}}{{range $k, $v := .NetworkSettings.Networks}} {{$k}}={{$v.IPAddress}}{{end}}' "$c"; done
	sx cat /etc/system/data/dns/hosts.local
	policies 'true'
	rules
	d iptables -t raw -S NETGO-RAW
	sx tail -30 /etc/system/log/network-go/network-go.log
}

echo "== VPN firewall files (without a VPN)"
sx sh -c 'cd /tmp && { [ -d wireguard-proxy-client ] || git clone -q https://github.com/safeboxnetwork/wireguard-proxy-client.git; } && cp wireguard-proxy-client/firewall-*.json /etc/user/config/services/'
d docker network create --subnet 172.19.250.0/24 vpn-test >/dev/null
d docker run -d --name wireguardproxy --network vpn-test alpine sleep 900 >/dev/null
for f in firewall-vpn-smarthost-loadbalancer firewall-vpn-proxy-postrouting firewall-vpn-proxy-prerouting; do
	sx /scripts/service-exec.sh "$f" start >/dev/null 2>&1 || bad "$f"
done
pid=$(d docker inspect -f '{{.State.Pid}}' wireguardproxy)
nsrules() { d docker exec network-go nsenter -t "$pid" -n iptables -t nat -S "$1"; }
check "prerouting: DNAT from wg0 in the VPN container" wait_for 90 sh -c "docker exec $NAME docker exec network-go nsenter -t $pid -n iptables -t nat -S NETGO-PREROUTING | grep -q -- '-i wg0 .*--dport 443 .*DNAT'"
check "postrouting: masquerade towards the loadbalancer" sh -c "docker exec $NAME docker exec network-go nsenter -t $pid -n iptables -t nat -S NETGO-POSTROUTING | grep -q -- '--dport 80 .*MASQUERADE'"
check "VPN container reaches the loadbalancer" wait_for 60 tcp wireguardproxy "$(ip_of "$lb")" 80
sx sh -c 'mkdir -p /etc/user/secret/vpn-proxy && touch /etc/user/secret/vpn-proxy/wg0.conf'
task check_vpn '{}'
check "check_vpn sees the VPN container" wait_for 90 output_has check_vpn '"STATUS":"1"'
d docker rm -f wireguardproxy >/dev/null

# Saving a domain makes the proxy scheduler restart the proxies, so this is the
# last step of the Go setup.
echo "== remote access"
remote() {
	task settings "{\"USER_AUTH\":\"yes\",\"AUTH_USERNAME\":\"tester\",\"AUTH_PASSWORD\":\"e2e-password-1\",\"ENABLE_GUARD\":\"no\",\"REMOTE_ACCESS\":\"$1\"}"
}
recorded() { sx awk '$2 == "safebox-webserver" {print $1}' /etc/system/data/dns/hosts.local; }
# a replaced webserver can get any free address: move it away from the usual one
webip=172.19.255.20
d docker network disconnect framework-network "$(running webserver)"
d docker network connect --ip "$webip" framework-network "$(running webserver)"
be=$(running smarthost_backend-1)
lb=$(running smarthost_loadbalancer)
remote box.example.com
check "remote access records its rule" wait_for 90 sh -c "docker exec $NAME docker exec $(scheduler) grep -q firewall-safebox /etc/user/config/networks.json"
check "backend reaches the webserver" wait_for 60 tcp "$be" "$webip" 8080
check "the hosts file has the webserver's address" sh -c "[ '$(recorded)' = '$webip' ]"
remote ""
check "disabling it removes the rule" wait_for 120 sh -c "! docker exec $NAME docker exec $(scheduler) grep -q firewall-safebox /etc/user/config/networks.json"
check "its iptables rule is gone" wait_for 60 sh -c "! docker exec $NAME iptables -S NETGO-FORWARD | grep -q 'proxy for safebox webserver'"
check "backend no longer reaches the webserver" wait_for 60 sh -c "! docker exec $NAME docker run --rm --network container:$be alpine nc -z -w 3 $webip 8080"

echo "== network-go log"
sx grep -cE '\[(ERROR|WARN)\]' /etc/system/log/network-go/network-go.log
sx grep -E '\[(ERROR|WARN)\]' /etc/system/log/network-go/network-go.log | sed -E 's/^[^[]*//' | sort | uniq -c | sort -rn | head -15

echo "== $passed passed, $failed failed"
[ "$failed" = 0 ]
