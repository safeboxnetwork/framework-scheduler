#!/bin/sh
# Runs the service-exec binary of this image (service-exec-go) with what the
# scheduler's tasks expect from the former "docker run ... setup" command.

cd /etc/user/config/services/ || exit 1

export HOST_FILE="${HOST_FILE:-/etc/system/data/dns/hosts.local}"
# firewall-*.json files become rules of the network-go container
export SERVICE_EXEC_FIREWALL="${SERVICE_EXEC_FIREWALL:-network-go}"
# the scheduler logs in to the registry once, at its start
unset DOCKER_REGISTRY_PASSWORD

exec /usr/local/bin/service-exec "$@"
