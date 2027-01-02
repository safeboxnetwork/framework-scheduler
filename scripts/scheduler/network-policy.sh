#!/bin/sh
# Processes the NETWORK_POLICY and DOMAINS arrays of the containers of the
# service files: the rules go into networks.json, which network-go applies, and
# the domains become route files of Traefik.
#
#   network-policy.sh apply <name>    for <name>.json of the service folder
#   network-policy.sh remove <name>   take away what came from it
#   network-policy.sh sync            everything, also removing what belongs to
#                                     a file which is gone
#
# With PROXY_ENGINE=traefik the domain files of the old proxy are read too:
# service files of domain-check containers, and smarthost-domains/.
#
# Rules have an "origin" starting with "scheduler", route files a first line
# which starts with "# framework-scheduler:". Only those are changed: rules and
# files written by hand stay.

SERVICE_DIR=${SERVICE_DIR:-/etc/user/config/services}
NETWORKS_FILE=${NETWORKS_CONFIG_PATH:-/etc/user/config/networks.json}
PROXY_NAME=${PROXY_NAME:-central-proxy}
PROXY_ENGINE=${PROXY_ENGINE:-legacy}
DOMAINS_DIR=${PROXY_DOMAINS_DIR:-/etc/user/config/central-proxy/domains}
PROXY_SETTINGS=${PROXY_SETTINGS:-/etc/user/config/central-proxy/settings.json}
SMARTHOST_DOMAINS_DIR=${SMARTHOST_DOMAINS_DIR:-/etc/user/config/smarthost-domains}
HTPASSWD_FILE=${HTPASSWD_FILE:-/etc/system/config/smarthost-proxy/nginx/.htpasswd}
WEB_SERVER=${WEB_SERVER:-webserver}
MARK="# framework-scheduler:"

warn() { echo "WARNING: $*"; }

DEFS='
def list: if . == null or . == "" or . == "null" then [] elif type == "array" then . else [.] end;
def str: if . == null or . == "null" then "" else tostring end;
def words: list | map(str | split(" ")[]) | map(select(. != ""));
'

# Input: a service file. Output: the rules of its NETWORK_POLICY entries, with
# the fields service-exec would write.
POLICIES="$DEFS"'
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

# Input: a service file. Output: its domain entries, each with its owner. A file
# of domain-check containers is translated; its entries imply their rule.
SERVICE_ENTRIES="$DEFS"'
if ([.containers[]?] | length) > 0 and all(.containers[]?; .ROLES == "domain_checker") then
  if $traefik != "true" then [] else
    [ .containers[] | ([.ENVS[]? | to_entries[]] | from_entries) as $e
      | select(($e.OPERATION | str) != "DELETE")
      | ($e.DOMAIN | str) as $domain | select($domain != "" and ($domain | startswith("#") | not))
      | ($e.PORT | str) as $port
      | (($port | capture("^(?<port>[0-9]+)(?<path>/.*)?$")) // {port: $port, path: null}) as $p
      | ($e.LOCATION | str | if . == "" then . else "/" + ltrimstr("/") end) as $location
      | { owner: $owner, implied: true, entry: {
            DOMAIN: $domain, HOST: ($e.TARGET | str), PORT: $p.port,
            TARGET_PATH: ($p.path // "" | rtrimstr("/")),
            PATH: $location, STRIP_PATH: ($location != ""),
            ALLOWED_NETWORK: ($e.ALLOWED_NETWORKS | words), ALLOW_READ: true } } ]
  end
else
  [ .containers[]? | . as $c | $c.DOMAINS | list[]
    | { owner: $owner, implied: false, entry: ., selector: $c.SELECTOR, policies: ($c.NETWORK_POLICY | list) } ]
end
'

# Input: a domain file of the old proxy (see domain.sample). Output: entries.
SMARTHOST_ENTRIES="$DEFS"'
if type != "object" or (.DOMAIN | str) == "" or (.OPERATION | str) == "DELETE" then [] else
  . as $d
  | ($d.LOCAL_NAME | str | if . == "" then ($d.LOCAL_IP | str) else . end) as $host
  | ($d.HTTP_PORT | str) as $http | ($d.HTTPS_PORT | str) as $https
  | { DOMAIN: $d.DOMAIN, ALIASES_HTTP: ($d.ALIASES_HTTP | words), ALIASES_HTTPS: ($d.ALIASES_HTTPS | words),
      BASIC_AUTH: (($d.BASIC_AUTH | str | ascii_upcase) == "TRUE"), DEBUG: $d.DEBUG, ALLOW_READ: true } as $common
  | [ (if $host != "" then
        $common + { HOST: $host,
          PORT: (if $https != "" then $https else $http end), HTTPS: ($https != ""),
          HTTP_PORT: (if $https != "" and $http != "80" then $http else "" end),
          REDIRECT: ($d.REDIRECT_HTTPS | str),
          REDIRECT_HTTP: ($d.REDIRECT_HTTP | str | if startswith("https://" + ($d.DOMAIN | str)) then "" else . end),
          ERROR_PAGE: ($d.ERROR_PAGE | str), MAX_BODY_SIZE: ($d.MAX_BODY_SIZE | str),
          ALLOWED_NETWORK: ($d.ALLOWED_NETWORK | words) }
       else empty end),
      ( $d.ALTERNATE_LOCATION_PATH | list[] | select(type == "object" and (.LOCAL_PATH | str) != "")
        | $common + {
          PATH: ("/" + (.LOCAL_PATH | str | ltrimstr("/"))), STRIP_PATH: true,
          HOST: ([.LOCAL_NAME, .LOCAL_IP, $host] | map(str) | map(select(. != "")) | .[0]),
          PORT: ([.LOCAL_PORT, $http, "80"] | map(str) | map(select(. != "")) | .[0]),
          ALLOWED_NETWORK: (.LOCAL_ALLOWED_NETWORK | words) } )
    | { owner: $owner, implied: true, entry: . } ]
end
'

# Input: all entries. Output: {errors, warnings, rules, files: {domain: {claims, config}}}
ROUTES="$DEFS"'
def is_name: . == "localhost" or test("^(\\*[.])?[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$");
def truthy: . == true or (str | ascii_downcase) == "true";
def is_url: test("^https?://[^` \t\n]+$");
def bytes: capture("^(?<n>[0-9]+)(?<u>[KkMmGg]?)") | (.n | tonumber) * ({"": 1, k: 1024, m: 1048576, g: 1073741824}[.u | ascii_downcase]);
def names: map(str | ascii_downcase);

# an entry with all defaults, or {error}
def normalize:
  .owner as $owner | .implied as $implied | .selector as $selector | (.policies // []) as $policies
  | .entry as $e
  | if ($e | type) != "object" then {error: "an entry of DOMAINS is not an object"} else
    ($e.DOMAIN | str | ascii_downcase) as $domain
    | ($e.HOST // $selector | str) as $host
    | (($e.PORT | str) | if . == "" then "80" else . end) as $port
    | ($e.HTTP_PORT | str) as $http_port
    | ($e.PATH | str) as $path
    | ($e.TARGET_PATH | str) as $target
    | ($e.ALLOWED_NETWORK | words) as $allow
    | ($e.BASIC_AUTH) as $auth
    | (if ($auth | type) == "array" then $auth elif ($auth | truthy) then $users else [] end) as $accounts
    # the web page signs in the users of the password file itself
    | (($users | length) > 0 and ($host == "safebox-webserver" or ($host | test("^" + $web + "(-[0-9a-f]{8})?$")))) as $own_login
    | ($e.REDIRECT | str) as $redirect | ($e.REDIRECT_HTTP | str) as $redirect_http
    | ($e.ERROR_PAGE | str | ltrimstr("http://")) as $error_page
    | ($e.MAX_BODY_SIZE | str) as $max
    | ($e.ALIASES | words | names) as $both
    | (($e.ALIASES_HTTP | words | names) + $both) as $http_names
    | (($e.ALIASES_HTTPS | words | names) + $both) as $https_names
    | (if ($domain | is_name | not) then "invalid DOMAIN \($e.DOMAIN)"
       elif ($http_names + $https_names | all(is_name) | not) then "\($domain): invalid ALIASES"
       elif ($port | test("^[0-9]{1,5}$") | not) then "\($domain): invalid PORT \($port)"
       elif ($http_port | test("^([0-9]{1,5})?$") | not) then "\($domain): invalid HTTP_PORT \($http_port)"
       elif $host == "" then "\($domain): the container needs a SELECTOR or the entry a HOST"
       elif ($host | test("^[A-Za-z0-9_.-]+$") | not) then "\($domain): invalid HOST"
       elif ($path | test("^(/[A-Za-z0-9._~/-]*)?$") | not) then "\($domain): invalid PATH \($path)"
       elif ($target | test("^(/[A-Za-z0-9._~/-]*)?$") | not) then "\($domain): invalid TARGET_PATH \($target)"
       elif ($e.CERT_RESOLVER | str | test("^[A-Za-z0-9_-]*$") | not) then "\($domain): invalid CERT_RESOLVER"
       elif ($allow | all(test("^[0-9a-fA-F.:]+(/[0-9]{1,3})?$")) | not) then "\($domain): invalid ALLOWED_NETWORK"
       elif ($auth != null and $auth != false and $auth != "" and ($accounts | length) == 0 and ($auth | truthy))
         then "\($domain): BASIC_AUTH is on but there is no password file"
       elif ($auth != null and $auth != "" and ($auth | type) != "array" and ($auth | str | ascii_downcase | . != "true" and . != "false"))
         then "\($domain): BASIC_AUTH has to be true or a list of \"user:password-hash\""
       elif ($accounts | all(type == "string" and test("^[^:]+:.+")) | not) then "\($domain): BASIC_AUTH has to be true or a list of \"user:password-hash\""
       elif ([$redirect, $redirect_http] | all(. == "" or is_url) | not) then "\($domain): REDIRECT and REDIRECT_HTTP have to be URLs"
       elif ($error_page | test("^([A-Za-z0-9_.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?)?$") | not) then "\($domain): invalid ERROR_PAGE"
       elif ($max | test("^([0-9]+[KkMmGg]?[Bb]?)?$") | not) then "\($domain): invalid MAX_BODY_SIZE \($max)"
       else null end) as $error
    | if $error then {error: $error, owner: $owner} else
      { owner: $owner, implied: $implied, policies: $policies, domain: $domain, host: $host, port: $port,
        http_port: (if $http_port == $port then "" else $http_port end),
        http_names: $http_names, https_names: $https_names, path: (if $path == "/" then "" else $path end),
        strip: ($e.STRIP_PATH | truthy), target: ($target | rtrimstr("/")),
        https: (($e.HTTPS | str | ascii_downcase) != "false"),
        resolver: (if $e.CERT_RESOLVER == null then $resolver else $e.CERT_RESOLVER end),
        allow: $allow, allow_read: ($e.ALLOW_READ | truthy), users: (if $own_login then [] else $accounts end),
        auth_left_off: ($own_login and ($accounts | length) > 0),
        redirect: $redirect, redirect_http: $redirect_http, error_page: $error_page,
        max: (if $max == "" or $max == "0" then 0 else ($max | bytes) end),
        debug: ($e.DEBUG | if . == null or . == "" then null else truthy end),
        passthrough: ($e.PASSTHROUGH | truthy), proxy_protocol: ($e.PROXY_PROTOCOL | truthy) }
      end
    end;

def matcher($kind):
  map(if startswith("*.") then "\($kind)Regexp(`^[^.]+\(ltrimstr("*") | gsub("[.]"; "[.]"))$`)" else "\($kind)(`\(.)`)" end)
  | join(" || ");

def build($entries):
  ($entries[0].domain | gsub("^\\*[.]"; "wildcard-") | gsub("[^a-z0-9]"; "-")) as $slug
  | reduce range(0; $entries | length) as $i ({http: {routers: {}, middlewares: {}, services: {}}, tcp: {routers: {}, services: {}}};
      $entries[$i] as $e
      | (if $i == 0 then $slug else "\($slug)-\($i)" end) as $n
      | ([$e.domain] + $e.https_names | unique) as $secure
      | ([$e.domain] + $e.http_names | unique) as $plain
      | def rule($hosts): ($hosts | matcher("Host")) as $h
          | if $e.path == "" then $h else "(\($h)) && PathPrefix(`\($e.path)`)" end;
        ((if ($e.users | length) > 0 then ["\($n)-auth"] else [] end)
         + (if $e.max > 0 then ["\($n)-body"] else [] end)
         + (if $e.error_page != "" then ["\($n)-errors"] else [] end)
         + (if $e.strip and $e.path != "" then ["\($n)-strip"] else [] end)
         + (if $e.target != "" then ["\($n)-prefix"] else [] end)) as $shared
      | ((if ($e.allow | length) > 0 then ["\($n)-allow"] else [] end) + $shared) as $guards
      | def with_middlewares($list): if ($list | length) > 0 then . + {middlewares: $list} else . end;
        def observed: if $e.debug == null then . else . + {observability: {accessLogs: $e.debug}} end;
        # the router of one entry point, and one without the allow list for reads
        def routers($name; $entry; $hosts; $service; $tls):
          ({entryPoints: [$entry], rule: rule($hosts), service: $service} + $tls | observed) as $base
          | .http.routers[$name] = ($base | with_middlewares($guards))
          | if ($e.allow | length) > 0 and $e.allow_read then
              .http.routers["\($name)-read"] = ($base + {rule: "(\(rule($hosts))) && (Method(`GET`) || Method(`HEAD`))"} | with_middlewares($shared))
            else . end;
        def moved($name; $entry; $hosts; $url):
          .http.routers[$name] = ({entryPoints: [$entry], rule: rule($hosts), service: $n, middlewares: ["\($name)-moved"]} | observed)
          | .http.middlewares["\($name)-moved"] = {redirectRegex: {regex: "^.*$", replacement: $url, permanent: true}};
        (if $e.resolver == "" or ($e.domain | startswith("*.")) then {} else {certResolver: $e.resolver} end) as $cert
      | if $e.https then
          (if $e.passthrough then
             .tcp.routers[$n] = {entryPoints: ["https"], rule: ($secure | matcher("HostSNI")), service: $n, tls: {passthrough: true}}
             | .tcp.services[$n] = {loadBalancer: ({servers: [{address: "\($e.host):\($e.port)"}]}
                 + (if $e.proxy_protocol then {proxyProtocol: {version: 2}} else {} end))}
           elif $e.redirect != "" then moved($n; "https"; $secure; $e.redirect) | .http.routers[$n].tls = $cert
           else routers($n; "https"; $secure; $n; {tls: $cert})
           end)
          | (if $e.redirect_http != "" then moved("\($n)-http"; "http"; $plain; $e.redirect_http)
             elif $e.http_port != "" then
               routers("\($n)-http"; "http"; $plain; "\($n)-plain"; {})
               | .http.services["\($n)-plain"] = {loadBalancer: {servers: [{url: "http://\($e.host):\($e.http_port)"}]}}
             else
               .http.routers["\($n)-http"] = {entryPoints: ["http"], rule: rule($plain), service: $n, middlewares: ["\($slug)-redirect"]}
               | .http.middlewares["\($slug)-redirect"] = {redirectScheme: {scheme: "https", permanent: true}}
             end)
        elif $e.redirect_http != "" then moved($n; "http"; $plain; $e.redirect_http)
        else routers($n; "http"; $plain; $n; {})
        end
      | if ($e.allow | length) > 0 then .http.middlewares["\($n)-allow"] = {ipAllowList: {sourceRange: $e.allow}} else . end
      | if ($e.users | length) > 0 then .http.middlewares["\($n)-auth"] = {basicAuth: {users: $e.users, realm: "SAFEBOX AUTHORIZATION"}} else . end
      | if $e.max > 0 then .http.middlewares["\($n)-body"] = {buffering: {maxRequestBodyBytes: $e.max}} else . end
      | if $e.strip and $e.path != "" then .http.middlewares["\($n)-strip"] = {stripPrefix: {prefixes: [$e.path]}} else . end
      | if $e.target != "" then .http.middlewares["\($n)-prefix"] = {addPrefix: {prefix: $e.target}} else . end
      | if $e.error_page != "" then
          ($e.error_page | capture("^(?<host>[^/]+)(?<path>/.*)?$")) as $page
          | .http.middlewares["\($n)-errors"] = {errors: {status: ["404"], service: "\($n)-page", query: ($page.path // "/")}}
          | .http.services["\($n)-page"] = {loadBalancer: {servers: [{url: "http://\($page.host)"}]}}
        else . end
      # a redirect or a passthrough needs no service of its own
      | if any(.http.routers[]; .service == $n) then .http.services[$n] = {loadBalancer: {servers: [{url: "http://\($e.host):\($e.port)"}]}} else . end )
  | with_entries(.value |= with_entries(select(.value != {}))) | with_entries(select(.value != {}));

# does a rule of the container let the proxy reach this port?
def reachable($port):
  [ .[] | select([.FROM | words[]] | any(. == $proxy or . == "any" or . == "public"))
    | [.PORT] + (.PORTS | list) | map(select(. != null and . != "") | tostring)
    | select(length == 0 or index([$port])) ] | length > 0;

def target($host): if $host == "safebox-webserver" then $web else $host end;

(add // [] | map(normalize)) as $all
| [$all[] | select(.error == null)] as $good
# a domain which a service file declares is not taken from the old domain files
| ([$good[] | select(.owner | startswith("domain:") | not) | .domain] | unique) as $declared
| [$good[] | select((.owner | startswith("domain:") | not) or (.domain as $d | $declared | index([$d]) | not))] as $entries
# one owner for each path of a domain: the one it had, else the first name
| ($entries | group_by([.domain, .path]) | map(
    . as $same | (.[0].domain) as $d | (.[0].path) as $p
    | ([$same[].owner] | unique) as $owners
    | (($prev[$d] // {})[$p]) as $old
    | (if $old != null and ($owners | index([$old])) then $old else $owners[0] end) as $owner
    | { domain: $d, path: $p, owner: $owner, entry: ([$same[] | select(.owner == $owner)][-1]),
        refused: ($owners - [$owner]) })) as $claims
| { errors: [$all[] | select(.error != null) | .error],
    warnings: ([ $claims[] | . as $c | .refused[] | "\($c.domain)\($c.path) is not changed for \(.), it belongs to \($c.owner)" ]
      + [ $claims[].entry | select(.implied | not) | select(.port as $port | .policies | reachable($port) | not)
          | "\(.domain): no NETWORK_POLICY lets \($proxy) reach \(.host):\(.port)" ]
      + [ $claims[].entry | select(.auth_left_off)
          | "\(.domain)\(.path): BASIC_AUTH is left off, the web page asks for the password itself" ]),
    rules: ([ $claims[].entry | select(.implied) | . as $e
        | ({name: $e.host, to: target($e.host), port: $e.port}, (if $e.http_port != "" then {name: $e.host, to: target($e.host), port: $e.http_port} else empty end))
        | {name, service_name: "domain", from: $proxy, to, port: (.port | tonumber), proto: "tcp", origin: "scheduler-domain:\($e.owner)"} ] | unique),
    files: ($claims | group_by(.domain) | map({ key: .[0].domain, value: {
        owners: ([.[].owner] | unique | join(" ")),
        claims: (map({key: .path, value: .owner}) | from_entries),
        config: build(sort_by(.path | length) | map(.entry)) } }) | from_entries) }
'

# update_networks FILTER [jq options] - changes networks.json under the lock of
# service-exec; the file is created only when it gets content
update_networks() {
    local FILTER="$1"
    shift
    mkdir -p "$(dirname "$NETWORKS_FILE")"
    (
        flock 9 || exit 1
        CURRENT="$WORK/networks"
        if [ -s "$NETWORKS_FILE" ]; then
            cp "$NETWORKS_FILE" "$CURRENT"
        else
            echo '{}' >"$CURRENT"
        fi
        jq "$@" "$FILTER" "$CURRENT" >"$WORK/updated" || exit 1
        [ "$(jq -cS . "$CURRENT")" = "$(jq -cS . "$WORK/updated")" ] && exit 0
        [ -s "$NETWORKS_FILE" ] || jq -e '(.policies // []) | length > 0' "$WORK/updated" >/dev/null || exit 0
        cp "$WORK/updated" "$NETWORKS_FILE.new" && chmod 644 "$NETWORKS_FILE.new" &&
            mv "$NETWORKS_FILE.new" "$NETWORKS_FILE"
    ) 9>"$NETWORKS_FILE.lock" || warn "cannot update $NETWORKS_FILE"
}

# set_rules NAME FILE - replaces the NETWORK_POLICY rules of NAME with those of
# FILE, and drops the copies which service-exec records when it starts a
# container, also the copies of rules which are no longer declared
set_rules() {
    update_networks '
        def key: [.service_name, .from, .to, (.port // 0), (.proto // ""), (.iface // ""), (.nat // "")];
        ($new[0] + [(.policies // [])[] | select(.origin == $origin)] | map(key)) as $mine
        | .networks //= {} | .ips //= {}
        | .policies = [ (.policies // [])[]
            | select(.origin != $origin)
            | select(.origin != null or (key as $k | any($mine[]; . == $k) | not)) ] + $new[0]
    ' --arg origin "scheduler:$1" --slurpfile new "$2"
}

marked() { head -1 "$1" 2>/dev/null | grep -q "^$MARK"; }
file_of() { echo "$DOMAINS_DIR/$(echo "$1" | sed 's/^\*\./_wildcard./').yml"; }

apply_policies() {
    local FILE="$SERVICE_DIR/$1.json"
    [ -f "$FILE" ] || return 0
    if jq --arg origin "scheduler:$1" "$POLICIES" "$FILE" >"$WORK/policies" 2>"$WORK/error"; then
        set_rules "$1" "$WORK/policies"
    else
        warn "$1.json: NETWORK_POLICY cannot be processed: $(cat "$WORK/error")"
    fi
}

# the entries of every source; EXCLUDE names a service file which is being removed
collect() {
    local FILE NAME TRAEFIK=false
    [ "$PROXY_ENGINE" = "traefik" ] && TRAEFIK=true
    : >"$WORK/entries"
    for FILE in "$SERVICE_DIR"/*.json; do
        NAME=$(basename "$FILE" .json)
        [ -f "$FILE" ] && [ "$NAME" != "$EXCLUDE" ] || continue
        jq -c --arg owner "$NAME" --arg traefik "$TRAEFIK" "$SERVICE_ENTRIES" "$FILE" >>"$WORK/entries" 2>"$WORK/error" ||
            warn "$NAME.json: DOMAINS cannot be processed: $(cat "$WORK/error")"
    done
    [ "$TRAEFIK" = "true" ] || return 0
    for FILE in "$SMARTHOST_DOMAINS_DIR"/*; do
        [ -f "$FILE" ] || continue
        jq -c --arg owner "domain:$(basename "$FILE")" "$SMARTHOST_ENTRIES" "$FILE" >>"$WORK/entries" 2>"$WORK/error" ||
            warn "$FILE cannot be processed: $(cat "$WORK/error")"
    done
}

# writes the route files of all domains, and removes those which nobody declares
render_locked() {
    local DOMAIN TARGET
    collect
    echo '{}' >"$WORK/prev"
    for TARGET in "$DOMAINS_DIR"/*.yml; do
        marked "$TARGET" || continue
        DOMAIN=$(basename "$TARGET" .yml | sed 's/^_wildcard\./*./')
        jq --arg d "$DOMAIN" --argjson c "$(sed -n '2s/^# claims: //p' "$TARGET" | grep . || echo '{}')" '.[$d] = $c' \
            "$WORK/prev" >"$WORK/prev.new" && mv "$WORK/prev.new" "$WORK/prev"
    done
    if [ -f "$HTPASSWD_FILE" ]; then
        jq -R . "$HTPASSWD_FILE" | jq -s 'map(select(test("^[^:]+:.+")))' >"$WORK/users"
    else
        echo '[]' >"$WORK/users"
    fi
    jq -s --arg proxy "$PROXY_NAME" --arg web "$WEB_SERVER" \
        --arg resolver "$(jq -r 'if has("CERT_RESOLVER") then .CERT_RESOLVER else "letsencrypt" end' "$PROXY_SETTINGS" 2>/dev/null || echo letsencrypt)" \
        --slurpfile prev "$WORK/prev" --slurpfile users "$WORK/users" \
        '$prev[0] as $prev | $users[0] as $users | '"$ROUTES" "$WORK/entries" >"$WORK/routes" 2>"$WORK/error" || {
        warn "DOMAINS cannot be processed: $(cat "$WORK/error")"
        return 1
    }
    if [ "${QUIET:-}" != "true" ]; then
        jq -r '(.errors[] | "WARNING: not published, \(.)"), (.warnings[] | "WARNING: \(.)")' "$WORK/routes"
    fi
    for DOMAIN in $(jq -r '.files | keys[]' "$WORK/routes"); do
        TARGET=$(file_of "$DOMAIN")
        if [ -e "$TARGET" ] && ! marked "$TARGET"; then
            warn "$DOMAIN is not changed, $TARGET is written by hand"
            continue
        fi
        mkdir -p "$DOMAINS_DIR"
        # JSON is YAML too
        {
            echo "$MARK $(jq -r --arg d "$DOMAIN" '.files[$d].owners' "$WORK/routes")"
            echo "# claims: $(jq -c --arg d "$DOMAIN" '.files[$d].claims' "$WORK/routes")"
            jq --arg d "$DOMAIN" '.files[$d].config' "$WORK/routes"
        } >"$WORK/route"
        cmp -s "$WORK/route" "$TARGET" && continue
        cp "$WORK/route" "$TARGET.new" && mv "$TARGET.new" "$TARGET" && echo "domain $DOMAIN -> $TARGET" ||
            warn "cannot write $TARGET"
    done
    for TARGET in "$DOMAINS_DIR"/*.yml; do
        marked "$TARGET" || continue
        DOMAIN=$(basename "$TARGET" .yml | sed 's/^_wildcard\./*./')
        jq -e --arg d "$DOMAIN" '.files | has($d)' "$WORK/routes" >/dev/null || { rm -f "$TARGET" && echo "domain $DOMAIN removed"; }
    done
    jq '.rules' "$WORK/routes" >"$WORK/implied"
    update_networks '.networks //= {} | .ips //= {}
        | .policies = [(.policies // [])[] | select((.origin // "") | startswith("scheduler-domain:") | not)] + $new[0]' \
        --slurpfile new "$WORK/implied"
}

render() {
    mkdir -p "$(dirname "$PROXY_SETTINGS")"
    (
        flock 8 || exit 1
        render_locked
    ) 8>"$(dirname "$PROXY_SETTINGS")/.routes.lock"
}

sync_all() {
    local FILE NAME
    for FILE in "$SERVICE_DIR"/*.json; do
        [ -f "$FILE" ] && apply_policies "$(basename "$FILE" .json)"
    done
    for NAME in $(jq -r '.policies[]?.origin // empty | select(startswith("scheduler:")) | ltrimstr("scheduler:")' "$NETWORKS_FILE" 2>/dev/null | sort -u); do
        [ -f "$SERVICE_DIR/$NAME.json" ] && continue
        echo '[]' >"$WORK/policies"
        set_rules "$NAME" "$WORK/policies"
    done
    render
}

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
EXCLUDE=""

case "$1:$#" in
apply:2)
    apply_policies "$2"
    render
    ;;
remove:2)
    echo '[]' >"$WORK/policies"
    set_rules "$2" "$WORK/policies"
    EXCLUDE="$2"
    render
    ;;
sync:1) sync_all ;;
*)
    echo "usage: $0 apply <name> | remove <name> | sync" >&2
    exit 2
    ;;
esac
