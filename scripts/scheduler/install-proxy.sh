#!/bin/sh
# Installation with the Traefik proxy (PROXY_ENGINE=traefik). Takes the
# installation.json of the web page, base64 encoded, and creates the system
# services it asks for from /templates/variables and the service template.

VARIABLES_DIR=${VARIABLES_DIR:-/templates/variables}
CREATE_SERVICE=${CREATE_SERVICE:-/scripts/create-service.sh}
USER_JSON=${USER_JSON:-/etc/user/config/user.json}
PROXY_SETTINGS=${PROXY_SETTINGS:-/etc/user/config/central-proxy/settings.json}

JSON=$(printf '%s' "$1" | base64 -d)
FAILED=0

# the values are data: nothing of them is run
value() { printf '%s' "$JSON" | jq -r --arg k "$1" '.[$k] // "" | tostring'; }
wanted() { case "$(value "$1" | tr '[:upper:]' '[:lower:]')" in yes | true | y) return 0 ;; esac; return 1; }

# deploy NAME [jq filter over its variables] [jq options]
deploy() {
    local NAME="$1" FILTER="${2:-.}" VARIABLES
    shift
    [ $# -gt 0 ] && shift
    VARIABLES=$(jq -c "$@" "$FILTER" "$VARIABLES_DIR/$NAME.json") &&
        sh "$CREATE_SERVICE" service "$NAME" "$VARIABLES" || {
        echo "ERROR: cannot deploy $NAME"
        FAILED=1
    }
}

MAIL=$(value LETSENCRYPT_MAIL)
RESOLVER=letsencrypt
if [ -z "$MAIL" ] || wanted SELF_SIGNED_CERTIFICATE; then
    RESOLVER=""
fi

mkdir -p "$(dirname "$PROXY_SETTINGS")" "$(dirname "$USER_JSON")"
jq -n --arg resolver "$RESOLVER" '{CERT_RESOLVER: $resolver}' >"$PROXY_SETTINGS"
if [ -n "$MAIL" ]; then
    CURRENT=$(jq -c . "$USER_JSON" 2>/dev/null)
    [ -n "$CURRENT" ] || CURRENT='{}'
    printf '%s' "$CURRENT" | jq --arg email "$MAIL" --arg server "$(value LETSENCRYPT_SERVERNAME)" \
        '. + {letsencrypt: {EMAIL: $email, SERVERNAME: $server}}' >"$USER_JSON.new" && mv "$USER_JSON.new" "$USER_JSON"
fi

deploy core-dns

# Without a load balancer the proxy itself listens on ports 80 and 443. Clients
# can then arrive through the gateway of its network, so a PROXY header from there
# is not believed. With one, the gateway is where the load balancer's connections
# come from: traffic between two networks is masqueraded.
LOCAL=false
wanted LOCAL_PROXY && LOCAL=true
deploy central-proxy '
    .LETSENCRYPT_MAIL = $mail
    | if $mail == "" then del(.FILES[].CONTENT.certificatesResolvers?) else . end
    | if $ca != "" and $mail != "" then (.FILES[].CONTENT.certificatesResolvers? | values | .letsencrypt.acme.caServer) = $ca else . end
    | if $local == "true" then . else
        .PORTS = ["80:8080", "443:8443"]
        | (.FILES[].CONTENT.entryPoints? | values | .[].proxyProtocol.trustedIPs) -= ["172.18.200.1/32"]
      end
' --arg mail "$MAIL" --arg ca "${ACME_CA_SERVER:-}" --arg local "$LOCAL"

[ "$LOCAL" = "true" ] && deploy local-loadbalancer
wanted LOCAL_BACKEND && deploy local-backend
wanted CRON && deploy cron

if wanted VPN_PROXY; then
    echo "WARNING: the VPN proxy is not set up with PROXY_ENGINE=traefik"
fi

exit $FAILED
