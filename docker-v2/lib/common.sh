#!/bin/bash
# common.sh — docker-v2 脚本共用函数库（由各部署脚本 source 引入，不单独执行）
# 兼容 macOS / Linux / Windows（Git Bash、WSL）
# shellcheck disable=SC2034

# ---------------- 输出 ----------------
if [ -t 1 ] && command -v tput >/dev/null 2>&1 && [ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ] 2>/dev/null; then
  red=$(tput setaf 1)
  green=$(tput setaf 2)
  yellow=$(tput setaf 3)
  bold=$(tput bold)
  reset=$(tput sgr0)
else
  red=""; green=""; yellow=""; bold=""; reset=""
fi

log_info() { echo "🧐 $*"; }
log_ok()   { echo "✅ ${green}$*${reset}"; }
log_warn() { echo "⚠️  ${yellow}$*${reset}"; }
log_err()  { echo "❌ ${red}$*${reset}" >&2; }
die()      { log_err "$@"; exit 1; }

# ---------------- 语言 ----------------
# 默认保持中文，避免未接入语言选择的脚本出现中英混排；install.sh 会主动调用检测函数。
SWANLAB_SCRIPT_LANG=zh

# swanlab_msg <中文> <English>：返回当前脚本语言对应的文案
swanlab_msg() {
  if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
    printf '%s' "$2"
  else
    printf '%s' "$1"
  fi
}

# 按 gettext 的区域设置优先级选择语言。中性的 C.UTF-8 在 macOS 上回退到系统区域设置。
detect_script_language() {
  local locale="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
  locale="${locale%%@*}"
  case "$locale" in
    zh|zh_*|zh-*) SWANLAB_SCRIPT_LANG=zh ;;
    C.UTF-8|C.utf8|POSIX.UTF-8|POSIX.utf8)
      local system_locale=""
      if command -v defaults >/dev/null 2>&1; then
        system_locale=$(defaults read -g AppleLocale 2>/dev/null || true)
      fi
      system_locale="${system_locale%%.*}"
      system_locale="${system_locale%%@*}"
      case "$system_locale" in
        zh|zh_*|zh-*) SWANLAB_SCRIPT_LANG=zh ;;
        *)            SWANLAB_SCRIPT_LANG=en ;;
      esac
      ;;
    *)            SWANLAB_SCRIPT_LANG=en ;;
  esac
}

# 部署形态与存量数据识别
# shellcheck source=deployment.sh
source "$(dirname "${BASH_SOURCE[0]}")/deployment.sh"

# ---------------- 环境检查 ----------------

# Vector 每个实例有 4 个 ClickHouse sink（默认单 sink 10GiB，共 40GiB），另留 10GiB 运行余量
VECTOR_DISK_PER_INSTANCE_GIB=40
VECTOR_DISK_MIN_FREE_GIB=10
VECTOR_BUFFER_DEFAULT_BYTES=10737418240
# Vector 0.61 的磁盘缓冲最少容纳 2 个 128 MiB 数据文件及 32 字节 ledger
VECTOR_BUFFER_MIN_BYTES=268435488

# 计算单个 Vector 实例的磁盘缓冲需求（GiB，按 VECTOR_BUFFER_MAX_SIZE × 4 向上取整）
vector_disk_per_instance_gib() {
  local envfile="${1:-}" buf=""
  [ -n "$envfile" ] && buf=$(env_get VECTOR_BUFFER_MAX_SIZE "$envfile")
  if [[ ! "$buf" =~ ^[1-9][0-9]*$ ]]; then
    buf="$VECTOR_BUFFER_DEFAULT_BYTES"
  fi
  awk -v b="$buf" 'BEGIN { g = int((b * 4 + 1073741823) / 1073741824); print (g < 1 ? 1 : g) }'
}

# 计算推荐磁盘余量（GiB）
# 用法: vector_disk_recommended <实例数> [可选 .env 文件]
vector_disk_recommended() {
  local replicas="$1" envfile="${2:-}" per_gib
  per_gib=$(vector_disk_per_instance_gib "$envfile")
  printf '%s\n' "$(( replicas * per_gib + VECTOR_DISK_MIN_FREE_GIB ))"
}

# 检查 Docker 是否安装且运行
require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    die "$(swanlab_msg "未检测到 Docker，请先安装 Docker" "Docker not found. Please install Docker first.")"
  fi
  if docker info >/dev/null 2>&1; then
    log_ok "$(swanlab_msg "Docker 服务运行中" "Docker service is running")"
    return 0
  fi
  log_warn "$(swanlab_msg "Docker 服务未运行" "Docker service is not running")"
  if [ "$(uname -s)" = "Linux" ]; then
    read -r -p "$(swanlab_msg "😁 是否现在启动 Docker? (y/n): " "😁 Start Docker now? (y/n): ")" START_DOCKER
    if [[ "$START_DOCKER" =~ ^[Yy]$ ]]; then
      systemctl start docker || die "$(swanlab_msg "启动 Docker 失败（可能需要 sudo）" "Failed to start Docker (sudo may be required)")"
      local i
      for i in 1 2 3 4 5 6 7 8 9 10; do
        systemctl is-active --quiet docker && break
        sleep 1
      done
      if systemctl is-active --quiet docker; then
        log_ok "$(swanlab_msg "Docker 已启动" "Docker has started")"
      else
        die "$(swanlab_msg "Docker 启动失败" "Failed to start Docker")"
      fi
    else
      die "$(swanlab_msg "Docker 未运行，操作已取消" "Docker is not running. Installation cancelled.")"
    fi
  else
    die "$(swanlab_msg "请先启动 Docker Desktop 后重试" "Please start Docker Desktop and try again.")"
  fi
}

# 检查 docker compose 版本（要求 >= 5.0，include 合并同名 service）
compose_version_ok() {
  local ver major
  ver=$(docker compose version --short 2>/dev/null | sed 's/^v//' | cut -d- -f1)
  [ -n "$ver" ] || return 2
  major=$(echo "$ver" | cut -d. -f1)
  major=${major:-0}
  [ "$major" -ge 5 ]
}

require_compose_v5() {
  local ver
  ver=$(docker compose version --short 2>/dev/null | sed 's/^v//' | cut -d- -f1)
  if ! compose_version_ok; then
    if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
      die "docker compose >= v5.0 is required (current: ${ver:-unavailable})"
    fi
    die "需要 docker compose >= v5.0（当前: ${ver:-不可用}）"
  fi
  if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
    log_ok "docker compose version meets the requirement (${ver})"
  else
    log_ok "docker compose 版本满足要求（${ver}）"
  fi
}

# 自动探测 Docker socket 路径
resolve_docker_socket_path() {
  local docker_host="${DOCKER_HOST:-}"
  local rootless_socket
  rootless_socket="/run/user/$(id -u)/docker.sock"

  if [ -z "$docker_host" ]; then
    docker_host=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)
  fi

  if [[ "$docker_host" == unix://* ]]; then
    DOCKER_SOCKET_PATH="${docker_host#unix://}"
  elif [ -S "$rootless_socket" ]; then
    DOCKER_SOCKET_PATH="$rootless_socket"
  else
    DOCKER_SOCKET_PATH="/var/run/docker.sock"
  fi

  if [ ! -S "$DOCKER_SOCKET_PATH" ]; then
    if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
      log_warn "Docker socket not found (${DOCKER_SOCKET_PATH}); the gateway may not be able to discover service containers"
    else
      log_warn "未找到 Docker socket（${DOCKER_SOCKET_PATH}），网关可能无法发现服务容器"
    fi
  else
    log_ok "Docker socket: ${DOCKER_SOCKET_PATH}"
  fi
}

# 生成随机密码
random_password() {
  openssl rand -base64 12 | tr -dc 'a-zA-Z0-9' | cut -c1-10
}

# 检查属于同一 compose 项目、但工作目录不同的容器（软链接按物理路径比较）
foreign_project_container() {
  local run_dir="$1" project="${2:-swanlab}" run_dir_abs parent ids id wd wd_abs
  FOREIGN_CONTAINER=""
  FOREIGN_WD=""
  if [ -d "$run_dir" ]; then
    run_dir_abs=$(cd "$run_dir" && pwd -P)
  else
    parent=$(dirname "$run_dir")
    [ -d "$parent" ] || parent="."
    run_dir_abs=$(cd "$parent" && pwd -P)/$(basename "$run_dir")
  fi

  ids=$(docker ps -a --filter "label=com.docker.compose.project=${project}" --format '{{.ID}}' 2>/dev/null)
  for id in $ids; do
    wd=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id" 2>/dev/null)
    [ -z "$wd" ] && continue
    # 容器记录的目录可能已被删除或重命名
    wd_abs="$wd"
    [ -d "$wd" ] && wd_abs=$(cd "$wd" && pwd -P 2>/dev/null || echo "$wd")
    if [ "$wd_abs" != "$run_dir_abs" ]; then
      FOREIGN_CONTAINER=$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')
      FOREIGN_WD="$wd_abs"
      return 0
    fi
  done
  FOREIGN_WD=""
  return 1
}

# 检查是否已有同名项目在其他目录运行，避免端口和容器冲突
require_project_name_free() {
  if foreign_project_container "$1"; then
    if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
      log_err "An existing deployment is already using the project name swanlab: container ${FOREIGN_CONTAINER} (directory: ${FOREIGN_WD})"
      log_err "Two swanlab deployments cannot run side by side on the same machine because they will conflict over ports and containers."
      log_err "To migrate an older deployment, explicitly run ./migrate.sh <old-directory> during a maintenance window. Alternatively, run docker compose down in the old directory and try again."
    else
      log_err "检测到已有部署正在使用项目名 swanlab：容器 ${FOREIGN_CONTAINER}（目录: ${FOREIGN_WD}）"
      log_err "同一台机器不能并行运行两套 swanlab 部署，否则会导致端口和容器冲突。"
      log_err "如需从旧版迁移请在维护窗口明确执行 ./migrate.sh <旧目录>；或先在旧目录执行 docker compose down 后重试。"
    fi
    exit 1
  fi
  return 0
}

# ---------------- .env 解析与配置校验 ----------------

# 读取环境变量值，重复键以最后一条为准（自动去除 Windows CRLF 末尾 \r）
env_get() {
  [ -f "$2" ] || return 0
  ENV_KEY="$1" awk '
    BEGIN { k = ENVIRON["ENV_KEY"] "="; n = length(k) }
    { sub(/\r$/, "") }
    substr($0, 1, n) == k { v = substr($0, n + 1) }
    END { print v }
  ' "$2" 2>/dev/null
}

# 环境变量校验：检查配置项完整性与数据源模式一致性
# S3 桶名：3-63 位，小写字母/数字/./-，首尾为字母或数字，不能含连续点
is_valid_s3_bucket() {
  local name="$1"
  [[ "$name" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] && [[ "$name" != *".."* ]]
}

validate_s3_bucket() {
  local name="$1" label="${2:-$(swanlab_msg "S3 桶名" "S3 bucket name")}"
  is_valid_s3_bucket "$name" \
    || die "$(swanlab_msg "${label}不合法: ${name}（3-63 位，仅小写字母/数字/./-，首尾为字母或数字，不能含连续点）" "Invalid ${label}: ${name} (3-63 characters; lowercase letters, digits, dots, and hyphens only; must start and end with a letter or digit; no consecutive dots)")"
}

is_valid_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

# 主机名或 IP；带端口的 URL authority 使用 is_valid_host_port
is_valid_host() {
  local host="$1" inner
  [ -n "$host" ] || return 1
  case "$host" in
    \[*\])
      inner=${host#[}; inner=${inner%]}
      [[ "$inner" =~ ^[0-9A-Fa-f:.]+$ ]]
      ;;
    *)
      [[ ! "$host" =~ [[:space:]/?#@:] ]]
      ;;
  esac
}

is_valid_host_port() {
  local hostport="$1" host port
  case "$hostport" in
    \[*\]:*)
      host=${hostport#[}; host=${host%%]*}
      port=${hostport##*\]:}
      [ -n "$host" ] && is_valid_port "$port"
      ;;
    \[*\])
      host=${hostport#[}; host=${host%]}
      [[ "$host" =~ ^[0-9A-Fa-f:.]+$ ]]
      ;;
    *:*)
      host=${hostport%:*}
      port=${hostport##*:}
      is_valid_host "$host" && is_valid_port "$port"
      ;;
    *)
      is_valid_host "$hostport"
      ;;
  esac
}

# 校验连接串协议及主机部分。kind: postgres / redis / http
is_valid_service_url() {
  local url="$1" kind="$2" rest authority hostport
  [[ "$url" =~ [[:space:]] ]] && return 1
  case "$kind" in
    postgres) [[ "$url" == postgres://* || "$url" == postgresql://* ]] || return 1 ;;
    redis) [[ "$url" == redis://* || "$url" == rediss://* ]] || return 1 ;;
    http) [[ "$url" == http://* || "$url" == https://* ]] || return 1 ;;
    *) return 1 ;;
  esac
  rest=${url#*://}
  authority=${rest%%[/?#]*}
  hostport=${authority##*@}
  [ -n "$hostport" ] && is_valid_host_port "$hostport"
}

# profile 列表（逗号分隔）是否包含指定项
profile_enabled() {
  local list="$1" name="$2"
  case ",${list}," in *",${name},"*) return 0 ;; esac
  return 1
}

validate_env() {
  local envfile="$1"
  if [ ! -f "$envfile" ]; then
    if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
      die ".env not found: ${envfile}"
    fi
    die ".env 不存在: ${envfile}"
  fi

  local profiles
  profiles=$(env_get COMPOSE_PROFILES "$envfile")

  local errors=0 v port_key port_value bool_key bool_value

  # 检查版本号
  [ -z "$(env_get SWANLAB_VERSION "$envfile")" ] && { log_err "$(swanlab_msg "SWANLAB_VERSION 不能为空，请参考 .env.example 填写" "SWANLAB_VERSION cannot be empty. See .env.example for details.")"; errors=$((errors + 1)); }

  v=$(env_get EXPOSE_PORT "$envfile")
  if ! is_valid_port "$v"; then
    log_err "$(swanlab_msg "EXPOSE_PORT 必须为 1 到 65535 的端口号（当前: '${v}'）" "EXPOSE_PORT must be a port number from 1 to 65535 (current: '${v}')")"
    errors=$((errors + 1))
  fi

  v=$(env_get PUBLIC_HOST "$envfile")
  if [ -n "$v" ] && ! is_valid_service_url "$v" http; then
    log_err "$(swanlab_msg "PUBLIC_HOST 必须是以 http:// 或 https:// 开头的有效地址" "PUBLIC_HOST must be a valid URL starting with http:// or https://")"
    errors=$((errors + 1))
  fi

  # Vector 实例数（默认为 1）
  v=$(env_get VECTOR_REPLICAS "$envfile")
  if [ -n "$v" ]; then
    case "$v" in
      *[!0-9]*) log_err "$(swanlab_msg "VECTOR_REPLICAS 必须为整数（当前: '${v}'）" "VECTOR_REPLICAS must be an integer (current: '${v}')")"; errors=$((errors + 1)) ;;
      *) [ "$v" -ge 1 ] || { log_err "$(swanlab_msg "VECTOR_REPLICAS 至少为 1（当前: ${v}）" "VECTOR_REPLICAS must be at least 1 (current: ${v})")"; errors=$((errors + 1)); } ;;
    esac
  fi

  # Vector 单个 sink 的磁盘缓冲上限（字节，缺省 10 GiB）
  v=$(env_get VECTOR_BUFFER_MAX_SIZE "$envfile")
  if [ -n "$v" ]; then
    if [[ ! "$v" =~ ^[0-9]+$ ]]; then
      log_err "$(swanlab_msg "VECTOR_BUFFER_MAX_SIZE 必须为整数，单位为字节（当前: '${v}'）" "VECTOR_BUFFER_MAX_SIZE must be an integer in bytes (current: '${v}')")"
      errors=$((errors + 1))
    elif ! awk -v size="$v" -v min="$VECTOR_BUFFER_MIN_BYTES" 'BEGIN { exit !(size >= min) }'; then
      log_err "$(swanlab_msg "VECTOR_BUFFER_MAX_SIZE 不得小于 ${VECTOR_BUFFER_MIN_BYTES} 字节（256 MiB + 32 字节，当前: '${v}'）" "VECTOR_BUFFER_MAX_SIZE must be at least ${VECTOR_BUFFER_MIN_BYTES} bytes (256 MiB + 32 bytes; current: '${v}')")"
      errors=$((errors + 1))
    fi
  fi

  v=$(env_get DATABASE_URL "$envfile")
  if [ -n "$v" ] && ! is_valid_service_url "$v" postgres; then
    log_err "$(swanlab_msg "DATABASE_URL 格式无效，需使用 postgresql:// 或 postgres:// 连接串，并包含有效主机名" "Invalid DATABASE_URL: use a postgresql:// or postgres:// connection string with a valid hostname")"
    errors=$((errors + 1))
  fi
  if profile_enabled "$profiles" postgres; then
    [ -n "$v" ] && log_warn "$(swanlab_msg "PostgreSQL 为本机部署，但同时填写了 DATABASE_URL（将连接外部实例，本机容器不会被使用）" "PostgreSQL is configured for local deployment, but DATABASE_URL is also set. The external instance will be used and the local container will not be used.")"
    [ -z "$(env_get POSTGRES_PASSWORD "$envfile")" ] && { log_err "$(swanlab_msg "本机 PostgreSQL 需要设置 POSTGRES_PASSWORD" "POSTGRES_PASSWORD is required for local PostgreSQL")"; errors=$((errors + 1)); }
  else
    [ -z "$v" ] && { log_err "$(swanlab_msg "外接 PostgreSQL 时 DATABASE_URL 不能为空（或将 postgres 加回 COMPOSE_PROFILES）" "DATABASE_URL is required for external PostgreSQL (or add postgres back to COMPOSE_PROFILES)")"; errors=$((errors + 1)); }
  fi
  v=$(env_get DATABASE_URL_REPLICA "$envfile")
  if [ -n "$v" ] && ! is_valid_service_url "$v" postgres; then
    log_err "$(swanlab_msg "DATABASE_URL_REPLICA 格式无效，需使用 postgresql:// 或 postgres:// 连接串，并包含有效主机名" "Invalid DATABASE_URL_REPLICA: use a postgresql:// or postgres:// connection string with a valid hostname")"
    errors=$((errors + 1))
  fi

  v=$(env_get REDIS_URL "$envfile")
  if [ -n "$v" ] && ! is_valid_service_url "$v" redis; then
    log_err "$(swanlab_msg "REDIS_URL 格式无效，需使用 redis:// 或 rediss:// 连接串，并包含有效主机名" "Invalid REDIS_URL: use a redis:// or rediss:// connection string with a valid hostname")"
    errors=$((errors + 1))
  fi
  if profile_enabled "$profiles" redis; then
    [ -n "$v" ] && log_warn "$(swanlab_msg "Redis 为本机部署，但同时填写了 REDIS_URL（将连接外部实例，本机容器不会被使用）" "Redis is configured for local deployment, but REDIS_URL is also set. The external instance will be used and the local container will not be used.")"
  else
    [ -z "$v" ] && { log_err "$(swanlab_msg "外接 Redis 时 REDIS_URL 不能为空（或将 redis 加回 COMPOSE_PROFILES）" "REDIS_URL is required for external Redis (or add redis back to COMPOSE_PROFILES)")"; errors=$((errors + 1)); }
  fi

  v=$(env_get CLICKHOUSE_HOST "$envfile")
  if [ -n "$v" ] && ! is_valid_host "$v"; then
    log_err "$(swanlab_msg "CLICKHOUSE_HOST 只能填写主机名或 IP，不要包含协议、端口、路径或空白字符" "CLICKHOUSE_HOST must contain only a hostname or IP address, without a scheme, port, path, or whitespace")"
    errors=$((errors + 1))
  fi
  if profile_enabled "$profiles" clickhouse; then
    [ -n "$v" ] && log_warn "$(swanlab_msg "ClickHouse 为本机部署，但同时填写了 CLICKHOUSE_HOST（将连接外部实例，本机容器不会被使用）" "ClickHouse is configured for local deployment, but CLICKHOUSE_HOST is also set. The external instance will be used and the local container will not be used.")"
    [ -z "$(env_get CLICKHOUSE_PASSWORD "$envfile")" ] && { log_err "$(swanlab_msg "本机 ClickHouse 需要设置 CLICKHOUSE_PASSWORD" "CLICKHOUSE_PASSWORD is required for local ClickHouse")"; errors=$((errors + 1)); }
    if [ -n "$(env_get CLICKHOUSE_USER "$envfile")" ] && [ "$(env_get CLICKHOUSE_USER "$envfile")" != "swanlab" ]; then
      log_err "$(swanlab_msg "ClickHouse 为本机部署时 CLICKHOUSE_USER 只能使用默认用户 swanlab；外接请设置 CLICKHOUSE_HOST" "For local ClickHouse, CLICKHOUSE_USER must be the default user swanlab. For external ClickHouse, set CLICKHOUSE_HOST.")"
      errors=$((errors + 1))
    fi
  else
    if [ -z "$v" ]; then
      log_err "$(swanlab_msg "外接 ClickHouse 时 CLICKHOUSE_HOST 不能为空（或将 clickhouse 加回 COMPOSE_PROFILES）" "CLICKHOUSE_HOST is required for external ClickHouse (or add clickhouse back to COMPOSE_PROFILES)")"
      errors=$((errors + 1))
    fi
    [ -z "$(env_get CLICKHOUSE_PASSWORD "$envfile")" ] && { log_err "$(swanlab_msg "外接 ClickHouse 时 CLICKHOUSE_PASSWORD 不能为空" "CLICKHOUSE_PASSWORD is required for external ClickHouse")"; errors=$((errors + 1)); }
    [ -z "$(env_get CLICKHOUSE_USER "$envfile")" ] && { log_err "$(swanlab_msg "外接 ClickHouse 时 CLICKHOUSE_USER 不能为空" "CLICKHOUSE_USER is required for external ClickHouse")"; errors=$((errors + 1)); }
  fi
  v=$(env_get CLICKHOUSE_DATABASE "$envfile")
  if [ -n "$v" ] && [[ "$v" =~ [[:space:]] ]]; then
    log_err "$(swanlab_msg "CLICKHOUSE_DATABASE 不能包含空白字符" "CLICKHOUSE_DATABASE cannot contain whitespace")"
    errors=$((errors + 1))
  elif [ -z "$v" ] && ! profile_enabled "$profiles" clickhouse; then
    log_err "$(swanlab_msg "外接 ClickHouse 时 CLICKHOUSE_DATABASE 不能为空" "CLICKHOUSE_DATABASE is required for external ClickHouse")"
    errors=$((errors + 1))
  fi
  for port_key in CLICKHOUSE_HTTP_PORT CLICKHOUSE_TCP_PORT; do
    port_value=$(env_get "$port_key" "$envfile")
    if [ -n "$port_value" ]; then
      if ! is_valid_port "$port_value"; then
        log_err "$(swanlab_msg "${port_key} 必须为 1 到 65535 的端口号（当前: '${port_value}'）" "${port_key} must be a port number from 1 to 65535 (current: '${port_value}')")"
        errors=$((errors + 1))
      fi
    elif ! profile_enabled "$profiles" clickhouse; then
      log_err "$(swanlab_msg "外接 ClickHouse 时 ${port_key} 不能为空" "${port_key} is required for external ClickHouse")"
      errors=$((errors + 1))
    fi
  done

  local sst missing b
  sst=$(env_get SS_STORAGE_TYPE "$envfile")

  # 以下字段在两种模式下都会写入容器，只要填写就校验格式；外接模式另外校验必填
  for port_key in S3_PUBLIC_ENDPOINT S3_PRIVATE_ENDPOINT; do
    port_value=$(env_get "$port_key" "$envfile")
    if [ -n "$port_value" ] && ! is_valid_host "$port_value"; then
      log_err "$(swanlab_msg "${port_key} 只能填写主机名或 IP，不要包含协议、端口、路径或空白字符" "${port_key} must contain only a hostname or IP address, without a scheme, port, path, or whitespace")"
      errors=$((errors + 1))
    fi
  done
  for port_key in S3_PUBLIC_REGION S3_PRIVATE_REGION; do
    port_value=$(env_get "$port_key" "$envfile")
    if [ -n "$port_value" ] && [[ "$port_value" =~ [[:space:]] ]]; then
      log_err "$(swanlab_msg "${port_key} 不能包含空白字符" "${port_key} cannot contain whitespace")"
      errors=$((errors + 1))
    fi
  done
  v=$(env_get S3_PUBLIC_DOMAIN "$envfile")
  if [ -n "$v" ] && ! is_valid_service_url "$v" http; then
    log_err "$(swanlab_msg "S3_PUBLIC_DOMAIN 必须是以 http:// 或 https:// 开头的有效访问地址" "S3_PUBLIC_DOMAIN must be a valid URL starting with http:// or https://")"
    errors=$((errors + 1))
  fi
  for port_key in S3_PUBLIC_PORT S3_PRIVATE_PORT; do
    port_value=$(env_get "$port_key" "$envfile")
    if [ -n "$port_value" ]; then
      if ! is_valid_port "$port_value"; then
        log_err "$(swanlab_msg "${port_key} 必须为 1 到 65535 的端口号（当前: '${port_value}'）" "${port_key} must be a port number from 1 to 65535 (current: '${port_value}')")"
        errors=$((errors + 1))
      fi
    elif [ "$sst" = "remote" ]; then
      log_err "$(swanlab_msg "外接对象存储时 ${port_key} 不能为空" "${port_key} is required for external object storage")"
      errors=$((errors + 1))
    fi
  done
  for bool_key in S3_PUBLIC_USE_SSL S3_PRIVATE_USE_SSL S3_PUBLIC_PATH_STYLE S3_PRIVATE_PATH_STYLE; do
    bool_value=$(env_get "$bool_key" "$envfile")
    if [ -n "$bool_value" ]; then
      case "$bool_value" in
        true|false) ;;
        *) log_err "$(swanlab_msg "${bool_key} 只能设置为 true 或 false（当前: '${bool_value}'）" "${bool_key} must be set to true or false (current: '${bool_value}')")"; errors=$((errors + 1)) ;;
      esac
    elif [ "$sst" = "remote" ]; then
      log_err "$(swanlab_msg "外接对象存储时 ${bool_key} 不能为空" "${bool_key} is required for external object storage")"
      errors=$((errors + 1))
    fi
  done
  for port_key in S3_PUBLIC_BUCKET S3_PRIVATE_BUCKET; do
    port_value=$(env_get "$port_key" "$envfile")
    if [ -n "$port_value" ] || [ "$sst" = "remote" ]; then
      is_valid_s3_bucket "$port_value" \
        || { log_err "$(swanlab_msg "${port_key} 不合法: ${port_value:-<空>}（3-63 位，仅小写字母/数字/./-，首尾为字母或数字，不能含连续点）" "Invalid ${port_key}: ${port_value:-<empty>} (3-63 characters; lowercase letters, digits, dots, and hyphens only; must start and end with a letter or digit; no consecutive dots)")"; errors=$((errors + 1)); }
    fi
  done

  case "$sst" in
    local)
      profile_enabled "$profiles" minio || { log_err "$(swanlab_msg "SS_STORAGE_TYPE=local 需要 COMPOSE_PROFILES 包含 minio" "SS_STORAGE_TYPE=local requires minio in COMPOSE_PROFILES")"; errors=$((errors + 1)); }
      [ -z "$(env_get MINIO_ROOT_PASSWORD "$envfile")" ] && { log_err "$(swanlab_msg "本机 MinIO 需要设置 MINIO_ROOT_PASSWORD" "MINIO_ROOT_PASSWORD is required for local MinIO")"; errors=$((errors + 1)); }
      if [ -n "$(env_get S3_PUBLIC_ENDPOINT "$envfile")" ] || [ -n "$(env_get S3_PRIVATE_ENDPOINT "$envfile")" ] \
        || [ -n "$(env_get S3_PUBLIC_REGION "$envfile")" ] || [ -n "$(env_get S3_PRIVATE_REGION "$envfile")" ] \
        || [ -n "$(env_get S3_PUBLIC_DOMAIN "$envfile")" ] \
        || [ -n "$(env_get S3_ACCESS_KEY "$envfile")" ] || [ -n "$(env_get S3_SECRET_KEY "$envfile")" ]; then
        log_err "$(swanlab_msg "SS_STORAGE_TYPE=local 时不应填写外接 S3 的连接信息；外接请设置 SS_STORAGE_TYPE=remote" "Do not set external S3 connection details when SS_STORAGE_TYPE=local. For external storage, set SS_STORAGE_TYPE=remote.")"
        errors=$((errors + 1))
      fi
      ;;
    remote)
      profile_enabled "$profiles" minio && { log_err "$(swanlab_msg "SS_STORAGE_TYPE=remote 时请从 COMPOSE_PROFILES 移除 minio" "Remove minio from COMPOSE_PROFILES when SS_STORAGE_TYPE=remote")"; errors=$((errors + 1)); }
      missing=""
      [ -z "$(env_get S3_PUBLIC_ENDPOINT "$envfile")" ] && missing="${missing} S3_PUBLIC_ENDPOINT"
      [ -z "$(env_get S3_PRIVATE_ENDPOINT "$envfile")" ] && missing="${missing} S3_PRIVATE_ENDPOINT"
      [ -z "$(env_get S3_PUBLIC_REGION "$envfile")" ] && missing="${missing} S3_PUBLIC_REGION"
      [ -z "$(env_get S3_PRIVATE_REGION "$envfile")" ] && missing="${missing} S3_PRIVATE_REGION"
      [ -z "$(env_get S3_PUBLIC_DOMAIN "$envfile")" ] && missing="${missing} S3_PUBLIC_DOMAIN"
      [ -z "$(env_get S3_ACCESS_KEY "$envfile")" ] && missing="${missing} S3_ACCESS_KEY"
      [ -z "$(env_get S3_SECRET_KEY "$envfile")" ] && missing="${missing} S3_SECRET_KEY"
      [ -n "$missing" ] && { log_err "$(swanlab_msg "外接对象存储缺少必要配置:${missing}（存储桶需提前创建）" "External object storage is missing required settings:${missing} (buckets must be created in advance)")"; errors=$((errors + 1)); }
      # 提示可能的默认配置残留
      if [ "$(env_get S3_PUBLIC_PORT "$envfile")" = "9000" ] && [ "$(env_get S3_PUBLIC_USE_SSL "$envfile")" = "false" ]; then
        log_warn "$(swanlab_msg "外接 S3 端口为 9000 且未启用 SSL，请确认与外部存储配置一致" "External S3 is using port 9000 without SSL. Make sure this matches your storage configuration.")"
      fi
      if [ "$(env_get S3_PUBLIC_PATH_STYLE "$envfile")" = "true" ] && [ "$(env_get S3_PRIVATE_PATH_STYLE "$envfile")" = "true" ]; then
        log_warn "$(swanlab_msg "外接 S3 已启用 path-style 模式，请确认与外部存储配置一致" "Path-style addressing is enabled for external S3. Make sure this matches your storage configuration.")"
      fi
      ;;
    *)
      log_err "$(swanlab_msg "SS_STORAGE_TYPE 必须为 local 或 remote（当前: '${sst}'）" "SS_STORAGE_TYPE must be local or remote (current: '${sst}')")"
      errors=$((errors + 1))
      ;;
  esac

  [ "$errors" -eq 0 ] || return 1
  if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
    log_ok "Configuration validated (local services: ${profiles:-none}, object storage: ${sst})"
  else
    log_ok "配置校验通过（本机服务: ${profiles:-无}，对象存储: ${sst}）"
  fi
}

# 更新或追加环境变量：就地替换（保留原位置），同键重复行只保留一条
env_set() {
  local key="$1" value="$2" file="$3" tmp
  if [ ! -f "$file" ]; then
    if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then die ".env not found: ${file}"; fi
    die ".env 不存在: ${file}"
  fi
  tmp=$(mktemp "${file}.tmp.XXXXXX") || die "$(swanlab_msg "mktemp 失败" "mktemp failed")"
  if ! ENV_KEY="$key" ENV_VALUE="$value" awk '
    BEGIN { pre = ENVIRON["ENV_KEY"] "="; v = ENVIRON["ENV_VALUE"]; n = length(pre) }
    { sub(/\r$/, "") }
    substr($0, 1, n) == pre { if (!done) { print pre v; done = 1 }; next }
    { print }
    END { if (!done) print pre v }
  ' "$file" > "$tmp"; then
    rm -f "$tmp"
    die "$(swanlab_msg "写入 ${file} 失败" "Failed to write ${file}")"
  fi
  cat "$tmp" > "$file" || { rm -f "$tmp"; die "$(swanlab_msg "写入 ${file} 失败" "Failed to write ${file}")"; }
  rm -f "$tmp"
}

# 值不变时跳过写入（避免重复追加、保住原文件结构）
# 用法: env_apply <KEY> <值> <.env 文件>
env_apply() {
  local key="$1" value="$2" file="$3"
  [ "$(env_get "$key" "$file")" = "$value" ] && return 0
  env_set "$key" "$value" "$file"
}

# 以模板补齐目标 .env 中缺失的键（不覆盖已有键，含空值；同时规整 CRLF）
# 用法: env_fill_missing <模板文件> <.env 文件>
env_fill_missing() {
  local base="$1" file="$2" tmp
  [ -f "$base" ] || return 0
  [ -f "$file" ] || return 0
  tmp=$(mktemp "${file}.tmp.XXXXXX") || die "$(swanlab_msg "mktemp 失败" "mktemp failed")"
  if ! awk '
    { sub(/\r$/, "") }
    FILENAME == ARGV[1] {
      if ($0 ~ /^[^#=]+=/) { k = $0; sub(/=.*/, "", k); have[k] = 1 }
      print
      next
    }
    /^[[:space:]]*$/ { next }
    /^#/ { next }
    /^[^=]+=/ { k = $0; sub(/=.*/, "", k); if (!(k in have)) print }
  ' "$file" "$base" > "$tmp"; then
    rm -f "$tmp"
    die "$(swanlab_msg "读取模板 ${base} 失败" "Failed to read template ${base}")"
  fi
  cat "$tmp" > "$file" || { rm -f "$tmp"; die "$(swanlab_msg "写入 ${file} 失败" "Failed to write ${file}")"; }
  rm -f "$tmp"
}

# profile 列表维护（COMPOSE_PROFILES 逗号串）
profile_add() {  # <profiles> <name>
  case ",$1," in *",$2,"*) echo "$1" ;; *) echo "${1:+$1,}$2" ;; esac
}

profile_remove() {  # <profiles> <name>
  echo "$1" | tr ',' '\n' | grep -vx -- "$2" | paste -sd, -
}

# 检查磁盘剩余空间
# check_disk_space <路径> <最小GiB> <模式: strict|confirm|warn> [每实例缓冲GiB]
check_disk_space() {
  local path="$1" min_gib="$2" mode="${3:-warn}" per_gib="${4:-$VECTOR_DISK_PER_INSTANCE_GIB}" p avail_kb avail_gib
  p="$path"
  while [ ! -d "$p" ] && [ "$p" != "/" ]; do p=$(dirname "$p"); done
  # -P：POSIX 单行输出
  avail_kb=$(df -kP "$p" 2>/dev/null | awk 'NR==2{print $4}')
  if [ -z "$avail_kb" ]; then
    log_warn "$(swanlab_msg "无法检测磁盘剩余空间（df 无输出），跳过检查" "Unable to determine available disk space (df returned no output); skipping check")"
    return 0
  fi
  avail_gib=$((avail_kb / 1024 / 1024))
  if [ "$avail_gib" -ge "$min_gib" ]; then
    log_ok "$(swanlab_msg "磁盘剩余空间: ${avail_gib}GiB（建议 ≥ ${min_gib}GiB）" "Available disk space: ${avail_gib}GiB (recommended: >= ${min_gib}GiB)")"
    return 0
  fi
  local reason
  reason=$(swanlab_msg "每个 Vector 实例约需 ${per_gib}GiB 缓冲空间，另需预留运行与数据增长空间" "Each Vector instance needs about ${per_gib}GiB of buffer space, plus room for runtime and data growth")
  case "$mode" in
    strict)
      die "$(swanlab_msg "磁盘剩余空间 ${avail_gib}GiB，低于建议值 ${min_gib}GiB（${reason}），请更换数据路径或清理磁盘后重试" "Available disk space is ${avail_gib}GiB, below the recommended ${min_gib}GiB (${reason}). Choose another data path or free some disk space and try again.")"
      ;;
    confirm)
      log_warn "$(swanlab_msg "磁盘剩余空间 ${avail_gib}GiB，低于建议值 ${min_gib}GiB（${reason}）" "Available disk space is ${avail_gib}GiB, below the recommended ${min_gib}GiB (${reason})")"
      if [ -t 0 ]; then
        read -r -p "$(swanlab_msg "   仍要继续? (y/N): " "   Continue anyway? (y/N): ")" ANS_DISK
        [[ "$ANS_DISK" =~ ^[Yy]$ ]] || die "$(swanlab_msg "已取消，可指定其他数据路径后重试" "Cancelled. You can specify another data path and try again.")"
      else
        log_warn "$(swanlab_msg "非交互环境，继续执行" "Non-interactive environment; continuing")"
      fi
      ;;
    warn)
      log_warn "$(swanlab_msg "磁盘剩余空间 ${avail_gib}GiB，低于建议值 ${min_gib}GiB（${reason}）" "Available disk space is ${avail_gib}GiB, below the recommended ${min_gib}GiB (${reason})")"
      ;;
  esac
}

# ---------------- compose 操作 ----------------

# 获取运行目录对应的 compose 项目名
compose_project_name() {
  local run_dir="$1" name=""
  if [ -d "$run_dir" ]; then
    name=$( (cd "$run_dir" && docker compose config 2>/dev/null) | sed -n 's/^name:[[:space:]]*//p' | head -1 )
  fi
  [ -n "$name" ] || name=$(basename "${run_dir%/}")
  printf '%s\n' "$name"
}

# Compose 自动加载的 override 文件（存在时输出路径）
compose_override_file() {
  local f="${1%/}/docker-compose.override.yaml"
  [ -f "$f" ] && printf '%s\n' "$f"
}

# 读取并校验 .env 中的 VECTOR_REPLICAS（缺省 1）
vector_replicas() {
  local envfile="$1" n
  n=$(env_get VECTOR_REPLICAS "$envfile")
  [ -n "$n" ] || n=1
  case "$n" in *[!0-9]*) die "$(swanlab_msg "VECTOR_REPLICAS 必须为正整数（当前: '${n}'）" "VECTOR_REPLICAS must be a positive integer (current: '${n}')")" ;; esac
  [ "$n" -ge 1 ] || die "$(swanlab_msg "VECTOR_REPLICAS 至少为 1（当前: ${n}）" "VECTOR_REPLICAS must be at least 1 (current: ${n})")"
  printf '%s\n' "$n"
}

# 根据实例数生成 Vector 编排文件
# 用法: render_vector_compose <输出文件> <模板文件> <实例数>
render_vector_compose() {
  local out="$1" tpl="$2" n="${3:-}" i tmp
  [ -f "$tpl" ] || die "$(swanlab_msg "缺少 Vector 模板文件: ${tpl}" "Missing Vector template file: ${tpl}")"
  grep -q '^@@VECTOR_SERVICES@@$' "$tpl" || die "$(swanlab_msg "Vector 模板格式无效: ${tpl}" "Invalid Vector template format: ${tpl}")"
  case "$n" in ''|*[!0-9]*) die "$(swanlab_msg "VECTOR_REPLICAS 必须为正整数（当前: '${n}'）" "VECTOR_REPLICAS must be a positive integer (current: '${n}')")" ;; esac
  [ "$n" -ge 1 ] || die "$(swanlab_msg "VECTOR_REPLICAS 至少为 1（当前: ${n}）" "VECTOR_REPLICAS must be at least 1 (current: ${n})")"
  tmp=$(mktemp "${out}.XXXXXX") || die "$(swanlab_msg "创建临时文件失败" "Failed to create temporary file")"
  {
    printf '# 自动生成文件（根据 .env 中的 VECTOR_REPLICAS 生成），请勿手动修改\n'
    awk '/^@@VECTOR_SERVICES@@$/ { exit } { print }' "$tpl"
    for ((i = 1; i <= n; i++)); do
      printf '\n  vector-%s:\n    <<: *vector\n    volumes:\n' "$i"
      printf '      - ./config/vector/vector.yaml:/etc/vector/vector.yaml:ro\n'
      printf '      - ./config/vector/render.sh:/etc/vector/render.sh:ro\n'
      # shellcheck disable=SC2016
      printf '      - ${DATA_PATH:-./data}/vector-%s:/var/lib/vector\n' "$i"
    done
    # 一次性门禁：Traefik 靠 docker provider 异步发现容器（默认 ~2s 节流），
    # 而 House 启动即探测 http://gateway:8080/vector，路由未发布时会拿到 404 并直接 panic 退出。
    # 先确认经网关可访问 /vector 再放行 House，把竞态变成确定性等待。
    cat <<'GATE'

  vector-route-ready:
    image: repo.swanlab.cn/public/traefik:3.6
    networks:
      - swanlab-net
    restart: "no"
    logging:
      options:
        max-size: 10m
        max-file: "1"
    entrypoint: ["/bin/sh", "-c"]
    command:
      - |
        i=0
        while [ $$i -lt 90 ]; do
          if wget -q -O- --timeout=2 http://gateway:8080/vector/ping 2>/dev/null | grep -q pong; then
            echo "vector route ready after $${i}s"
            exit 0
          fi
          i=$$((i + 1))
          sleep 1
        done
        echo "vector route via gateway not ready after 90s" >&2
        exit 1
    depends_on:
      gateway:
        condition: service_healthy
      vector-1:
        condition: service_healthy
GATE
    # 等待全部 Vector 实例就绪、且 /vector 路由发布完成后，再启动 House
    printf '\n  swanlab-house:\n    depends_on:\n'
    printf '      vector-route-ready:\n        condition: service_completed_successfully\n'
    for ((i = 1; i <= n; i++)); do
      printf '      vector-%s:\n        condition: service_healthy\n' "$i"
    done
  } > "$tmp" || { rm -f "$tmp"; die "$(swanlab_msg "写入 ${out} 失败" "Failed to write ${out}")"; }
  mv "$tmp" "$out" || { rm -f "$tmp"; die "$(swanlab_msg "更新 ${out} 失败" "Failed to update ${out}")"; }
}

# 按 .env 中的 VECTOR_REPLICAS 重新生成 Vector 编排文件
render_vector_services() {
  local run_dir="$1" tpl="$2" n
  n=$(vector_replicas "${run_dir}/.env") || return 1
  render_vector_compose "${run_dir}/docker-compose.vector.yaml" "$tpl" "$n"
}

# 列出当前配置中的 Vector 服务
vector_services() {
  local services
  services=$(cd "$1" && docker compose config --services) || return 1
  printf '%s\n' "$services" | awk '/^vector-[0-9]+$/ {print}' | sort
}

# 统计指定 Vector 服务的容器数量
vector_replica_count() {
  local ids
  ids=$(cd "$1" && docker compose ps -aq "$2") || return 1
  printf '%s\n' "$ids" | awk 'NF {n++} END {print n+0}'
}

pause_house() {
  (cd "$1" && docker compose stop --timeout 60 swanlab-house) || return 1
}

resume_house() {
  (cd "$1" && docker compose start --no-deps swanlab-house) || return 1
}

# 停止所有 Vector 容器
stop_vector_services() {
  local run_dir="$1" services service ids id running project
  services=$(vector_services "$run_dir") || return 1
  [ -n "$services" ] || { log_err "$(swanlab_msg "配置中未找到 Vector 服务" "No Vector services found in the configuration")"; return 1; }
  local -a service_list
  read -r -a service_list <<< "$services"
  (cd "$run_dir" && docker compose stop --timeout 60 "${service_list[@]}") || return 1
  for service in $services; do
    ids=$(cd "$run_dir" && docker compose ps -aq "$service") || return 1
    for id in $ids; do
      running=$(docker inspect --format '{{.State.Running}}' "$id") || return 1
      [ "$running" = "false" ] || { log_err "$(swanlab_msg "${service} 仍在运行，停止失败" "${service} is still running; failed to stop it")"; return 1; }
    done
  done
  # 清理配置中已移除但仍在运行的旧 Vector 容器
  project=$(compose_project_name "$run_dir") || return 1
  ids=$(docker ps -q --filter "label=com.docker.compose.project=${project}") || return 1
  for id in $ids; do
    service=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id") || return 1
    case "$service" in
      vector-[0-9]*) ;;
      *) continue ;;
    esac
    docker stop --time 60 "$id" >/dev/null || return 1
    running=$(docker inspect --format '{{.State.Running}}' "$id") || return 1
    [ "$running" = "false" ] || return 1
  done
}

# 在 Vector 容器内读取本地 HTTP 指标（Debian 镜像自带 Bash）
vector_http_get() {
  local run_dir="$1" service="$2" port="$3" path="$4"
  (cd "$run_dir" && docker compose exec -T "$service" timeout 10 bash -ec '
    exec 3<>/dev/tcp/127.0.0.1/"$1"
    printf "GET %s HTTP/1.0\r\nHost: localhost\r\n\r\n" "$2" >&3
    IFS= read -r -t 5 status <&3
    [[ "$status" == *" 200 "* ]]
    cr=$(printf "\r")
    while IFS= read -r -t 5 header <&3; do [[ "$header" == "$cr" ]] && break; done
    [[ "$header" == "$cr" ]]
    while :; do
      line=
      if IFS= read -r -t 5 line <&3; then
        printf "%s\n" "$line"
      else
        result=$?
        [ -z "$line" ] || printf "%s\n" "$line"
        [ "$result" -eq 1 ] || exit 1
        break
      fi
    done
  ' bash "$port" "$path")
}

vector_downstream_ready() {
  (cd "$1" && docker compose exec -T "$2" timeout 10 bash -ec '
    exec 3<>/dev/tcp/"$CLICKHOUSE_HOST"/"$CLICKHOUSE_PORT"
    printf "GET /ping HTTP/1.0\r\nHost: localhost\r\n\r\n" >&3
    IFS= read -r -t 5 status <&3
    [[ "$status" == *" 200 "* ]]
  ')
}

# 通过各 ClickHouse 写入通道的计数判断缓冲是否已发送完（received - sent - discarded == 0）
vector_buffers_empty() {
  awk '
    /^vector_buffer_max_byte_size\{/ && /buffer_type="disk"/ {
      id=$0; sub(/^.*component_id="/, "", id); sub(/".*$/, "", id)
      if (id ~ /^clickhouse_(scalar|media|histogram|log)$/ && $2+0 > 0) maxed[id]=1
    }
    /^vector_component_(received|sent|discarded)_events_total\{/ {
      id=$0; sub(/^.*component_id="/, "", id); sub(/".*$/, "", id)
      if (id !~ /^clickhouse_(scalar|media|histogram|log)$/) next
      metric=$1; sub(/\{.*$/, "", metric)
      sub(/^vector_component_/, "", metric); sub(/_events_total$/, "", metric)
      if ($2 !~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/) { invalid=1; next }
      if ((id SUBSEP metric) in values) invalid=1
      values[id SUBSEP metric]=$2
    }
    END {
      n = split("clickhouse_scalar clickhouse_media clickhouse_histogram clickhouse_log", ids, " ")
      for (i = 1; i <= n; i++) {
        id=ids[i]
        if (!(id in maxed)) invalid=1
        buffered = values[id SUBSEP "received"] + 0 - (values[id SUBSEP "sent"] + 0) - (values[id SUBSEP "discarded"] + 0)
        if (buffered != 0) invalid=1
      }
      exit invalid ? 1 : 0
    }'
}

# 打印各写入通道的收发计数，便于排查缓冲未清空原因
vector_buffer_report() {
  local run_dir="$1" services service metrics
  services=$(vector_services "$run_dir") || return 1
  for service in $services; do
    metrics=$(vector_http_get "$run_dir" "$service" 9090 /metrics) || { log_warn "$(swanlab_msg "${service}: 无法读取指标" "${service}: unable to read metrics")"; continue; }
    printf '%s\n' "$metrics" | awk -v svc="$service" '
      /^vector_component_(received|sent|discarded)_events_total\{/ {
        id=$0; sub(/^.*component_id="/, "", id); sub(/".*$/, "", id)
        if (id !~ /^clickhouse_(scalar|media|histogram|log)$/) next
        metric=$1; sub(/\{.*$/, "", metric)
        sub(/^vector_component_/, "", metric); sub(/_events_total$/, "", metric)
        values[id SUBSEP metric]=$2+0
      }
      END {
        n = split("clickhouse_scalar clickhouse_media clickhouse_histogram clickhouse_log", ids, " ")
        for (i = 1; i <= n; i++) {
          id=ids[i]
          r=values[id SUBSEP "received"]+0; s=values[id SUBSEP "sent"]+0; d=values[id SUBSEP "discarded"]+0
          printf "  %s %s: received=%d sent=%d discarded=%d backlog=%d\n", svc, id, r, s, d, r-s-d
        }
      }'
  done
}

# 等待所有 Vector 实例缓冲发送完成（连续两次确认无积压）
wait_vector_buffers_drained() {
  local run_dir="$1" timeout="${2:-180}" services service metrics elapsed=0 zeros=0 all_empty
  services=$(vector_services "$run_dir") || return 1
  [ -n "$services" ] || return 1
  while [ "$elapsed" -le "$timeout" ]; do
    all_empty=1
    for service in $services; do
      vector_http_get "$run_dir" "$service" 8686 /ping >/dev/null || {
        log_err "$(swanlab_msg "${service} 无响应，无法确认缓冲是否已发送完成" "${service} is not responding; unable to confirm that the buffer has been fully sent")"; return 1;
      }
      vector_downstream_ready "$run_dir" "$service" || {
        log_err "$(swanlab_msg "${service} 无法连接 ClickHouse，请先检查 ClickHouse 服务状态" "${service} cannot connect to ClickHouse. Check the ClickHouse service status first.")"; return 1;
      }
      metrics=$(vector_http_get "$run_dir" "$service" 9090 /metrics) || return 1
      printf '%s\n' "$metrics" | vector_buffers_empty || all_empty=0
    done
    if [ "$all_empty" -eq 1 ]; then zeros=$((zeros + 1)); else zeros=0; fi
    [ "$zeros" -ge 2 ] && { log_ok "$(swanlab_msg "Vector 缓冲数据已全部发送完成" "All buffered Vector data has been sent")"; return 0; }
    [ "$((elapsed + 35))" -le "$timeout" ] || break
    sleep 35
    elapsed=$((elapsed + 35))
  done
  log_err "$(swanlab_msg "等待 Vector 缓冲发送完成超时；当前配置和缓冲数据均已保留，请检查 ClickHouse 后重试" "Timed out waiting for the Vector buffer to drain. The current configuration and buffered data have been preserved. Check ClickHouse and try again.")"
  return 1
}

# 在本机 ClickHouse 执行 SQL
clickhouse_exec() {
  local run_dir="$1" sql="$2" user pass
  user=$(env_get CLICKHOUSE_USER "$run_dir/.env")
  user="${user:-swanlab}"
  pass=$(env_get CLICKHOUSE_PASSWORD "$run_dir/.env")
  (cd "$run_dir" && docker compose exec -T clickhouse \
    clickhouse-client --user "$user" --password "$pass" --query "$sql" < /dev/null)
}

# 为本机 ClickHouse 已有系统日志表设置 7 天保留期
apply_system_log_ttl() {
  local run_dir="$1" profiles tables table ttl_col total=0 failed=0
  profiles=$(env_get COMPOSE_PROFILES "$run_dir/.env")
  case ",${profiles}," in
    *,clickhouse,*) ;;
    *)
      log_warn "$(swanlab_msg "ClickHouse 为外接实例，跳过系统日志保留期设置（如有需要请手动配置）" "ClickHouse is external; skipping system log retention setup (configure it manually if needed)")"
      return 0
      ;;
  esac

  tables=$(clickhouse_exec "$run_dir" \
    "SELECT name FROM system.tables WHERE database='system' AND endsWith(name, '_log') FORMAT TSV" 2>/dev/null) || {
    log_warn "$(swanlab_msg "无法读取 ClickHouse 系统表，跳过系统日志保留期设置" "Unable to read ClickHouse system tables; skipping system log retention setup")"
    return 0
  }
  [ -n "$tables" ] || { log_ok "$(swanlab_msg "无已有系统日志表，跳过保留期设置" "No existing system log tables; skipping retention setup")"; return 0; }

  while IFS= read -r table; do
    [ -n "$table" ] || continue
    case "$table" in
      opentelemetry_span_log) ttl_col=finish_date ;;
      *) ttl_col=event_date ;;
    esac
    total=$((total + 1))
    if clickhouse_exec "$run_dir" \
      "ALTER TABLE system.${table} MODIFY TTL ${ttl_col} + INTERVAL 7 DAY" >/dev/null 2>&1; then
      clickhouse_exec "$run_dir" \
        "ALTER TABLE system.${table} MODIFY SETTING ttl_only_drop_parts = 1" >/dev/null 2>&1 || true
    else
      failed=$((failed + 1))
      log_warn "$(swanlab_msg "系统日志表 ${table} 设置保留期失败，请手动检查" "Failed to set retention for system log table ${table}. Check it manually.")"
    fi
  done <<< "$tables"

  if [ "$failed" -eq 0 ]; then
    log_ok "$(swanlab_msg "已为 ${total} 张 ClickHouse 系统日志表设置 7 天保留期" "Set a 7-day retention period for ${total} ClickHouse system log tables")"
  else
    log_warn "$(swanlab_msg "系统日志保留期设置完成（共 ${total} 张，${failed} 张失败，请手动检查）" "Finished setting system log retention (${total} tables total, ${failed} failed; check them manually)")"
  fi
}

# 检查 Compose 配置能否正确解析
# 用法: render_check <目录> [提示中显示的配置文件，默认 <目录>/.env]
render_check() {
  local run_dir="$1" source="${2:-${1%/}/.env}"
  (cd "$run_dir" && docker compose config --quiet) \
    || die "$(swanlab_msg "Compose 配置检查失败，请检查 ${source} 与 docker-compose.yaml" "Compose configuration check failed. Check ${source} and docker-compose.yaml.")"
  log_ok "$(swanlab_msg "Compose 配置检查通过" "Compose configuration check passed")"
}

# 获取当前启用的镜像列表
compose_required_images() {
  local run_dir="$1" out
  out=$( (cd "$run_dir" && docker compose config --images 2>/dev/null) )
  if [ -z "$out" ]; then
    out=$( (cd "$run_dir" && docker compose config 2>/dev/null) \
      | awk '/^[[:space:]]+image: /{print $2}' | tr -d '"' )
  fi
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | sort -u
}

# 检查本地镜像是否齐全
verify_local_images() {
  local run_dir="$1" images img missing="" count
  images=$(compose_required_images "$run_dir") || {
    log_err "$(swanlab_msg "无法解析所需镜像列表，请检查 Compose 配置" "Unable to determine the required images. Check the Compose configuration.")"
    return 1
  }
  for img in $images; do
    docker image inspect "$img" >/dev/null 2>&1 || missing="${missing} ${img}"
  done
  if [ -n "$missing" ]; then
    log_err "$(swanlab_msg "本地缺少以下镜像:${missing}" "The following images are missing locally:${missing}")"
    return 1
  fi
  count=$(printf '%s\n' "$images" | wc -l | tr -d ' ')
  log_ok "$(swanlab_msg "本地镜像检查通过（共 ${count} 个）" "Local image check passed (${count} images)")"
  return 0
}

# 拉取镜像；离线模式或拉取失败时检查本地镜像
pull_images() {
  local run_dir="$1" offline="${2:-0}"
  if [ "$offline" -eq 1 ]; then
    log_info "$(swanlab_msg "离线模式：跳过镜像拉取，改为检查本地镜像" "Offline mode: skipping image pull and checking local images")"
    verify_local_images "$run_dir"
    return $?
  fi
  log_info "$(swanlab_msg "正在拉取镜像..." "Pulling images...")"
  if (cd "$run_dir" && docker compose pull); then
    return 0
  fi
  log_warn "$(swanlab_msg "镜像拉取失败（网络不可达或离线环境）" "Image pull failed (network unavailable or offline environment)")"
  log_info "$(swanlab_msg "改为检查本地是否已有全部所需镜像..." "Checking whether all required images are available locally...")"
  verify_local_images "$run_dir"
}

# 获取需要健康检查的服务列表
compose_services_for_profiles() {
  local envfile="$1"
  local profiles
  profiles=$(env_get COMPOSE_PROFILES "$envfile")
  local svcs="gateway swanlab-server swanlab-auth swanlab-house swanlab-cloud swanlab-next"
  case ",$profiles," in *,postgres,*) svcs="$svcs postgres" ;; esac
  case ",$profiles," in *,redis,*) svcs="$svcs redis" ;; esac
  case ",$profiles," in *,clickhouse,*) svcs="$svcs clickhouse" ;; esac
  case ",$profiles," in *,minio,*) svcs="$svcs minio" ;; esac
  echo "$svcs"
}

# 启动服务，失败时重试
# 依赖就绪存在启动竞态（典型：Traefik 通过 docker provider 异步发布 /vector 路由，默认 ~2s 节流），
# 首次 up 可能因依赖容器短暂 unhealthy 而中断，重试即可收敛。
# 用法: compose_up <运行目录> [docker compose up -d 的额外参数...]
compose_up() {
  local run_dir="$1"
  shift
  local attempts="${COMPOSE_UP_ATTEMPTS:-3}" delay="${COMPOSE_UP_RETRY_DELAY:-10}"
  local i=1 rc=0
  while :; do
    rc=0
    (cd "$run_dir" && docker compose up -d "$@") || rc=$?
    [ "$rc" -eq 0 ] && return 0
    if [ "$i" -ge "$attempts" ]; then
      return "$rc"
    fi
    log_warn "$(swanlab_msg "docker compose up 失败（第 ${i}/${attempts} 次，退出码 ${rc}），${delay}s 后重试..." "docker compose up failed (attempt ${i}/${attempts}, exit code ${rc}); retrying in ${delay}s...")"
    sleep "$delay"
    i=$((i + 1))
  done
}

# 等待各服务容器就绪
wait_services_healthy() {
  local run_dir="$1" timeout="${2:-300}"
  local svcs vector_svcs failed svc ids id name status run_state info i
  vector_svcs=$(vector_services "$run_dir") || return 1
  svcs="$vector_svcs $(compose_services_for_profiles "$run_dir/.env")"
  failed=""

  for svc in $svcs; do
    ids=$( (cd "$run_dir" && docker compose ps -aq "$svc") )
    if [ -z "$ids" ]; then
      case "$svc" in
        vector-[0-9]*)
          log_err "$(swanlab_msg "未找到 Vector 服务容器: ${svc}" "Vector service container not found: ${svc}")"
          failed="$failed $svc"
          continue
          ;;
      esac
      log_warn "$(swanlab_msg "服务 ${svc} 未启用或未启动，跳过健康检查" "Service ${svc} is not enabled or not started; skipping health check")"
      continue
    fi
    for id in $ids; do
      name=$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')
      if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then echo -n "🔍 Waiting for ${name} ..."; else echo -n "🔍 等待 ${name} ..."; fi
      status=""
      run_state=""
      i=0
      while [ "$i" -lt "$timeout" ]; do
        info=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null)
        run_state=${info%% *}
        status=${info##* }
        case "$run_state" in
          created|exited|dead|restarting|"") break ;;
        esac
        [ "$status" = "healthy" ] && break
        [ "$status" = "none" ] && break
        sleep 2
        i=$((i + 2))
      done
      case "$run_state" in
        created|exited|dead|restarting)
          printf '%s\n' "$(swanlab_msg " ❌ 未运行（状态: ${run_state}）" " ❌ Not running (state: ${run_state})")"
          failed="$failed $name"
          ;;
        "")
          printf '%s\n' "$(swanlab_msg " ❌ 容器不存在" " ❌ Container does not exist")"
          failed="$failed $name"
          ;;
        *)
          if [ "$status" = "healthy" ]; then
            printf '%s\n' "$(swanlab_msg " ✅ 正常" " ✅ Healthy")"
          elif [ "$status" = "none" ]; then
            printf '%s\n' "$(swanlab_msg " ⏭️  跳过（无健康检查）" " ⏭️  Skipped (no health check)")"
          else
            if [ "$SWANLAB_SCRIPT_LANG" = "en" ]; then
              echo " ❌ Unhealthy (${status:-timed out})"
            else
              echo " ❌ 异常（${status:-超时}）"
            fi
            failed="$failed $name"
          fi
          ;;
      esac
    done
  done

  if [ -n "$failed" ]; then
    log_err "$(swanlab_msg "以下服务未在 ${timeout}s 内就绪:${failed}" "The following services were not ready within ${timeout}s:${failed}")"
    printf '%s\n' "$(swanlab_msg "💡 查看日志: cd ${run_dir} && docker compose logs <service>" "💡 View logs: cd ${run_dir} && docker compose logs <service>")"
    return 1
  fi
  log_ok "$(swanlab_msg "所有服务均已就绪" "All services are ready")"
}

# ---------------- 收尾输出 ----------------

print_access_urls() {
  local port="$1"
  local lan_ip="" wan_ip="" os_type
  printf '%s\n' "$(swanlab_msg "🎉 安装完成！可通过以下地址访问 SwanLab：" "🎉 Installation complete! Access SwanLab at:")"
  echo "   > Local:    http://localhost:${port}"
  echo "               http://127.0.0.1:${port}"
  os_type=$(uname -s)
  if [ "$os_type" = "Linux" ]; then
    lan_ip=$(ip route get 1 2>/dev/null | awk '{print $7; exit}')
    [ -z "$lan_ip" ] && lan_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  elif [ "$os_type" = "Darwin" ]; then
    lan_ip=$(ifconfig 2>/dev/null | grep "inet " | grep -v "127.0.0.1" | awk '{print $2}' | head -n 1)
  fi
  [ -n "$lan_ip" ] && echo "   > Network:  http://${lan_ip}:${port}"
  if command -v curl >/dev/null 2>&1; then
    wan_ip=$(curl -s --max-time 2 ifconfig.me 2>/dev/null)
  fi
  [ -n "$wan_ip" ] && printf '%s\n' "$(swanlab_msg "   > Internet: http://${wan_ip}:${port}（需开放端口/防火墙）" "   > Internet: http://${wan_ip}:${port} (open this port in your firewall)")"
  echo
}
