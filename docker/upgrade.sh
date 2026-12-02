#!/bin/bash

# update docker-compose.yaml swanlab.* image version

COMPOSE_FILE="${1:-swanlab/docker-compose.yaml}"
# update swanlab-server replica database config
add_replica_env() {
    sed -i.bak -E '
    /^[[:space:]]*swanlab-server:/,/^$/ {
        /environment:/,/^[[:space:]]*- / {
            /^[[:space:]]*- DATABASE_URL=/ {
                p
                s/DATABASE_URL=/DATABASE_URL_REPLICA=/
            }
        }
    }
    ' "$COMPOSE_FILE"
}

# 为指定 service 添加 traefik 端口 label
add_traefik_port_label() {
  local service=$1
  local port=$2
  add_new_var "$service" "labels" "- \"traefik.http.services.${service}.loadbalancer.server.port=${port}\""
}

# 向某一个服务下新增一个子块加一条值，例如向clickhouse添加
# labels:
#    - "traefik.enable=false"
add_new_key_with_value() {
  local service=$1
  local service_name="$1"
  local label_key="$2"
  local new_val="$3"
  local file_path="$COMPOSE_FILE"

    # mktemp
    local tmp_file
    tmp_file=$(mktemp) || {
        echo "can not make temp file" >&2
        return 1
    }
    awk -v service="$service_name" \
        -v label="$label_key" \
        -v val="$new_val" '
    BEGIN { in_service = 0; indent = "" }
    $0 ~ "^  " service ":$" { in_service = 1; print; next }
    in_service && $0 ~ "^    image:" {
        print
        match($0, /^ */); indent = substr($0, 1, RLENGTH)
        print indent label ":"
        print indent "  " val
        next
    }
    /^  [a-zA-Z-]+:/ && !/^  'service':$/ { in_service = 0 }
    { print }
    ' "$file_path" > "$tmp_file"

    # replace  file
    if ! mv "$tmp_file" "$file_path"; then
        echo "replace fail, update docker-compose.yaml locate on ${tmp_file} " >&2
        return 2
    fi
}

# 为服务添加健康检查
add_health_check(){
  local service=$1
  local port=$2

  add_new_key_with_value "$service" "healthcheck" "start_period: 5s"
  add_new_var "$service" "healthcheck" "retries: 5"
  add_new_var "$service" "healthcheck" "timeout: 3s"
  add_new_var "$service" "healthcheck" "interval: 5s"
  add_new_var "$service" "healthcheck" "test: [\"CMD\", \"wget\", \"--spider\", \"-q\", \"0.0.0.0:${port}\"]"
}

# add new variable for containers config
add_new_var() {
    # Arguments:
    #   : service name
    #   : label key
    #   : new variable
    local service_name="$1"
    local label_key="$2"
    local new_val="$3"
    local file_path="$COMPOSE_FILE"
    # check arguments
    if [[ -z "$service_name" || -z "$new_val" ]]; then
        echo "error: must input service name and new environment variable" >&2
        return 1
    fi

    # mktemp
    local tmp_file
    tmp_file=$(mktemp) || {
        echo "can not make temp file" >&2
        return 2
    }
    # do awk operation
    awk -v service="$service_name" \
        -v label="$label_key" \
        -v val="$new_val" '
    BEGIN { in_service=0; inserted=0 }
    $0 ~ "^  " service ":$" { in_service=1 }
    /^  [a-zA-Z-]+:/ && !( $0 ~ "^  " service ":$") { in_service=0 }
    in_service && $0 ~ "^    " label ":" {
        print $0
        print "      " val
        inserted=1
        next
    }
    { print }
    ' "$file_path" > "$tmp_file"

    # replace  file
    if ! mv "$tmp_file" "$file_path"; then
        echo "replace fail, update docker-compose.yaml locate on ${tmp_file} " >&2
        return 3
    fi
}

# update swanlab-server command config
update_server_command() {
    sed -i.bak '
    /^[[:space:]]*command: bash -c "npx prisma migrate deploy && pm2-runtime app.js"/ {
        s/&& pm2-runtime app.js"/\&\& node migrate.js \&\& pm2-runtime app.js"/
    }
    ' "$COMPOSE_FILE"
}

# change version
update_version() {
    local version="$1"

    if [ -z "$version" ]; then
        echo "Error: Version number is required."
        return 1
    fi

    sed -i.bak -E "
        /^[[:space:]]+image: .*swanlab-.*:v[^:]+$/ {
            s/(:v)[^:]+$/\1${version}/
        }
    " "$COMPOSE_FILE"
}

# update specific service version
update_service_version() {
    local service="$1"
    local version="$2"

    if [ -z "$service" ] || [ -z "$version" ]; then
        echo "Error: Service name and version number are required."
        return 1
    fi

    sed -i.bak -E "
        /^[[:space:]]+image: .*${service}:[^:]+$/ {
            s/(:v?)[^:]+$/\1${version}/
        }
    " "$COMPOSE_FILE"
}

# apply all target versions to the compose file
apply_target_versions() {
    update_self_hosted_version "3.6.4"
    update_version "3.6.4"
    update_service_version "fluent-bit" "3.1"
    update_service_version "traefik" "3.1"
}

# update self-hosted version
update_self_hosted_version() {
    local full_version="$1"
    sed -i.bak -E "
        /^[[:space:]]*swanlab-server:/,/^$/ {
            /^[[:space:]]*environment:/,/^$/ {
                /^[[:space:]]*- VERSION=[0-9]+([.][0-9]+)*[.][0-9]+/ {
                    s/(VERSION=)[0-9]+([.][0-9]+)*[.][0-9]+/\\1${full_version}/
                }
            }
        }
    " "$COMPOSE_FILE"
}

# 为 fluent-bit 挂载仓库内置配置，避免依赖镜像里的旧配置（缺少 histogram 分流）
ensure_fluent_bit_conf() {
    local compose_dir
    compose_dir=$(dirname "$COMPOSE_FILE")
    local conf_file="$compose_dir/fluent-bit.conf"
    local tmp_conf
    tmp_conf=$(mktemp) || return 1

    cat > "$tmp_conf" <<'FLUENT_BIT_CONF'
[SERVICE]
    Flush           3
    Parsers_File    /conf/parsers.conf
[INPUT]
    Name             tail
    Tag              metrics
    Path             ${LOG_PATH}
    Read_from_Head   true
    parser           sh_json
    DB               /data/house.db
    Buffer_Chunk_Size 25M
    Buffer_Max_Size   100M
[FILTER]
    Name    rewrite_tag
    Match   metrics
    Rule    $type ^(log|scalar|media|histogram)$ metrics.$type false
# log
[OUTPUT]
    Name                http
    Match               metrics.log
    Host                ${CLICKHOUSE_HOST}
    Port                ${CLICKHOUSE_PORT}
    URI                 /?query=INSERT+INTO+app.log+FORMAT+JSONEachRow
    Format              json_stream
    Compress gzip
    json_date_key       timestamp
    json_date_format    java_sql_timestamp
    http_user           ${CLICKHOUSE_USER}
    http_passwd         ${CLICKHOUSE_PASS}
[OUTPUT]
    Name  counter
    Match metrics.log
# scalar
[OUTPUT]
    Name                http
    Match               metrics.scalar
    Host                ${CLICKHOUSE_HOST}
    Port                ${CLICKHOUSE_PORT}
    URI                 /?query=INSERT+INTO+app.scalar+FORMAT+JSONEachRow
    Format              json_stream
    Compress gzip
    json_date_key       timestamp
    json_date_format    java_sql_timestamp
    http_user           ${CLICKHOUSE_USER}
    http_passwd         ${CLICKHOUSE_PASS}
[OUTPUT]
    Name  counter
    Match metrics.scalar
# media
[OUTPUT]
    Name                http
    Match               metrics.media
    Host                ${CLICKHOUSE_HOST}
    Port                ${CLICKHOUSE_PORT}
    URI                 /?query=INSERT+INTO+app.media+FORMAT+JSONEachRow
    Format              json_stream
    Compress gzip
    json_date_key       timestamp
    json_date_format    java_sql_timestamp
    http_user           ${CLICKHOUSE_USER}
    http_passwd         ${CLICKHOUSE_PASS}
[OUTPUT]
    Name  counter
    Match metrics.media
# histogram
[OUTPUT]
    Name                http
    Match               metrics.histogram
    Host                ${CLICKHOUSE_HOST}
    Port                ${CLICKHOUSE_PORT}
    URI                 /?query=INSERT+INTO+app.histogram+FORMAT+JSONEachRow
    Format              json_stream
    Compress gzip
    json_date_key       timestamp
    json_date_format    java_sql_timestamp
    http_user           ${CLICKHOUSE_USER}
    http_passwd         ${CLICKHOUSE_PASS}
[OUTPUT]
    Name  counter
    Match metrics.histogram

# null
[OUTPUT]
    Name    stdout
    Match   metrics
FLUENT_BIT_CONF

    if ! cmp -s "$tmp_conf" "$conf_file"; then
        mv "$tmp_conf" "$conf_file"
        chmod 644 "$conf_file"
    else
        rm -f "$tmp_conf"
    fi

    if ! grep -q 'fluent-bit.conf:/conf/fluent-bit.conf' "$COMPOSE_FILE"; then
        local tmp_file
        tmp_file=$(mktemp) || return 1
        awk -v line='      - ./fluent-bit.conf:/conf/fluent-bit.conf:ro' '
            /^  fluent-bit:/ { infb=1; print; next }
            infb && /^  [^[:space:]]/ { infb=0 }
            { print }
            infb && /^    volumes:[[:space:]]*$/ { print line; infb=0 }
        ' "$COMPOSE_FILE" > "$tmp_file" && mv "$tmp_file" "$COMPOSE_FILE"
        rm -f "$tmp_file"
    fi
}

# migrate legacy image layout to the current ACR layout on repo.swanlab.cn:
#   - all services live under the self-hosted/ namespace
#   - infra images reuse the long-standing ACR repos:
#       redis-stack-server -> redis-stack, clickhouse -> clickhouse-server,
#       minio -> minio/minio, minio-mc -> minio/mc, logrotate:v1 -> logrotate:1.0
# handles both the original Tencent CCR layout and the early plain-prefix ACR layout
migrate_registry() {
    # NOTE: legacy logrotate is identified by the "v1" tag; the current layout is
    # "logrotate:1.0", so matching bare "logrotate:" would false-positive forever.
    if ! grep -qE 'ccr\.ccs\.tencentyun\.com|repo\.swanlab\.cn/self-hosted/((redis-stack-server|clickhouse|minio|minio-mc):|logrotate:v1)' "$COMPOSE_FILE"; then
        return 0
    fi

    echo "🔁 Detected legacy image layout, migrating to repo.swanlab.cn ..."

    sed -i.bak -E \
        -e 's|ccr\.ccs\.tencentyun\.com/self-hosted/|repo.swanlab.cn/self-hosted/|g' \
        -e 's|repo\.swanlab\.cn/self-hosted/redis-stack-server:[^[:space:]]+|repo.swanlab.cn/self-hosted/redis-stack:7.2.0-v15|' \
        -e 's|repo\.swanlab\.cn/self-hosted/clickhouse:[^[:space:]]+|repo.swanlab.cn/self-hosted/clickhouse-server:24.3|' \
        -e 's|repo\.swanlab\.cn/self-hosted/minio-mc:[^[:space:]]+|repo.swanlab.cn/self-hosted/minio/mc:RELEASE.2025-04-08T15-39-49Z|' \
        -e 's|repo\.swanlab\.cn/self-hosted/minio:[^[:space:]]+|repo.swanlab.cn/self-hosted/minio/minio:RELEASE.2025-02-28T09-55-16Z|' \
        -e 's|repo\.swanlab\.cn/self-hosted/logrotate:v[^[:space:]]+|repo.swanlab.cn/self-hosted/logrotate:1.0|' \
        "$COMPOSE_FILE"

    if grep -qE 'ccr\.ccs\.tencentyun\.com|repo\.swanlab\.cn/self-hosted/((redis-stack-server|clickhouse|minio|minio-mc):|logrotate:v1)' "$COMPOSE_FILE"; then
        echo "❌ Registry migration incomplete, please check ${COMPOSE_FILE} manually."
        exit 1
    fi
    echo "✅ Registry migrated to repo.swanlab.cn"
}

# check docker-compose.yaml exists
if [ ! -f "$COMPOSE_FILE" ]; then
    echo "docker-compose.yaml not found, please run install.sh directly"
    exit 1
fi

# # confirm information
read -p "Updating the container version will restart docker compose. Do you agree? [y/N] " confirm

# Detect and use appropriate docker compose commands
detect_and_run_docker_compose() {
    local action="${1:-up}"
    local -a compose_cmd=()

    # check docker compose
    if docker compose version &>/dev/null; then
        compose_cmd=(docker compose)
    # check docker-compose
    elif command -v docker-compose &>/dev/null; then
        compose_cmd=(docker-compose)
    else
        echo "😰 Neither 'docker compose' nor 'docker-compose' found." >&2
        echo "💡 Please install Docker Compose plugin or standalone docker-compose." >&2
        exit 1
    fi

    if [ "$action" = "pull" ]; then
        echo "📦 Pulling images with: ${compose_cmd[*]} -f \"$COMPOSE_FILE\" pull"
        "${compose_cmd[@]}" -f "$COMPOSE_FILE" pull
    elif [ "$action" = "verify-local" ]; then
        local images img missing="" count
        images=$("${compose_cmd[@]}" -f "$COMPOSE_FILE" config --images 2>/dev/null)
        if [ -z "$images" ]; then
            images=$("${compose_cmd[@]}" -f "$COMPOSE_FILE" config 2>/dev/null \
                | awk '/^[[:space:]]+image: /{print $2}' | tr -d '"')
        fi
        images=$(printf '%s\n' "$images" | awk 'NF' | sort -u)
        if [ -z "$images" ]; then
            echo "❌ Failed to resolve required images from compose file." >&2
            return 1
        fi
        for img in $images; do
            docker image inspect "$img" >/dev/null 2>&1 || missing="${missing} ${img}"
        done
        if [ -n "$missing" ]; then
            echo "❌ Missing local images:${missing}" >&2
            return 1
        fi
        count=$(printf '%s\n' "$images" | wc -l | tr -d ' ')
        echo "✅ All required images are available locally (${count})."
        return 0
    else
        echo "🚀 Starting Docker services with: ${compose_cmd[*]} -f \"$COMPOSE_FILE\" up -d"
        "${compose_cmd[@]}" -f "$COMPOSE_FILE" up -d
    fi
}

# # check y or Y
if [[ "$confirm" == [yY] || "$confirm" == [yY][eE][sS] ]]; then
    echo "begin update"

    # 0. 停机前提前拉取镜像：在临时副本上套用 registry/版本变更后再拉取；失败时回退校验本地镜像，原配置与运行中服务均不受影响
    echo "📦 Pulling target images before stopping services (running services are not affected)..."
    PREPULL_COMPOSE=$(mktemp "${COMPOSE_FILE}.prepull.XXXXXX") \
      || { echo "❌ Failed to create temporary compose file" >&2; exit 1; }
    cp "$COMPOSE_FILE" "$PREPULL_COMPOSE" \
      || { echo "❌ Failed to copy ${COMPOSE_FILE}" >&2; rm -f "$PREPULL_COMPOSE"; exit 1; }
    # shellcheck disable=SC2064  # 立即展开路径
    trap "rm -f '${PREPULL_COMPOSE}' '${PREPULL_COMPOSE}.bak'" EXIT
    ORIGINAL_COMPOSE="$COMPOSE_FILE"
    COMPOSE_FILE="$PREPULL_COMPOSE"
    migrate_registry
    apply_target_versions
    if ! detect_and_run_docker_compose pull; then
      echo "⚠️  Image pull failed (offline/intranet or registry unreachable); checking local images..." >&2
      if ! detect_and_run_docker_compose verify-local; then
        COMPOSE_FILE="$ORIGINAL_COMPOSE"
        echo "❌ Required images are not available; upgrade aborted and running services were not affected." >&2
        exit 1
      fi
    fi
    COMPOSE_FILE="$ORIGINAL_COMPOSE"
    trap - EXIT
    rm -f "$PREPULL_COMPOSE" "${PREPULL_COMPOSE}.bak"

    # 1. 真正的升级：变更 compose 前，在同目录 backups/ 下留一份带时间戳的副本
    BACKUP_DIR="$(dirname "$COMPOSE_FILE")/backups"
    mkdir -p "$BACKUP_DIR" \
      || { echo "❌ Failed to create ${BACKUP_DIR}" >&2; exit 1; }
    COMPOSE_BACKUP="${BACKUP_DIR}/$(basename "$COMPOSE_FILE").bak.$(date +%Y%m%d%H%M%S)"
    cp "$COMPOSE_FILE" "$COMPOSE_BACKUP" \
      || { echo "❌ Failed to back up ${COMPOSE_FILE}" >&2; exit 1; }
    echo "💾 Compose backup: ${COMPOSE_BACKUP}"
    # migrate legacy registry (Tencent CCR -> repo.swanlab.cn), must run before version bumps
    migrate_registry
    apply_target_versions

    # update DATABASE_URL_REPLICA
    if ! grep -q "DATABASE_URL_REPLICA" "$COMPOSE_FILE"; then
      add_replica_env
    fi

    # update traefik port label
    if ! grep -q "traefik.http.services.swanlab-server.loadbalancer.server.port=3000" "$COMPOSE_FILE"; then
      add_traefik_port_label "swanlab-server" 3000
      add_traefik_port_label "swanlab-house" 3000
      add_traefik_port_label "swanlab-next" 3000

      #  为指定 service 添加 traefik.enable=false
      add_new_key_with_value "postgres" "labels" "- \"traefik.enable=false\""
      add_new_key_with_value "redis" "labels" "- \"traefik.enable=false\""
      add_new_key_with_value "clickhouse" "labels" "- \"traefik.enable=false\""
      add_new_key_with_value "fluent-bit" "labels" "- \"traefik.enable=false\""
      add_new_key_with_value "create-buckets" "labels" "- \"traefik.enable=false\""
      add_new_key_with_value "swanlab-cloud" "labels" "- \"traefik.enable=false\""
    fi

    # update swanlab-server command
    if ! grep -q "node migrate.js" "$COMPOSE_FILE"; then
       update_server_command
    fi

    # delete backup
    rm -f "${COMPOSE_FILE}.bak"

    # add new variable for containers config, it only can be added once and can not be update existing
    # add swanlab-house environment variable
    if ! grep -q "SH_DISTRIBUTED_ENABLE" "$COMPOSE_FILE"; then
      add_new_var "swanlab-house" "environment" "- SH_DISTRIBUTED_ENABLE=true"
    fi
    if ! grep -q "SH_REDIS_URL" "$COMPOSE_FILE"; then
      add_new_var "swanlab-house" "environment" "- SH_REDIS_URL=redis://default@redis:6379"
    fi
    # add swanlab-server environment variable
    if ! grep -q "VERSION" "$COMPOSE_FILE"; then
      add_new_var "swanlab-server" "environment" "- VERSION=2.4.0"
    fi

    # add missing minio middleware if needed
    if ! grep -q "traefik.http.routers.minio2.middlewares=minio-host@file" "$COMPOSE_FILE"; then
      add_new_var "minio" "labels" "- \"traefik.http.routers.minio2.middlewares=minio-host@file\""
    fi
    if ! grep -q 'traefik.http.routers.minio2.rule=PathPrefix(`/swanlab-private`)' "$COMPOSE_FILE"; then
      add_new_var "minio" "labels" "- \"traefik.http.routers.minio2.rule=PathPrefix(\`/swanlab-private\`)\""
    fi
    # delete old minio labels if exists
    if grep -q 'traefik.http.routers.minio2.rule=PathPrefix(`/swanlab-private/exports`)' "$COMPOSE_FILE"; then
      sed -i.bak '\|traefik\.http\.routers\.minio2\.rule=PathPrefix(`/swanlab-private/exports`)|d' "$COMPOSE_FILE"
    fi
    if grep -q 'traefik.http.routers.minio3.rule=PathPrefix(`/swanlab-private`)' "$COMPOSE_FILE"; then
      sed -i.bak '\|traefik\.http\.routers\.minio3\.rule=PathPrefix(`/swanlab-private`)|d' "$COMPOSE_FILE"
    fi
    # delete minio ports mapping
    # 删除以 'ports:' 开头，并且下一行包含 9000:9000 的两行
    sed -i.bak '/^[[:space:]]*ports:[[:space:]]*$/{
    N
    /"9000:9000"/d
    }' "$COMPOSE_FILE"
    # add healthcheck for swanlab-cloud
    if ! grep -A 10 'swanlab-cloud:' "$COMPOSE_FILE" | grep -q '^    healthcheck:'; then
      add_health_check "swanlab-cloud" 80
    fi
    # add healthcheck for swanlab-next
    if ! grep -A 10 'swanlab-next:' "$COMPOSE_FILE" | grep -q '^    healthcheck:'; then
      add_health_check "swanlab-next" 3000
    fi
    # 确保 fluent-bit 使用内置配置（含 histogram 分流）
    ensure_fluent_bit_conf
    # restart docker-compose；失败时保留新 compose，由用户决定是否回滚
    if ! detect_and_run_docker_compose; then
        echo "❌ docker compose up failed." >&2
        echo "💾 Previous compose saved at: ${COMPOSE_BACKUP}" >&2
        echo "   To roll back manually: cp '${COMPOSE_BACKUP}' '${COMPOSE_FILE}' && docker compose -f '${COMPOSE_FILE}' up -d" >&2
        exit 1
    fi

    echo "⏳ Waiting for services to become healthy..."

    # Define services to check (based on docker-compose.yml)
    SERVICES=(
      swanlab-server
      swanlab-house
      swanlab-cloud
      swanlab-next
      swanlab-postgres
      swanlab-clickhouse
      swanlab-redis
      swanlab-minio
      swanlab-traefik
    )

    NOT_HEALTHY_SERVICES=()

    # Wait for each service to become healthy (timeout = 30s)
    for SERVICE in "${SERVICES[@]}"; do
      echo -n "🔍 Checking $SERVICE..."
      for i in {1..30}; do
        STATUS=$(docker inspect --format='{{.State.Health.Status}}' $SERVICE 2>/dev/null || echo "starting")
        if [ "$STATUS" == "healthy" ]; then
          echo " ✅ healthy"
          break
        fi
        sleep 1
      done
      if [ "$STATUS" != "healthy" ]; then
        echo " ❌ $SERVICE is not healthy after timeout."
        NOT_HEALTHY_SERVICES+=("$SERVICE")
      fi
    done

    if [ ${#NOT_HEALTHY_SERVICES[@]} -ne 0 ]; then
      echo -e "\n\033[0;31m❌ Oops! The following services failed to start properly:\033[0m"
      for SERVICE in "${NOT_HEALTHY_SERVICES[@]}"; do
        echo "   - $SERVICE"
      done
      echo -e "\n🔧 You can check logs using: docker logs <service-name>"
      echo "💡 Or inspect health details: docker inspect <service-name>"
      echo "💾 Previous compose saved at: ${COMPOSE_BACKUP}"
      echo "   To roll back manually: cp '${COMPOSE_BACKUP}' '${COMPOSE_FILE}' && docker compose -f '${COMPOSE_FILE}' up -d"
      exit 1
    else
        echo "finish update"
        echo "💾 Previous compose saved at: ${COMPOSE_BACKUP}"
    fi
else
    echo "update canceled"
    exit 1
fi
