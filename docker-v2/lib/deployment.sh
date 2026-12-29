#!/bin/bash
# 部署与存量数据识别（由 lib/common.sh 加载）

# 以脚本仓库为锚点解析默认部署位置，避免行为取决于调用者的当前目录。
DEPLOYMENT_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
DEPLOYMENT_REPO_ROOT=$(cd "${DEPLOYMENT_SCRIPT_DIR}/.." && pwd -P)

# 解析运行目录使用的数据根目录。相对路径始终相对于运行目录。
resolve_deployment_data_root() {
  local run_dir="$1" data_path="${2:-./data}"
  [ -n "$data_path" ] || data_path="./data"
  case "$data_path" in
    /*) printf '%s\n' "${data_path%/}" ;;
    *)  printf '%s/%s\n' "${run_dir%/}" "${data_path#./}" ;;
  esac
}

# 只认真实数据库/对象存储文件，避免把预先创建的空目录当成存量数据。
deployment_data_root_has_data() {
  local root="$1" path
  [ -f "${root}/postgres/data/PG_VERSION" ] && return 0
  for path in redis/dump.rdb redis/appendonly.aof redis/appendonlydir; do
    [ -e "${root}/${path}" ] && return 0
  done
  for path in clickhouse minio; do
    [ -d "${root}/${path}" ] || continue
    [ -n "$(find "${root}/${path}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] && return 0
  done
  return 1
}

compose_is_docker_v2() {
  local compose="$1"
  grep -q 'docker-compose.vector.yaml' "$compose" 2>/dev/null && return 0
  grep -Eq '^  gateway:' "$compose" 2>/dev/null \
    && grep -q 'SwanLab Self-Hosted（docker-v2）' "$compose" 2>/dev/null
}

compose_is_legacy_docker() {
  grep -q 'swanlab-fluentbit' "$1" 2>/dev/null
}

# 查找唯一的默认运行目录。
# 搜索范围只包括 docker-v2/swanlab、仓库根目录/swanlab 与旧 Docker 默认目录 docker/swanlab。
# 0 表示唯一匹配，1 表示无匹配，2 表示多个匹配。歧义时列出所有候选并要求调用者显式选择。
discover_deployment_dir() {
  local wanted="${1:-any}" candidate state resolved
  local -a candidates=(
    "${DEPLOYMENT_SCRIPT_DIR}/swanlab"
    "${DEPLOYMENT_REPO_ROOT}/swanlab"
    "${DEPLOYMENT_REPO_ROOT}/docker/swanlab"
  )
  local -a matches=()

  for candidate in "${candidates[@]}"; do
    [ -f "${candidate}/.env" ] && [ -f "${candidate}/docker-compose.yaml" ] || continue
    state=$(detect_deployment_state "$candidate" "$(env_get DATA_PATH "${candidate}/.env")")
    case "$state" in legacy|v2) ;; *) continue ;; esac
    [ "$wanted" = any ] || [ "$state" = "$wanted" ] || continue
    resolved=$(cd "$candidate" && pwd -P) || continue
    matches+=("$resolved")
  done

  case "${#matches[@]}" in
    0) return 1 ;;
    1) printf '%s\n' "${matches[0]}"; return 0 ;;
    *)
      printf '发现多个匹配的运行目录，请显式指定路径：\n' >&2
      printf '  %s\n' "${matches[@]}" >&2
      return 2
      ;;
  esac
}

# 输出 fresh | legacy | v2 | data-only | unknown。
# 存在编排文件时绝不回退成 fresh，防止安装脚本覆盖无法识别的存量部署。
detect_deployment_state() {
  local run_dir="${1%/}" data_path="${2:-./data}" compose data_root
  compose="${run_dir}/docker-compose.yaml"
  if [ -e "$compose" ] || [ -L "$compose" ]; then
    [ -f "$compose" ] || { printf '%s\n' unknown; return 0; }
    if compose_is_legacy_docker "$compose"; then
      printf '%s\n' legacy
    elif compose_is_docker_v2 "$compose"; then
      printf '%s\n' v2
    else
      printf '%s\n' unknown
    fi
    return 0
  fi

  data_root=$(resolve_deployment_data_root "$run_dir" "$data_path")
  if deployment_data_root_has_data "$data_root"; then
    printf '%s\n' data-only
  else
    printf '%s\n' fresh
  fi
}

DATA_PASSWORD_KEYS=(POSTGRES_PASSWORD CLICKHOUSE_PASSWORD MINIO_ROOT_PASSWORD)

validate_legacy_deployment() {
  local dir="$1" env_file="$1/.env" compose="$1/docker-compose.yaml" svc key
  { [ -f "$env_file" ] && [ -f "$compose" ]; } \
    || die "${dir} 不是有效的旧版运行目录（缺少 .env 或 docker-compose.yaml）"

  grep -q 'swanlab-fluentbit' "$compose" \
    || die "未在 ${compose} 中检测到可迁移的 Docker 部署；如果该运行目录已经完成迁移，请使用 upgrade.sh 更新服务"

  for svc in postgres redis clickhouse minio; do
    grep -qE "^  ${svc}:" "$compose" \
      || die "旧版 docker-compose.yaml 缺少 ${svc} 服务，migrate.sh 仅支持数据服务全部本机部署的环境，详见 docker-v2/README.md"
  done

  for key in "${DATA_PASSWORD_KEYS[@]}"; do
    [ -n "$(env_get "$key" "$env_file")" ] || die "旧版 .env 缺少必要密码配置（${key}），无法迁移"
  done
}

validate_target_version() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
    || die "--version 格式应为 X.Y.Z（当前: $1）"
}

# 3.7.0 是 docker-v2 的最低目标版本，源架构仍按 Compose 判断。
legacy_target_version() {
  [[ "$1" =~ ^([0-2]\.[0-9]+|3\.[0-6])\. ]]
}

check_no_cross_arch_override() {
  local file
  for file in "$1"/{docker-compose,compose}.override.{yaml,yml}; do
    if [ -e "$file" ] || [ -L "$file" ]; then
      die "跨架构迁移和回滚不支持覆盖文件：${file}。请先另行备份并移出运行目录，确认当前服务可使用基础配置，再重试。切换后需按目标架构重新配置，脚本不会继承该文件。"
    fi
  done
}

# 快照恢复通过切换本地 data 目录完成，不能替换外部路径或符号链接。
check_snapshot_layout() {
  local dir="$1" path part
  path=$(env_get DATA_PATH "$dir/.env")
  case "${path:-./data}" in
    data|./data) ;;
    *) die "快照仅支持默认 DATA_PATH=./data" ;;
  esac
  [ ! -L "$dir/backups" ] \
    || die "快照不支持链接的备份目录"
  for part in data data/postgres data/postgres/data data/redis data/clickhouse data/minio; do
    [ -d "$dir/$part" ] && [ ! -L "$dir/$part" ] || die "快照目录缺失或为链接: $dir/$part"
  done
  [ -f "$dir/data/postgres/data/PG_VERSION" ] || die "快照缺少 PostgreSQL 数据"
}

# create-buckets 正常退出后不再运行，只等待旧版常驻服务就绪。
start_legacy_services() {
  local dir="$1" container status deadline
  (cd "$dir" && docker compose up -d --pull never) || return 1
  deadline=$((SECONDS + 300))
  for container in swanlab-{postgres,redis,clickhouse,minio,fluentbit,server,house,cloud,next,traefik}; do
    while true; do
      status=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container") || return 1
      case "$status" in
        "running healthy"|"running none") break ;;
        "running starting"|"created "*|"restarting "*) [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 2 ;;
        *) log_err "$container 未就绪: $status"; return 1 ;;
      esac
    done
  done
}

project_containers_within_legacy_compose() {
  local project="$1" compose="$2" ids id svc
  ids=$(docker ps -a --filter "label=com.docker.compose.project=${project}" --format '{{.ID}}' 2>/dev/null) || return 1
  for id in $ids; do
    svc=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id" 2>/dev/null) || return 1
    grep -qE "^  ${svc}:" "$compose" 2>/dev/null || return 1
  done
  return 0
}

check_legacy_migration_runtime() {
  local dir="$1" project="$2" c running
  local containers="swanlab-postgres swanlab-redis swanlab-clickhouse swanlab-minio swanlab-fluentbit swanlab-house swanlab-server"
  for c in $containers; do
    running=$(docker ps --filter "name=^/${c}$" --format '{{.Names}}' 2>/dev/null) || die "无法查询旧版容器 $c"
    [ "$running" = "$c" ] \
      || die "旧版容器 ${c} 未运行。迁移前请确保旧版所有服务正常启动（可在 ${dir} 执行 docker compose up -d 后重试）"
  done

  if foreign_project_container "$dir" "$project"; then
    if project_containers_within_legacy_compose "$project" "$dir/docker-compose.yaml"; then
      log_warn "检测到旧版容器 ${FOREIGN_CONTAINER} 记录的启动目录为 ${FOREIGN_WD}（与当前目录 ${dir} 不同）"
      log_warn "目录可能曾被移动或重命名，已确认为待迁移的旧版部署，继续执行"
    else
      die "检测到其他目录存在同名项目（${project}）的容器: ${FOREIGN_CONTAINER}
       • 容器所在目录: ${FOREIGN_WD}
       • 当前传入目录: ${dir}
    该容器不属于本次迁移的旧版部署。请确认传入目录是否正确，或先在对应目录执行 docker compose down 后重试。"
    fi
  fi
}
