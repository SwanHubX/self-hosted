#!/bin/bash
# SwanLab Self-Hosted 迁移执行器（旧版 docker → docker-v2）
#
# v1 → v2 存量迁移的显式入口：
#   ./migrate.sh [旧 swanlab 运行目录] [--offline|-o] [--yes|-y]
# 示例：
#   ./migrate.sh /opt/swanlab                       # 原地迁移
#   ./migrate.sh /opt/swanlab -o -y                  # 离线镜像且明确确认执行
#
# 流程：
#   校验旧部署 → 预拉镜像 → 备份配置 → 准备 Redis AOF → 停止写入并等待落盘 → 下线旧容器 → 应用已校验的配置 → 启动并校验
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/transition.sh"

# 项目名固定为 swanlab（原地迁移依赖同名网络）
PROJECT_NAME="swanlab"
LEGACY_DIR=""
OFFLINE=0
ASSUME_YES=0
CHECK_ONLY=0
TARGET_VERSION=""

usage() {
  cat <<'EOF'
用法: ./migrate.sh [运行目录] [--offline|-o] [--yes|-y]

  [运行目录]              可选：未传入时自动查找，交互终端找不到时提示输入
  --check                仅校验最终配置，不拉取镜像或停止服务
  --version X.Y.Z        迁移目标版本（至少 3.7.0）
  -o, --offline          离线模式：跳过拉取，仅检查本地镜像
  -y, --yes              跳过交互确认

示例:
  ./migrate.sh /opt/swanlab
  ./migrate.sh /opt/swanlab -o -y
EOF
}

# ---------------- 参数解析 ----------------
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --version) [ -n "${2:-}" ] || die "--version 需要版本号"; TARGET_VERSION="$2"; shift 2 ;;
    --to)
      die "不支持 --to。升级必须在原运行目录中执行，避免回滚时丢失数据" ;;
    --offline|-o) OFFLINE=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --fast)
      log_err "不再支持 --fast 选项，迁移会自动等待数据写入完成后再切换"
      usage; exit 1 ;;
    -*)
      log_err "未知选项: $1"; usage; exit 1 ;;
    *)
      if [ -n "$LEGACY_DIR" ]; then
        log_err "多余的位置参数: $1"; usage; exit 1
      fi
      LEGACY_DIR="$1"; shift ;;
  esac
done

if [ -z "$LEGACY_DIR" ]; then
  if LEGACY_DIR=$(discover_deployment_dir legacy); then
    log_info "已找到待迁移运行目录: ${LEGACY_DIR}"
  else
    discovery_status=$?
    [ "$discovery_status" -ne 2 ] || die "自动发现到多个旧版运行目录，请通过位置参数明确指定其中一个"
    if [ -t 0 ]; then
      read -r -p "未自动找到运行目录，请输入旧部署运行目录: " LEGACY_DIR
    fi
    [ -n "$LEGACY_DIR" ] || { log_err "未找到可迁移的运行目录。请在交互终端输入路径，或以参数传入运行目录"; usage; exit 1; }
  fi
fi

echo "${bold}===== SwanLab Self-Hosted 旧版迁移（docker → docker-v2）=====${reset}"

if [ "$CHECK_ONLY" = 1 ]; then
  docker info >/dev/null 2>&1 || die "无法连接 Docker"
else
  require_docker
fi
require_compose_v5
resolve_docker_socket_path
SOCKET_PATH="${DOCKER_SOCKET_PATH}"

# 交互确认
confirm_or_die() {
  local prompt="$1"
  if [ "$ASSUME_YES" -eq 1 ]; then return 0; fi
  if [ ! -t 0 ]; then
    die "迁移必须在交互终端中人工确认"
  fi
  read -r -p "${prompt} (y/N): " ANS_MIGRATE
  [[ "$ANS_MIGRATE" =~ ^[Yy]$ ]] || die "已取消"
}

# ---------------- 检查旧版目录 ----------------
LEGACY_COMPOSE="${LEGACY_DIR}/docker-compose.yaml"
LEGACY_ENV="${LEGACY_DIR}/.env"
validate_legacy_deployment "$LEGACY_DIR"
check_no_cross_arch_override "$LEGACY_DIR"
LEGACY_ABS=$(cd "$LEGACY_DIR" && pwd -P)

# 读取旧版凭据与配置
PG_PASS=$(env_get POSTGRES_PASSWORD "$LEGACY_ENV")
CH_PASS=$(env_get CLICKHOUSE_PASSWORD "$LEGACY_ENV")
MINIO_PASS=$(env_get MINIO_ROOT_PASSWORD "$LEGACY_ENV")
DATA_PATH_V=$(env_get DATA_PATH "$LEGACY_ENV"); [ -z "$DATA_PATH_V" ] && DATA_PATH_V="./data"
DATA_PATH_V="${DATA_PATH_V%/}"
EXPOSE_PORT_V=$(env_get EXPOSE_PORT "$LEGACY_ENV"); [ -z "$EXPOSE_PORT_V" ] && EXPOSE_PORT_V="8000"

# 读取版本号
LEGACY_VERSION=$(grep -oE 'swanlab-server:v[0-9]+\.[0-9]+\.[0-9]+' "$LEGACY_COMPOSE" | head -1 | sed 's/.*:v//')
[ -n "$TARGET_VERSION" ] || TARGET_VERSION=$(env_get SWANLAB_VERSION "${SCRIPT_DIR}/.env.example")
[ -n "$TARGET_VERSION" ] || die "模板 .env.example 缺少 SWANLAB_VERSION"

validate_target_version "$TARGET_VERSION"
if legacy_target_version "$TARGET_VERSION"; then die "迁移目标版本不能低于 3.7.0"; fi

check_legacy_migration_runtime "$LEGACY_ABS" "$PROJECT_NAME"

# ---------------- 磁盘空间检查 ----------------
case "$DATA_PATH_V" in
  /*) DISK_CHECK_PATH="$DATA_PATH_V" ;;
  *)  DISK_CHECK_PATH="${LEGACY_ABS}/${DATA_PATH_V}" ;;
esac

set -e
stage_transition
# ---------------- 生成新配置文件 ----------------
log_info "正在生成 docker-v2 配置文件到 ${STAGE} ..."
cp -f "${SCRIPT_DIR}/docker-compose.yaml" "${STAGE}/" || die "复制 docker-compose.yaml 失败"
cp -R "${SCRIPT_DIR}/config" "${STAGE}/config" || die "复制 config 目录失败"

# 基于 .env.example 合并旧版 .env 中的非空配置
LEGACY_ENV_SRC="$LEGACY_ENV"
ENV_FILE="${STAGE}/.env"
cp "${SCRIPT_DIR}/.env.example" "$ENV_FILE" || die "生成 ${ENV_FILE} 失败"
chmod 600 "$ENV_FILE"

merged=0
while IFS='=' read -r key val || [ -n "$key" ]; do
  key="${key//[[:space:]]/}"
  val="${val%$'\r'}"
  case "$key" in ''|'#'*) continue ;; esac
  case "$key" in *[!A-Za-z0-9_]*) log_warn "旧 .env 键名非法，已跳过: ${key}"; continue ;; esac
  [ -n "$val" ] || continue
  env_set "$key" "$val" "$ENV_FILE"
  merged=$((merged + 1))
done < "$LEGACY_ENV_SRC"
log_ok "已继承旧版 .env 中的 ${merged} 项配置"

# 写入新版参数与原有凭据
env_set COMPOSE_PROJECT_NAME    "$PROJECT_NAME"        "$ENV_FILE"
env_set SWANLAB_VERSION         "$TARGET_VERSION"      "$ENV_FILE"
env_set DOCKER_SOCKET_PATH      "$SOCKET_PATH"         "$ENV_FILE"
env_set EXPOSE_PORT             "$EXPOSE_PORT_V"       "$ENV_FILE"
env_set DATA_PATH               "$DATA_PATH_V"         "$ENV_FILE"
env_set POSTGRES_PASSWORD       "$PG_PASS"             "$ENV_FILE"
env_set CLICKHOUSE_PASSWORD     "$CH_PASS"             "$ENV_FILE"
env_set MINIO_ROOT_PASSWORD     "$MINIO_PASS"          "$ENV_FILE"
log_ok "已生成配置文件 ${ENV_FILE}（沿用原有凭据、端口与数据目录）"
render_vector_compose "${STAGE}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$(vector_replicas "$ENV_FILE")" \
  || die "生成 Vector 配置失败"

replicas=$(vector_replicas "$ENV_FILE")
disk_mode=confirm
if [ "$CHECK_ONLY" = 1 ]; then disk_mode=warn; fi
check_disk_space "$DISK_CHECK_PATH" "$(vector_disk_recommended "$replicas" "$ENV_FILE")" "$disk_mode" "$(vector_disk_per_instance_gib "$ENV_FILE")"
# 停服前也校验恢复路径。若新版已启动，保留新数据服务并恢复旧版业务。
mkdir "$STAGE/recovery"
prepare_legacy_app "$STAGE" "$LEGACY_ABS" "$STAGE/recovery"
if [ -f "$LEGACY_ABS/fluent-bit.conf" ]; then cp "$LEGACY_ABS/fluent-bit.conf" "$STAGE/recovery/"; fi
render_check "$STAGE/recovery"
preflight_transition "$STAGE" v2
if [ "$CHECK_ONLY" -eq 1 ]; then
  log_ok "迁移前检查完成，未修改部署"
  exit 0
fi
log_info "将原地升级到 docker-v2 v$TARGET_VERSION，数据目录为 ${DATA_PATH_V}，服务会短暂中断"
confirm_or_die "确认开始迁移?"
backup_transition "$LEGACY_ABS" migrate
{
  echo "date=$(date '+%Y-%m-%dT%H:%M:%S%z')"
  echo "from=docker(fluent-bit) v${LEGACY_VERSION:-unknown}"
  echo "to=docker-v2 v${TARGET_VERSION}"
  echo "dir=${LEGACY_ABS}"
  echo "hostname=$(hostname 2>/dev/null)"
} > "$BACKUP_DIR/metadata.txt"
cp "$LEGACY_COMPOSE" "${LEGACY_ABS}/docker-compose.legacy.yaml.bak"
cp "$LEGACY_ENV" "${LEGACY_ABS}/.env.legacy.bak"
cp -R "$STAGE/recovery" "$BACKUP_DIR/recovery"

# 新版默认开启 Redis AOF，若旧版未开启则先在线开启并等待持久化完成，避免重启后空库启动
legacy_redis_cli() {
  docker compose --project-directory "$LEGACY_ABS" exec -T redis redis-cli --raw "$@" 2>/dev/null
}

prepare_legacy_redis_aof() {
  local current info deadline
  local aof_enabled rewriting scheduled rewrite_status write_status

  LEGACY_REDIS_DBSIZE=$(legacy_redis_cli DBSIZE | tr -d '\r')
  case "$LEGACY_REDIS_DBSIZE" in
    ''|*[!0-9]*)
      log_err "无法读取旧版 Redis 键数量"
      return 1
      ;;
  esac
  current=$(legacy_redis_cli CONFIG GET appendonly | tr -d '\r' | tail -1)
  case "$current" in
    yes)
      log_ok "旧版 Redis 已开启 AOF（当前键数: ${LEGACY_REDIS_DBSIZE}）"
      ;;
    no)
      log_warn "旧版 Redis 未开启 AOF（当前键数: ${LEGACY_REDIS_DBSIZE}），正在迁移前自动开启..."
      legacy_redis_cli CONFIG SET appendonly yes >/dev/null || {
        log_err "开启 Redis AOF 失败"
        return 1
      }
      ;;
    *)
      log_err "无法获取旧版 Redis AOF 状态"
      return 1
      ;;
  esac

  log_info "正在等待 Redis AOF 初始化完成（最长 600s）..."
  deadline=$((SECONDS + 600))
  while [ "$SECONDS" -lt "$deadline" ]; do
    info=$(legacy_redis_cli INFO persistence | tr -d '\r') || return 1
    aof_enabled=$(printf '%s\n' "$info" | sed -n 's/^aof_enabled://p')
    rewriting=$(printf '%s\n' "$info" | sed -n 's/^aof_rewrite_in_progress://p')
    scheduled=$(printf '%s\n' "$info" | sed -n 's/^aof_rewrite_scheduled://p')
    rewrite_status=$(printf '%s\n' "$info" | sed -n 's/^aof_last_bgrewrite_status://p')
    write_status=$(printf '%s\n' "$info" | sed -n 's/^aof_last_write_status://p')
    if [ "$aof_enabled" = "1" ] && [ "$rewriting" = "0" ] && [ "$scheduled" = "0" ] \
      && [ "$rewrite_status" = "ok" ] && [ "$write_status" = "ok" ]; then
      log_ok "Redis AOF 已就绪"
      return 0
    fi
    sleep 5
  done
  log_err "等待 Redis AOF 初始化超时"
  return 1
}

save_legacy_redis_rdb() {
  log_info "正在保存 Redis 数据快照..."
  legacy_redis_cli SAVE >/dev/null || {
    log_err "保存 Redis 快照失败"
    return 1
  }
  log_ok "Redis 快照已保存"
}

verify_migrated_redis() {
  local run_dir="$1" before="$2" after
  after=$( (cd "$run_dir" && docker compose exec -T redis redis-cli --raw DBSIZE </dev/null) 2>/dev/null | tr -d '\r')
  case "$after" in
    ''|*[!0-9]*)
      log_err "无法读取迁移后的 Redis 键数量"
      return 1
      ;;
  esac
  if [ "$before" -gt 0 ] && [ "$after" -eq 0 ]; then
    log_err "Redis 迁移前有 ${before} 个键，迁移后为 0，数据可能未正确加载"
    return 1
  fi
  if [ "$after" -lt "$before" ]; then
    log_warn "Redis 键数变化: ${before} → ${after}（减少可能为过期键自动清理，请按需确认）"
  else
    log_ok "Redis 数据校验通过（键数: ${before} → ${after}）"
  fi
}

# 从旧版容器只读挂载日志和 Tail 数据库，SQLite 仅操作临时副本。
fluent_offsets_complete() {
  docker run --rm -i --pull never --network none --volumes-from "$1:ro" \
    --entrypoint sh "$2" -es <<'CHECK'
test -d /metrics
for file in /metrics/*.log; do
  [ -e "$file" ] || continue
  [ -f "$file" ] && [ -r "$file" ] || exit 1
  [ -s "$file" ] || continue
  # 最后一条不完整时，Tail 可能已推进 offset 但尚未发出记录。
  [ "$(tail -c 1 "$file" | wc -l)" -eq 1 ] || exit 1
  if [ ! -f /tmp/house.db ]; then cp /data/house.db* /tmp/; fi
  inode=$(stat -c %i "$file")
  size=$(stat -c %s "$file")
  offset=$(clickhouse-local -q "SELECT max(offset) FROM sqlite('/tmp/house.db','in_tail_files') WHERE inode=$inode AND rotated=0")
  [ "$offset" = "$size" ] || exit 1
done
echo complete
CHECK
}

# 停止前先拒绝有重试或丢弃记录的实例；停止后再核对退出时的待处理任务。
fluent_delivery_ok() {
  docker logs --since "$2" "$1" 2>&1 | awk -v stopped="$3" '
    /cannot be retried|failed to flush|retry limit|dropped records|\[error\]/ {failed=1}
    /service has stopped \(0 pending tasks\)/ {empty=1}
    END {exit (failed || (stopped && !empty)) ? 1 : 0}'
}

drain_poll() {
  local fb image started state deadline=$((SECONDS + 150))
  fb=$(cd "$LEGACY_ABS" && docker compose ps --status running -q fluent-bit) || return 1
  [ -n "$fb" ] || return 1
  image=$(docker inspect --format '{{.Image}}' "$(cd "$LEGACY_ABS" && docker compose ps -q clickhouse)") || return 1
  started=$(docker inspect --format '{{.State.StartedAt}}' "$fb") || return 1
  log_info "正在核对 Fluent Bit 日志消费位置和发送积压..."
  while [ "$(fluent_offsets_complete "$fb" "$image")" != complete ]; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 5
  done
  fluent_delivery_ok "$fb" "$started" 0 || {
    log_err "本次 Fluent Bit 运行期间存在发送异常或无法读取日志，请核对 ClickHouse 数据"
    return 1
  }
  (cd "$LEGACY_ABS" && docker compose stop --timeout 60 fluent-bit) || return 1
  state=$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$fb") || return 1
  [ "$state" = "exited 0" ] || return 1
  [ "$(fluent_offsets_complete "$fb" "$image")" = complete ] || return 1
  fluent_delivery_ok "$fb" "$started" 1 || return 1
  log_ok "Fluent Bit 已读至文件末尾，退出时无积压任务"
}

run_transition "$LEGACY_ABS" "$STAGE" migrate
DEST_DIR="$LEGACY_ABS"
rollback_hint() {
  printf '回滚业务版本并保留当前数据: %q %q --rollback %q\n' "$SCRIPT_DIR/upgrade.sh" "$LEGACY_ABS" "$BACKUP_DIR"
}

log_info "正在为 ClickHouse 已有系统日志表设置 7 天保留期..."
apply_system_log_ttl "$DEST_DIR"

# ---------------- 迁移完成 ----------------
echo
echo "${green}${bold}迁移完成: 旧版 Docker v${LEGACY_VERSION:-未知} → docker-v2 v${TARGET_VERSION}${reset}"
print_access_urls "$EXPOSE_PORT_V"
echo "📁 运行目录: ${DEST_DIR}（数据目录 ${DATA_PATH_V}，原地保留）"
echo "🧰 迁移备份: ${BACKUP_DIR}"
echo
echo "${bold}----- 后续操作 -----${reset}"
echo "  1. 状态检查:     ${SCRIPT_DIR}/check.sh ${DEST_DIR}"
echo "  2. 请保留 swanlab-house 和 fluent-bit 数据卷，核对迁移前的实验指标。"
echo
echo "${bold}----- 回滚方法（如需恢复旧版）-----${reset}"
rollback_hint
