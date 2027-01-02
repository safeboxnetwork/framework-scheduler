#!/bin/sh
# Installs from the installation.json of the web page with PROXY_ENGINE=traefik,
# in Docker-in-Docker on a Linux host with privileged containers. The host needs:
#
#   framework-scheduler:$TAG (built from this folder), network-go:$NETWORK_GO_TAG,
#   web-installer:latest, core-dns:latest, cron:latest, traefik:v3.8.2,
#   docker:dind
set -u

TAG=${TAG:-tmpl}
NETWORK_GO_TAG=${NETWORK_GO_TAG:-dev}
NAME=${NAME:-safebox-install}
REG=${REG:-registry.dev.format.hu}
LOG=${LOG:-${TMPDIR:-/tmp}/safebox-install.log}
passed=0
failed=0

cleanup() { [ "${KEEP:-}" = 1 ] || docker rm -f -v "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT
trap 'exit 130' INT TERM

d() { docker exec "$NAME" "$@"; }
scheduler() { d docker ps --format '{{.Names}}' | grep '^framework-scheduler-' | head -1; }
sx() { d docker exec "$(scheduler)" "$@"; }
check() {
	desc=$1
	shift
	if "$@" >>"$LOG" 2>&1; then
		passed=$((passed + 1))
		echo "  ok    $desc"
	else
		failed=$((failed + 1))
		echo "  FAIL  $desc"
	fi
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
is_running() { d docker ps --filter status=running --format '{{.Names}}' | grep -qE "^$1(-[0-9a-f]{8})?\$"; }
code() { [ "$(d curl -sk -m 5 -o /dev/null -w '%{http_code}' --resolve "$1:443:127.0.0.1" --resolve "$1:80:127.0.0.1" "$2://$1$3")" = "$4" ]; }
# declared DOMAINS_AS_JSON - what service-framework.json declares for the web page
declared() { sx jq -e "[.containers[] | select(.NAME == \"webserver\").DOMAINS[].DOMAIN] == $1" /etc/user/config/services/service-framework.json; }
# task NAME JSON - a task file of the web page
task() {
	printf '%s' "$2" | docker exec -i "$NAME" docker exec -i "$(scheduler)" sh -c "cat > /var/tmp/shared/input/$1.json"
	wait_for 300 sx test ! -e "/var/tmp/shared/input/$1.json"
}

: >"$LOG"
echo "log: $LOG"
docker rm -f -v "$NAME" >/dev/null 2>&1
docker run -d --privileged --name "$NAME" -e DOCKER_TLS_CERTDIR= docker:dind \
	--bip=10.213.0.1/24 --default-address-pool base=10.214.0.0/16,size=24 >/dev/null || exit 1
wait_for 60 d docker info || exit 1
d apk add -q --no-cache curl || exit 1
for image in "$REG/framework-scheduler:$TAG" "$REG/network-go:$NETWORK_GO_TAG" "$REG/web-installer:latest" \
	"$REG/core-dns:latest" "$REG/cron:latest" traefik:v3.8.2; do
	docker save "$image" | docker exec -i "$NAME" docker load -q >>"$LOG" || exit 1
done

# no certificate authority is contacted from a test
d docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -e DOCKER_REGISTRY_URL="$REG" \
	-e FRAMEWORK_SCHEDULER_VERSION="$TAG" -e NETWORK_GO_VERSION="$NETWORK_GO_TAG" \
	-e PROXY_ENGINE=traefik -e ACME_CA_SERVER=https://127.0.0.1:1/directory \
	"$REG/framework-scheduler:$TAG" >>"$LOG" 2>&1
check "the scheduler watches for tasks" wait_for 180 sh -c "docker exec $NAME docker logs \$(docker exec $NAME docker ps --format '{{.Names}}' | grep '^framework-scheduler-' | head -1) 2>&1 | grep -q 'Watches established'"

echo "== install"
task install '{"USER_AUTH":"yes","AUTH_USERNAME":"zoli","AUTH_PASSWORD":"password","AUTH_PASSWORD2":"password","AUTH_ROLE":"admin","REMOTE_ACCESS":"admin.example.hu","VPN_PROXY":"yes","VPN_PASS":"43271013","VIRTUAL_SAFEBOX":"true","VIRTUAL_SAFEBOX_SERVER_IP":"10.0.12.250","VIRTUAL_SAFEBOX_SERVER_NAME":"vpn1.safebox.network","LETSENCRYPT_MAIL":"info@safebox.network","DIAGNOSTIC":"no","VPN_DOMAIN":"https://pro.safebox.network","LETSENCRYPT_SERVERNAME":"letsencrypt","DOCKER_REGISTRY_URL":"'"$REG"'","SMARTHOST_PROXY":"yes","DOMAIN":"localhost","LOCAL_BACKEND":"no","LOCAL_PROXY":"no","CRON":"yes","CREATION_DATE":"","LAST_UPDATE":""}'
check "the install finishes" wait_for 300 sx sh -c 'jq -e ".INSTALL_STATUS != \"0\"" /var/tmp/shared/output/install.json'
for s in core_dns central-proxy cron; do
	check "$s runs" wait_for 60 is_running "$s"
done
check "no load balancer without LOCAL_PROXY" sh -c "! docker exec $NAME docker ps -a --format '{{.Names}}' | grep -q local-loadbalancer"
check "no container of the old proxy" sh -c "! docker exec $NAME docker ps -a --format '{{.Names}}' | grep -qE 'smarthost|letsencrypt|domain_checker'"
check "the proxy listens on 80 and 443 itself" sh -c "docker exec $NAME docker port central-proxy | grep -q '8443/tcp -> 0.0.0.0:443'"
check "Let's Encrypt gets LETSENCRYPT_MAIL" sx jq -e '.certificatesResolvers.letsencrypt.acme.email == "info@safebox.network"' /etc/user/config/central-proxy/traefik.yml
check "user.json keeps it" sx jq -e '.letsencrypt.EMAIL == "info@safebox.network"' /etc/user/config/user.json
check "the password file has the user" sx grep -q '^zoli:' /etc/system/config/smarthost-proxy/nginx/.htpasswd
check "REMOTE_ACCESS is published" sh -c "docker exec $NAME docker exec \$(docker exec $NAME docker ps --format '{{.Names}}' | grep '^framework-scheduler-' | head -1) grep -q 'safebox-webserver:8080' /etc/user/config/central-proxy/domains/admin.example.hu.yml"
check "service-framework.json declares the domain" declared '["admin.example.hu"]'
check "no file and no rule of the old proxy" sx sh -c '! ls /etc/user/config/services/*-safebox.json && jq -e "all(.policies[]; .from != \"smarthostbackend\")" /etc/user/config/networks.json'
check "central-proxy.json declares the way to core-dns" sx jq -e '[.containers[].NETWORK_POLICY[] | select(.PORT == 53) | .PROTO] | sort == ["tcp", "udp"]' /etc/user/config/services/central-proxy.json
check "both rules are recorded" sx jq -e '[.policies[] | select(.from == "central-proxy" and .to == "coredns" and .port == 53 and .origin == "scheduler:central-proxy") | .proto] | sort == ["tcp", "udp"]' /etc/user/config/networks.json
check "the proxy reaches core-dns over TCP" wait_for 60 sh -c "docker exec $NAME sh -c 'docker exec central-proxy nc -z -w 3 \$(docker inspect -f \"{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}\" \$(docker ps --format \"{{.Names}}\" | grep ^core_dns)) 53'"
check "the proxy may reach the web page" sx jq -e 'any(.policies[]; .from == "central-proxy" and .to == "webserver" and .port == 8080)' /etc/user/config/networks.json
check "https://admin.example.hu serves the web page" wait_for 90 sh -c "docker exec $NAME curl -sk -m 5 -o /dev/null -w '%{http_code}' --resolve admin.example.hu:443:127.0.0.1 https://admin.example.hu/ | grep -qE '^(200|302)\$'"
check "and http redirects there" code admin.example.hu http / 301
# without a load balancer a client reaches the proxy through the gateway here
d curl -sk -m 5 -o /dev/null --haproxy-clientip 9.9.9.9 --resolve admin.example.hu:443:127.0.0.1 https://admin.example.hu/ >>"$LOG" 2>&1
check "a PROXY header from there is not believed" sh -c "! docker exec $NAME docker logs central-proxy 2>&1 | grep -q '^9[.]9[.]9[.]9 '"
check "the VPN gap is reported" sh -c "docker exec $NAME docker logs \$(docker exec $NAME docker ps --format '{{.Names}}' | grep '^framework-scheduler-' | head -1) 2>&1 | grep -q 'VPN proxy is not set up'"

echo "== the web page signs in itself: the proxy does not ask too"
sx sh -c 'cd /etc/user/config/services && cp -p service-framework.json /tmp/framework.json &&
	jq "(.containers[] | select(.NAME == \"webserver\")).DOMAINS[0].BASIC_AUTH = true" /tmp/framework.json >service-framework.json &&
	sh /scripts/network-policy.sh apply service-framework' >"$LOG.auth" 2>&1
check "BASIC_AUTH on the web page is reported" grep -q 'admin.example.hu: BASIC_AUTH is left off' "$LOG.auth"
check "its route asks for no password" sx sh -c '! grep -q basicAuth /etc/user/config/central-proxy/domains/admin.example.hu.yml'
check "and the page answers without one" wait_for 30 sh -c "docker exec $NAME curl -sk -m 5 -o /dev/null -w '%{http_code}' --resolve admin.example.hu:443:127.0.0.1 https://admin.example.hu/ | grep -qE '^(200|302)$'"
cat "$LOG.auth" >>"$LOG"

echo "== settings: another domain, then none"
# the settings form of the web page sends the login with the domain
login='"USER_AUTH":"yes","AUTH_USERNAME":"zoli","AUTH_PASSWORD":"password"'
task settings "{$login,\"REMOTE_ACCESS\":\"new.example.hu\"}"
check "the new domain is served" wait_for 90 sh -c "docker exec $NAME curl -sk -m 5 -o /dev/null -w '%{http_code}' --resolve new.example.hu:443:127.0.0.1 https://new.example.hu/ | grep -qE '^(200|302)\$'"
check "the old one is not" wait_for 30 code admin.example.hu https / 404
check "and service-framework.json declares the new one" declared '["new.example.hu"]'
d docker restart "$(scheduler)" >>"$LOG" 2>&1
sleep 20
check "a restart of the scheduler keeps it" declared '["new.example.hu"]'
task settings "{$login,\"REMOTE_ACCESS\":\"\"}"
check "without remote access no domain is served" wait_for 30 code new.example.hu https / 404
check "and none is declared" declared '[]'

sx cat /var/tmp/shared/output/install.json >>"$LOG" 2>&1
d docker logs "$(scheduler)" >>"$LOG" 2>&1
d docker logs central-proxy >>"$LOG" 2>&1
echo
echo "passed $passed, failed $failed"
[ "$failed" -eq 0 ]
