#!/bin/bash
# =============================================================================
# [2026-09-17] 관리 VM 구성에서는 이 스크립트를 사용하지 않는다 (파일은 참고용으로 유지, 동작 변경 없음)
#
# 관리 VM 구성에서 제외된 기능:
#   - <suffix>-source 커넥터 (cloud_dr_manager 전체를 테이블별 토픽으로 복제, root 계정 사용)
#   - Sink Manager 연동: project_check_req/res 대기, sink_request, agent_script_sync
#   - kafka-db-consumer-<suffix> 컨테이너와 <suffix>_edit 토픽
#   - 외부 중앙 Kafka 로의 연결 (BOOTSTRAP)
#
# 대체: deploy/data/compose.yaml 의 kafka · kafka-connect · cdc-init 서비스와
#       deploy/data/cdc/register_connector.py (job 이벤트 커넥터 <suffix>-zm-job-events 하나만 등록)
# 이미 이 스크립트로 설치한 컨테이너는 `-a uninstall` 로 정리할 수 있다.
# 근거: 위 목록은 커넥터 설계에서 옮긴 것이다. `scripts/stack.sh` 의
#       `verify_connector_json_doc` 이 실행 중에 그 블록을 읽는다.
# =============================================================================

# Check root permission
if [ "$(id -u)" != "0" ]; then
    echo "Permission denied. Use sudo command or login root."
    exit 1
fi

# --- Default Values ---
DB_HOST="${DB_HOST:-zconverter-db}"
DB_PORT="${DB_PORT:-53306}"
DB_USER="${DB_USER:-root}"
DB_PW="${DB_PW:-(04)tkdnjf}"

BOOTSTRAP="${BOOTSTRAP:-}"
AGENT_ID="${AGENT_ID:-}"
DB_SUFFIX="${DB_SUFFIX:-}"
OS_PROJECT="${OS_PROJECT:-admin}"
ACTION="${ACTION:-install}"
SOURCE_ROUTE_IP=""
MARIADB_CONFIG_FOUND=false
MARIADB_NEEDS_MANUAL_CHECK=false
CONSUMER_IMAGE_AVAILABLE=false
KAFKA_IMAGE_FILE="${KAFKA_IMAGE_FILE:-zconverter-kafka.tar}"
DEBEZIUM_IMAGE_NAME="${DEBEZIUM_IMAGE_NAME:-ZIASTACK/debezium:latest}"
CONSUMER_IMAGE_NAME="${CONSUMER_IMAGE_NAME:-ZIASTACK/consumer:latest}"

SERVER_ID="${SERVER_ID:-1001}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONNECT_LOG4J_FILE="${CONNECT_LOG4J_FILE:-${SCRIPT_DIR}/connect-log4j.properties}"
OS_UBUNTU="ubuntu"
OS_ROCKY="rocky"
OS_CENTOS="centos"
OS_RHEL="rhel"
OS_ID=$(grep -P "^ID=" /etc/os-release | cut -d"=" -f2 | sed 's/\"//g')

install_docker_only() {
    echo ">> Docker not found. Installing Docker..."

    case ${OS_ID} in
        ${OS_UBUNTU})
            apt-get update
            apt-get install -y apt-transport-https ca-certificates curl gnupg lsb-release
            curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list
            apt-get update
            apt-get install -y docker-ce docker-ce-cli containerd.io
            ;;
        ${OS_ROCKY})
            dnf config-manager --add-repo=https://download.docker.com/linux/centos/docker-ce.repo
            dnf install -y docker-ce docker-ce-cli containerd.io
            ;;
        ${OS_RHEL})
            dnf config-manager --add-repo=https://download.docker.com/linux/rhel/docker-ce.repo
            dnf install -y docker-ce docker-ce-cli containerd.io
            ;;
        ${OS_CENTOS})
            yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
            yum install -y docker-ce docker-ce-cli containerd.io
            ;;
        *)
            echo ">> Error: Unsupported OS for Docker auto-install: ${OS_ID}"
            exit 1
            ;;
    esac

    systemctl start docker
    systemctl enable docker
}

ensure_docker_ready() {
    if command -v docker >/dev/null 2>&1; then
        echo ">> Docker already installed. Skip installation."
    else
        install_docker_only
    fi

    if ! command -v docker >/dev/null 2>&1; then
        echo ">> Error: docker command not found after installation."
        exit 1
    fi

    if ! docker info >/dev/null 2>&1; then
        echo ">> Docker daemon not running. Starting docker service..."
        systemctl start docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
        sleep 2
    fi

    if ! docker info >/dev/null 2>&1; then
        echo ">> Error: Docker daemon is not available."
        exit 1
    fi
}

usage() {
    echo "Usage: $0 [-a ACTION] -b [BOOTSTRAP] -s [SUFFIX] -o [OS_PROJECT] [-h HOST] [-P PORT] [-u USER] [-p PASS]"
    echo "  -a : Action (install|uninstall, Default: install)"
    echo "  -b : Kafka Bootstrap Server (Required for install)"
    echo "  -s : DB Name Suffix (Required for install, e.g. 01, seoul)"
    echo "  -o : OpenStack Project Name (Default: admin)"
    echo "  -h : DB Hostname (Default: 127.0.0.1)"
    echo "  -P : DB Port (Default: 53306)"
    echo "  -u : DB User (Default: root)"
    echo "  -p : DB Password"
    exit 1
}

generate_agent_id() {
    if command -v uuidgen >/dev/null 2>&1; then
        uuidgen | tr -d '\n'
        return 0
    fi
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        tr -d '\n' < /proc/sys/kernel/random/uuid
        return 0
    fi
    date +%s%N
}

is_valid_suffix() {
    local suffix="$1"
    [[ -n "$suffix" && "$suffix" =~ ^[A-Za-z0-9_]+$ ]]
}

prompt_suffix() {
    local input_suffix=""
    while true; do
        read -p "Enter a new Suffix (letters/numbers/underscore only): " input_suffix
        if ! is_valid_suffix "$input_suffix"; then
            echo "Invalid suffix. Use only letters, numbers, and underscore (_)."
            continue
        fi
        DB_SUFFIX="$input_suffix"
        return 0
    done
}

get_bootstrap_host() {
    local raw="$1"
    local host="$raw"
    if [[ "$raw" == *:* ]]; then
        host="${raw%%:*}"
    fi
    echo "$host"
}

get_route_ip_for_bootstrap() {
    local bootstrap_host="$1"
    local route_ip=""

    route_ip=$(ip route get "$bootstrap_host" 2>/dev/null | awk '/ src / {for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')

    if [[ -z "$route_ip" ]]; then
        route_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    fi

    echo "$route_ip"
}

remove_container_if_exists() {
    local container_name="$1"

    if docker container inspect "$container_name" >/dev/null 2>&1; then
        echo ">> Removing container: $container_name"
        docker rm -f "$container_name" >/dev/null
    else
        echo ">> Container not found, skip: $container_name"
    fi
}

remove_consumer_containers() {
    mapfile -t consumer_containers < <(docker ps -aq --filter "name=^kafka-db-consumer-")

    if [[ ${#consumer_containers[@]} -eq 0 ]]; then
        echo ">> No kafka-db-consumer containers found."
        return 0
    fi

    echo ">> Removing kafka-db-consumer containers..."
    docker rm -f "${consumer_containers[@]}" >/dev/null
}

remove_image_if_exists() {
    local image_name="$1"

    if docker image inspect "$image_name" >/dev/null 2>&1; then
        echo ">> Removing image: $image_name"
        if ! docker rmi "$image_name"; then
            echo ">> Warning: Failed to remove image '$image_name'. Check whether another container is still using it."
        fi
    else
        echo ">> Image not found, skip: $image_name"
    fi
}

uninstall_deployment() {
    echo ""
    echo "=========================================="
    echo "Uninstall Debezium Deployment"
    echo "=========================================="

    ensure_docker_ready

    remove_container_if_exists "kafka-connect"
    remove_consumer_containers
    remove_image_if_exists "$DEBEZIUM_IMAGE_NAME"
    remove_image_if_exists "$CONSUMER_IMAGE_NAME"

    echo ""
    echo "=========================================="
    echo "Uninstall Complete!"
    echo "=========================================="
}

configure_mariadb_log_slave_updates() {
    local config_file=""
    local current_setting=""

    echo ""
    echo "=========================================="
    echo "0. MariaDB Slave Log Pre-check"
    echo "=========================================="

    if [ -d "/etc/mysql/mariadb.conf.d" ]; then
        config_file="/etc/mysql/mariadb.conf.d/application.cnf"
    elif [ -d "/etc/my.cnf.d" ]; then
        config_file="/etc/my.cnf.d/application.cnf"
    fi

    if [[ -z "$config_file" ]]; then
        echo ">> [WARNING] MariaDB config directory not found (/etc/mysql/mariadb.conf.d or /etc/my.cnf.d)."
        echo ">> [WARNING] Continue installation without changing log_slave_updates."
        MARIADB_NEEDS_MANUAL_CHECK=true
        return 0
    fi

    if [[ ! -f "$config_file" ]]; then
        echo ">> [WARNING] MariaDB config file not found: $config_file"
        echo ">> [WARNING] Continue installation without changing log_slave_updates."
        MARIADB_NEEDS_MANUAL_CHECK=true
        return 0
    fi

    MARIADB_CONFIG_FOUND=true
    echo ">> MariaDB config file found: $config_file"

    if grep -Eq '^[[:space:]]*log_slave_updates[[:space:]]*=' "$config_file"; then
        current_setting=$(awk -F= '/^[[:space:]]*log_slave_updates[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print tolower($2); exit}' "$config_file")
        if [[ "$current_setting" == "on" || "$current_setting" == "1" ]]; then
            echo ">> log_slave_updates already set to ON. Skip update and MariaDB restart."
            return 0
        fi

        echo ">> log_slave_updates is '${current_setting}'. Updating to ON."
        sed -i -E 's|^[[:space:]]*log_slave_updates[[:space:]]*=.*$|log_slave_updates = ON|I' "$config_file"
    else
        echo ">> Adding 'log_slave_updates = ON' to $config_file"
        printf '\nlog_slave_updates = ON\n' >> "$config_file"
    fi

    echo ">> Restarting MariaDB service..."
    if systemctl restart mariadb >/dev/null 2>&1; then
        echo ">> MariaDB restarted successfully (systemctl)."
    elif service mariadb restart >/dev/null 2>&1; then
        echo ">> MariaDB restarted successfully (service mariadb)."
    elif service mysql restart >/dev/null 2>&1; then
        echo ">> MariaDB restarted successfully (service mysql)."
    else
        echo ">> Error: Failed to restart MariaDB. Stop installation."
        exit 1
    fi
}

send_script_payload() {
    local project="$1"
    local project_id="$2"
    local script_key="$3"
    local script_path="$4"
    local script_content=""
    local payload=""

    if [[ ! -f "$script_path" ]]; then
        echo ">> Warning: Script file not found, skip: $script_path"
        return 0
    fi

    if [[ -z "$SOURCE_ROUTE_IP" ]]; then
        SOURCE_ROUTE_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
        echo ">> Warning: SOURCE_ROUTE_IP was empty. Fallback to '${SOURCE_ROUTE_IP}'."
    fi
    if [[ -z "$SOURCE_ROUTE_IP" ]]; then
        echo ">> Error: SOURCE_ROUTE_IP is still empty. Skip: $script_path"
        return 1
    fi

    script_content=$(cat "$script_path")

    script_content=$(printf '%s\n' "$script_content" | sed -E \
        -e 's|^([[:space:]]*ZDM_IP[[:space:]]*=[[:space:]]*).*$|\1'"${SOURCE_ROUTE_IP}"'|g' \
        -e 's|^([[:space:]]*\$ZDM_IP[[:space:]]*=[[:space:]]*").*("[[:space:]]*)$|\1'"${SOURCE_ROUTE_IP}"'\2|g')

    payload=$(jq -cn \
        --arg event_type "agent_script_sync" \
        --arg project_name "$project" \
        --arg project_id "$project_id" \
        --arg db_suffix "$DB_SUFFIX" \
        --arg source_ip "$SOURCE_ROUTE_IP" \
        --arg sScriptKey "$script_key" \
        --arg sScriptContent "$script_content" \
        '{
            event_type: $event_type,
            project_name: $project_name,
            project_id: $project_id,
            db_suffix: $db_suffix,
            source_ip: $source_ip,
            sScriptKey: $sScriptKey,
            sScriptContent: $sScriptContent
        }')

    if ! echo "$payload" | docker exec -i kafka-connect /kafka/bin/kafka-console-producer.sh \
      --bootstrap-server "$BOOTSTRAP" \
      --topic sink_request; then
        echo ">> Error: Failed to send script payload to Kafka."
        return 1
    fi

    echo ">> Script payload sent: key=$script_key, project=$project, project_id=$project_id, suffix=$DB_SUFFIX, source_ip=$SOURCE_ROUTE_IP"
}

send_agent_scripts() {
    local project="$1"
    local project_id="$2"

    send_script_payload "$project" "$project_id" "windows_source" "/var/www/ZConverter_Manager/public/install_agent_source.ps1"
    send_script_payload "$project" "$project_id" "windows_target" "/var/www/ZConverter_Manager/public/install_agent_target.ps1"
    send_script_payload "$project" "$project_id" "linux_source" "/var/www/ZConverter_Manager/public/install_agent_source.sh"
    send_script_payload "$project" "$project_id" "linux_target" "/var/www/ZConverter_Manager/public/install_agent_target.sh"
}

while getopts "a:b:s:o:h:P:u:p:" opt; do
    case "$opt" in
        a) ACTION=$OPTARG ;;
        b) BOOTSTRAP=$OPTARG ;;
        s) DB_SUFFIX=$OPTARG ;;
        o) OS_PROJECT=$OPTARG ;;
        h) DB_HOST=$OPTARG ;;
        P) DB_PORT=$OPTARG ;;
        u) DB_USER=$OPTARG ;;
        p) DB_PW=$OPTARG ;;
        *) usage ;;
    esac
done

if [[ "$ACTION" != "install" && "$ACTION" != "uninstall" ]]; then
    echo "Error: Invalid action '$ACTION'. Use 'install' or 'uninstall'."
    usage
fi

if [[ "$ACTION" == "uninstall" ]]; then
    uninstall_deployment
    exit 0
fi

# 필수값 체크
if [[ -z "$BOOTSTRAP" || -z "$DB_SUFFIX" ]]; then
    echo "Error: Missing required arguments (-b, -s)."
    usage
fi
if ! is_valid_suffix "$DB_SUFFIX"; then
    echo "Error: Invalid suffix '$DB_SUFFIX'. Use only letters, numbers, and underscore (_)."
    exit 1
fi
AGENT_ID="$(generate_agent_id)"
echo "Generated Agent ID: ${AGENT_ID}"

BOOTSTRAP_HOST="$(get_bootstrap_host "$BOOTSTRAP")"
SOURCE_ROUTE_IP="$(get_route_ip_for_bootstrap "$BOOTSTRAP_HOST")"
echo "Detected source route IP for bootstrap ($BOOTSTRAP_HOST): ${SOURCE_ROUTE_IP}"

ensure_docker_ready
configure_mariadb_log_slave_updates

echo "=========================================="
echo "1. Image Preparation"
echo "=========================================="

# zconverter-kafka.tar contains both the Debezium Connect and consumer images.
if docker image inspect "$DEBEZIUM_IMAGE_NAME" >/dev/null 2>&1 \
  && docker image inspect "$CONSUMER_IMAGE_NAME" >/dev/null 2>&1; then
    echo "Kafka images already exist. Skipping image load."
elif [ -f "$KAFKA_IMAGE_FILE" ]; then
    echo "Loading $KAFKA_IMAGE_FILE..."
    docker load -i "$KAFKA_IMAGE_FILE"
else
    echo "Error: Kafka images are not available and $KAFKA_IMAGE_FILE was not found."
    exit 1
fi

if ! docker image inspect "$DEBEZIUM_IMAGE_NAME" >/dev/null 2>&1 \
  || ! docker image inspect "$CONSUMER_IMAGE_NAME" >/dev/null 2>&1; then
    echo "Error: $KAFKA_IMAGE_FILE must contain $DEBEZIUM_IMAGE_NAME and $CONSUMER_IMAGE_NAME."
    exit 1
fi
CONSUMER_IMAGE_AVAILABLE=true

echo ""
echo "=========================================="
echo "2. Restarting Kafka Connect Container"
echo "=========================================="

if ! docker network inspect zdm-net >/dev/null 2>&1; then
    echo "Network 'zdm-net' not found. Creating..."
    docker network create zdm-net >/dev/null
fi

docker rm -f kafka-connect 2>/dev/null

echo "Starting Agent Container..."
docker run -d \
  --name kafka-connect \
  --network zdm-net \
  --log-opt max-size=50m \
  --log-opt max-file=5 \
  -v "${CONNECT_LOG4J_FILE}:/kafka/config/log4j.properties:ro" \
  -p 48083:48083 \
  -e BOOTSTRAP_SERVERS=${BOOTSTRAP} \
  -e GROUP_ID=${AGENT_ID} \
  -e CONFIG_STORAGE_TOPIC=${AGENT_ID}_configs \
  -e OFFSET_STORAGE_TOPIC=${AGENT_ID}_offsets \
  -e STATUS_STORAGE_TOPIC=${AGENT_ID}_statuses \
  -e KEY_CONVERTER=org.apache.kafka.connect.json.JsonConverter \
  -e VALUE_CONVERTER=org.apache.kafka.connect.json.JsonConverter \
  -e CONNECT_KEY_CONVERTER_SCHEMAS_ENABLE=true \
  -e CONNECT_VALUE_CONVERTER_SCHEMAS_ENABLE=true \
  -e CONNECT_REST_ADVERTISED_HOST_NAME="localhost" \
  -e CONNECT_REST_HOST_NAME="0.0.0.0" \
  -e CONNECT_LISTENERS="http://0.0.0.0:48083" \
  --restart unless-stopped \
  ${DEBEZIUM_IMAGE_NAME}

echo ""
echo "=========================================="
echo "3. API Readiness"
echo "=========================================="

MAX_RETRY=30
COUNT=0
while [[ "$(curl -s -o /dev/null -w '%{http_code}' http://localhost:48083/connectors)" != "200" ]]; do
    echo "Waiting for Kafka Connect API... ($((COUNT*5))s)"
    if [ $COUNT -gt $MAX_RETRY ]; then
        echo "Error: Kafka Connect failed to start in time."
        docker logs kafka-connect | tail -n 20
        exit 1
    fi
    sleep 5
    ((COUNT++))
done

echo ""
echo "=========================================="
echo "4. OpenStack Project Validation"
echo "=========================================="

IFS=',' read -ra PROJECTS <<< "$OS_PROJECT"

for PROJECT in "${PROJECTS[@]}"; do
    PROJECT=$(echo "$PROJECT" | xargs)

    while true; do
        REQUEST_ID="$(date +%s%N)"
        echo "Requesting validation for Project: '$PROJECT' (Target Suffix: $DB_SUFFIX, Agent ID: $AGENT_ID)"

        CHECK_PAYLOAD="{\"suffix\": \"$DB_SUFFIX\", \"project\": \"$PROJECT\", \"agent_id\": \"$AGENT_ID\", \"request_id\": \"$REQUEST_ID\", \"source_ip\": \"$SOURCE_ROUTE_IP\"}"

        echo "$CHECK_PAYLOAD" | docker exec -i kafka-connect /kafka/bin/kafka-console-producer.sh \
          --bootstrap-server "$BOOTSTRAP" \
          --topic project_check_req

        echo "Waiting for Sink Manager to validate project..."

        RESPONSE=$(docker exec -i kafka-connect \
            /kafka/bin/kafka-console-consumer.sh \
            --bootstrap-server "$BOOTSTRAP" \
            --topic project_check_res \
            --from-beginning \
            --timeout-ms 30000 \
            --property print.key=true \
            --property print.value=true 2>/dev/null \
        | awk -F'\t' -v rid="$REQUEST_ID" '$1 == rid { print $2 }' \
        | tail -n 1)

        if [[ $RESPONSE == *"\"result\": \"OK\""* ]]; then
            SERVER_ID=$(echo "$RESPONSE" | jq -r '.server_id')
            PROJECT_ID=$(echo "$RESPONSE" | jq -r '.project_id // empty')
            echo ">> Success: Project '$PROJECT' validated in OpenStack."
            send_agent_scripts "$PROJECT" "$PROJECT_ID"
            break
        elif [[ $RESPONSE == *"\"result\": \"DUPLICATE_SUFFIX\""* ]]; then
            echo ">> Error: Suffix '$DB_SUFFIX' already exists in zdm_suffix."
            prompt_suffix
        elif [[ $RESPONSE == *"\"result\": \"FAIL\""* ]]; then
            echo ">> Error: Project '$PROJECT' not found in OpenStack."
            read -p "Enter a valid OpenStack Project Name: " PROJECT
            if [[ -z "$PROJECT" ]]; then exit 1; fi
        else
            echo ">> Timeout or Invalid response from Sink Manager. Retrying..."
        fi
    done
done

echo ""
echo "=========================================="
echo "5. Registering Debezium Connector"
echo "=========================================="

curl -X POST -H "Content-Type: application/json" --data "{
  \"name\": \"${DB_SUFFIX}-source\",
  \"config\": {
    \"connector.class\": \"io.debezium.connector.mariadb.MariaDbConnector\",
    \"tasks.max\": \"1\",
    \"database.hostname\": \"$DB_HOST\",
    \"database.port\": \"$DB_PORT\",
    \"database.user\": \"$DB_USER\",
    \"database.password\": \"$DB_PW\",
    \"database.server.id\": \"$SERVER_ID\",
    \"topic.prefix\": \"${AGENT_ID}_db\",
    \"database.include.list\": \"cloud_dr_manager\",
    \"schema.history.internal.kafka.bootstrap.servers\": \"$BOOTSTRAP\",
    \"schema.history.internal.kafka.topic\": \"schema-changes.cloud_dr_manager_${DB_SUFFIX}\",
    \"include.schema.changes\": \"true\",
    \"snapshot.mode\": \"initial\",
    \"field.name.adjustment.mode\": \"none\",
    \"column.propagate.source.type\": \".*\",
    \"database.connectionTimeZone\": \"Asia/Seoul\",
    \"topic.creation.default.replication.factor\": \"1\",
    \"topic.creation.default.partitions\": \"1\",
    \"topic.creation.default.cleanup.policy\": \"compact\",
    \"transforms\": \"renameTopic\",
    \"transforms.renameTopic.type\": \"org.apache.kafka.connect.transforms.RegexRouter\",
    \"transforms.renameTopic.regex\": \".*\\\\.cloud_dr_manager\\\\.(.*)\",
    \"transforms.renameTopic.replacement\": \"cloud_dr_manager_${DB_SUFFIX}.\$1\"
  }
}" http://localhost:48083/connectors

echo ""
echo "Connector registered successfully."

echo ""
echo "=========================================="
echo "6. Sending Sink Deployment Request"
echo "=========================================="

SINK_PAYLOAD="{\"agent_id\": \"$AGENT_ID\", \"db_suffix\": \"$DB_SUFFIX\", \"target_topic_pattern\": \"cloud_dr_manager_${DB_SUFFIX}.*\", \"project_name\": \"$OS_PROJECT\"}"

echo "$SINK_PAYLOAD" | docker exec -i kafka-connect /kafka/bin/kafka-console-producer.sh \
  --bootstrap-server "$BOOTSTRAP" \
  --topic sink_request

echo "Request sent: $SINK_PAYLOAD"

# Consumer Agent 배포
if [[ "$CONSUMER_IMAGE_AVAILABLE" == true ]]; then
    echo ""
    echo "=========================================="
    echo "7. Deploying DB Edit Consumer Agent"
    echo "=========================================="

    # Remove existing consumer container if exists
    docker rm -f kafka-db-consumer-${DB_SUFFIX} 2>/dev/null

    echo "Starting DB Edit Consumer Agent..."
    docker run -d \
      --name kafka-db-consumer-${DB_SUFFIX} \
      --network zdm-net \
      --log-opt max-size=50m \
      --log-opt max-file=5 \
      -v /var/www/ZConverter_Manager:/var/www/ZConverter_Manager \
      -e BOOTSTRAP_SERVERS=${BOOTSTRAP} \
      -e DB_SUFFIX=${DB_SUFFIX} \
      -e DB_HOST=${DB_HOST} \
      -e DB_PORT=${DB_PORT} \
      -e DB_USER=${DB_USER} \
      -e DB_PASSWORD="${DB_PW}" \
      --restart unless-stopped \
      ${CONSUMER_IMAGE_NAME}

    echo ""
    echo "Waiting for Consumer Agent to initialize..."
    sleep 3

    # Check if consumer is running
    if docker ps | grep -q kafka-db-consumer-${DB_SUFFIX}; then
        echo "Consumer Agent is running"
        echo "Container Name: kafka-db-consumer-${DB_SUFFIX}"
        echo "Listening Topic: ${DB_SUFFIX}_edit"
        echo ""
        echo "View logs: docker logs -f kafka-db-consumer-${DB_SUFFIX}"
        echo ""
    else
        echo "Consumer Agent failed to start"
        echo "Check logs: docker logs kafka-db-consumer-${DB_SUFFIX}"
        exit 1
    fi
fi

echo ""
echo "=========================================="
echo "Deployment Complete!"
echo "=========================================="
echo ""
echo "Summary:"
echo "  - Debezium Connector: kafka-connect"
if [[ "$CONSUMER_IMAGE_AVAILABLE" == true ]]; then
echo "  - DB Edit Consumer: kafka-db-consumer-${DB_SUFFIX}"
echo "  - Edit Topic: ${DB_SUFFIX}_edit"
fi
echo "  - DB Suffix: ${DB_SUFFIX}"
echo "  - OpenStack Project: ${OS_PROJECT}"
echo ""

if [[ "$MARIADB_NEEDS_MANUAL_CHECK" == true ]]; then
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "!! MANUAL ACTION REQUIRED:              !!"
    echo "!! Please verify MariaDB slave log      !!"
    echo "!! setting: log_slave_updates = ON      !!"
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo ""
fi
