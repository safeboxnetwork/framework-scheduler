#!/bin/sh
# Processes the NETWORK_POLICY and DOMAINS arrays of the containers of a service
# file: the rules go into networks.json, which network-go applies, and each
# domain becomes a route file of Traefik.
#
#   network-policy.sh apply <name>    for <name>.json of the service folder
#   network-policy.sh remove <name>   take away what came from it
#   network-policy.sh sync            apply every service file, and remove what
#                                     belongs to a file which is gone
#
# Rules have the "origin" scheduler:<name>, route files a first line which names
# <name>. Only those are changed: rules and files written by hand stay.

SERVICE_DIR=${SERVICE_DIR:-/etc/user/config/services}
NETWORKS_FILE=${NETWORKS_CONFIG_PATH:-/etc/user/config/networks.json}
PROXY_NAME=${PROXY_NAME:-central-proxy}
DOMAINS_DIR=${PROXY_DOMAINS_DIR:-/etc/user/config/central-proxy/domains}
MARK="# framework-scheduler:"

warn() { echo "WARNING: $*"; }

# Input: a service file. Output: the rules of its NETWORK_POLICY entries, with
# the fields service-exec would write.
POLICIES='
def list: if . == null or . == "" or . == "null" then [] elif type == "array" then . else [.] end;
def str: if . == null or . == "null" then "" else tostring end;
(.main.SERVICE_NAME | str | if . == "" then "null" else . end) as $service
| [ .containers[]? | . as $c
    | ($c.SELECTOR | str) as $selector
    | $c.NETWORK_POLICY | list[] | . as $p
    | ($p.FROM | list | join(" ") | if . == "" then $selector else . end) as $from
    | ($p.TO | list | join(" ") | if . == "" then $selector else . end) as $to
    | select($from != "" or $to != "")
    | ([$p.PORT] + ($p.PORTS | list) | map(select(. != null and . != "") | tonumber) | map(select(. > 0)) | unique) as $ports
    | (if ($ports | length) == 0 then [0] else $ports end)[] as $port
    | { name: ($c.NAME | str), service_name: $service, iface: ($p.IFACE | str), nat: ($p.NAT | str),
        from: $from, to: $to, port: $port, proto: ($p.PROTO | str), origin: $origin }
    | with_entries(select(.key == "proto" or (.value != "" and .value != 0)))
    | select(.name != null) ]
'

# Input: a service file. Output: {errors, warnings, routes: {domain: config}}
ROUTES='
def list: if . == null or . == "" or . == "null" then [] elif type == "array" then . else [.] end;
def str: if . == null or . == "null" then "" else tostring end;
def is_domain: type == "string" and test("^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$");
def check($c):
  . as $d
  | if type != "object" then "an entry of DOMAINS is not an object"
    elif (.DOMAIN | str | ascii_downcase | is_domain | not) then "invalid DOMAIN \(.DOMAIN)"
    elif ([.ALIASES | list[] | str | ascii_downcase | is_domain] | all | not) then "\(.DOMAIN): invalid ALIASES"
    elif ((.PORT // 80) | tostring | test("^[0-9]{1,5}$") | not) then "\(.DOMAIN): invalid PORT \(.PORT)"
    elif ((.HOST // $c.SELECTOR) | str) == "" then "\(.DOMAIN): the container needs a SELECTOR or the entry a HOST"
    elif ((.HOST // $c.SELECTOR) | str | test("^[A-Za-z0-9_.-]+$") | not) then "\(.DOMAIN): invalid HOST"
    elif (.PATH | str | test("^(/[A-Za-z0-9._~/-]*)?$") | not) then "\(.DOMAIN): invalid PATH \(.PATH)"
    elif (.CERT_RESOLVER | str | test("^[A-Za-z0-9_-]*$") | not) then "\(.DOMAIN): invalid CERT_RESOLVER"
    elif ([.ALLOWED_NETWORK | list[] | str | test("^[0-9a-fA-F.:]+(/[0-9]{1,3})?$")] | all | not) then "\(.DOMAIN): invalid ALLOWED_NETWORK"
    elif (.BASIC_AUTH != null and .BASIC_AUTH != false and .BASIC_AUTH != "" and
          ((.BASIC_AUTH | type) != "array" or ([.BASIC_AUTH[] | type == "string" and test("^[^:]+:.+")] | all | not)))
      then "\(.DOMAIN): BASIC_AUTH has to be a list of \"user:password-hash\""
    else null end;

# does a rule of the container let the proxy reach this port?
def reachable($c; $port):
  [ $c.NETWORK_POLICY | list[]
    | select([.FROM | list[] | tostring | split(" ")[]] | any(. == $proxy or . == "any" or . == "public"))
    | [.PORT] + (.PORTS | list) | map(select(. != null and . != "") | tostring)
    | select(length == 0 or index([$port])) ] | length > 0;

[ .containers[]? | . as $c | $c.DOMAINS | list[] | . as $d | {d: $d, c: $c, error: ($d | check($c))} ]
| { errors: [ .[] | .error | values ],
    entries: [ .[] | select(.error == null) | .c as $c | .d
      | { domain: (.DOMAIN | ascii_downcase),
          aliases: [.ALIASES | list[] | ascii_downcase],
          host: ((.HOST // $c.SELECTOR) | str),
          port: ((.PORT // 80) | tostring),
          path: (.PATH | str),
          https: (.HTTPS != false and .HTTPS != "false"),
          resolver: (if .CERT_RESOLVER == null then "letsencrypt" else .CERT_RESOLVER end),
          allow: [.ALLOWED_NETWORK | list[]],
          users: (.BASIC_AUTH | if type == "array" then . else [] end),
          c: $c } ] }
| { errors,
    warnings: [ .entries[] | . as $e | select(reachable($e.c; $e.port) | not)
      | "\($e.domain): no NETWORK_POLICY lets \($proxy) reach \($e.host):\($e.port)" ],
    routes: (.entries | group_by(.domain) | map(
      . as $group
      | (.[0].domain | gsub("[^a-z0-9]"; "-")) as $slug
      | { key: .[0].domain,
          value: (reduce range(0; $group | length) as $i ({routers: {}, middlewares: {}, services: {}};
            $group[$i] as $e
            | (if $i == 0 then $slug else "\($slug)-\($i)" end) as $n
            | ([$e.domain] + $e.aliases | map("Host(`\(.)`)") | join(" || ")) as $hosts
            | (if $e.path == "" then $hosts else "(\($hosts)) && PathPrefix(`\($e.path)`)" end) as $rule
            | ((if ($e.allow | length) > 0 then ["\($n)-allow"] else [] end)
               + (if ($e.users | length) > 0 then ["\($n)-auth"] else [] end)) as $guards
            | ({rule: $rule, service: $n} + (if ($guards | length) > 0 then {middlewares: $guards} else {} end)) as $router
            | if $e.https then
                .routers["\($n)-http"] = {entryPoints: ["http"], rule: $rule, service: $n, middlewares: ["\($slug)-redirect"]}
                | .middlewares["\($slug)-redirect"] = {redirectScheme: {scheme: "https", permanent: true}}
                | .routers[$n] = ($router + {entryPoints: ["https"],
                    tls: (if $e.resolver == "" then {} else {certResolver: $e.resolver} end)})
              else
                .routers[$n] = ($router + {entryPoints: ["http"]})
              end
            | if ($e.allow | length) > 0 then .middlewares["\($n)-allow"] = {ipAllowList: {sourceRange: $e.allow}} else . end
            | if ($e.users | length) > 0 then .middlewares["\($n)-auth"] = {basicAuth: {users: $e.users}} else . end
            | .services[$n] = {loadBalancer: {servers: [{url: "http://\($e.host):\($e.port)"}]}}
          ) | with_entries(select(.value != {})) | {http: .}) } ) | from_entries) }
'

# set_rules NAME FILE - replaces the rules of NAME with those of FILE, and drops
# the copies which service-exec records when it starts a container, also the
# copies of rules which are no longer declared
set_rules() {
    # nothing to add and nothing to take away: the file is not even created
    [ -s "$NETWORKS_FILE" ] || [ "$(jq 'length' "$2")" != "0" ] || return 0
    mkdir -p "$(dirname "$NETWORKS_FILE")"
    (
        # the lock of service-exec
        flock 9 || exit 1
        CURRENT="$WORK/networks"
        if [ -s "$NETWORKS_FILE" ]; then
            cp "$NETWORKS_FILE" "$CURRENT"
        else
            echo '{}' >"$CURRENT"
        fi
        jq --arg origin "scheduler:$1" --slurpfile new "$2" '
            def key: [.service_name, .from, .to, (.port // 0), (.proto // ""), (.iface // ""), (.nat // "")];
            # what is declared now, and what was declared before
            ($new[0] + [(.policies // [])[] | select(.origin == $origin)] | map(key)) as $mine
            | .networks //= {} | .ips //= {}
            | .policies = [ (.policies // [])[]
                | select(.origin != $origin)
                | select(.origin != null or (key as $k | any($mine[]; . == $k) | not)) ] + $new[0]
        ' "$CURRENT" >"$WORK/updated" || exit 1
        [ "$(jq -cS . "$CURRENT")" = "$(jq -cS . "$WORK/updated")" ] && exit 0
        cp "$WORK/updated" "$NETWORKS_FILE.new" && chmod 644 "$NETWORKS_FILE.new" &&
            mv "$NETWORKS_FILE.new" "$NETWORKS_FILE"
    ) 9>"$NETWORKS_FILE.lock" || warn "cannot update $NETWORKS_FILE"
}

owner_of() { sed -n "1s/^$MARK //p" "$1" 2>/dev/null | tr -d '\r'; }

# set_routes NAME FILE - writes the route files of NAME from the routes of FILE,
# and removes the ones it no longer declares
set_routes() {
    local DOMAIN TARGET OLD
    for DOMAIN in $(jq -r '.routes | keys[]' "$2"); do
        TARGET="$DOMAINS_DIR/$DOMAIN.yml"
        if [ -e "$TARGET" ] && [ "$(owner_of "$TARGET")" != "$1" ]; then
            OLD="$(owner_of "$TARGET")"
            warn "$DOMAIN is not changed, $TARGET belongs to ${OLD:-a file written by hand}"
            continue
        fi
        mkdir -p "$DOMAINS_DIR"
        # JSON is YAML too
        { echo "$MARK $1" && jq --arg d "$DOMAIN" '.routes[$d]' "$2"; } >"$WORK/route"
        cmp -s "$WORK/route" "$TARGET" && continue
        cp "$WORK/route" "$TARGET.new" && mv "$TARGET.new" "$TARGET" && echo "domain $DOMAIN -> $TARGET" ||
            warn "cannot write $TARGET"
    done
    for TARGET in "$DOMAINS_DIR"/*.yml; do
        [ -e "$TARGET" ] && [ "$(owner_of "$TARGET")" = "$1" ] || continue
        DOMAIN=$(basename "$TARGET" .yml)
        jq -e --arg d "$DOMAIN" '.routes | has($d)' "$2" >/dev/null || { rm -f "$TARGET" && echo "domain $DOMAIN removed"; }
    done
}

apply() {
    local FILE="$SERVICE_DIR/$1.json"
    [ -f "$FILE" ] || return 0
    if ! jq --arg origin "scheduler:$1" "$POLICIES" "$FILE" >"$WORK/policies" 2>"$WORK/error"; then
        warn "$1.json: NETWORK_POLICY cannot be processed: $(cat "$WORK/error")"
    else
        set_rules "$1" "$WORK/policies"
    fi
    if ! jq --arg proxy "$PROXY_NAME" "$ROUTES" "$FILE" >"$WORK/routes" 2>"$WORK/error"; then
        warn "$1.json: DOMAINS cannot be processed: $(cat "$WORK/error")"
        return 1
    fi
    if [ "${QUIET:-}" != "true" ]; then
        jq -r '(.errors[] | "WARNING: not published, \(.)"), (.warnings[] | "WARNING: \(.)")' "$WORK/routes"
    fi
    set_routes "$1" "$WORK/routes"
}

remove() {
    echo '[]' >"$WORK/policies"
    set_rules "$1" "$WORK/policies"
    echo '{"routes": {}}' >"$WORK/routes"
    set_routes "$1" "$WORK/routes"
}

sync_all() {
    local FILE NAME
    for FILE in "$SERVICE_DIR"/*.json; do
        [ -f "$FILE" ] && apply "$(basename "$FILE" .json)"
    done
    for NAME in $(
        {
            jq -r '.policies[]?.origin // empty | select(startswith("scheduler:")) | ltrimstr("scheduler:")' "$NETWORKS_FILE" 2>/dev/null
            for FILE in "$DOMAINS_DIR"/*.yml; do owner_of "$FILE"; done
        } | sort -u
    ); do
        [ -f "$SERVICE_DIR/$NAME.json" ] || remove "$NAME"
    done
}

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT

case "$1:$#" in
apply:2) apply "$2" ;;
remove:2) remove "$2" ;;
sync:1) sync_all ;;
*)
    echo "usage: $0 apply <name> | remove <name> | sync" >&2
    exit 2
    ;;
esac
