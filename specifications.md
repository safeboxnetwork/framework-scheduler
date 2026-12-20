INIT:

TASKS:
    install
    system
    deployment
    settings
    debug
    upgrade
    backup
    monitor
    disks

FUNCTIONS:
define_engines

check_volumes
check_dirs_and_files
check_subnets
check_framework_scheduler_status

create_repositories_json
create_user_json
create_system_json
create_framework_json

get_repositories

add_envs
docker_login
debug
add_json_target
deploy_additionals
remove_additionals
add_repository
execute_task

create_remote_access_json
create_framework_dns_records
create_htpasswd_file

BACKUP
    backup_query_state
    generate_backup_server_secrets
    defaulting_missing_parameters
    create_backup_service
    backup_set_service
    backup_set_client
    backup_challenge_clients
    restore_from_backup

UPGRADE
    upgrade_scheduler
    upgrade

VARIABLES
VERSION="1.2.4"
DOCKER_REGISTRY_URL=${DOCKER_REGISTRY_URL:-safebox}
DOCKER_REGISTRY_USERNAME=$DOCKER_REGISTRY_USERNAME
DOCKER_REGISTRY_PASSWORD=$DOCKER_REGISTRY_PASSWORD
USER_INIT_PATH=$USER_INIT_PATH
GLOBAL_VERSION=${GLOBAL_VERSION:-latest}
SERVICE_DIR=${SERVICE_DIR:-/etc/user/config/services}
SECRET_DIR=${SECRET_DIR:-/etc/user/secret}
SHARED=${SHARED:-/var/tmp/shared}
FRAMEWORK_SCHEDULER_IMAGE=${FRAMEWORK_SCHEDULER_IMAGE:-framework-scheduler}
FRAMEWORK_SCHEDULER_NAME=${FRAMEWORK_SCHEDULER_NAME:-framework-scheduler}
FRAMEWORK_SCHEDULER_NETWORK=${FRAMEWORK_SCHEDULER_NETWORK:-framework-network}
FRAMEWORK_SCHEDULER_NETWORK_SUBNET=${FRAMEWORK_SCHEDULER_NETWORK_SUBNET:-"172.19.255.0/24"}
FRAMEWORK_SCHEDULER_VERSION=${FRAMEWORK_SCHEDULER_VERSION:-latest}
RUN_FORCE=${RUN_FORCE:-false}
WEB_SERVER=${WEB_SERVER:-webserver}
WEB_IMAGE=${WEB_IMAGE:-web-installer}
WEBSERVER_PORT=${WEBSERVER_PORT:-8080}
WEBSERVER_VERSION=${WEBSERVER_VERSION:-latest}
REDIS_SERVER=${REDIS_SERVER:-redis-server}
REDIS_PORT=${REDIS_PORT:-6379}
REDIS_IMAGE=${REDIS_IMAGE:-redis}
REDIS_VERSION=${REDIS_VERSION:-latest}
SOURCE=${SOURCE:-user-config}
SMARTHOST_PROXY_PATH=$SMARTHOST_PROXY_PATH
HTPASSWD_FILE=${HTPASSWD_FILE:-/etc/system/config/smarthost-proxy/nginx/.htpasswd}
GIT_URL=${GIT_URL:-github.com}
ORGANIZATION=${ORGANIZATION:-safeboxnetwork}
REPO=$REPO