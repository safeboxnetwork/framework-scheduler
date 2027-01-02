#! /bin/sh

cd /scripts
. /scripts/docker-api.sh
DEBUG_MODE=${DEBUG_MODE:-false}

GLOBAL_ENV='[]'

add_env() {
    key="$1"
    value="$2"

    export "$key=$value"

    GLOBAL_ENV=$(printf '%s' "$GLOBAL_ENV" | jq -c \
        --arg k "$key" \
        --arg v "$value" \
        '. += [{($k): $v}]')
}

VERSION="1.2.4"
add_env VERSION "$VERSION"
DOCKER_REGISTRY_URL=${DOCKER_REGISTRY_URL:-safebox}
add_env DOCKER_REGISTRY_URL "$DOCKER_REGISTRY_URL"

DOCKER_REGISTRY_USERNAME=$DOCKER_REGISTRY_USERNAME
add_env DOCKER_REGISTRY_USERNAME "$DOCKER_REGISTRY_USERNAME"
DOCKER_REGISTRY_PASSWORD=$DOCKER_REGISTRY_PASSWORD
add_env DOCKER_REGISTRY_PASSWORD "$DOCKER_REGISTRY_PASSWORD"

if [ -n "$DOCKER_REGISTRY_USERNAME" ] && [ -n "$DOCKER_REGISTRY_PASSWORD" ]; then
    echo "Logging in to Docker registry $DOCKER_REGISTRY_URL"
    registry_login "$DOCKER_REGISTRY_URL" "$DOCKER_REGISTRY_USERNAME" "$DOCKER_REGISTRY_PASSWORD" && echo "Login Succeeded"

else
    echo "No Docker registry credentials provided, skipping login."
fi

USER_INIT_PATH=$USER_INIT_PATH
add_env USER_INIT_PATH "$USER_INIT_PATH"
GLOBAL_VERSION=${GLOBAL_VERSION:-latest}
add_env GLOBAL_VERSION "$GLOBAL_VERSION"
SERVICE_DIR=${SERVICE_DIR:-/etc/user/config/services}
add_env SERVICE_DIR "$SERVICE_DIR"
SECRET_DIR=${SECRET_DIR:-/etc/user/secret}
add_env SECRET_DIR "$SECRET_DIR"

SHARED=${SHARED:-/var/tmp/shared}
add_env SHARED "$SHARED"

FRAMEWORK_SCHEDULER_IMAGE=${FRAMEWORK_SCHEDULER_IMAGE:-framework-scheduler}
add_env FRAMEWORK_SCHEDULER_IMAGE "$FRAMEWORK_SCHEDULER_IMAGE"
FRAMEWORK_SCHEDULER_NAME=${FRAMEWORK_SCHEDULER_NAME:-framework-scheduler}
add_env FRAMEWORK_SCHEDULER_NAME "$FRAMEWORK_SCHEDULER_NAME"
FRAMEWORK_SCHEDULER_NETWORK=${FRAMEWORK_SCHEDULER_NETWORK:-framework-network}
add_env FRAMEWORK_SCHEDULER_NETWORK "$FRAMEWORK_SCHEDULER_NETWORK"
FRAMEWORK_SCHEDULER_NETWORK_SUBNET=${FRAMEWORK_SCHEDULER_NETWORK_SUBNET:-"172.19.255.0/24"}
add_env FRAMEWORK_SCHEDULER_NETWORK_SUBNET "$FRAMEWORK_SCHEDULER_NETWORK_SUBNET"
# Without FRAMEWORK_SCHEDULER_VERSION the version given to "docker run" stays:
# the tag of this container's image, if that is the configured image.
own_image_version() {
    local IMAGE="$(container_get $HOSTNAME .Config.Image)"
    case "$IMAGE" in
    *@*) ;;
    "$DOCKER_REGISTRY_URL/$FRAMEWORK_SCHEDULER_IMAGE:"*) echo "${IMAGE##*:}" ;;
    esac
}
FRAMEWORK_SCHEDULER_VERSION=${FRAMEWORK_SCHEDULER_VERSION:-$(own_image_version)}
FRAMEWORK_SCHEDULER_VERSION=${FRAMEWORK_SCHEDULER_VERSION:-latest}
add_env FRAMEWORK_SCHEDULER_VERSION "$FRAMEWORK_SCHEDULER_VERSION"
RUN_FORCE=${RUN_FORCE:-false}
add_env RUN_FORCE "$RUN_FORCE"

NETWORK_GO_NAME="network-go"
NETWORK_GO_IMAGE=${NETWORK_GO_IMAGE:-network-go}
add_env NETWORK_GO_IMAGE "$NETWORK_GO_IMAGE"
NETWORK_GO_VERSION=${NETWORK_GO_VERSION:-${GLOBAL_VERSION:-latest}}
add_env NETWORK_GO_VERSION "$NETWORK_GO_VERSION"

# the reverse proxy which publishes the DOMAINS of the service files.
# "traefik" also installs it and takes over the domain files of the old proxy.
PROXY_ENGINE=${PROXY_ENGINE:-legacy}
add_env PROXY_ENGINE "$PROXY_ENGINE"
# another certificate authority than Let's Encrypt, for example its staging one
ACME_CA_SERVER=${ACME_CA_SERVER:-}
add_env ACME_CA_SERVER "$ACME_CA_SERVER"
PROXY_NAME=${PROXY_NAME:-central-proxy}
add_env PROXY_NAME "$PROXY_NAME"
PROXY_DOMAINS_DIR=${PROXY_DOMAINS_DIR:-/etc/user/config/central-proxy/domains}
add_env PROXY_DOMAINS_DIR "$PROXY_DOMAINS_DIR"

WEB_SERVER=${WEB_SERVER:-webserver}
add_env WEB_SERVER "$WEB_SERVER"
WEB_IMAGE=${WEB_IMAGE:-web-installer}
add_env WEB_IMAGE "$WEB_IMAGE"
WEBSERVER_PORT=${WEBSERVER_PORT:-8080}
add_env WEBSERVER_PORT "$WEBSERVER_PORT"
WEBSERVER_VERSION=${WEBSERVER_VERSION:-latest}
add_env WEBSERVER_VERSION "$WEBSERVER_VERSION"
REDIS_SERVER=${REDIS_SERVER:-redis-server}
add_env REDIS_SERVER "$REDIS_SERVER"
REDIS_PORT=${REDIS_PORT:-6379}
add_env REDIS_PORT "$REDIS_PORT"
REDIS_IMAGE=${REDIS_IMAGE:-redis}
add_env REDIS_IMAGE "$REDIS_IMAGE"
REDIS_VERSION=${REDIS_VERSION:-latest}
add_env REDIS_VERSION "$REDIS_VERSION"

SOURCE=${SOURCE:-user-config}
add_env SOURCE "$SOURCE"
SMARTHOST_PROXY_PATH=$SMARTHOST_PROXY_PATH
add_env SMARTHOST_PROXY_PATH "$SMARTHOST_PROXY_PATH"
HTPASSWD_FILE=${HTPASSWD_FILE:-/etc/system/config/smarthost-proxy/nginx/.htpasswd}
add_env HTPASSWD_FILE "$HTPASSWD_FILE"

GIT_URL=${GIT_URL:-github.com}
add_env GIT_URL "$GIT_URL"
ORGANIZATION=${ORGANIZATION:-safeboxnetwork}
add_env ORGANIZATION "$ORGANIZATION"
REPO=$REPO
add_env REPO "$REPO"

# scheduler settings
CURL_SLEEP_SHORT=${CURL_SLEEP_SHORT:-5}
add_env CURL_SLEEP_SHORT "$CURL_SLEEP_SHORT"
CURL_RETRIES=${CURL_RETRIES:-360}
add_env CURL_RETRIES "$CURL_RETRIES"

SCHEDULER_SERVICEFILE_GENERATE_TEST=${SCHEDULER_SERVICEFILE_GENERATE_TEST:-false}
add_env SCHEDULER_SERVICEFILE_GENERATE_TEST "$SCHEDULER_SERVICEFILE_GENERATE_TEST"

if [ "$DOCKER_REGISTRY_URL" == "null" ]; then
    DOCKER_REGISTRY_URL=""
fi

DNS_DIR="/etc/system/data/dns"
HOST_FILE=$DNS_DIR"/hosts.local"
mkdir -p $DNS_DIR
touch $HOST_FILE

mkdir -p /etc/system/data/ssl/certs
mkdir -p /etc/system/data/ssl/keys

CA_PATH=/etc/system/data/ssl/certs
mkdir -p $CA_PATH

# service-exec-go is part of this image, see service-exec.sh
service_exec="/scripts/service-exec.sh"

DEBUG=1

# writes debug message if DEBUG variable is set
debug() {
    if [ $DEBUG -eq 1 ]; then
        echo "DEBUG: "$1 $2 $3
    fi
}

add_json_target(){

        local TASK_NAME=$1

        if [ -n "$TASK_NAME" ]; then
            TASK="upgrade-$TASK_NAME"
        fi

        if [ ! -f $SHARED/output/$TASK.json ]; then
            install -m 666 -g 65534 /dev/null $SHARED/output/$TASK.json
        fi
        echo $JSON_TARGET | base64 -d >$SHARED/output/$TASK.json
}

create_firewall_from_template() {
    
    ACTION=$1
    ADDITIONAL=""
    # network-go finds the running webserver by its name, at any address
    local TARGET="$WEB_SERVER"

    ADDITIONAL='"NAME": "firewall", "ROLES": "firewall", "NETWORK": "host", "SCALE": "0", "VOLUMES": [ { "SOURCE": "/etc/user/config/services", "DEST": "/services", "TYPE": "ro" }, { "SOURCE": "/etc/system/data/dns/hosts.local", "DEST": "/etc/dns/hosts.local", "TYPE": "ro" }, { "SOURCE": "/run", "DEST": "/run", "TYPE": "rw" }, { "SOURCE": "/var/run/docker.sock", "DEST": "/var/run/docker.sock", "TYPE": "rw" } ], "EXTRA": "--rm --privileged", "PRE_START": [], "DEPEND": [], "POST_START": [], "CMD": ""'

    echo '{
        "main": {
            "SERVICE_NAME": "framework-scheduler",
            "DOMAIN": "'$DOMAIN'"
        },
            "containers": [
                {
                "IMAGE": "'$DOCKER_REGISTRY_URL'/firewall:latest",
                "UPDATE": "true",
                "MEMORY": "64M",
                '$ADDITIONAL',
                "ENVS": [
                    { "CHAIN": "DOCKER-USER" },
                    { "SOURCE": "smarthostbackend" },
                    { "TARGET": "'$TARGET'" },
                    { "TARGET_PORT": "8080" },
                    { "TYPE": "tcp" },
                    { "COMMENT": "proxy for safebox webserver" },
                    { "OPERATION": "'$ACTION'"}
                ]
                }
            ]
        }' | jq -r . > $SERVICE_DIR/firewall-safebox.json

}

create_domain_from_template() {

    ACTION=$1
    DOMAIN=$2
    
    ADDITIONAL=""
    ADDITIONAL='"NAME": "domain_checker", "ROLES": "domain_checker", "NETWORK": "host", "SCALE": "0", "EXTRA": "--rm --privileged", "PRE_START": [], "DEPEND": [], "POST_START": [], "CMD": ""'
    echo '{
        "main": {
            "SERVICE_NAME": "framework-scheduler",
            "DOMAIN": "'$DOMAIN'"
        },
        "containers": [
            {
            "IMAGE": "'$DOCKER_REGISTRY_URL'/domain-check:latest",
            "UPDATE": "true",
            "MEMORY": "64M",
            '$ADDITIONAL',
            "ENVS": [
                { "PROXY": "smarthostloadbalancer" },
                { "TARGET": "safebox-webserver" },
                { "PORT": "8080" },
                { "DOMAIN": "'$DOMAIN'" },
                { "SMARTHOST_PROXY_PATH": "/smarthost-domains" },
                { "OPERATION": "'$ACTION'"}
                ],
            "VOLUMES": [
                {
                "SOURCE": "/etc/user/config/smarthost-domains",
                "DEST": "/smarthost-domains",
                "TYPE": "rw"
                },
                { 
                "SOURCE": "/etc/system/data/dns/hosts.local",
                "DEST": "/etc/dns/hosts.local",
                "TYPE": "ro" 
                }
            ]
            }
        ]
    }' | jq -r . > $SERVICE_DIR/domain-safebox.json
}

# The domain of the web page is declared in service-framework.json, like the
# domains of every service. An empty one takes it away.
set_remote_access_domain() {

    local FILE=$SERVICE_DIR/service-framework.json
    [ -f $FILE ] || return 0
    # a copy keeps the permissions: the file holds the registry password
    cp -p $FILE $FILE.new &&
        jq --arg web "$WEB_SERVER" --arg domain "$1" '
            (.containers[] | select(.NAME == $web)).DOMAINS =
                (if $domain == "" then [] else [{DOMAIN: $domain, HOST: "safebox-webserver", PORT: 8080}] end)
        ' $FILE >$FILE.new &&
        mv $FILE.new $FILE || echo "ERROR: cannot set the domain in $FILE"
    sh /scripts/network-policy.sh apply service-framework
}

# the containers of the old proxy; with Traefik there are no such files
start_remote_access() {

    local FILE
    for FILE in firewall-safebox domain-safebox; do
        if [ -f $SERVICE_DIR/$FILE.json ]; then
            $service_exec $FILE start info
        fi
    done
}

create_remote_access_json() {

    local DOMAIN=$1
    local ACTION=$2
    local DECLARED="$DOMAIN"
    if [ "$ACTION" == "DELETE" ]; then
        DECLARED=""
    fi

    # Traefik takes the domain from service-framework.json
    if [ "$PROXY_ENGINE" == "traefik" ]; then
        # what an installation with the old proxy has left
        if [ -f $SERVICE_DIR/firewall-safebox.json ]; then
            create_firewall_from_template "DELETE" # takes its rules away
            $service_exec firewall-safebox start info
        fi
        rm -f $SERVICE_DIR/firewall-safebox.json $SERVICE_DIR/domain-safebox.json
        set_remote_access_domain "$DECLARED"
        echo "safebox remote access for URL $DOMAIN ${ACTION:-CREATE}"
        return 0
    fi
    set_remote_access_domain "$DECLARED"

    if [[ -z "$ACTION"  && -f $SERVICE_DIR/firewall-safebox.json ]] || [[ -z "$ACTION"  && -f $SERVICE_DIR/domain-safebox.json ]]; then
        ACTION="MODIFY"
    elif [ -z "$ACTION" ]; then
        ACTION="CREATE"
    fi
    create_firewall_from_template "$ACTION"
    create_domain_from_template "$ACTION" "$DOMAIN"

    echo "safebox remote access for URL $DOMAIN $ACTION"

}

create_framework_dns_records() {

    if [ ! -d /etc/system/data/dns ]; then
        mkdir -p /etc/system/data/dns
        touch /etc/system/data/dns/hosts.local
    fi

    if ! grep -q "safeboxserver" /etc/system/data/dns/hosts.local; then
        FRAMEWORK_IP="$(echo "$FRAMEWORK_SCHEDULER_NETWORK_SUBNET" | cut -d '.' -f1-3).2"
        echo "$FRAMEWORK_IP safeboxserver" >> /etc/system/data/dns/hosts.local
    fi
    if ! grep -q "safebox-webserver" /etc/system/data/dns/hosts.local; then
        FRAMEWORK_WEBSERVER_IP="$(echo "$FRAMEWORK_SCHEDULER_NETWORK_SUBNET" | cut -d '.' -f1-3).3"
        echo "$FRAMEWORK_WEBSERVER_IP safebox-webserver" >> /etc/system/data/dns/hosts.local
    fi

    # A replaced webserver can get another address: record the current one.
    local WEB_CONTAINER="$(container_list 0 .name | grep -E "^$WEB_SERVER(-[0-9a-f]{8})?\$" | head -1)"
    if [ -n "$WEB_CONTAINER" ]; then
        local WEB_IP="$(container_get $WEB_CONTAINER ".NetworkSettings.Networks[\"$FRAMEWORK_SCHEDULER_NETWORK\"].IPAddress // empty")"
        if [ -n "$WEB_IP" ]; then
            local HOSTS=/etc/system/data/dns/hosts.local
            local UPDATED="$(awk '$2 != "safebox-webserver"' $HOSTS; echo "$WEB_IP safebox-webserver")"
            # written in place: containers mount this file itself
            echo "$UPDATED" >$HOSTS
        fi
    fi

}

backup_query_state() {

    echo "backup_query_state"

}

generate_backup_server_secrets () {

        mkdir -p $SECRET_DIR/backup/server

        echo '{ 
            "backupserver":{
                "SSH_HOST":"'$SSH_HOST'",
                "SSH_USER":"'$SSH_USER'",
                "SSH_PORT":"'$SSH_PORT'",
                "SSH_PASSWORD":"'$SSH_PASSWORD'",
                "BACKUP_PASSWORD":"'$BACKUP_PASSWORD'",
                "PERIOD":"'$PERIOD'",
                "COMPRESSION":"'$COMPRESSION'",
                "DIRECTORIES":"'$DIRECTORIES'",
                "SERVICES":"'$SERVICES'"
            }
        }' | jq -r . > $SECRET_DIR/backup/server/backup.json
}

defaulting_missing_parameters() {

    if [ "$SSH_HOST" == "" ] || [ "$SSH_HOST" == "null" ]; then
        SSH_HOST="localhost"
    fi

    if [ "$SSH_PORT" == "" ] || [ "$SSH_PORT" == "null" ]; then
        SSH_PORT="20022"
    fi

    if [ "$SSH_USER" == "" ] || [ "$SSH_USER" == "null" ]; then
        SSH_USER="backup"
    fi

    if [ "$SSH_PASSWORD" == "" ] || [ "$SSH_PASSWORD" == "null" ]; then
        SSH_PASSWORD="backup"
    fi
}

create_backup_service () {

    ADDITIONAL=""
        ADDITIONAL='"EXTRA":"--rm","PRE_START":[],"DEPEND": [],"CMD":""'

        BACKUP_SERVER='{
    "main": {
    "SERVICE_NAME": "backup-server"
    },
    "containers": [
    {
    "IMAGE": "alpine:latest",
    "NAME": "backup-init",
    "NETWORK": "host",
    "UPDATE": "true",
    "MEMORY": "64M",
    "EXTRA": "--rm",
    "VOLUMES":[
        {
        "SOURCE": "/etc/user/data",
        "DEST": "/etc/user/data/",
        "TYPE": "rw"
        }
            ],
    "ENTRYPOINT": "sh -c",
    "CMD": "mkdir -p /etc/user/data/backup/server/ssh",
    "POST_START": []
    },
    {
    "IMAGE": "safebox/backup-server:latest",
    "NAME": "backupserver",
    "NETWORK": "'$NETWORK'",
    "UPDATE": "true",
    "MEMORY": "64M",
    "VOLUMES":[
        {
        "SOURCE": "/etc/user/data",
        "DEST": "/etc/user/data/",
        "TYPE": "ro"
        },
        {
        "SOURCE": "/etc/user/config",
        "DEST": "/etc/user/config/",
        "TYPE": "ro"
        },
        {
        "SOURCE": "/etc/user/secret",
        "DEST": "/etc/user/secret/",
        "TYPE": "ro"
        },
        {
        "SOURCE": "/etc/user/data/backup/server/ssh",
        "DEST": "/home/'$SSH_USER'/",
        "TYPE": "rw"
        }
            ],
    "ENV_FILES":["/etc/user/secret/backup/server/backup.json"],
    '$ADDITIONAL',
    "POST_START": []
        }
    ]
 }' 
    # create backup server secrets from variables
    generate_backup_server_secrets
}

backup_set_service() {

    local BACKUP_PASSWORD="$1"
    local PERIOD="$2"
    local COMPRESSION="$3"

    local PLANNED_TIME="$(echo "$4" | base64 -d)"
    local DIRECTORIES="$5"
    local SERVICES="$6"
    local SSH_HOST="$7"

    local VPN="$8"
    local SSH_PORT="$9"
    local SSH_USER="${10}"
    local SSH_PASSWORD="${11}"
    local OPERATION="${12}"

    defaulting_missing_parameters

    if [ "$OPERATION" == "DELETE" ]; then

        sed -i '/service-backup/d' /etc/user/data/cron/crontab.txt
        # delete service
        rm -f /etc/user/config/services/service-backup-server*
        rm -rf /etc/user/data/backup/server
        rm -rf /etc/user/secret/backup/server
        debug "Service backup server service deleted."

    elif [ "$OPERATION" == "MODIFY" ]; then

        # modify only secrets for backup server, it will be affected at the next cron job
        generate_backup_server_secrets

    else

        if [ -z "$SSH_PORT" ] ; then
            SSH_PORT=20022
        fi

        if [ "$VPN" == "true" ]; then
            NETWORK=$VPN_NETWORK
            create_backup_service
        else
            NETWORK="host"
            create_backup_service
        fi
    
    fi

    if [ -n "$PLANNED_TIME" ]; then
        if [ "$VPN" == "true" ]; then
            if [ -n "$BACKUP_SERVER" ] ; then
                echo "$BACKUP_SERVER" | jq -r . >/etc/user/config/services/service-backup-server-vpn.json
            fi
            echo "'$PLANNED_TIME' service service-backup-server-vpn" >> /etc/user/data/cron/crontab.txt 
        else
            if [ -n "$BACKUP_SERVER" ] ; then
             echo "$BACKUP_SERVER" | jq -r . >/etc/user/config/services/service-backup-server-local.json
            fi
            echo "'$PLANNED_TIME' service service-backup-server-local" >> /etc/user/data/cron/crontab.txt 
        fi
    fi    


}

backup_set_client() {

    local NAME="$1"
    local SIZE="$2"
    local VPN="$3"
    local SSH_PORT="$4"
    local SSH_USER="$5"
    local SSH_PASSWORD="$6"
    local OPERATION="$7"
    local VPN_KEY="$8"

    defaulting_missing_parameters

    if [ "$OPERATION" == "DELETE" ]; then
        # delete service
        if [ -f "/etc/user/config/services/service-backup-client-$NAME.json" ]; then

            debug "service-backup-client-$NAME.json stop force dns-remove"
            $service_exec service-backup-client-$NAME.json stop force dns-remove
            rm -f /etc/user/config/services/service-backup-client-$NAME.json
            debug "Service backup client $NAME deleted."

        fi

    else

        if [ -z "$SSH_PORT" ] ; then
            SSH_PORT=20022
        fi

        if [ "$VPN" == "true" ]; then
            NETWORK=$NAME
            PORT='"PORTS": [{"SOURCE":"null","DEST":"'$SSH_PORT'","TYPE":"tcp"}],'
        else
            NETWORK="host"
            PORT='"PORTS": [{"SOURCE":"'$SSH_PORT'","DEST":"'$SSH_PORT'","TYPE":"tcp"}],'
        fi

        ADDITIONAL=""
        ADDITIONAL='"EXTRA":"--restart=always","PRE_START":[],"DEPEND":[],"CMD": ""'
        ENVS='"ENVS":[{"SSH_USER":"'$SSH_USER'"},{"SSH_PORT":"'$SSH_PORT'"},{"SSH_PASSWORD":"'$SSH_PASSWORD'"},{"VPN_CLIENT_KEY":"'$VPN_KEY'"}],'

        echo '{
    "main": {
    "SERVICE_NAME": "'$NAME'"
    },
    "containers": [
    {
    "IMAGE": "alpine:latest",
    "NAME": "'$NAME'-init",
    "NETWORK": "host",
    "UPDATE": "true",
    "MEMORY": "64M",
    "EXTRA": "--rm",
    "VOLUMES":[
        {
        "SOURCE": "/etc/user/data",
        "DEST": "/etc/user/data/",
        "TYPE": "rw"
        }
            ],
    "ENTRYPOINT": "sh -c",
    "CMD": "mkdir -p /etc/user/data/backup/clients/'$NAME'/backup && mkdir -p /etc/user/data/backup/clients/'$NAME'/ssh && chmod -R '$SSH_USER':'$SSH_USER' /etc/user/data/backup/clients/'$NAME'",
    "POST_START": []
    },
    {
    "IMAGE": "safebox/backup-client:latest",
    "NAME": "'$NAME'",
    "UPDATE": "true",
    "MEMORY": "64M",
    "NETWORK": "'$NETWORK'",
    '$ADDITIONAL',
    '$ENVS'
    '$PORT'
    "VOLUMES":[
        { 
        "SOURCE": "/etc/user/data/backup/clients/'$NAME'/backup",
        "DEST": "/home/'$SSH_USER'/backup",
        "TYPE": "rw"                   
        },                       
        {
        "SOURCE": "/etc/user/data/backup/clients/'$NAME'/ssh",                   
        "DEST": "/home/'$SSH_USER'/.ssh",
        "TYPE": "rw"
        }
            ],
    "POST_START": []
        }
    ]
 }' | jq -r . >/etc/user/config/services/service-backup-client-$NAME.json

        debug "service-backup-client-$NAME.json start info"
        $service_exec service-backup-client-$NAME.json start info &

    fi

}

backup_challenge_clients() {

    echo "backup_challenge_clients"

}

restore_from_backup() {

    echo "restore_from_backup"

}

create_htpasswd_file() {

    local USER="$1"
    local PASSWD="$2"

    mkdir -p $(dirname $HTPASSWD_FILE)

    install -m 644 -o 65534 -g 65534 /dev/null $HTPASSWD_FILE
    htpasswd -cbB $HTPASSWD_FILE $USER $PASSWD
    # domains with BASIC_AUTH carry the users
    sh /scripts/network-policy.sh sync
}

deploy_additionals() {

    local DIR="$1"
    local NAME="$2"
    local JSON="$(echo "$3" | base64 -d)"

    debug "DEPLOY: $NAME"
    debug "JSON: $JSON"

    if [ ! -d "$SECRET_DIR/$NAME" ]; then
        mkdir -p "$SECRET_DIR/$NAME"
    fi

    # copy json files into service directory
    cp -rv $DIR/$NAME-secret.json $SECRET_DIR/$NAME/$NAME.json

    cp -rv $DIR/*.json $SERVICE_DIR/
    rm $SERVICE_DIR/template.json
    rm $SERVICE_DIR/$NAME-secret.json

    # env variables are named by "key" from the source template
    # for example NEXTCLOUD_DOMAIN, NEXTCLOUD_USERNAME, NEXTCLOUD_PASSWORD have to be set by according to template

    # Loop through each key in the JSON and create a variable
    for key in $(echo "$JSON" | jq -r 'keys[]'); do
        value=$(echo "$JSON" | jq -r --arg k "$key" '.[$k]')
        # eval "$key=$value"
        value=$(echo "$value" | sed 's/\//\\\//g') # escape / character

        # replace variables in secret and domain files
        sed -i "s/#$key/$value/g" $SECRET_DIR/$NAME/$NAME.json
        #sed -i "s/#"$key"/"$value"/g" $SERVICE_DIR/domain-$NAME.json
        sed -i "s/#$key/$value/g" $SERVICE_DIR/*$NAME*.json
    done

    # start service
    debug "$service_exec service-$NAME.json start info"
    $service_exec service-$NAME.json start info &
    PID=$!
}

remove_additionals() {
    local DIR="$1"
    local NAME="$2"

    debug "UNINSTALL: $NAME"

    # delete firewall rules
    FIREWALLS=""
    FIREWALLS="$(ls $SERVICE_DIR/firewall-*.json | grep $NAME)"
    for FIREWALL in $(echo $FIREWALLS); do
        cat $FIREWALL | jq '.containers[] |= (
        if (.ENVS | map(has("OPERATION")) | any) then
            # If any entry has OPERATION key, update it
            .ENVS = [.ENVS[] | if has("OPERATION") then {"OPERATION": "DELETE"} else . end]
        else
            # If no entry has OPERATION key, add new entry
            .ENVS += [{"OPERATION": "DELETE"}]
        end
        )' >$FIREWALL.tmp
        debug "$service_exec $FIREWALL.tmp start info"
        $service_exec $FIREWALL.tmp start info
        rm $FIREWALL.tmp
    done

    # delete domains
    DOMAINS=""
    DOMAINS="$(ls $SERVICE_DIR/domain-*.json | grep $NAME)"
    for DOMAIN in $(echo $DOMAINS); do
        cat $DOMAIN | jq '.containers[] |= (
        if (.ENVS | map(has("OPERATION")) | any) then
            # If any entry has OPERATION key, update it
            .ENVS = [.ENVS[] | if has("OPERATION") then {"OPERATION": "DELETE"} else . end]
        else
            # If no entry has OPERATION key, add new entry
            .ENVS += [{"OPERATION": "DELETE"}]
        end
        )' >$DOMAIN.tmp
        debug "$service_exec $DOMAIN.tmp start info"
        $service_exec $DOMAIN.tmp start info
        rm $DOMAIN.tmp
    done

    # remove related directories and files
    # get volume destinations
    DESTINATIONS=""
    VOLUMES=""
    DESTINATIONS=$(cat $SERVICE_DIR/service-$NAME.json | jq -r '[.containers[] | select(has("VOLUMES")) | .VOLUMES[] | select(.SHARED != "true") | .SOURCE] | unique[]' | grep $NAME)
    for DESTINATION in $(echo $DESTINATIONS); do
        if [ -d "$DESTINATION" ] || [ -f "$DESTINATION" ]; then
            rm -rf $DESTINATION
            debug "deleted directory or file: $DESTINATION"
        fi
    done

    ENV_FILES=$(cat $SERVICE_DIR/service-$NAME.json | jq -r '[.containers[] | select(has("ENV_FILES")) | .ENV_FILES[]] | unique[]')
    for ENV_FILE in $(echo $ENV_FILES); do
        if [ -f "$ENV_FILE" ]; then
            rm -rf $ENV_FILE
            debug "deleted environment file: $ENV_FILE"
        fi
    done

    VOLUMES=$(cat $SERVICE_DIR/service-$NAME.json | jq -r '[.containers[] | select(has("VOLUMES")) | .VOLUMES[] | select(.SHARED != "true") | .SOURCE] | unique[]' | grep -vE 'USER|SYSTEM')

    # stop service
    # force: also removes the stopped containers
    debug "$service_exec service-$NAME.json stop force dns-remove"
    $service_exec service-$NAME.json stop force dns-remove

    for VOLUME in $(echo $VOLUMES | grep -vE 'USER|SYSTEM|SHARED'); do
        if [ "$(echo $VOLUME | cut -d '/' -f1)" ]; then
            volume_remove $VOLUME
            debug "deleted volume: $VOLUME"

        fi
    done

    # remove service files
    rm $SERVICE_DIR/*"-"$NAME.json # service, domain, etc.
    sh /scripts/network-policy.sh sync

}

get_repositories() {

    local REPOS
    local BASE
    local TREES=""
    local REPO

    if [ ! -f "/etc/user/config/repositories.json" ]; then
        create_repositories_json
    fi

    REPOS=$(jq -r .repositories[] /etc/user/config/repositories.json) # list of repos, delimiter by space
    for REPO in $REPOS; do

        BASE=$(basename $REPO | cut -d '.' -f1)
        if [ ! -d "/tmp/$BASE" ]; then
            GIT_HTTP_CONNECT_TIMEOUT=10 GIT_HTTP_TIMEOUT=30 git clone $REPO /tmp/$BASE >/dev/null
        else
            cd /tmp/$BASE
	    date >> /tmp/pull.log
            GIT_HTTP_CONNECT_TIMEOUT=10 GIT_HTTP_TIMEOUT=30 git pull >> /tmp/pull.log
        fi
        if [ -f "/tmp/$BASE/applications-tree.json" ]; then
            TREES=$TREES" /tmp/$BASE/applications-tree.json"
        fi
    done

    echo $TREES
}

check_volumes() {

    RET=1
    if [ ! -d "/var/tmp/shared" ]; then
        volume_create SHARED
        RET=0
    else
        rm -rf /var/tmp/shared/input/*
        rm -rf /var/tmp/shared/output/*
    fi

    if [ ! -d "/etc/system/data/" ]; then
        volume_create SYSTEM_DATA
        RET=0
    fi
    if [ ! -d "/etc/system/config/" ]; then
        volume_create SYSTEM_CONFIG
        RET=0
    fi
    if [ ! -d "/etc/system/log/" ]; then
        volume_create SYSTEM_LOG
        RET=0
    fi
    if [ ! -d "/etc/user/data/" ]; then
        volume_create USER_DATA
        RET=0
    fi
    if [ ! -d "/etc/user/config/" ]; then
        volume_create USER_CONFIG
        RET=0
    fi
    if [ ! -d "/etc/user/secret/" ]; then
        volume_create USER_SECRET
        RET=0
    fi
    echo $RET
}

check_dirs_and_files() {

    RET=0
    if [ ! -d "/var/tmp/shared" ]; then
        mkdir -p /var/tmp/shared
    fi

    if [ ! -d "/var/tmp/shared/input" ]; then
        mkdir -p /var/tmp/shared/input
    fi

    if [ ! -d "/var/tmp/shared/output" ]; then
        mkdir -p /var/tmp/shared/output
    fi
    # Setting file and directory permssion
    chown -R 65534:65534 /var/tmp/shared
    chmod -R a+rws /var/tmp/shared
    setfacl -d -m u:65534:rw /var/tmp/shared
    setfacl -d -m g:65534:rw /var/tmp/shared
    setfacl -d -m o:65534:rw /var/tmp/shared

    if [ ! -d "/etc/user/config/services/" ]; then
        mkdir -p /etc/user/config/services/
    fi

    if [ ! -d "/etc/user/config/services/tmp/" ]; then
        mkdir -p /etc/user/config/services/tmp/

        if [[ -f "/etc/user/config/system.json" && -f "/etc/user/config/user.json" ]]; then
            RET=1
        fi
    fi

    if [ ! -d "/etc/system" ]; then
        mkdir -p "/etc/system"
    fi

    if [ ! -d "/etc/user/secret" ]; then
        mkdir -p "/etc/user/secret"
    fi
    echo $RET
}

check_subnets() {

    RET=1
    SUBNETS=$(network_list 'select(.Driver == "bridge") | .IPAM.Config[]?.Subnet')
    RES=$(echo "$SUBNETS" | grep "172.19.")
    if [ "$RES" != "" ] && [ -n "$(network_list .Name | grep framework-network)" ]; then
        for R in $RES; do
            NUMBER=$(echo $R | cut -d '.' -f3)
            if [[ $NUMBER -ge 0 && $NUMBER -le 254 ]]; then
                RET=0
            fi
        done
    fi
    echo $RET
}

check_framework_scheduler_status() {

    ACTUAL_FRAMEWORK_SCHEDULER_NAME=$1

    RET=1
    if [ "$ACTUAL_FRAMEWORK_SCHEDULER_NAME" != "$FRAMEWORK_SCHEDULER_NAME" ]; then
        RET=0
    else
        desired_subnet=$FRAMEWORK_SCHEDULER_NETWORK_SUBNET
        existing_subnets=$(network_list '.IPAM.Config[]?.Subnet')

        # Check if the desired subnet is in the list of existing subnets
        if echo "$existing_subnets" | grep -q "$desired_subnet"; then
            if [ "$(network_get $FRAMEWORK_SCHEDULER_NETWORK '[.IPAM.Config[]?.Subnet] | join("")')" != "$FRAMEWORK_SCHEDULER_NETWORK_SUBNET" ]; then
                RET=0
            fi
        else
            RET=0
        fi
    fi

}

add_repository() {
    NEW_REPO="$1"

    if [ ! -f "/etc/user/config/repositories.json" ]; then
        create_repositories_json
    fi
    UPDATED_REPOS=$(cat /etc/user/config/repositories.json | jq '.repositories += ["'$NEW_REPO'"]')
    echo "$UPDATED_REPOS" | jq -r . >/etc/user/config/repositories.json
}

create_repositories_json() {

    echo ' {
    "repositories": [ "https://github.com/safeboxnetwork/default-applications-tree.git" ]
    }' | jq -r . >/etc/user/config/repositories.json
}

create_system_json() {
    echo '{
    "NETWORK": {
        "IP_POOL_START": "172.19.0.0",
        "IP_POOL_END": "172.19.254.0",
        "IP_SUBNET": "24"
        }
    }' | jq -r . >/etc/user/config/system.json
}

create_user_json() {
    touch /etc/user/config/user.json
}

create_framework_json() {

    if [ "$DEBUG_MODE" == "true" ]; then
        ENTRYPOINT='"ENTRYPOINT": "sh","CMD": "sleep 86400",'
    else
        ENTRYPOINT=""
    fi



    ADDITIONAL=""
    ADDITIONAL='"EXTRA": "--label logging=promtail_user --label logging_jobname=containers --restart=always", "PRE_START": [], "DEPEND": [], "CMD": ""'

    # A scheduler started from this file replaces the one of an installation,
    # where applications use the subnet range: check_subnets must not stop it.
    SCHEDULER_ENV=$(printf '%s' "$GLOBAL_ENV" | jq -c '. + [{"UPGRADE": "true"}]')

    # The file is written anew at every start: the domains which install and
    # settings have declared for the web page stay.
    local WEB_DOMAINS="$(jq -c --arg web "$WEB_SERVER" '[.containers[] | select(.NAME == $web) | .DOMAINS[]?]' \
        /etc/user/config/services/service-framework.json 2>/dev/null)"

    # network-go applies the rules in networks.json. It is the only privileged
    # part, and it survives upgrades of the scheduler.
    NETWORK_GO=', {
      "IMAGE": "'$DOCKER_REGISTRY_URL'/'$NETWORK_GO_IMAGE':'$NETWORK_GO_VERSION'",
      "NAME": "'$NETWORK_GO_NAME'",
      "UPDATE": "true",
      "MEMORY": "128M",
      "NETWORK": "host",
      "EXTRA": "--pid host --cap-add NET_ADMIN --cap-add SYS_ADMIN --cap-add SYS_PTRACE --label logging=promtail_user --label logging_jobname=containers --restart=unless-stopped",
      "PRE_START": [], "DEPEND": [], "CMD": "",
      "NETWORK_POLICY": [], "DOMAINS": [],
      "ENVS": [
        { "NETWORKS_CONFIG_PATH": "/etc/user/config/networks.json" },
        { "HOSTS_FILE_PATH": "/etc/system/data/dns/hosts.local" },
        { "NETWORK_GO_LOG_PATH": "/etc/system/log/network-go/network-go.log" },
        { "XTABLES_LOCKFILE": "/run/host/xtables.lock" }
      ],
      "VOLUMES": [
        { "SOURCE": "/var/run/docker.sock", "DEST": "/var/run/docker.sock", "TYPE": "rw" },
        { "SOURCE": "/run", "DEST": "/run/host", "TYPE": "rw" },
        { "SOURCE": "/etc/user/config", "DEST": "/etc/user/config", "TYPE": "rw" },
        { "SOURCE": "/etc/system/data", "DEST": "/etc/system/data", "TYPE": "ro" },
        { "SOURCE": "/etc/system/log", "DEST": "/etc/system/log", "TYPE": "rw" }
      ],
      "POST_START": []
    }'

    echo '{
  "main": {
    "SERVICE_NAME": "framework"
  },
  "containers": [
    {
      "IMAGE": "'$DOCKER_REGISTRY_URL'/'$FRAMEWORK_SCHEDULER_IMAGE':'$FRAMEWORK_SCHEDULER_VERSION'",
      "NAME": "'$FRAMEWORK_SCHEDULER_NAME'",
      "UPDATE": "true",
      "MEMORY": "256M",
      "NETWORK": "'$FRAMEWORK_SCHEDULER_NETWORK'",
      '$ADDITIONAL',
      "ENVS": '"$SCHEDULER_ENV"',
      "NETWORK_POLICY": [], "DOMAINS": [],
      '$ENTRYPOINT'
      "VOLUMES":[
        { "SOURCE": "/var/tmp/shared",
          "DEST": "'$SHARED'",
          "TYPE": "rw"
        },
        { "SOURCE": "/etc/system/data",
          "DEST": "/etc/system/data",
          "TYPE": "rw"
        },
        { "SOURCE": "/etc/system/config",
          "DEST": "/etc/system/config",
          "TYPE": "rw"
        },
        { "SOURCE": "/etc/system/log",
          "DEST": "/etc/system/log",
          "TYPE": "rw"
        },
        { "SOURCE": "/etc/user/data",
          "DEST": "/etc/user/data",
          "TYPE": "rw"
        },
        { "SOURCE": "/etc/user/config",
          "DEST": "/etc/user/config",
          "TYPE": "rw"
        },
        { "SOURCE": "/etc/user/secret",
          "DEST": "/etc/user/secret",
          "TYPE": "rw"
        },
        { "SOURCE": "/var/run/docker.sock",
          "DEST": "/var/run/docker.sock",
          "TYPE": "rw"
        }
            ],
      "POST_START": []
    },
	{
      "IMAGE": "'$DOCKER_REGISTRY_URL'/'$WEB_IMAGE':'$WEBSERVER_VERSION'",
      "NAME": "'$WEB_SERVER'",
      "UPDATE": "true",
      "MEMORY": "128M",
      "NETWORK": "'$FRAMEWORK_SCHEDULER_NETWORK'",
      '$ADDITIONAL',
      "NETWORK_POLICY": [
        { "FROM": ["'$PROXY_NAME'"], "TO": ["'$WEB_SERVER'"], "PORT": 8080, "PROTO": "tcp" }
      ],
      "DOMAINS": '"${WEB_DOMAINS:-[]}"',
      "PORTS":[
        { "SOURCE": "'$WEBSERVER_PORT'",
          "DEST": "8080",
          "TYPE": "tcp"
        }
            ],
      "VOLUMES":[
        { "SOURCE": "/var/tmp/shared",
          "DEST": "'$SHARED'",
          "TYPE": "rw"
        }
            ],
      "POST_START": []
    }'"$NETWORK_GO"'
  ]
}
  ' | jq -r . >/etc/user/config/services/service-framework.json
}

ensure_network_go() {

    if [ "$(container_get $NETWORK_GO_NAME .State.Status)" == "running" ]; then
        return 0
    fi
    if [ ! -f $SERVICE_DIR/service-framework.json ]; then
        return 1
    fi
    echo "Starting $NETWORK_GO_NAME"
    container_remove $NETWORK_GO_NAME
    $service_exec service-framework.containers.$NETWORK_GO_NAME start
}

# The rules stay in place while the container is replaced.
upgrade_network_go() {

    local IMAGE="$DOCKER_REGISTRY_URL/$NETWORK_GO_IMAGE:$NETWORK_GO_VERSION"
    image_pull "$IMAGE" || true
    if ! image_exists "$IMAGE"; then
        echo "Image $IMAGE is not available, keeping the running $NETWORK_GO_NAME"
        return 1
    fi
    container_remove $NETWORK_GO_NAME
    ensure_network_go
}

# At start the configured image also replaces a network-go which already runs.
start_network_go() {

    local CURRENT="$(container_get $NETWORK_GO_NAME '.Config.Image // empty')"
    if [ -n "$CURRENT" ] && [ "$CURRENT" != "$DOCKER_REGISTRY_URL/$NETWORK_GO_IMAGE:$NETWORK_GO_VERSION" ]; then
        echo "Replacing $NETWORK_GO_NAME, which runs $CURRENT"
        upgrade_network_go
    else
        ensure_network_go
    fi
}

check_update() {

    local IMAGE="$1"

    debug "IMAGE: $IMAGE"

    REPOSITORY_URL=$(echo $IMAGE | cut -d '/' -f1)

    # if image repository url doesn't contain dot (safebox)
    if [[ "$(echo "$REPOSITORY_URL" | grep '\.')" == "" ]]; then
        REMOTE_URL="registry.hub.docker.com"
        TEMP_PATH=$IMAGE
        TEMP_IMAGE=$(echo $TEMP_PATH | cut -d ':' -f1)
        TOKEN=$(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:{$TEMP_IMAGE}:pull" | jq -r .token)
        TOKEN_HEADER='-H "Authorization: Bearer '$TOKEN'"'
    else
        REMOTE_URL=""
        # -f2- IMAGE can contain subdirectories
        TEMP_PATH=$(echo $IMAGE | cut -d '/' -f2-)
        TOKEN=""
        TOKEN_HEADER=""
    fi

    debug "TEMP PATH: $TEMP_PATH"
    TEMP_IMAGE=$(echo $TEMP_PATH | cut -d ':' -f1)
    TEMP_VERSION=$(echo $TEMP_PATH | cut -d ':' -f2)
    if [ "$TEMP_VERSION" == "$TEMP_IMAGE" ]; then # version is not set
        TEMP_VERSION="latest"
    fi

    REMOTE_URL="https://$REMOTE_URL/v2/$TEMP_IMAGE/manifests/$TEMP_VERSION"
    debug "REMOTE_URL: $REMOTE_URL"

    # Check whether repository url is available
    #CURL_CHECK="curl -m 5 -s -o /dev/null -w "%{http_code}" https://$REPOSITORY_URL/v2/"
    CURL_CHECK='curl -m 5 -s -o /dev/null -I '"$TOKEN_HEADER"' -w "%{http_code}" '"$REMOTE_URL"
    CURL_CHECK_CODE=$(eval $CURL_CHECK)

    # if valid accessible url
    if [[ "$CURL_CHECK_CODE" == "200" ]]; then
        debug "$REMOTE_URL repository accessed successfully"

        #digest=$(curl --silent -H "Accept: application/vnd.docker.distribution.manifest.v2+json" "$REMOTE_URL" | jq -r '.config.digest');
        # Digest for the whole manifest, which includes all architectures.
        CURL_DIGEST='curl -s -I '"$TOKEN_HEADER"' -H "Accept: application/vnd.oci.image.index.v1+json" '"$REMOTE_URL"' | grep -i Docker-Content-Digest | cut -d " " -f2 | tr -d "\r\n"'
        digest=$(eval $CURL_DIGEST)

        # Digest for the whole manifest, which includes all architectures.
        local_digest=$(image_digest $IMAGE)

        debug "REMOTE DIGEST: $digest"
        debug "LOCAL DIGEST: $local_digest"

        if [ "$digest" != "$local_digest" ]; then
            echo "Update available. You can execute update command..."
            UPDATE="1"
        else
            UPDATE="0"
            echo "Already up to date. Nothing to do."
        fi
    else
        debug "$REMOTE_URL not accessible, http error code: $CURL_CHECK_CODE"

        echo "Force image pull has started without digest check..."
        image_pull "$IMAGE"
        STATUS=$?
        debug "PULL STATUS: $STATUS"
        if [ $STATUS != 0 ]; then # Exit status of last task
            echo "PULL ERROR: $IMAGE no any new image accessible in registry $REPOSITORY_URL"
        else
            UPDATE="1"
        fi
    fi
}

upgrade_scheduler() {

    if [ -f $SERVICE_DIR/service-framework.json ]; then
        # The replacement takes over the name, which this container may have. It
        # would count as "already running", and removing it would leave none.
        local OWN_NAME="$(container_get $HOSTNAME '.Name | ltrimstr("/")')"
        local RETIRING="$FRAMEWORK_SCHEDULER_NAME-retiring-$(head /dev/urandom | tr -dc '0-9' | head -c 6)"
        container_rename $HOSTNAME $RETIRING
        $service_exec service-framework.containers.$FRAMEWORK_SCHEDULER_NAME start
        if [ "$(container_get $FRAMEWORK_SCHEDULER_NAME .State.Running)" != "true" ]; then
            echo "The new framework scheduler did not start, keeping this one"
            container_remove $FRAMEWORK_SCHEDULER_NAME
            container_rename $HOSTNAME $OWN_NAME
            return 1
        fi
    else
        # # Upgrading framework scheduler
        debug "Upgrading framework scheduler..."
        local IMAGE="$DOCKER_REGISTRY_URL/$FRAMEWORK_SCHEDULER_IMAGE:$FRAMEWORK_SCHEDULER_VERSION"
        image_pull "$IMAGE" >/dev/null 2>&1

        FRAMEWORK_SCHEDULER_NAME="$FRAMEWORK_SCHEDULER_NAME-$(head /dev/urandom | tr -dc '0-9' | head -c 6)"

        # the settings of this installation, then what the new scheduler needs;
        # they contain the registry password, so nothing of it is printed
        local CONFIG=$(printf '%s' "$GLOBAL_ENV" | jq -c \
            --arg image "$IMAGE" --arg network "$FRAMEWORK_SCHEDULER_NETWORK" --arg port "$WEBSERVER_PORT" \
            --arg force "$RUN_FORCE" --arg url "$DOCKER_REGISTRY_URL" --arg debug "$DEBUG_MODE" '
            (add + {WEBSERVER_PORT: $port, RUN_FORCE: $force, UPGRADE: "true", DOCKER_REGISTRY_URL: $url}
                + (if $debug == "true" then {DEBUG_MODE: "true"} else {} end)) as $env
            | {
                Image: $image,
                WorkingDir: "/etc/user/config/services/",
                Env: ($env | to_entries | map("\(.key)=\(.value)")),
                HostConfig: {
                    Binds: [
                        "SHARED:/var/tmp/shared",
                        "/var/run/docker.sock:/var/run/docker.sock",
                        "SYSTEM_DATA:/etc/system/data",
                        "SYSTEM_CONFIG:/etc/system/config",
                        "SYSTEM_LOG:/etc/system/log",
                        "USER_DATA:/etc/user/data",
                        "USER_CONFIG:/etc/user/config",
                        "USER_SECRET:/etc/user/secret"
                    ],
                    RestartPolicy: {Name: "always"},
                    NetworkMode: $network
                }
            }
            + (if $debug == "true" then {Entrypoint: ["sh"], Cmd: ["-c", "sleep 86400"]} else {} end)')
        echo "Starting $FRAMEWORK_SCHEDULER_NAME from $IMAGE"
        container_run $FRAMEWORK_SCHEDULER_NAME "$CONFIG"
    fi
}

upgrade() {
    local NAME=$1

    if [ "$NAME" == "webserver" ]; then
        debug "$service_exec service-framework.containers.$NAME stop force"
        $service_exec service-framework.containers.$NAME stop force
        debug "$service_exec service-framework.containers.$NAME start info"
        $service_exec service-framework.containers.$NAME start info &
    else
        if ! echo "$NAME" | grep -q '\.'; then
        NAME="$NAME.json"
        fi
        
        debug "$service_exec $NAME stop force"
        $service_exec $NAME stop force
        debug "$service_exec $NAME start info"
        $service_exec $NAME start info &

    fi

    PID=$!
}

execute_task() {
    TASK="$1"
    B64_JSON="$2"
    DATE=$(date +"%Y%m%d%H%M")

    # Executing task
    TASK_NAME=$(echo $TASK | cut -d ':' -f1)
    if [ "$TASK_NAME" != "check_vpn" ]; then
        debug "TASK: $(echo $TASK_NAME | cut -d ':' -f1)"
    fi

    # these tasks can record firewall rules
    case "$TASK_NAME" in
    install | deployment | settings | backup | upgrade | save_vpn | request_letsencrypt | create_service | start_service)
        ensure_network_go
        ;;
    esac

    # checking sytem status
    SYSTEM_STATUS=$(ls /etc/user/config/services/*.json | grep -v service-framework.json)
    if [ "$SYSTEM_STATUS" != "" ]; then
        INSTALL_STATUS="1" # has previous install
    else
        INSTALL_STATUS="2" # new install
    fi

    if [ "$TASK_NAME" == "install" ]; then
        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "INSTALL_STATUS": "0" }' | jq -r . | base64 -w0) # install has started
        #redis-cli -h $REDIS_SERVER -p $REDIS_PORT SET $TASK "$JSON_TARGET"
        install -m 666 -g 65534 /dev/null $SHARED/output/$TASK.json
        echo $JSON_TARGET | base64 -d >$SHARED/output/$TASK.json

        if [ "$PROXY_ENGINE" == "traefik" ] &&
            echo $B64_JSON | base64 -d | jq -e '.SMARTHOST_PROXY // "" | ascii_downcase | . == "yes" or . == "y" or . == "true"' >/dev/null; then
            sh /scripts/install-proxy.sh "$B64_JSON"
        else
            sh /scripts/install.sh "$B64_JSON" "$service_exec" "true" "$GLOBAL_VERSION"
        fi

        # check username and password
        AUTH_USERNAME=$(echo $B64_JSON | base64 -d | jq -r .AUTH_USERNAME)
        AUTH_PASSWORD=$(echo $B64_JSON | base64 -d | jq -r .AUTH_PASSWORD)
        ENABLE_GUARD=$(echo $B64_JSON | base64 -d | jq -r .ENABLE_GUARD)
        REMOTE_ACCESS=$(echo $B64_JSON | base64 -d | jq -r .REMOTE_ACCESS)
        REMOTE_ACCESS_DOMAIN=$(echo $B64_JSON | base64 -d | jq -r .REMOTE_ACCESS_DOMAIN)
        # installation.json may name the domain in REMOTE_ACCESS itself
        if echo "$REMOTE_ACCESS" | grep -q '\.'; then
            REMOTE_ACCESS_DOMAIN="$REMOTE_ACCESS"
            REMOTE_ACCESS="yes"
        fi


        if [ $(echo $B64_JSON | base64 -d | jq -r .USER_AUTH) == "yes" ]; then 

            if [[ "$AUTH_USERNAME" != "null" &&  ! -z "$AUTH_USERNAME" ]] && [[ "$AUTH_PASSWORD" != "null" && ! -z "$AUTH_PASSWORD" ]]; then
                create_htpasswd_file "$AUTH_USERNAME" "$AUTH_PASSWORD"
            fi
        fi
        if [ "$REMOTE_ACCESS" == "yes" ]; then
            if [[ "$REMOTE_ACCESS_DOMAIN" != "" && "$AUTH_USERNAME" != "null" &&  ! -z "$AUTH_USERNAME" ]] && [[ "$AUTH_PASSWORD" != "null" && ! -z "$AUTH_PASSWORD" ]]; then

                create_framework_dns_records
                create_remote_access_json "$REMOTE_ACCESS_DOMAIN"
                create_htpasswd_file "$AUTH_USERNAME" "$AUTH_PASSWORD"

                start_remote_access &
            fi
        else
            if [ "$REMOTE_ACCESS" == "no" ]; then
                create_remote_access_json "" DELETE
            fi
        fi
        
        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "INSTALL_STATUS": "'$INSTALL_STATUS'" }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "request_letsencrypt" ]; then
        DOMAINS=$(echo $B64_JSON | base64 -d | jq -r 'keys[]')
        for DOMAIN in $(echo $DOMAINS); do
            REQUEST=$(echo $B64_JSON | base64 -d | jq -r ".[\"$DOMAIN\"].status")

            if [ "$REQUEST" == "requested" ]; then
                echo "New certificate for $DOMAIN is requested."
                echo "Modifying $DOMAIN_FILE.json for $DOMAIN"
                jq '.containers[0].ENVS |= map(if has("OPERATION") then .OPERATION = "MODIFY" else . end) | \
                .containers[0].ENVS |= map(if has("DOMAIN") then .DOMAIN = "'$DOMAIN'" else . end)' \
                /etc/user/config/services/$DOMAIN_FILE.json > /tmp/$DOMAIN_FILE.json && \
                mv /tmp/$DOMAIN_FILE.json /etc/user/config/services/$DOMAIN_FILE.json
                debug "$service_exec $DOMAIN_FILE.json start info"
                $service_exec $DOMAIN_FILE.json start info &
            fi
        done
        JSON_TARGET=$B64_JSON

    elif [ "$TASK_NAME" == "system" ]; then
        SYSTEM_LIST="core-dns.json cron.json letsencrypt.json local-proxy.json service-framework.json smarthost-proxy-scheduler.json smarthost-proxy.json"
        INSTALLED_SERVICES=$(ls /etc/user/config/services/*.json)
        SERVICES=""
        for SERVICE in $(echo $INSTALLED_SERVICES); do
            X=$(echo $SYSTEM_LIST | grep -w "$(basename $SERVICE)")
            if [ "$X" == "" ] && [ "$(jq -r '.main.SYSTEM // empty' $SERVICE)" == "true" ]; then
                X="SYSTEM" # created from a template as a system service
            fi
            if [ "$X" != "" ]; then # is is a system file
                CONTENT=$(cat $SERVICE | base64 -w0)
                if [ "$SERVICES" != "" ]; then
                    SEP=","
                else
                    SEP=""
                fi

                SERVICE_NAME=$(cat $SERVICE | jq -r .main.SERVICE_NAME)
                CONTAINER_NAMES=$(cat $SERVICE | jq -r .containers[].NAME)

                CON_IDS=""
                for CONTAINER_NAME in $CONTAINER_NAMES; do
                    CON_ID=$(container_list 1 '"\(.Id[0:12]) \(.name)"' | grep -E " $CONTAINER_NAME(-|$)" | awk '{print $1}')
                    CON_IDS=$CON_IDS" "$CON_ID

                done
                CON_IDS=$(echo "$CON_IDS" | tr ' ' '\n' | sort -u | tr '\n' ' ')

                CONTAINERS=""
                for CON_ID in $CON_IDS; do
                    if [ "$CONTAINERS" != "" ]; then
                        CONTAINERS=$CONTAINERS"|"
                    fi
                    CONTAINERS="$CONTAINERS"$(container_list 1 "select(.Id | startswith(\"$CON_ID\")) | \"\(.name)#\(.image)#\(.Status)\"")
                done

                SERVICES=$SERVICES$SEP'"'$SERVICE_NAME'": {"content": "'$CONTENT'", "running": "'$CONTAINERS'"}'
            fi
        done

        if [ -f $HTPASSWD_FILE ]; then
            HTPASSWD_CONTENT=$(cat $HTPASSWD_FILE | base64 -w0)
        fi

        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "INSTALL_STATUS": "'$INSTALL_STATUS'", "INSTALLED_SERVICES": {'$SERVICES'},"HTPASSWD":"'$HTPASSWD_CONTENT'"}' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "services" ]; then
        SYSTEM_LIST="core-dns.json cron.json letsencrypt.json local-proxy.json service-framework.json smarthost-proxy-scheduler.json smarthost-proxy.json"
        INSTALLED_SERVICES=$(ls /etc/user/config/services/*.json)
        SERVICES=""
        for SERVICE in $(echo $INSTALLED_SERVICES); do
            X=$(echo $SYSTEM_LIST | grep -w "$(basename $SERVICE)")
            if [ "$X" == "" ] && [ "$(jq -r '.main.SYSTEM // empty' $SERVICE)" == "true" ]; then
                X="SYSTEM"
            fi

            if [ "$X" == "" ]; then # not a system file
                CONTENT=$(cat $SERVICE | base64 -w0)
                if [ "$SERVICES" != "" ]; then
                    SEP=","
                else
                    SEP=""
                fi

                SERVICE_NAME=$(cat $SERVICE | jq -r .main.SERVICE_NAME)
                if [ "$SERVICE_NAME" != "firewalls" ]; then
                    CONTAINER_NAMES=$(cat $SERVICE | jq -r .containers[].NAME)

                    CON_IDS=""
                    for CONTAINER_NAME in $CONTAINER_NAMES; do
                        CON_ID=$(container_list 1 '"\(.Id[0:12]) \(.name)"' | grep -E " $CONTAINER_NAME(-|$)" | awk '{print $1}')
                        CON_IDS=$CON_IDS" "$CON_ID

                    done
                    CON_IDS=$(echo "$CON_IDS" | tr ' ' '\n' | sort -u | tr '\n' ' ')

                    CONTAINERS=""
                    for CON_ID in $CON_IDS; do
                        if [ "$CONTAINERS" != "" ]; then
                            CONTAINERS=$CONTAINERS"|"
                        fi
                        CONTAINERS="$CONTAINERS"$(container_list 1 "select(.Id | startswith(\"$CON_ID\")) | \"\(.name)#\(.image)#\(.Status)\"")
                    done

                    SERVICES=$SERVICES$SEP'"'$SERVICE_NAME'": {"content": "'$CONTENT'", "running": "'$CONTAINERS'"}'
                fi
            fi
        done

        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "INSTALL_STATUS": "'$INSTALL_STATUS'", "INSTALLED_SERVICES": {'$SERVICES'} }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "updates" ]; then
        INSTALLED_SERVICES=$(ls /etc/user/config/services/*.json)
        SERVICES=""
        for SERVICE in $(echo $INSTALLED_SERVICES); do
            if [ "$SERVICES" != "" ]; then
                SEP=","
            else
                SEP=""
            fi

            SERVICE_NAME=$(cat $SERVICE | jq -r .main.SERVICE_NAME)
            if [ "$SERVICE_NAME" != "firewalls" ]; then
                CONTAINER_NAMES=$(cat $SERVICE | jq -r .containers[].NAME)
                UPDATE_CONTAINERS=""
                UPTODATE_CONTAINERS=""
                ERROR_CONTAINERS=""
                for CONTAINER_NAME in $CONTAINER_NAMES; do
                    #IMAGE=$(cat $SERVICE | jq -rc '.containers[] | select(.NAME=="'$CONTAINER_NAME'") | .IMAGE');
                    IMAGE=$(cat $SERVICE | jq -rc --arg NAME "$CONTAINER_NAME" '.containers[] | select(.NAME==$NAME) | .IMAGE')
                    if [ "$IMAGE" != "" ]; then
                        UPDATE=""
                        check_update "$IMAGE"
                        if [ "$UPDATE" == "1" ]; then
                            UPDATE_CONTAINERS="$UPDATE_CONTAINERS $CONTAINER_NAME"
                        elif [ "$UPDATE" == "0" ]; then
                            UPTODATE_CONTAINERS="$UPTODATE_CONTAINERS $CONTAINER_NAME"
                        else
                            ERROR_CONTAINERS="$ERROR_CONTAINERS $CONTAINER_NAME"
                        fi
                    fi
                done
                SERVICES=$SERVICES$SEP'"'$SERVICE_NAME'": {"uptodate": "'$UPTODATE_CONTAINERS'", "update": "'$UPDATE_CONTAINERS'", "error": "'$ERROR_CONTAINERS'"}'
            fi
        done

        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "INSTALL_STATUS": "'$INSTALL_STATUS'", "INSTALLED_SERVICES": {'$SERVICES'} }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "deployments" ]; then
        DEPLOYMENTS=""
        TREES=$(get_repositories)
        for TREE in "$TREES"; do
            APPS=$(jq -rc '.apps[]' $TREE)
            #for APP in "$APPS"; do #space problem
            while IFS= read -r APP; do
                APP_NAME=$(echo "$APP" | jq -r '.name')
                APP_SUBTITLE="$(echo "$APP" | jq -r '.subtitle')"
                APP_VERSION=$(echo "$APP" | jq -r '.version')
                APP_ICON=$(echo "$APP" | jq -r '.icon')
                if [ "$DEPLOYMENTS" != "" ]; then
                    SEP=","
                else
                    SEP=""
                fi
                DEPLOYMENTS="$DEPLOYMENTS"$SEP'"'$APP_NAME'":{"subtitle":"'"$APP_SUBTITLE"'","version":"'"$APP_VERSION"'","icon":"'"$APP_ICON"'"}'
            done < <(echo "$APPS") # preserve DEPLOYMENTS variable
        done
        if [ "$DEPLOYMENTS" == "" ]; then
            DEPLOYMENTS='"deployments": "NONE"'
        fi

        INSTALLED_SERVICES=$(ls /etc/user/config/services/service-*.json)
        SERVICES=""
        for SERVICE in $(echo $INSTALLED_SERVICES); do
            if [ "$(basename $SERVICE)" != "service-framework.json" ]; then # NOT system file
                CONTENT=$(cat $SERVICE | base64 -w0)
                if [ "$SERVICES" != "" ]; then
                    SEP=","
                else
                    SEP=""
                fi
                SERVICES=$SERVICES$SEP'"'$(cat $SERVICE | jq -r .main.SERVICE_NAME)'": "'$CONTENT'"'
            fi
        done
        if [ "$SERVICES" == "" ]; then
            SERVICES='"services": "NONE"'
        fi

        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "INSTALL_STATUS": "'$INSTALL_STATUS'", "DEPLOYMENTS": {'$DEPLOYMENTS'}, "INSTALLED_SERVICES": {'$SERVICES'} }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "deployment" ]; then
        JSON="$(echo $B64_JSON | base64 -d)"
        DEPLOY_NAME=$(echo "$JSON" | jq -r .NAME | awk '{print tolower($0)}')
        DEPLOY_ACTION=$(echo "$JSON" | jq -r .ACTION)
        TREES=$(get_repositories)
        debug "$JSON"

        for TREE in $TREES; do
            APPS=$(jq -rc '.apps[]' $TREE)
            #for APP in $APPS; do
            while IFS= read -r APP; do
                APP_NAME=$(echo "$APP" | jq -r '.name' | awk '{print tolower($0)}')
                APP_SUBTITLE=$(echo "$APP" | jq -r '.subtitle')
                APP_VERSION=$(echo "$APP" | jq -r '.version')
                APP_DIR=$(dirname $TREE)"/"$APP_NAME
                if [ "$APP_NAME" == "$DEPLOY_NAME" ]; then
                    if [ "$DEPLOY_ACTION" == "ask" ]; then
                        APP_TEMPLATE=$APP_DIR"/template.json"
                        TEMPLATE=$(cat $APP_TEMPLATE | base64 -w0)
                        debug "$APP_TEMPLATE"
                        JSON_TARGET=$(echo '{"DATE":"'$DATE'","STATUS": "0","TEMPLATE":"'$TEMPLATE'"}' | jq -r . | base64 -w0)
                    elif [ "$DEPLOY_ACTION" == "reinstall" ]; then
                        APP_TEMPLATE=$APP_DIR"/template.json"
                        TEMPLATE=$(cat $APP_TEMPLATE)
                        for LINE in $(cat $SERVICE_DIR/service-$DEPLOY_NAME.json | jq -rc '.containers[].ENVS[] ? | to_entries[]' 2>/dev/null); do
                            KEY=$(echo $LINE | jq -r .key)
                            VALUE=$(echo $LINE | jq -r .value)
                            debug "$KEY: $VALUE"
                            # write ENV value from service files to template value by key name
                            #TEMPLATE=$(echo "$TEMPLATE" | jq -r '.fields |= map(.value = "'$VALUE'")')
                            TEMPLATE=$(echo "$TEMPLATE" | jq -r '.fields |= map(if .key == "'$KEY'" then .value = "'$VALUE'" else . end)')
                        done
                        # write ENV value from domain file to template value by key name
                        for LINE in $(cat $SERVICE_DIR/domain-$DEPLOY_NAME.json | jq -rc '.containers[].ENVS[] ? | to_entries[]' 2>/dev/null); do
                            KEY=$(echo $LINE | jq -r .key)
                            VALUE=$(echo $LINE | jq -r .value)
                            debug "$KEY: $VALUE"
                            TEMPLATE=$(echo "$TEMPLATE" | jq -r '.fields |= map(if .key == "'$KEY'" then .value = "'$VALUE'" else . end)')
                        done
                        # write ENV value from secret file to template value by key name
                        for LINE in $(cat $SECRET_DIR/$DEPLOY_NAME/$DEPLOY_NAME.json | jq -rc '.[] | to_entries[]' 2>/dev/null); do
                            KEY=$(echo $LINE | jq -r .key)
                            VALUE=$(echo $LINE | jq -r .value)
                            debug "$KEY: $VALUE"
                            TEMPLATE=$(echo "$TEMPLATE" | jq -r '.fields |= map(if .key == "'$KEY'" then .value = "'$VALUE'" else . end)')
                        done
                        #echo $TEMPLATE;

                        TEMPLATE=$(echo "$TEMPLATE" | base64 -w0)
                        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "0", "TEMPLATE": "'$TEMPLATE'" }' | jq -r . | base64 -w0)

                    elif [ "$DEPLOY_ACTION" == "deploy" ]; then
                        JSON_TARGET=""
                        #JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "1" }' | jq -r . | base64 -w0) # deployment has started
                        #redis-cli -h $REDIS_SERVER -p $REDIS_PORT SET "$DEPLOY_ACTION-$DEPLOY_NAME" "$JSON_TARGET"                # web_in

                        DEPLOY_PAYLOAD=$(echo "$JSON" | jq -r .PAYLOAD) # base64 list of key-value pairs in JSON
                        deploy_additionals "$APP_DIR" "$DEPLOY_NAME" "$DEPLOY_PAYLOAD"
                        sh /scripts/check_pid.sh "$PID" "$SHARED" "$DEPLOY_ACTION-$DEPLOY_NAME" "$DATE" "$DEBUG" &
                    elif [ "$DEPLOY_ACTION" == "redeploy" ]; then
                        JSON_TARGET=""
                        remove_additionals "$APP_DIR" "$DEPLOY_NAME"

                        DEPLOY_PAYLOAD=$(echo "$JSON" | jq -r .PAYLOAD) # base64 list of key-value pairs in JSON
                        deploy_additionals "$APP_DIR" "$DEPLOY_NAME" "$DEPLOY_PAYLOAD"
                        sh /scripts/check_pid.sh "$PID" "$SHARED" "deploy-$DEPLOY_NAME" "$DATE" "$DEBUG" &

                    elif [ "$DEPLOY_ACTION" == "edit" ]; then
                        JSON_TARGET=""
                        DEPLOY_PAYLOAD=$(echo "$JSON" | jq -r .PAYLOAD) # base64 list of key-value pairs in JSON

                        # stop service before edit
                        debug "$service_exec service-$DEPLOY_NAME.json stop force"
                        $service_exec service-$DEPLOY_NAME.json stop force

                        deploy_additionals "$APP_DIR" "$DEPLOY_NAME" "$DEPLOY_PAYLOAD"
                        sh /scripts/check_pid.sh "$PID" "$SHARED" "deploy-$DEPLOY_NAME" "$DATE" "$DEBUG" &

                    elif [ "$DEPLOY_ACTION" == "uninstall" ]; then
                        remove_additionals "$APP_DIR" "$DEPLOY_NAME"
                        # uninstall has finished
                        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "2" }' | jq -r . | base64 -w0)
                        debug "JSON_TARGET: $JSON_TARGET"
                        echo $JSON_TARGET | base64 -d >$SHARED/output/"uninstall-"$DEPLOY_NAME.json
                        JSON_TARGET=""
                    fi
                fi
            done < <(echo "$APPS") # preserve variables
        done

    elif [ "$TASK_NAME" == "repositories" ]; then
        if [ ! -f "/etc/user/config/repositories.json" ]; then
            create_repositories_json
        fi
        REPOS=$(cat /etc/user/config/repositories.json)
        if [ "$REPOS" != "" ]; then
            EXISTS="1"
            REPOS=$(echo "$REPOS" | base64 -w0)
        else
            EXISTS="0"
            REPOS=""
        fi
        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "EXISTS": "'$EXISTS'", "REPOSITORIES": "'$REPOS'" }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "add_repository" ]; then
        JSON="$(echo $B64_JSON | base64 -d)"
        NEW_REPO=$(echo "$JSON" | jq -r .NEW_REPO)
        add_repository "$NEW_REPO"
        JSON_TARGET=""

    elif [ "$TASK_NAME" == "check_vpn" ]; then

        VPN_STATUS="0"
        VPN_RESULT=""
        if [ -f $SECRET_DIR/vpn-proxy/wg0.conf ]; then
            CONTAINERS=$(container_list 1 '"\(.name) \(.Status)"' | grep -w wireguardproxy)
            if [ "$CONTAINERS" != "" ]; then
                UP=$(echo $CONTAINERS | grep -w 'Up')
                if [ "$UP" != "" ]; then
                    VPN_STATUS="1"
                else
                    VPN_STATUS="2"
                fi
                VPN_RESULT=$(echo "$CONTAINERS" | base64 -w0)
            fi
        fi
        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "'$VPN_STATUS'", "RESULT": "'$VPN_RESULT'" }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "save_vpn" ]; then

        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "0", "RESULT": "" }' | jq -r . | base64 -w0)
        add_json_target

        VPN_PROXY_REPO="wireguard-proxy-client"
        if [ ! -d "/tmp/$VPN_PROXY_REPO" ]; then
            git clone https://git.format.hu/safebox/$VPN_PROXY_REPO.git /tmp/$VPN_PROXY_REPO >/dev/null
        else
            cd /tmp/$VPN_PROXY_REPO
            git pull >/dev/null
        fi

        cp -av /tmp/$VPN_PROXY_REPO/*.json $SERVICE_DIR/

        VPN_VOLUMES=$(jq -r .containers[0].VOLUMES[0].SOURCE $SERVICE_DIR/vpn-proxy.json)
        VOLUME=$(dirname $VPN_VOLUMES)
        mkdir -p $VOLUME

        # install vpn only
        sh /scripts/install.sh "$B64_JSON" "$service_exec" "vpn" "$GLOBAL_VERSION"

        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "1", "RESULT": "'$VPN_RESULT'" }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "containers" ]; then # not in use
        CONTAINERS=$(container_list 1 '"\(.name) \(.Status)"' | grep -v framework-scheduler)
        RESULT=$(echo "$CONTAINERS" | base64 -w0)
        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "RESULT": "'$RESULT'" }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "settings" ]; then
        # check username and password
        USER_AUTH=$(echo $B64_JSON | base64 -d | jq -r .USER_AUTH)
        AUTH_USERNAME=$(echo $B64_JSON | base64 -d | jq -r .AUTH_USERNAME)
        AUTH_PASSWORD=$(echo $B64_JSON | base64 -d | jq -r .AUTH_PASSWORD)
        ENABLE_GUARD=$(echo $B64_JSON | base64 -d | jq -r .ENABLE_GUARD)
        DOMAINS=$(echo $B64_JSON | base64 -d | jq -r '[.. | objects | .DOMAINS? // empty] | first // empty')
        REMOTE_ACCESS=$(echo $B64_JSON | base64 -d | jq -r .REMOTE_ACCESS)

        if [ "$USER_AUTH" == "yes" ]; then 

            if [[ "$AUTH_USERNAME" != "null" &&  ! -z "$AUTH_USERNAME" ]] && [[ "$AUTH_PASSWORD" != "null" && ! -z "$AUTH_PASSWORD" ]]; then
                create_htpasswd_file "$AUTH_USERNAME" "$AUTH_PASSWORD"
            fi

            if [ "$ENABLE_GUARD" == "yes" ]; then
                set_guard "ENABLED" "$DOMAINS"
            else
                set_guard "DISABLED" "$DOMAINS"
            fi

            if [ "$REMOTE_ACCESS" != "null" ]; then
                if [ "$REMOTE_ACCESS" != "" ]; then
                    create_framework_dns_records
                    create_remote_access_json "$REMOTE_ACCESS"

                    start_remote_access &
                else
                    create_remote_access_json "$REMOTE_ACCESS" "DELETE"
                    # not in the background: the files are removed right after
                    start_remote_access
                    rm -f $SERVICE_DIR/firewall-safebox.json $SERVICE_DIR/domain-safebox.json
                fi
            fi

        fi


        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "1" }' | jq -r . | base64 -w0)
        add_json_target
    

    elif [ "$TASK_NAME" == "backup" ]; then

        TASK_TYPE=$(echo $B64_JSON | base64 -d | jq -r '.TASK_TYPE')

        if [ "$TASK_TYPE" == "backup_query_state" ]; then
            echo "task type is backup_query_state"

        elif [ "$TASK_TYPE" == "backup_set_service" ]; then

            BACKUP_PASSWORD="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_SERVER_PASSWORD')"
            PERIOD="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_PERIOD')"
            COMPRESSION="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_COMPRESSION')"
            PLANNED_TIME="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_PLANNED_TIME')"
            DIRECTRIES="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_DIRECTORIES')"
            SERVICES="$(echo $B64_JSON | base64 -d | jq -r '.SERVICES')"
            BACKUP_LOCAL_CLIENTS="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_LOCAL_CLIENTS')"
            BACKUP_VPN_CLIENTS="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_VPN_CLIENTS')"
            VPN="$(echo $B64_JSON | base64 -d | jq -r '.VPN')"
            SSH_HOST="$(echo $B64_JSON | base64 -d | jq -r '.SSH_HOST')"
            SSH_PORT="$(echo $B64_JSON | base64 -d | jq -r '.SSH_PORT')"
            SSH_USER="$(echo $B64_JSON | base64 -d | jq -r '.SSH_USER')"
            SSH_PASSWORD="$(echo $B64_JSON | base64 -d | jq -r '.SSH_PASSWORD')"
            OPERATION="$(echo $B64_JSON | base64 -d | jq -r '.OPERATION')"

            echo "task type is backup_set_service"
            backup_set_service "$BACKUP_PASSWORD" "$PERIOD" "$COMPRESSION" "$PLANNED_TIME" "$DIRECTRIES" "$SERVICES" "$SSH_HOST" "$VPN" "$SSH_PORT" "$SSH_USER" "$SSH_PASSWORD" "$OPERATION"

        elif [ "$TASK_TYPE" == "backup_set_client" ]; then
            
            NAME="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_NAME')"
            SIZE="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_SIZE')"
            VPN="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_VPN')"
            SSH_PORT="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_SSH_PORT')"
            SSH_USER="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_SSH_USER')"
            SSH_PASSWORD="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_SSH_PASSWORD')"
            OPERATION="$(echo $B64_JSON | base64 -d | jq -r '.BACKUP_CLIENT_OPERATION')"
            
            debug "task type is backup_set_client for $NAME"
            backup_set_client "$NAME" "$SIZE" "$VPN" "$SSH_PORT" "$SSH_USER" "$SSH_PASSWORD" "$OPERATION"

        elif [ "$TASK_TYPE" == "backup_challenge_clients" ]; then
            echo "task type is backup_challenge_clients"

        elif [ "$TASK_TYPE" == "restore_from_backup" ]; then
            echo "task type is restore_from_backup"

        else
            echo "Unknown task type: $TASK_TYPE"
        fi

        RESULT=$(echo "$CONTAINERS" | base64 -w0)
        JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "RESULT": "'$RESULT'" }' | jq -r . | base64 -w0)

    elif [ "$TASK_NAME" == "upgrade" ]; then
        JSON="$(echo $B64_JSON | base64 -d)"
        NAME=$(echo "$JSON" | jq -r .NAME | awk '{print tolower($0)}')
        if [ "$NAME" == "framework" ]; then
            JSON_TARGET=$(echo '{"DATE":"'$DATE'","STATUS":1}' | jq -r . | base64 -w0)
            add_json_target $NAME
            echo "Upgrading service: webserver"
            upgrade webserver

            echo "Upgrading network-go..."
            upgrade_network_go

            echo "Upgrading framework scheduler..."
            if upgrade_scheduler; then
                echo "Removing old framework scheduler container..."
                JSON_TARGET=$(echo '{"DATE":"'$DATE'","STATUS":2,"VERSION":"'$VERSION'"}' | jq -r . | base64 -w0)
                add_json_target $NAME
                sleep 1
                container_remove $HOSTNAME
            fi

            JSON_TARGET="" # do not create upgrade.json

        else
            echo "Upgrading service: $NAME"
            upgrade "$NAME"
        fi
        sh /scripts/check_pid.sh "$PID" "$SHARED" "$TASK_NAME-$NAME" "$DATE" "$DEBUG" &

    elif [ "$TASK_NAME" == "create_service" ]; then
        # {"NAME": "core-dns", "ACTION": "deploy", "PAYLOAD": "<base64 of the variables>"}
        # ACTION: deploy (default), redeploy or uninstall. TEMPLATE: default "service".
        JSON="$(echo $B64_JSON | base64 -d)"
        local NEW_NAME=$(printf '%s' "$JSON" | jq -r '.NAME // empty')
        local NEW_TEMPLATE=$(printf '%s' "$JSON" | jq -r '.TEMPLATE // "service"')
        local NEW_ACTION=$(printf '%s' "$JSON" | jq -r '.ACTION // "deploy"')
        local RESULT="ok" MESSAGE VARIABLES
        # PAYLOAD as in a deployment task, or VARIABLES as plain JSON
        if printf '%s' "$JSON" | jq -e 'has("PAYLOAD")' >/dev/null 2>&1; then
            VARIABLES=$(printf '%s' "$JSON" | jq -r .PAYLOAD | base64 -d 2>/dev/null)
        else
            VARIABLES=$(printf '%s' "$JSON" | jq -c '.VARIABLES // {}')
        fi
        case "$NEW_ACTION" in
        deploy | redeploy)
            MESSAGE=$(sh /scripts/create-service.sh "$NEW_TEMPLATE" "$NEW_NAME" "$VARIABLES" 2>&1) || RESULT="error"
            ;;
        uninstall)
            MESSAGE=$(sh /scripts/create-service.sh --remove "$NEW_NAME" 2>&1) || RESULT="error"
            ;;
        *)
            MESSAGE="ERROR: unknown action $NEW_ACTION"
            RESULT="error"
            ;;
        esac
        echo "$MESSAGE"
        JSON_TARGET=$(jq -n --arg date "$DATE" --arg name "$NEW_NAME" --arg result "$RESULT" --arg message "$MESSAGE" \
            '{DATE: $date, STATUS: "2", NAME: $name, RESULT: $result, MESSAGE: $message}' | base64 -w0)

    elif [ "$TASK_NAME" == "start_service" ]; then
        # from the cron container:
        # {"NAME": "<file>", "ACTION": "start", "PAYLOAD": "<base64 of {SERVICE_FILE}>"}
        # SERVICE_FILE: <file>[.json][.containers.<name>]
        local SERVICE_FILE SERVICE_NAME
        SERVICE_FILE=$(echo $B64_JSON | base64 -d | jq -r '.PAYLOAD // empty' | base64 -d 2>/dev/null |
            jq -r '.SERVICE_FILE // empty | select(test("\\A[A-Za-z0-9_-]+(\\.json)?(\\.containers\\.[A-Za-z0-9_-]+)?\\z"))' 2>/dev/null)
        SERVICE_NAME=${SERVICE_FILE%%.containers.*}
        SERVICE_NAME=${SERVICE_NAME%.json}
        if [ -n "$SERVICE_FILE" ] && [ -f "$SERVICE_DIR/$SERVICE_NAME.json" ]; then
            JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "1" }' | jq -r . | base64 -w0)
            add_json_target
            # in the background: a long job must not hold up the other tasks
            (
                RESULT="ok"
                $service_exec "$SERVICE_FILE" start || RESULT="error"
                JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "2", "RESULT": "'$RESULT'" }' | jq -r . | base64 -w0)
                add_json_target
            ) &
            JSON_TARGET=""
        else
            echo "ERROR: $TASK names no service file"
            JSON_TARGET=$(echo '{ "DATE": "'$DATE'", "STATUS": "2", "RESULT": "error" }' | jq -r . | base64 -w0)
        fi
    fi

#    if [ "$TASK_NAME" != "check_vpn" ]; then
#        debug "JSON_TARGET: $JSON_TARGET"
#    fi

    if [ "$JSON_TARGET" != "" ]; then
        add_json_target
    fi

}

### SYSTEM INITIALIZATION ###
## Start prevously deployed firewall rules depend on framework scheduler startup at first time

if [ -d /etc/user/config/services ]; then
    cd /etc/user/config/services
    for FIREWALL in $(ls firewall*.json 2>/dev/null); do
        $service_exec $FIREWALL start &
    done
fi

SN=$(check_subnets)
if [ "$SN" != "1" ]; then
    echo "Desired network subnet not available running ahead is your own risk"
    if [ "$RUN_FORCE" == "true" ] || [ "$UPGRADE" == "true" ]; then
        echo "Force mode is enabled or upgrade process is activated, continuing..."
    else
        echo "Desired network subnet not available, exiting"
        exit
    fi
fi
STATUS=$(check_framework_scheduler_status $HOSTNAME)
if [ "$STATUS" != "1" ]; then
    network_create $FRAMEWORK_SCHEDULER_NETWORK $FRAMEWORK_SCHEDULER_NETWORK_SUBNET
fi

VOL=$(check_volumes)
if [ "$VOL" != "1" ]; then
    upgrade_scheduler && container_remove $HOSTNAME
fi

DF=$(check_dirs_and_files)
if [ "$DF" != "1" ]; then
    create_system_json
    create_user_json
    create_framework_json
fi

# NETWORK_POLICY and DOMAINS of the service files which are already there
sh /scripts/network-policy.sh sync

start_network_go

WS=$(container_list 0 .name | grep -o webserver)

if [ "$WS" == "" ] && [ ! -f $SHARED/output/upgrade-framework.json ]; then
    # START SERVICES
    echo "Starting webserver"
    $service_exec service-framework.containers.webserver start &

fi

# STARTING SCHEDULER PROCESSES
# Initial parameters
DATE=$(date +%F-%H-%M-%S)

# Set env variables
DIR=$SHARED/input

# Triggers by certificate or domain config changes
# Set installed version number
echo '{}' | jq --arg VERSION "$VERSION" '.VERSION = $VERSION' > $SHARED/output/version.json
############################

if [ "$DEBUG_MODE" == "true" ]; then
    rm $DIR/*
fi
unset IFS

inotifywait --exclude "\.(swp|tmp)" -m -e CREATE,CLOSE_WRITE,DELETE,MOVED_TO -r $DIR |
    while read dir op file; do
        if [ "${op}" == "CLOSE_WRITE,CLOSE" ]; then
            if [ "$file" != "check_vpn.json" ]; then
                echo "new file created: $file"
            fi
            B64_JSON=$(cat $DIR/$file | base64 -w0)
            TASK=$(echo $file | cut -d '.' -f1)
            execute_task "$TASK" "$B64_JSON"
            rm -f $dir/$file
        fi
    done