#!/bin/sh
# Runs the service-exec binary of this image (service-exec-go) with what the
# scheduler's tasks expect. The NETWORK_POLICY and DOMAINS arrays of the service
# file are processed first, see network-policy.sh.

cd /etc/user/config/services/ || exit 1

export HOST_FILE="${HOST_FILE:-/etc/system/data/dns/hosts.local}"
# firewall-*.json files become rules of the network-go container
export SERVICE_EXEC_FIREWALL="${SERVICE_EXEC_FIREWALL:-network-go}"
# the scheduler logs in to the registry once, at its start
unset DOCKER_REGISTRY_PASSWORD

# <file>[.containers.<name>|.networks.<name>] -> the name of the service file
NAME=${1##*/}
NAME=${NAME%%.containers.*}
NAME=${NAME%%.networks.*}
NAME=${NAME%.json}
ACTION=${2:-start}

declarations() {
    sh /scripts/network-policy.sh "$1" "$NAME" || echo "WARNING: the declarations of $NAME are incomplete"
}

case "$ACTION" in
start | restart) declarations apply ;;
esac

# The domain-check containers belong to the old proxy: with Traefik their file
# is only read for its domain.
if [ "${PROXY_ENGINE:-legacy}" = "traefik" ] &&
    jq -e '[.containers[]?] | length > 0 and all(.ROLES == "domain_checker")' "$NAME.json" >/dev/null 2>&1; then
    exit 0
fi

/usr/local/bin/service-exec "$@"
STATUS=$?

case "$ACTION" in
# once more: service-exec has recorded the rules of what it started as well
start | restart) QUIET=true declarations apply ;;
stop)
    # an uninstall of the whole file, not the stop before an upgrade
    ARGS=" $* "
    case "$1" in
    *.containers.* | *.networks.*) ;;
    *)
        if [ "$STATUS" = 0 ] && [ "${ARGS#* force }" != "$ARGS" ] && [ "${ARGS#* dns-remove }" != "$ARGS" ]; then
            declarations remove
        fi
        ;;
    esac
    ;;
esac

exit $STATUS
