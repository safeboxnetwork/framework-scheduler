# The operations of the scheduler on the Docker Engine API, over its socket. No
# docker command is needed, only curl and jq. To be sourced.

DOCKER_SOCKET=${DOCKER_SOCKET:-/var/run/docker.sock}
# config.json with the registry logins; service-exec reads the same file
DOCKER_CONFIG=${DOCKER_CONFIG:-$HOME/.docker}

# docker_api METHOD PATH [curl options] - prints the reply. A refusal prints the
# daemon's message to stderr and returns 1.
docker_api() {
    local METHOD="$1" API_PATH="$2" REPLY CODE
    shift 2
    REPLY=$(curl -sS --unix-socket "$DOCKER_SOCKET" -X "$METHOD" -w '\n%{http_code}' "$@" "http://docker$API_PATH") || return 1
    CODE=$(printf '%s\n' "$REPLY" | tail -n 1)
    REPLY=$(printf '%s\n' "$REPLY" | sed '$d')
    if [ "$CODE" -ge 400 ]; then
        echo "Error response from daemon: $(printf '%s' "$REPLY" | jq -r '.message // .' 2>/dev/null)" >&2
        return 1
    fi
    printf '%s\n' "$REPLY"
}

# docker_post PATH - sends the JSON on stdin
docker_post() {
    docker_api POST "$1" -H 'Content-Type: application/json' --data-binary @-
}

### containers

# container_list ALL FILTER - a jq filter for each container; ALL=1 includes the
# stopped ones. ".name" and ".image" are what "ps" would show.
container_list() {
    docker_api GET "/containers/json?all=$1" | jq -r '.[]
        | .name = (.Names[0] | ltrimstr("/"))
        | .image = (if (.Image | startswith("sha256:")) then .Image[7:19] else .Image end)
        | '"$2"
}

# container_get NAME FILTER - a jq filter on the inspected container; prints
# nothing if there is none
container_get() {
    docker_api GET "/containers/$1/json" 2>/dev/null | jq -r "$2"
}

# container_remove NAME - also a running one; no error if there is none
container_remove() {
    docker_api DELETE "/containers/$1?force=1" >/dev/null 2>&1
}

container_rename() {
    docker_api POST "/containers/$1/rename?name=$2" >/dev/null
}

# container_run NAME CONFIG - creates and starts a container from the JSON of
# the API, pulling its image if it is missing, and prints its ID
container_run() {
    local NAME="$1" CONFIG="$2" IMAGE ID
    IMAGE=$(printf '%s' "$CONFIG" | jq -r .Image)
    if ! image_exists "$IMAGE"; then
        image_pull "$IMAGE" >/dev/null || return 1
    fi
    ID=$(printf '%s' "$CONFIG" | docker_post "/containers/create?name=$NAME") || return 1
    ID=$(printf '%s' "$ID" | jq -r .Id)
    docker_api POST "/containers/$ID/start" >/dev/null || return 1
    echo "$ID"
}

### volumes and networks

volume_create() {
    jq -n --arg name "$1" '{Name: $name}' | docker_post /volumes/create | jq -r .Name
}

volume_remove() {
    docker_api DELETE "/volumes/$1" >/dev/null && echo "$1"
}

# network_list FILTER - a jq filter for each network
network_list() {
    docker_api GET /networks | jq -r '.[] | '"$1"
}

# network_get NAME FILTER
network_get() {
    docker_api GET "/networks/$1" 2>/dev/null | jq -r "$2"
}

# network_create NAME SUBNET
network_create() {
    jq -n --arg name "$1" --arg subnet "$2" '{Name: $name, Driver: "bridge", IPAM: {Config: [{Subnet: $subnet}]}}' |
        docker_post /networks/create | jq -r .Id
}

### images and registries

# registry_of IMAGE_OR_URL - the server which holds it
registry_of() {
    local FIRST="${1%%/*}"
    case "$FIRST" in
    docker.io | index.docker.io) ;;
    *.* | *:* | localhost)
        # "name:tag" without a registry is an image of Docker Hub
        if [ "$FIRST" != "$1" ] || [ "$2" = "server" ]; then
            echo "$FIRST"
            return
        fi
        ;;
    esac
    echo "https://index.docker.io/v1/"
}

# registry_login URL USERNAME PASSWORD - checks the login and keeps it in
# config.json, as "docker login" does. "safebox" is a name on Docker Hub.
registry_login() {
    local SERVER CONFIG="$DOCKER_CONFIG/config.json" CURRENT UPDATED
    SERVER=$(registry_of "$1" server)
    P="$3" jq -n --arg u "$2" --arg s "$SERVER" '{username: $u, password: env.P, serveraddress: $s}' |
        docker_post /auth >/dev/null || return 1
    mkdir -p "$DOCKER_CONFIG"
    CURRENT=$(cat "$CONFIG" 2>/dev/null)
    [ -n "$CURRENT" ] || CURRENT='{}'
    UPDATED=$(printf '%s' "$CURRENT" | P="$3" jq --arg u "$2" --arg s "$SERVER" '.auths[$s] = {auth: ($u + ":" + env.P | @base64)}') || return 1
    (umask 077 && printf '%s\n' "$UPDATED" >"$CONFIG")
}

# registry_header IMAGE - the X-Registry-Auth header of a stored login
registry_header() {
    local SERVER AUTH
    SERVER=$(registry_of "$1")
    AUTH=$(jq -r --arg s "$SERVER" '.auths[$s].auth // empty' "$DOCKER_CONFIG/config.json" 2>/dev/null)
    [ -n "$AUTH" ] || return 0
    printf 'X-Registry-Auth: %s\n' "$(printf '%s' "$AUTH" | jq -R -r --arg s "$SERVER" '
        (@base64d | index(":")) as $i
        | {username: (@base64d)[:$i], password: (@base64d)[$i + 1:], serveraddress: $s}
        | tojson | @base64 | gsub("\\+"; "-") | gsub("/"; "_")')"
}

# image_pull IMAGE - prints the status messages; 1 if it failed
image_pull() {
    local IMAGE="$1" NAME TAG="" LAST REPLY FAILURE
    NAME="$IMAGE"
    LAST="${IMAGE##*/}"
    case "$IMAGE" in
    *@*) ;;
    *)
        # without a tag the API would fetch every tag
        TAG=latest
        case "$LAST" in
        *:*)
            TAG="${LAST##*:}"
            NAME="${IMAGE%:*}"
            ;;
        esac
        ;;
    esac
    REPLY=$(registry_header "$IMAGE" | docker_api POST "/images/create?fromImage=$NAME${TAG:+&tag=$TAG}" -H @-) || return 1
    # errors during the download are part of the stream
    FAILURE=$(printf '%s' "$REPLY" | jq -r 'select(.error) | .error')
    if [ -n "$FAILURE" ]; then
        echo "$FAILURE" >&2
        return 1
    fi
    printf '%s' "$REPLY" | jq -r 'select(.status and (.progress | not)) | .status'
}

image_exists() {
    docker_api GET "/images/$1/json" >/dev/null 2>&1
}

# image_digest IMAGE - the digest it was pulled with
image_digest() {
    docker_api GET "/images/$1/json" 2>/dev/null | jq -r '.RepoDigests[0] // "" | split("@")[1] // ""'
}
