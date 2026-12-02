#!/bin/bash

# some fancy scripts
red=$(tput setaf 1)
green=$(tput setaf 2)
yellow=$(tput setaf 3)
bold=$(tput bold)
reset=$(tput sgr0)

# -----------------------------------------------
# The following are all the parameters that can be set.
# the path to store data
# shell flag: -d, such as: -d /path/to/data
DATA_PATH="./data"
# the port to expose, and port 8000 is the default network port for web servers using HTTP.
# shell flag: -p, such as: -p 8080
EXPOSE_PORT=8000
# skip input, default is 0
# shell flag: -s, if -s is added, no manual input is required
SKIP_INPUT=0

while getopts ":d:p:s" opt; do
  case ${opt} in
    d )
      DATA_PATH="$OPTARG"
      ;;
    p )
      EXPOSE_PORT="$OPTARG"
      ;;
    s )
      SKIP_INPUT=1
      ;;
    \? )
      echo "🧐 Invalid option: -$OPTARG" >&2
      exit 1
      ;;
    : )
      echo "🧐 Option -$OPTARG need a parameter." >&2
      exit 1
      ;;
  esac
done

# -----------------------------------------------

# check if docker is installed
if ! command -v docker &>/dev/null; then
    echo "😰 ${red}Docker is not installed.${reset}"
    echo "😁 ${bold}Please use the install script (${green}install-docker.sh${reset})${bold} located in the scripts directory.${reset}"
    echo
    exit 1
fi

echo "🤩 ${bold}Docker is installed, so let's get started.${reset}"

# check if docker compose is installed
if ! docker compose version &>/dev/null;  then
    echo "😰 ${yellow}Docker Compose may not install ${reset}"

    if [[ "$(uname -s)" == "Linux" ]]; then
        echo "😁 ${bold}You can use the install script (${green}install-docker-compose.sh${reset})${bold} located in the scripts directory.${reset}"
    else
        echo "🧐 ${red}macOS/Windows detected: Docker Compose is included in Docker Desktop. Please install Docker Desktop${reset}"
        exit 1
    fi
fi


# check if docker daemon is running
echo "🧐 Checking if Docker is running..."
docker_not_running=1

if docker info >/dev/null 2>&1; then
    docker_not_running=0
fi

if [[ $docker_not_running -eq 1 ]]; then
    echo "😰 ${red}Docker daemon is not running.${reset}"
    if [[ "$(uname -s)" == "Linux" ]]; then
        # Linux systems provide options for automatic startup
        read -p "😁 ${bold}Would you like to start Docker now? (y/n): " START_DOCKER
        if [[ "$START_DOCKER" =~ ^[Yy]$ ]]; then
            if ! systemctl start docker; then
                echo "❌ ${red}Failed to start Docker. You may need to run with sudo.${reset}"
                exit 1
            fi
            echo "🚀 Starting Docker service..."
            # waiting Docker startup
            max_attempts=5
            attempt=1
            while [ $attempt -le $max_attempts ]; do
                if systemctl is-active --quiet docker; then
                    echo "✅ ${green}Docker started successfully!${reset}"
                    break
                fi
                sleep 1
                ((attempt++))
            done

            # final check
            if ! systemctl is-active --quiet docker; then
                echo "❌ ${red}Docker failed to start after $max_attempts second attempts${reset}"
                exit 1
            fi
        else
            echo "👋 ${yellow}Operation canceled. Docker must be running to continue.${reset}"
            exit 1
        fi
    else
        # macOS/Windows systems don't provide automatic startup options
        echo "💡 ${yellow}Please start Docker Desktop manually and ensure it's running:"
        echo "1. Open Docker Desktop application"
        echo "2. Wait until the whale icon shows \"Docker Desktop is running\""
        echo "3. Rerun this installation script${reset}"
        exit 1
    fi
fi

resolve_docker_socket_path() {
    local docker_host="${DOCKER_HOST:-}"
    local rootless_socket="/run/user/$(id -u)/docker.sock"

    if [ -z "$docker_host" ]; then
        docker_host=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)
    fi

    if [[ "$docker_host" == unix://* ]]; then
        DOCKER_SOCKET_PATH="${docker_host#unix://}"
    elif [[ -S "$rootless_socket" ]]; then
        DOCKER_SOCKET_PATH="$rootless_socket"
    else
        DOCKER_SOCKET_PATH="/var/run/docker.sock"
    fi

    if [ ! -S "$DOCKER_SOCKET_PATH" ]; then
        echo "⚠️ ${yellow}Docker socket not found at ${DOCKER_SOCKET_PATH}. Traefik may fail to access Docker events.${reset}"
    else
        echo "🐳 Using Docker socket: ${green}${DOCKER_SOCKET_PATH}${reset}"
    fi
}

resolve_docker_socket_path

mkdir -p swanlab && cd swanlab

# fluent-bit 配置，挂载覆盖镜像内置的 /conf/fluent-bit.conf
cat > fluent-bit.conf <<'FLUENT_BIT_CONF'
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

# Select whether to use this configuration
if [ ! -f .env ] && [ "$SKIP_INPUT" -eq 0 ]; then
  # ---- DATA_PATH
  echo
  read -p "1. Use the default path  (${bold}$DATA_PATH${reset})? (y/n): " USE_DEFAULT

  # Process the user's choice
  if [[ -n "$USE_DEFAULT" && ! "$USE_DEFAULT" =~ ^[Yy]$ ]]; then
    read -p "   Enter a custom path: " DATA_PATH
  fi
  # Trim the end of `/`
  DATA_PATH=$(echo "$DATA_PATH" | sed 's:/*$::')
  echo "   The selected path is: ${green}$DATA_PATH${reset}"

  # ---- EXPOSE_PORT
  read -p "2. Use the default port  (${bold}$EXPOSE_PORT${reset})? (y/n): " USE_DEFAULT1

  # Process the user's choice
  if [[ -n "$USE_DEFAULT1" && ! "$USE_DEFAULT1" =~ ^[Yy]$ ]]; then
    read -p "   Enter a custom port:  " EXPOSE_PORT
  fi
  echo "   The exposed port is: ${green}$EXPOSE_PORT${reset}
  "
fi

# random 12-digit password include numbers, uppercase and lowercase letters
random_password() {
    openssl rand -base64 12 | tr -dc 'a-zA-Z0-9' | cut -c1-10
}

POSTGRES_PASSWORD=$(random_password)
CLICKHOUSE_PASSWORD=$(random_password)
MINIO_ROOT_PASSWORD=$(random_password)

if [ ! -f ".env" ]; then
  echo "🤐 Create .env file in current directory to save keys"
  echo "POSTGRES_PASSWORD=$POSTGRES_PASSWORD" > .env
  echo "CLICKHOUSE_PASSWORD=$CLICKHOUSE_PASSWORD" >> .env
  echo "MINIO_ROOT_PASSWORD=$MINIO_ROOT_PASSWORD" >> .env
  echo "DATA_PATH=$DATA_PATH" >> .env
  echo "EXPOSE_PORT=$EXPOSE_PORT" >> .env
fi

export $(grep -v '^#' .env | xargs)

echo "🥳 Everything's ready for execution."

# create docker-compose.yaml
[ -f "docker-compose.yaml" ] && rm docker-compose.yaml
cat > docker-compose.yaml <<EOF
networks:
  swanlab-net:
    name: swanlab-net

volumes:
  swanlab-house:
    name: swanlab-house
  fluent-bit:
    name: fluent-bit

x-common: &common
  networks:
    - swanlab-net
  restart: unless-stopped
  logging:
    options:
      max-size: 50m
      max-file: "3"

services:
  # Gateway
  traefik:
    <<: *common
    image: repo.swanlab.cn/self-hosted/traefik:v3.1
    container_name: swanlab-traefik
    ports:
      - "${EXPOSE_PORT}:80"
    volumes:
      - ${DOCKER_SOCKET_PATH}:/var/run/docker.sock
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "0.0.0.0:8080/ping"]
      interval: 10s
      timeout: 5s
      retries: 3
  # Databases
  postgres:
    <<: *common
    image: repo.swanlab.cn/self-hosted/postgres:16.1
    container_name: swanlab-postgres
    environment:
      TZ: UTC
      POSTGRES_USER: swanlab
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: app
    volumes:
      - ${DATA_PATH}/postgres/data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready"]
      interval: 10s
      timeout: 5s
      retries: 5
    labels:
      - "traefik.enable=false"
  redis:
    <<: *common
    image: repo.swanlab.cn/self-hosted/redis-stack:7.2.0-v15
    container_name: swanlab-redis
    # 开启 AOF（everysec：最坏丢约 1 秒），会话/缓存重启后可恢复
    environment:
      REDIS_ARGS: "--appendonly yes --appendfsync everysec"
    volumes:
      - ${DATA_PATH}/redis:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 3
    labels:
      - "traefik.enable=false"
  clickhouse:
    <<: *common
    image: repo.swanlab.cn/self-hosted/clickhouse-server:24.3
    container_name: swanlab-clickhouse
    volumes:
      - ${DATA_PATH}/clickhouse:/var/lib/clickhouse/
    environment:
      TZ: UTC
      CLICKHOUSE_USER: swanlab
      CLICKHOUSE_PASSWORD: ${CLICKHOUSE_PASSWORD}
      CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT: 1
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "0.0.0.0:8123/ping"]
      interval: 10s
      timeout: 5s
      retries: 3
    labels:
      - "traefik.enable=false"
  logrotate:
    <<: *common
    image: repo.swanlab.cn/self-hosted/logrotate:1.0
    container_name: swanlab-logrotate
    volumes:
      - swanlab-house:/data
    environment:
      LOGS_DIRECTORIES: "/data"
      LOGROTATE_COPIES: 25
      LOGROTATE_SIZE: "25M"
      LOGROTATE_CRONSCHEDULE: "*/20 * * * * *"
      LOGROTATE_INTERVAL: daily
    labels:
      - "traefik.enable=false"
  fluent-bit:
    <<: *common
    image: repo.swanlab.cn/self-hosted/fluent-bit:3.1
    container_name: swanlab-fluentbit
    command: ["fluent-bit/bin/fluent-bit", "-c", "/conf/fluent-bit.conf"]
    volumes:
      - fluent-bit:/data
      - swanlab-house:/metrics
      - ./fluent-bit.conf:/conf/fluent-bit.conf:ro
    environment:
      LOG_PATH: /metrics/*.log
      CLICKHOUSE_HOST: clickhouse
      CLICKHOUSE_PORT: 8123
      CLICKHOUSE_USER: swanlab
      CLICKHOUSE_PASS: ${CLICKHOUSE_PASSWORD}
    labels:
      - "traefik.enable=false"
  minio:
    <<: *common
    image: repo.swanlab.cn/self-hosted/minio/minio:RELEASE.2025-02-28T09-55-16Z
    container_name: swanlab-minio
    volumes:
      - ${DATA_PATH}/minio:/data
    environment:
      MINIO_ROOT_USER: swanlab
      MINIO_ROOT_PASSWORD: ${MINIO_ROOT_PASSWORD}
    labels:
      - "traefik.http.services.minio.loadbalancer.server.port=9000"
      - "traefik.http.routers.minio1.rule=PathPrefix(\`/swanlab-public\`)"
      - "traefik.http.routers.minio1.middlewares=minio-host@file"
      - "traefik.http.routers.minio2.rule=PathPrefix(\`/swanlab-private\`)"
      - "traefik.http.routers.minio2.middlewares=minio-host@file"
    command: server /data --console-address ":9001"
    healthcheck:
      test: ["CMD", "mc", "ready", "local"]
      interval: 10s
      timeout: 5s
      retries: 3
  create-buckets:
    image: repo.swanlab.cn/self-hosted/minio/mc:RELEASE.2025-04-08T15-39-49Z
    container_name: swanlab-minio-mc
    networks:
      - swanlab-net
    depends_on:
      minio:
        condition: service_healthy
    entrypoint: >
      /bin/sh -c "
        mc alias set myminio http://minio:9000 swanlab ${MINIO_ROOT_PASSWORD}
        # private bucket
        mc mb --ignore-existing myminio/swanlab-private
        mc anonymous set private myminio/swanlab-private
        # public bucket
        mc mb --ignore-existing myminio/swanlab-public
        mc anonymous set public myminio/swanlab-public
      "
    labels:
      - "traefik.enable=false"
  # swanlab services
  swanlab-server:
    <<: *common
    image: repo.swanlab.cn/self-hosted/swanlab-server:v3.6.4
    container_name: swanlab-server
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    environment:
      - DATABASE_URL=postgresql://swanlab:${POSTGRES_PASSWORD}@postgres:5432/app?schema=public
      - DATABASE_URL_REPLICA=postgresql://swanlab:${POSTGRES_PASSWORD}@postgres:5432/app?schema=public
      - REDIS_URL=redis://default@redis:6379
      - SERVER_PREFIX=/api
      - ACCESS_KEY=swanlab
      - SECRET_KEY=${MINIO_ROOT_PASSWORD}
      - VERSION=3.6.4
    labels:
      - "traefik.http.services.swanlab-server.loadbalancer.server.port=3000"
      - "traefik.http.routers.swanlab-server.rule=PathPrefix(\`/api\`)"
      - "traefik.http.routers.swanlab-server.middlewares=preprocess@file"
    command: bash -c "npx prisma migrate deploy && node migrate.js && pm2-runtime app.js"
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "0.0.0.0:3000/api/"]
      interval: 10s
      timeout: 5s
      retries: 3
  swanlab-house:
    <<: *common
    image: repo.swanlab.cn/self-hosted/swanlab-house:v3.6.4
    container_name: swanlab-house
    depends_on:
      clickhouse:
        condition: service_healthy
      redis:
        condition: service_healthy
    environment:
      - SH_API_PREFIX=/api/house
      - SH_LOG_PATH=/data/metrics.log
      - SH_DATABASE_URL=tcp://swanlab:${CLICKHOUSE_PASSWORD}@clickhouse:9000/app
      - SH_SERVER_URL=http://swanlab-server:3000/api
      - SH_MINIO_SECRET_ID=swanlab
      - SH_MINIO_SECRET_KEY=${MINIO_ROOT_PASSWORD}
      - SH_DISTRIBUTED_ENABLE=true
      - SH_REDIS_URL=redis://default@redis:6379
    labels:
      - "traefik.http.services.swanlab-house.loadbalancer.server.port=3000"
      - "traefik.http.routers.swanlab-house.rule=PathPrefix(\`/api/house\`) || PathPrefix(\`/api/internal\`)"
      - "traefik.http.routers.swanlab-house.middlewares=preprocess@file"
    volumes:
      - swanlab-house:/data
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "0.0.0.0:3000/api/house/health"]
      interval: 10s
      timeout: 5s
      retries: 3
  swanlab-cloud:
    <<: *common
    image: repo.swanlab.cn/self-hosted/swanlab-cloud:v3.6.4
    container_name: swanlab-cloud
    depends_on:
      swanlab-server:
        condition: service_healthy
    labels:
      - "traefik.enable=false"
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "0.0.0.0:80"]
      interval: 5s
      timeout: 3s
      retries: 5
      start_period: 5s
  swanlab-next:
    <<: *common
    image: repo.swanlab.cn/self-hosted/swanlab-next:v3.6.4
    container_name: swanlab-next
    depends_on:
      swanlab-server:
        condition: service_healthy
    environment:
      - NEXT_CLOUD_URL=http://swanlab-cloud:80
    labels:
      - "traefik.http.services.swanlab-next.loadbalancer.server.port=3000"
      - "traefik.http.routers.swanlab-next.rule=PathPrefix(\`/\`)"
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "0.0.0.0:3000"]
      interval: 5s
      timeout: 3s
      retries: 5
      start_period: 5s
EOF

# Detect and use appropriate docker compose commands
detect_and_run_docker_compose() {
    local -a compose_cmd=()

    # check docker compose
    if docker compose version &>/dev/null; then
        compose_cmd=(docker compose)
    # check docker-compose
    elif command -v docker-compose &>/dev/null; then
        compose_cmd=(docker-compose)
    else
        echo "😰 ${red}Neither 'docker compose' nor 'docker-compose' found.${reset}" >&2
        echo "💡 ${bold}Please install Docker Compose plugin or standalone docker-compose.${reset}" >&2
        exit 1
    fi

    echo "🚀 Starting Docker services with: ${compose_cmd[*]} up -d"
    "${compose_cmd[@]}" up -d
}

# 镜像拉取偶发网络重置时重试，避免半启动后进入长时间健康检查
start_docker_compose_with_retry() {
    local max_attempts=3 attempt=1
    until detect_and_run_docker_compose; do
        if [ "$attempt" -ge "$max_attempts" ]; then
            echo "❌ Failed to start Docker services after ${max_attempts} attempts." >&2
            echo "💡 Check registry connectivity and Docker logs, then rerun this script." >&2
            exit 1
        fi
        attempt=$((attempt + 1))
        echo "⚠️  Starting Docker services failed; retrying (${attempt}/${max_attempts}) in 5s..." >&2
        sleep 5
    done
}

# start docker services
start_docker_compose_with_retry

echo "⏳ Waiting for services to become healthy..."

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
  exit 1
else
    echo -e "${green}${bold}"
    echo "   _____                    _           _     ";
    echo "  / ____|                  | |         | |    ";
    echo " | (_____      ____ _ _ __ | |     __ _| |__  ";
    echo "  \___ \ \ /\ / / _\` | '_ \| |    / _\` | '_ \ ";
    echo "  ____) \ V  V / (_| | | | | |___| (_| | |_) |";
    echo " |_____/ \_/\_/ \__,_|_| |_|______\__,_|_.__/ ";
    echo "                                              ";
     echo " Self-Hosted Docker v3.6.4 - @SwanLab"
    echo -e "${reset}"
    print_access_urls() {
      local port="${EXPOSE_PORT}"

      echo "🎉 Wow, the installation is complete. Everything is perfect."
      echo "🥰 You can access self-hosted SwanLab via:"
      echo ""

      # 1. Local
      echo "   > Local:    http://localhost:${port}"
      echo "               http://127.0.0.1:${port}"

      # 2. Network (LAN)
      local lan_ip=""
      local os_type="$(uname -s)"

      if [[ "$os_type" == "Linux" ]]; then
          if command -v ip >/dev/null 2>&1; then
              lan_ip=$(ip route get 1 2>/dev/null | awk '{print $7; exit}')
          fi
          if [ -z "$lan_ip" ] && command -v hostname >/dev/null 2>&1; then
              lan_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
          fi
      elif [[ "$os_type" == "Darwin" ]]; then
           # Mac/BSD detection
           lan_ip=$(ifconfig | grep "inet " | grep -v "127.0.0.1" | awk '{print $2}' | head -n 1)
           lan_ip=${lan_ip#addr:}
      elif [[ "$os_type" == *"MINGW"* ]] || [[ "$os_type" == *"CYGWIN"* ]] || [[ "$os_type" == *"MSYS"* ]]; then
           # Windows detection using ipconfig
           # Look for "IPv4 Address ... : 192.168.1.5" or "IPv4 ... : 192.168.1.5"
           lan_ip=$(ipconfig | grep "IPv4" | head -n 1 | awk -F ':' '{print $2}' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*\r?$//')
      fi

      if [ -n "$lan_ip" ]; then
          echo "   > Network:  http://${lan_ip}:${port}"
      fi

      # 3. Internet (WAN) - Optional with timeout
      local wan_ip=""
      if command -v curl >/dev/null 2>&1; then
          wan_ip=$(curl -s --max-time 2 ifconfig.me)
      fi

      if [ -n "$wan_ip" ]; then
           printf "   > Internet: http://%s:%s (requires port forwarding/firewall open)\n" "$wan_ip" "$port"
      fi
      echo ""
    }

    print_access_urls
  fi
