#!/bin/bash
# common.sh — docker-v2 脚本共用函数库
# 由 install.sh / upgrade.sh / migrate.sh / configure.sh / check.sh source，不单独执行
# 兼容 macOS / Linux / Windows（Git Bash、WSL），不使用 Bash 4 特性
# 颜色变量与磁盘阈值常量由 source 本文件的脚本使用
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

# ---------------- 环境检查 ----------------

# 每个实例 4×10GiB 缓冲，另留 10GiB 运行余量（实例数见 VECTOR_REPLICAS）
VECTOR_DISK_PER_INSTANCE_GIB=40
VECTOR_DISK_MIN_FREE_GIB=10

# 推荐磁盘余量（GiB）= 实例数 × 40 + 10
vector_disk_recommended() {
  printf '%s\n' "$(( $1 * VECTOR_DISK_PER_INSTANCE_GIB + VECTOR_DISK_MIN_FREE_GIB ))"
}

# 检查 Docker 是否安装且运行
require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    die "Docker 未安装，请先安装 Docker"
  fi
  if docker info >/dev/null 2>&1; then
    log_ok "Docker daemon 运行中"
    return 0
  fi
  log_warn "Docker daemon 未运行"
  if [ "$(uname -s)" = "Linux" ]; then
    read -r -p "😁 是否现在启动 Docker? (y/n): " START_DOCKER
    if [[ "$START_DOCKER" =~ ^[Yy]$ ]]; then
      systemctl start docker || die "启动 Docker 失败（可能需要 sudo）"
      local i
      for i in 1 2 3 4 5 6 7 8 9 10; do
        systemctl is-active --quiet docker && break
        sleep 1
      done
      if systemctl is-active --quiet docker; then
        log_ok "Docker 已启动"
      else
        die "Docker 启动失败"
      fi
    else
      die "Docker 未运行，操作取消"
    fi
  else
    die "请手动启动 Docker Desktop 后重试"
  fi
}

# 检查 docker compose 版本（>= 2.24）
compose_version_ok() {
  local ver major minor
  ver=$(docker compose version --short 2>/dev/null | sed 's/^v//' | cut -d- -f1)
  [ -n "$ver" ] || return 2
  major=$(echo "$ver" | cut -d. -f1)
  minor=$(echo "$ver" | cut -d. -f2)
  major=${major:-0}
  minor=${minor:-0}
  [ "$major" -gt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -ge 24 ]; }
}

require_compose_v224() {
  local ver
  ver=$(docker compose version --short 2>/dev/null | sed 's/^v//' | cut -d- -f1)
  if ! compose_version_ok; then
    die "需要 docker compose >= v2.24（当前 ${ver:-不可用}）"
  fi
  log_ok "docker compose 版本满足要求（${ver} >= 2.24）"
}

# 探测 docker socket 路径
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
    log_warn "未在 ${DOCKER_SOCKET_PATH} 找到 docker socket，gateway 可能无法访问 Docker 事件"
  else
    log_ok "使用 Docker socket: ${DOCKER_SOCKET_PATH}"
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

# 检查项目名占用情况，避免端口冲突与容器管理冲突
require_project_name_free() {
  if foreign_project_container "$1"; then
    log_err "检测到 compose 项目 swanlab 已部署于其他目录：容器 ${FOREIGN_CONTAINER}（working_dir ${FOREIGN_WD}）"
    log_err "项目名固定为 swanlab，并存安装会造成端口冲突与容器管理冲突。"
    log_err "存量部署请使用 migrate.sh 迁移（./migrate.sh <旧目录>）；或在旧目录执行 docker compose down 后重试。"
    exit 1
  fi
  return 0
}

# ---------------- .env 解析与配置校验 ----------------

# 读取环境变量值，重复键以最后一条为准
env_get() {
  [ -f "$2" ] || return 0
  grep -E "^${1}=" "$2" 2>/dev/null | tail -1 | cut -d= -f2-
}

# 环境变量校验：检查配置项完整性与数据源模式一致性
# S3 桶名：3-63 位，小写字母/数字/./-，首尾为字母或数字，不能含连续点
is_valid_s3_bucket() {
  local name="$1"
  [[ "$name" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] && [[ "$name" != *".."* ]]
}

validate_s3_bucket() {
  local name="$1" label="${2:-S3 桶名}"
  is_valid_s3_bucket "$name" \
    || die "${label}不合法: ${name}（3-63 位，仅小写字母/数字/./-，首尾为字母或数字，不能含连续点）"
}

# profile 列表（逗号分隔）是否包含指定项
profile_enabled() {
  local list="$1" name="$2"
  case ",${list}," in *",${name},"*) return 0 ;; esac
  return 1
}

validate_env() {
  local envfile="$1"
  [ -f "$envfile" ] || die ".env 不存在: ${envfile}"

  local profiles
  profiles=$(env_get COMPOSE_PROFILES "$envfile")

  local errors=0 v

  # 检查版本号是否配置
  [ -z "$(env_get SWANLAB_VERSION "$envfile")" ] && { log_err "SWANLAB_VERSION 不能为空（镜像 tag 依赖此值；对照 .env.example 补写）"; errors=$((errors + 1)); }

  # Vector 实例数：>=1 的整数（缺省 1，兼容旧 .env）
  v=$(env_get VECTOR_REPLICAS "$envfile")
  if [ -n "$v" ]; then
    case "$v" in
      *[!0-9]*) log_err "VECTOR_REPLICAS 必须为整数（当前: '${v}'）"; errors=$((errors + 1)) ;;
      *) [ "$v" -ge 1 ] || { log_err "VECTOR_REPLICAS 至少为 1（当前: ${v}）"; errors=$((errors + 1)); } ;;
    esac
  fi

  v=$(env_get DATABASE_URL "$envfile")
  if profile_enabled "$profiles" postgres; then
    [ -n "$v" ] && log_warn "postgres 为本机部署，但 DATABASE_URL 已填写（将连外部实例，本机容器空转）"
    [ -z "$(env_get POSTGRES_PASSWORD "$envfile")" ] && { log_err "本机 postgres 需要 POSTGRES_PASSWORD"; errors=$((errors + 1)); }
  else
    [ -z "$v" ] && { log_err "外接 postgres：DATABASE_URL 不能为空（或把 postgres 加回 COMPOSE_PROFILES）"; errors=$((errors + 1)); }
  fi

  v=$(env_get REDIS_URL "$envfile")
  if profile_enabled "$profiles" redis; then
    [ -n "$v" ] && log_warn "redis 为本机部署，但 REDIS_URL 已填写（将连外部实例，本机容器空转）"
  else
    [ -z "$v" ] && { log_err "外接 redis：REDIS_URL 不能为空（或把 redis 加回 COMPOSE_PROFILES）"; errors=$((errors + 1)); }
  fi

  v=$(env_get CLICKHOUSE_HOST "$envfile")
  if profile_enabled "$profiles" clickhouse; then
    [ -n "$v" ] && log_warn "clickhouse 为本机部署，但 CLICKHOUSE_HOST 已填写（house/vector 将连外部实例）"
    [ -z "$(env_get CLICKHOUSE_PASSWORD "$envfile")" ] && { log_err "本机 clickhouse 需要 CLICKHOUSE_PASSWORD"; errors=$((errors + 1)); }
  else
    if [ -z "$v" ]; then
      log_err "外接 clickhouse：CLICKHOUSE_HOST 不能为空（或把 clickhouse 加回 COMPOSE_PROFILES）"
      errors=$((errors + 1))
    fi
    [ -z "$(env_get CLICKHOUSE_PASSWORD "$envfile")" ] && { log_err "外接 clickhouse：CLICKHOUSE_PASSWORD 不能为空"; errors=$((errors + 1)); }
    [ -z "$(env_get CLICKHOUSE_USER "$envfile")" ] && { log_err "外接 clickhouse：CLICKHOUSE_USER 不能为空"; errors=$((errors + 1)); }
  fi

  local sst missing
  sst=$(env_get SS_STORAGE_TYPE "$envfile")
  case "$sst" in
    local)
      profile_enabled "$profiles" minio || { log_err "SS_STORAGE_TYPE=local 需要 minio 在 COMPOSE_PROFILES 中"; errors=$((errors + 1)); }
      [ -z "$(env_get MINIO_ROOT_PASSWORD "$envfile")" ] && { log_err "本机 minio 需要 MINIO_ROOT_PASSWORD"; errors=$((errors + 1)); }
      ;;
    remote)
      profile_enabled "$profiles" minio && { log_err "SS_STORAGE_TYPE=remote 时不应保留 minio profile（请从 COMPOSE_PROFILES 移除）"; errors=$((errors + 1)); }
      # 校验外接 S3 必需参数
      missing=""
      [ -z "$(env_get S3_PUBLIC_ENDPOINT "$envfile")" ] && missing="${missing} S3_PUBLIC_ENDPOINT"
      [ -z "$(env_get S3_PRIVATE_ENDPOINT "$envfile")" ] && missing="${missing} S3_PRIVATE_ENDPOINT"
      [ -z "$(env_get S3_PUBLIC_REGION "$envfile")" ] && missing="${missing} S3_PUBLIC_REGION"
      [ -z "$(env_get S3_PRIVATE_REGION "$envfile")" ] && missing="${missing} S3_PRIVATE_REGION"
      [ -z "$(env_get S3_PUBLIC_DOMAIN "$envfile")" ] && missing="${missing} S3_PUBLIC_DOMAIN"
      [ -z "$(env_get S3_ACCESS_KEY "$envfile")" ] && missing="${missing} S3_ACCESS_KEY"
      [ -z "$(env_get S3_SECRET_KEY "$envfile")" ] && missing="${missing} S3_SECRET_KEY"
      [ -n "$missing" ] && { log_err "SS_STORAGE_TYPE=remote 缺少必要变量:${missing}（桶需预先创建）"; errors=$((errors + 1)); }
      local b
      for b in "$(env_get S3_PUBLIC_BUCKET "$envfile")" "$(env_get S3_PRIVATE_BUCKET "$envfile")"; do
        is_valid_s3_bucket "$b" || { log_err "S3 桶名不合法: ${b:-<空>}"; errors=$((errors + 1)); }
      done
      # 校验外接 S3 端口配置
      if [ "$(env_get S3_PUBLIC_PORT "$envfile")" = "9000" ] && [ "$(env_get S3_PUBLIC_USE_SSL "$envfile")" = "false" ]; then
        log_warn "外接 S3 端口 9000 且未启用 SSL，请确认与外部存储实际配置一致"
      fi
      # 校验外接 S3 寻址模式配置
      if [ "$(env_get S3_PUBLIC_PATH_STYLE "$envfile")" = "true" ] && [ "$(env_get S3_PRIVATE_PATH_STYLE "$envfile")" = "true" ]; then
        log_warn "外接 S3 配置为 path-style 模式，请确认与外部存储实际配置一致"
      fi
      ;;
    *)
      log_err "SS_STORAGE_TYPE 必须为 local 或 remote（当前: '${sst}'）"
      errors=$((errors + 1))
      ;;
  esac

  [ "$errors" -eq 0 ] || return 1
  log_ok "配置校验通过（COMPOSE_PROFILES=${profiles:-<空>} / SS_STORAGE_TYPE=${sst}）"
}

# 更新或追加环境变量，写入时保留原文件权限
env_set() {
  local key="$1" value="$2" file="$3" tmp
  [ -f "$file" ] || die ".env 不存在: ${file}"
  tmp=$(mktemp "${file}.tmp.XXXXXX") || die "mktemp 失败"
  grep -vE "^${key}=" "$file" > "$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  cat "$tmp" > "$file" || { rm -f "$tmp"; die "写入 ${file} 失败"; }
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
# check_disk_space <路径> <最小GiB> <模式: strict|confirm|warn>
check_disk_space() {
  local path="$1" min_gib="$2" mode="${3:-warn}" p avail_kb avail_gib
  p="$path"
  while [ ! -d "$p" ] && [ "$p" != "/" ]; do p=$(dirname "$p"); done
  # -P：POSIX 单行输出
  avail_kb=$(df -kP "$p" 2>/dev/null | awk 'NR==2{print $4}')
  if [ -z "$avail_kb" ]; then
    log_warn "无法检测磁盘剩余空间（df 无输出），跳过检查"
    return 0
  fi
  avail_gib=$((avail_kb / 1024 / 1024))
  if [ "$avail_gib" -ge "$min_gib" ]; then
    log_ok "磁盘剩余空间: ${avail_gib}GiB（要求 ≥ ${min_gib}GiB）"
    return 0
  fi
  local reason="Vector 缓冲每个实例 40GiB（实例数见 VECTOR_REPLICAS），另需预留运行空间和数据服务增长空间"
  case "$mode" in
    strict)
      die "磁盘剩余空间 ${avail_gib}GiB < ${min_gib}GiB：${reason}——请更换数据路径或清理磁盘后重试"
      ;;
    confirm)
      log_warn "磁盘剩余空间 ${avail_gib}GiB < ${min_gib}GiB（${reason}）"
      if [ -t 0 ]; then
        read -r -p "   仍要继续? (y/N): " ANS_DISK
        [[ "$ANS_DISK" =~ ^[Yy]$ ]] || die "已取消（可指定其他数据路径后重试）"
      else
        log_warn "非交互环境，继续执行"
      fi
      ;;
    warn)
      log_warn "磁盘剩余空间 ${avail_gib}GiB < ${min_gib}GiB（${reason}）"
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
  case "$n" in *[!0-9]*) die "VECTOR_REPLICAS 必须为正整数（当前: '${n}'）" ;; esac
  [ "$n" -ge 1 ] || die "VECTOR_REPLICAS 至少为 1（当前: ${n}）"
  printf '%s\n' "$n"
}

# 按实例数渲染 Vector 服务到 <out_file>（含 house 的 depends_on）
# 用法: render_vector_compose <out_file> <tpl_file> <实例数>
render_vector_compose() {
  local out="$1" tpl="$2" n="${3:-}" i tmp
  [ -f "$tpl" ] || die "缺少 Vector compose 模板: ${tpl}"
  grep -q '^@@VECTOR_SERVICES@@$' "$tpl" || die "Vector compose 模板缺少 @@VECTOR_SERVICES@@ 占位符: ${tpl}"
  case "$n" in ''|*[!0-9]*) die "VECTOR_REPLICAS 必须为正整数（当前: '${n}'）" ;; esac
  [ "$n" -ge 1 ] || die "VECTOR_REPLICAS 至少为 1（当前: ${n}）"
  tmp=$(mktemp "${out}.XXXXXX") || die "mktemp 失败"
  {
    printf '# 由 install.sh / upgrade.sh / configure.sh 按 .env 的 VECTOR_REPLICAS 生成，请勿直接修改\n'
    # 模板头部（到占位符为止）
    awk '/^@@VECTOR_SERVICES@@$/ { exit } { print }' "$tpl"
    for ((i = 1; i <= n; i++)); do
      printf '\n  vector-%s:\n    <<: *vector\n    volumes:\n' "$i"
      printf '      - ./config/vector/vector.yaml:/etc/vector/vector.yaml:ro\n'
      printf '      - ./config/vector/render.sh:/etc/vector/render.sh:ro\n'
      # shellcheck disable=SC2016  # 单引号内是交给 compose 的插值字面量
      printf '      - ${DATA_PATH:-./data}/vector-%s:/var/lib/vector\n' "$i"
    done
    # House 等全部实例健康后再接流量
    printf '\n  swanlab-house:\n    depends_on:\n'
    for ((i = 1; i <= n; i++)); do
      printf '      vector-%s:\n        condition: service_healthy\n' "$i"
    done
  } > "$tmp" || { rm -f "$tmp"; die "写入 ${out} 失败"; }
  mv "$tmp" "$out" || { rm -f "$tmp"; die "覆盖 ${out} 失败"; }
}

# 按运行目录 .env 的 VECTOR_REPLICAS 重新渲染
render_vector_services() {
  local run_dir="$1" tpl="$2" n
  n=$(vector_replicas "${run_dir}/.env") || return 1
  render_vector_compose "${run_dir}/docker-compose.vector.yaml" "$tpl" "$n"
}

# 识别当前配置中的 Vector 服务（vector-N）
vector_services() {
  local services
  services=$(cd "$1" && docker compose config --services) || return 1
  printf '%s\n' "$services" | awk '/^vector-[0-9]+$/ {print}' | sort
}

# 分别检查每个 service，避免总数掩盖实例缺失或误扩容。
vector_replica_count() {
  local ids
  ids=$(cd "$1" && docker compose ps -aq "$2") || return 1
  printf '%s\n' "$ids" | awk 'NF {n++} END {print n+0}'
}

pause_house() {
  (cd "$1" && docker compose stop --timeout 60 swanlab-house) || return 1
}

resume_house() {
  # --no-deps：只恢复 House，不连带启动其他已停止的服务
  (cd "$1" && docker compose start --no-deps swanlab-house) || return 1
}

# 按当前配置停止 Vector 容器
stop_vector_services() {
  local run_dir="$1" services service ids id running project
  services=$(vector_services "$run_dir") || return 1
  [ -n "$services" ] || { log_err "配置中未找到 Vector 服务"; return 1; }
  local -a service_list
  read -r -a service_list <<< "$services"
  (cd "$run_dir" && docker compose stop --timeout 60 "${service_list[@]}") || return 1
  for service in $services; do
    ids=$(cd "$run_dir" && docker compose ps -aq "$service") || return 1
    for id in $ids; do
      running=$(docker inspect --format '{{.State.Running}}' "$id") || return 1
      [ "$running" = "false" ] || { log_err "${service} 仍在运行，不能切换缓冲目录的写入进程"; return 1; }
    done
  done
  # 一并停止配置中已移除、但仍在运行的 Vector 容器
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

# Vector 0.61 的 disk buffer 不再暴露 buffer_size_* 指标，改用 sink 组件计数判断积压：
# received - sent - discarded = 0 即缓冲为空；首次写入前 sent/discarded 可能不存在，按 0 处理。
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

# 打印各 sink 的收发计数，用于排查排空失败
vector_buffer_report() {
  local run_dir="$1" services service metrics
  services=$(vector_services "$run_dir") || return 1
  for service in $services; do
    metrics=$(vector_http_get "$run_dir" "$service" 9090 /metrics) || { log_warn "${service}: 无法读取指标"; continue; }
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

# 内部指标每 30s 采样一次；两次零积压之间留出完整采样周期。
wait_vector_buffers_drained() {
  local run_dir="$1" timeout="${2:-180}" services service metrics elapsed=0 zeros=0 all_empty
  services=$(vector_services "$run_dir") || return 1
  [ -n "$services" ] || return 1
  while [ "$elapsed" -le "$timeout" ]; do
    all_empty=1
    for service in $services; do
      vector_http_get "$run_dir" "$service" 8686 /ping >/dev/null || {
        log_err "${service} 无法响应，不能确认缓冲已排空"; return 1;
      }
      vector_downstream_ready "$run_dir" "$service" || {
        log_err "${service} 无法访问 ClickHouse，回滚前请先恢复下游"; return 1;
      }
      metrics=$(vector_http_get "$run_dir" "$service" 9090 /metrics) || return 1
      printf '%s\n' "$metrics" | vector_buffers_empty || all_empty=0
    done
    if [ "$all_empty" -eq 1 ]; then zeros=$((zeros + 1)); else zeros=0; fi
    [ "$zeros" -ge 2 ] && { log_ok "Vector 缓冲已连续两次确认为空"; return 0; }
    [ "$((elapsed + 35))" -le "$timeout" ] || break
    sleep 35
    elapsed=$((elapsed + 35))
  done
  log_err "Vector 缓冲尚未排空；配置和缓冲数据均已保留，恢复下游后重试"
  return 1
}

# 在本机 ClickHouse 执行 SQL（外接实例不操作）
clickhouse_exec() {
  local run_dir="$1" sql="$2" user pass
  user=$(env_get CLICKHOUSE_USER "$run_dir/.env")
  # 本机模式 .env 留空，clickhouse 服务固定以 swanlab 运行
  user="${user:-swanlab}"
  pass=$(env_get CLICKHOUSE_PASSWORD "$run_dir/.env")
  # </dev/null：避免 exec 吞掉调用方循环的 stdin（如批量设置 TTL 时）
  (cd "$run_dir" && docker compose exec -T clickhouse \
    clickhouse-client --user "$user" --password "$pass" --query "$sql" < /dev/null)
}

# 系统日志表统一 7 天 TTL，按分区异步回收，不重写历史数据。
apply_system_log_ttl() {
  local run_dir="$1" profiles tables table ttl_col total=0 failed=0
  profiles=$(env_get COMPOSE_PROFILES "$run_dir/.env")
  case ",${profiles}," in
    *,clickhouse,*) ;;
    *)
      log_warn "ClickHouse 为外接部署，跳过系统日志 TTL 设置；如有需要请在外部实例手动设置 7 天 TTL"
      return 0
      ;;
  esac

  tables=$(clickhouse_exec "$run_dir" \
    "SELECT name FROM system.tables WHERE database='system' AND endsWith(name, '_log') FORMAT TSV" 2>/dev/null) || {
    log_warn "无法读取 ClickHouse 系统表，跳过系统日志 TTL 设置"
    return 0
  }
  [ -n "$tables" ] || { log_ok "无存量系统日志表，跳过 TTL 设置"; return 0; }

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
      log_warn "系统日志表 ${table} 设置 TTL 失败，请手动检查"
    fi
  done <<< "$tables"

  if [ "$failed" -eq 0 ]; then
    log_ok "存量系统日志表已设置 7 天 TTL（${total} 张，按分区回收）"
  else
    log_warn "系统日志 TTL 设置完成 ${total} 张，其中 ${failed} 张失败，请手动检查"
  fi
}

# 检查 compose 配置渲染
render_check() {
  local run_dir="$1"
  (cd "$run_dir" && docker compose config --quiet) \
    || die "docker compose 渲染失败，请检查 ${run_dir}/.env 与 docker-compose.yaml"
  log_ok "compose 渲染通过"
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

# 检查本地镜像完整性
verify_local_images() {
  local run_dir="$1" images img missing="" count
  images=$(compose_required_images "$run_dir") || {
    log_err "无法解析 compose 所需镜像清单（docker compose config 失败？）"
    return 1
  }
  for img in $images; do
    docker image inspect "$img" >/dev/null 2>&1 || missing="${missing} ${img}"
  done
  if [ -n "$missing" ]; then
    log_err "本地缺少以下镜像:${missing}"
    return 1
  fi
  count=$(printf '%s\n' "$images" | wc -l | tr -d ' ')
  log_ok "所需镜像均已存在于本地（${count} 个）"
  return 0
}

# 拉取镜像，pull 失败或离线模式下校验本地镜像
pull_images() {
  local run_dir="$1" offline="${2:-0}"
  if [ "$offline" -eq 1 ]; then
    log_info "离线模式：跳过 docker compose pull，校验本地镜像"
    verify_local_images "$run_dir"
    return $?
  fi
  log_info "拉取镜像（docker compose pull）..."
  if (cd "$run_dir" && docker compose pull); then
    return 0
  fi
  log_warn "docker compose pull 失败（离线/内网或 Registry 不可达）"
  log_info "降级：校验 compose 所需镜像是否已在本地..."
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

# 检查并等待各服务容器就绪与健康状态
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
          log_err "Vector 服务 ${svc} 没有容器"
          failed="$failed $svc"
          continue
          ;;
      esac
      log_warn "服务 ${svc} 没有容器（profile 未激活或未启动），跳过健康等待"
      continue
    fi
    for id in $ids; do
      name=$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')
      echo -n "🔍 等待 ${name} ..."
      status=""
      run_state=""
      i=0
      while [ "$i" -lt "$timeout" ]; do
        # 一次读取运行状态与健康状态
        info=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null)
        run_state=${info%% *}
        status=${info##* }
        case "$run_state" in
          # 容器未启动(created) / 已退出 / 崩溃重启 / 已被移除：退出等待
          created|exited|dead|restarting|"") break ;;
        esac
        [ "$status" = "healthy" ] && break
        [ "$status" = "none" ] && break
        sleep 2
        i=$((i + 2))
      done
      case "$run_state" in
        created|exited|dead|restarting)
          echo " ❌ 容器未运行（State.Status=${run_state}，未启动/启动失败或崩溃重启）"
          failed="$failed $name"
          ;;
        "")
          echo " ❌ 容器不存在（inspect 失败，可能已被重建/移除）"
          failed="$failed $name"
          ;;
        *)
          if [ "$status" = "healthy" ]; then
            echo " ✅ healthy"
          elif [ "$status" = "none" ]; then
            echo " ⏭️  无健康检查，跳过"
          else
            echo " ❌ ${status:-timeout}"
            failed="$failed $name"
          fi
          ;;
      esac
    done
  done

  if [ -n "$failed" ]; then
    log_err "以下容器未在 ${timeout}s 内变为健康:${failed}"
    echo "💡 查看日志: cd ${run_dir} && docker compose logs <service>"
    return 1
  fi
  log_ok "服务健康检查通过"
}

# ---------------- 收尾输出 ----------------

print_access_urls() {
  local port="$1"
  local lan_ip="" wan_ip="" os_type
  echo "🎉 安装完成！可通过以下地址访问 SwanLab："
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
  [ -n "$wan_ip" ] && echo "   > Internet: http://${wan_ip}:${port}（需开放端口/防火墙）"
  echo
}
