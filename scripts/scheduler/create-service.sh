#!/bin/sh
# Creates a service file from a template and variables, stores it with the other
# service files, and starts it.
#
#   create-service.sh <template> <name> <variables>
#   create-service.sh --remove <name>    stop it, delete its service file
#
#   <template>   /templates/<template>.json; "service" fits any container
#   <name>       the service file is <name>.json
#   <variables>  a JSON object, or @file which holds one
#
# A "${VAR}" or "${VAR:-default}" of the template takes the caller's variable,
# else the system variable (the environment of the scheduler). A field which
# gets neither is left out.

TEMPLATE_DIR=${TEMPLATE_DIR:-/templates}
SERVICE_DIR=${SERVICE_DIR:-/etc/user/config/services}
SERVICE_EXEC=${SERVICE_EXEC:-/scripts/service-exec.sh}
NETWORK_POLICY=${NETWORK_POLICY:-/scripts/network-policy.sh}
. "${DOCKER_API:-/scripts/docker-api.sh}"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# Input: {template, vars}. Output: {service, files}. Values are inserted as JSON
# data, so no character of a value can change the structure of the file.
RENDER='
def PH: "\\$\\{(?<n>[A-Za-z_][A-Za-z0-9_]*)(:-(?<d>[^}]*))?\\}";

def raw($v; $n):
  if $v[$n] != null then $v[$n]
  elif ($ENV[$n] // "") != "" then $ENV[$n]
  else null end;

# A value of the caller may name other variables; "$${" stays a literal "${".
def expand($v):
  walk(if type != "string" then . else
    gsub("(?<esc>\\$)?\\$\\{(?<n>[A-Za-z_][A-Za-z0-9_]*)\\}";
      . as $m
      | if $m.esc != null then "${\($m.n)}"
        else raw($v; $m.n) as $x
          | if $x == null then error("unknown variable \($m.n)") else $x | tostring end
        end)
  end);

def fill($v):
  if type == "string" then
    if test("^" + PH + "$") then
      capture(PH) as $m
      | raw($v; $m.n) as $x
      | if $x == null then $m.d else $x | expand($v) end
    else
      gsub(PH; . as $m | raw($v; $m.n) as $x
        | if $x == null then $m.d // "" else $x | expand($v) | tostring end)
    end
  elif type == "array" then map(fill($v)) | map(select(. != null and . != ""))
  elif type == "object" then with_entries(.value |= fill($v)) | with_entries(select(.value != null and .value != ""))
  else . end;

# short forms: "80:80/tcp", "/source:/destination:ro", {"NAME": "value"}
def listed: if type == "string" then split(",") elif type == "array" then . else [.] end;
def port:
  if type != "string" then . else
    split("/") as $p | ($p[0] | split(":")) as $a
    | (if ($a | length) == 2 then {SOURCE: $a[0], DEST: $a[1]} else {DEST: $a[0]} end) + {TYPE: ($p[1] // "tcp")}
  end;
def mount:
  if type != "string" then . else
    split(":") as $a
    | if ($a | length) < 2 then error("volume \(.) has no destination")
      else {SOURCE: $a[0], DEST: $a[1], TYPE: ($a[2] // "rw")} end
  end;
def short_forms:
  if .PORTS then .PORTS |= (listed | map(port)) else . end
  | if .VOLUMES then .VOLUMES |= (listed | map(mount)) else . end
  | if (.ENVS | type) == "object" then .ENVS |= (to_entries | map({NAME: .key, VALUE: .value})) else . end
  | .NETWORK_POLICY //= [] | .DOMAINS //= [];

.template as $t
| (.vars | .SERVICE_NAME //= $name) as $vars
# CONTAINERS gives several containers, each with variables of its own
| (($vars.CONTAINERS // [{}]) | map(($vars + .) | .NAME //= .SERVICE_NAME)) as $each
| {
    service: (
      ({main: $t.main, networks: $t.networks} | fill($vars))
      + {containers: [$each[] as $v | $t.containers[0] | fill($v) | short_forms
                      | if .IMAGE then . else error("container \(.NAME) has no IMAGE") end]}
    ),
    files: [($vars.FILES // [])[] | expand($vars)]
  }
'

# state of the containers of a service file: none, running or incomplete
containers_state() {
    local NAME FOUND ALL=0 UP=0 TOTAL=0 LIST
    LIST=$(container_list 1 '"\(.name) \(.State)"')
    for NAME in $(jq -r '.containers[].NAME' "$1"); do
        TOTAL=$((TOTAL + 1))
        # service-exec adds a random postfix to a name without "-"
        FOUND=$(printf '%s\n' "$LIST" | grep -E "^$NAME(-[0-9a-f]{8})? ")
        [ -n "$FOUND" ] && ALL=$((ALL + 1))
        printf '%s\n' "$FOUND" | grep -q ' running$' && UP=$((UP + 1))
    done
    if [ "$ALL" -eq 0 ]; then
        echo none
    elif [ "$UP" -eq "$TOTAL" ]; then
        echo running
    else
        echo incomplete
    fi
}

# Configuration files named in FILES: [{PATH, CONTENT, KEEP}]. KEEP leaves an
# existing file as it is.
write_files() {
    local I=0 COUNT TARGET
    COUNT=$(jq '.files | length' "$WORK/rendered")
    while [ "$I" -lt "$COUNT" ]; do
        TARGET=$(jq -r ".files[$I].PATH // empty" "$WORK/rendered")
        case "$TARGET" in
        *..*) die "invalid file path $TARGET" ;;
        /etc/user/* | /etc/system/*) ;;
        *) die "a file has to be under /etc/user or /etc/system: $TARGET" ;;
        esac
        if [ -e "$TARGET" ] && [ "$(jq -r ".files[$I].KEEP == true" "$WORK/rendered")" = "true" ]; then
            I=$((I + 1))
            continue
        fi
        if [ "$(jq -r ".files[$I].CONTENT | type" "$WORK/rendered")" = "string" ]; then
            jq -j ".files[$I].CONTENT" "$WORK/rendered" >"$WORK/content"
        else
            jq ".files[$I].CONTENT" "$WORK/rendered" >"$WORK/content"
        fi
        I=$((I + 1))
        cmp -s "$WORK/content" "$TARGET" && continue
        mkdir -p "$(dirname "$TARGET")" || die "cannot create the folder of $TARGET"
        # written in place: a container which mounts this file keeps seeing it
        cat "$WORK/content" >"$TARGET" || die "cannot write $TARGET"
        echo "file $TARGET"
        CHANGED=true
    done
}

# service-exec mounts folders of the platform volumes only when they exist
create_mount_sources() {
    jq -r '.containers[].VOLUMES[]?.SOURCE' "$WORK/service" | while read -r SOURCE_DIR; do
        case "$SOURCE_DIR" in
        /etc/user/* | /etc/system/*) [ -e "$SOURCE_DIR" ] || mkdir -p "$SOURCE_DIR" ;;
        esac
    done
}

check_name() {
    printf '%s' "$1" | grep -qE '^[a-z0-9][a-z0-9_-]*$' || die "invalid name: $1"
    case "$1" in
    # the files of the scheduler itself and of applications
    service-* | firewall-* | domain-*) die "the name $1 is reserved" ;;
    esac
}

# Stops and removes the containers, their addresses and networks, and the service
# file. Data and configuration files stay.
remove_service() {
    check_name "$1"
    [ -f "$SERVICE_DIR/$1.json" ] || die "there is no service $1"
    "$SERVICE_EXEC" "$1.json" stop force dns-remove || die "cannot remove $1"
    rm -f "$SERVICE_DIR/$1.json"
    echo "removed $1"
}

if [ $# -eq 2 ] && [ "$1" = "--remove" ]; then
    remove_service "$2"
    exit 0
fi

[ $# -eq 3 ] || die "usage: $0 <template> <name> <variables> | --remove <name>"
TEMPLATE_NAME=$1
NAME=$2
VARIABLES=$3
check_name "$TEMPLATE_NAME"
check_name "$NAME"
TEMPLATE="$TEMPLATE_DIR/$TEMPLATE_NAME.json"
[ -s "$TEMPLATE" ] || die "no template $TEMPLATE"

WORK=$(mktemp -d) || die "no temporary folder"
trap 'rm -rf "$WORK"' EXIT

case "$VARIABLES" in
@*) cat "${VARIABLES#@}" >"$WORK/vars" || die "cannot read ${VARIABLES#@}" ;;
*) printf '%s' "$VARIABLES" >"$WORK/vars" ;;
esac
jq -e 'type == "object"' "$WORK/vars" >/dev/null 2>&1 || die "the variables are not a JSON object"

jq -n --arg name "$NAME" --slurpfile t "$TEMPLATE" --slurpfile v "$WORK/vars" '{template: $t[0], vars: $v[0]}' |
    jq --arg name "$NAME" "$RENDER" >"$WORK/rendered" || die "cannot create $NAME from $TEMPLATE_NAME"

CHANGED=false
RULES_ONLY=false
write_files
jq .service "$WORK/rendered" >"$WORK/service"
create_mount_sources

FILE="$SERVICE_DIR/$NAME.json"
mkdir -p "$SERVICE_DIR"

# A service which moves to another network is removed with the old file first:
# else its old address stays in hosts.local and in networks.json, and network-go
# connects the new container to the old network again.
networks_of() { jq -cS '[.networks, [.containers[].NETWORK]]' "$1" 2>/dev/null; }
if [ -f "$FILE" ] && [ "$(networks_of "$FILE")" != "$(networks_of "$WORK/service")" ]; then
    echo "the network of $NAME changed, removing its containers and addresses"
    "$SERVICE_EXEC" "$NAME.json" stop force dns-remove || die "cannot remove $NAME from its old network"
fi

# service-exec leaves out a DNS server it does not know, and across networks the
# names are only known to it
for SERVER in $(jq -r '.containers[].DNS // empty | if type == "array" then .[] else . end' "$WORK/service"); do
    grep -qw -- "$SERVER" "${HOST_FILE:-/etc/system/data/dns/hosts.local}" 2>/dev/null ||
        echo "WARNING: the DNS server $SERVER of $NAME is not running; deploy it (core-dns), then uninstall and deploy $NAME again"
done

# new domains or rules alone need no restart of the containers
container_part() { jq -cS 'del(.containers[].NETWORK_POLICY, .containers[].DOMAINS)' "$1" 2>/dev/null; }
if ! cmp -s "$WORK/service" "$FILE"; then
    if [ "$CHANGED" != "true" ] && [ -f "$FILE" ] && [ "$(container_part "$FILE")" = "$(container_part "$WORK/service")" ]; then
        RULES_ONLY=true
    fi
    cp "$WORK/service" "$FILE.new" && mv "$FILE.new" "$FILE" || die "cannot store $FILE"
    echo "stored $FILE"
    CHANGED=true
fi

case "$(containers_state "$FILE")" in
none) ACTION=start ;;
incomplete) ACTION=restart ;;
running)
    if [ "$RULES_ONLY" = "true" ]; then
        echo "only the domains or rules of $NAME changed, its containers stay"
        sh "$NETWORK_POLICY" apply "$NAME"
        exit 0
    fi
    if [ "$CHANGED" != "true" ]; then
        echo "$NAME is unchanged and running"
        exit 0
    fi
    ACTION=restart
    ;;
esac
echo "$ACTION $NAME"
"$SERVICE_EXEC" "$NAME.json" "$ACTION"
