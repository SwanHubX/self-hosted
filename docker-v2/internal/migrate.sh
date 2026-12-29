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
#   校验旧部署 → 预拉镜像 → 备份配置 → 准备 Redis AOF → 停止写入并等待落盘 → 下线旧容器 → 生成新配置 → 启动并校验
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

# 项目名固定为 swanlab（原地迁移依赖同名网络）
PROJECT_NAME="swanlab"
# 旧版部署的业务容器列表
LEGACY_CONTAINERS="swanlab-postgres swanlab-redis swanlab-clickhouse swanlab-minio swanlab-fluentbit swanlab-house swanlab-server"

LEGACY_DIR=""
TO_DIR=""
OFFLINE=0
ASSUME_YES=0
SNAPSHOT=0
TARGET_VERSION=""

usage() {
  cat <<'EOF'
用法: ./migrate.sh [运行目录] [--offline|-o] [--yes|-y]

  [运行目录]              可选：未传入时自动查找，交互终端找不到时提示输入
  --snapshot             停服后复制本地 data 以备跨架构回滚
  --version X.Y.Z        迁移目标版本（至少 3.7.0）
  -o, --offline          离线模式：跳过拉取，仅检查本地镜像
  -y, --yes              跳过交互确认

示例:
  ./migrate.sh /opt/swanlab
  ./migrate.sh /opt/swanlab -o -y
EOF
}

# ---------------- 0. 参数解析 ----------------
while [ $# -gt 0 ]; do
  case "$1" in
    --snapshot) SNAPSHOT=1; shift ;;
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

require_docker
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

# ---------------- 1. 检查旧版目录 ----------------
LEGACY_COMPOSE="${LEGACY_DIR}/docker-compose.yaml"
LEGACY_ENV="${LEGACY_DIR}/.env"
validate_legacy_deployment "$LEGACY_DIR"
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

# ---------------- 2. 检查旧版容器运行状态 ----------------
for c in $LEGACY_CONTAINERS; do
  running=$(docker ps --filter "name=^/${c}$" --format '{{.Names}}' 2>/dev/null)
  [ "$running" = "$c" ] \
    || die "旧版容器 ${c} 未运行。迁移前请确保旧版所有服务正常启动（可在 ${LEGACY_ABS} 执行 docker compose up -d 后重试）"
done

# ---------------- 3. 项目冲突检查 ----------------
project_containers_within_legacy_compose() {
  local ids id svc
  ids=$(docker ps -a --filter "label=com.docker.compose.project=${PROJECT_NAME}" --format '{{.ID}}' 2>/dev/null)
  for id in $ids; do
    svc=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id" 2>/dev/null)
    grep -qE "^  ${svc}:" "$LEGACY_COMPOSE" 2>/dev/null || return 1
  done
  return 0
}

if foreign_project_container "$LEGACY_DIR" "$PROJECT_NAME"; then
  if project_containers_within_legacy_compose; then
    log_warn "检测到旧版容器 ${FOREIGN_CONTAINER} 记录的启动目录为 ${FOREIGN_WD}（与当前目录 ${LEGACY_ABS} 不同）"
    log_warn "目录可能曾被移动或重命名，已确认为待迁移的旧版部署，继续执行"
  else
    die "检测到其他目录存在同名项目（${PROJECT_NAME}）的容器: ${FOREIGN_CONTAINER}
     • 容器所在目录: ${FOREIGN_WD}
     • 当前传入目录: ${LEGACY_ABS}
  该容器不属于本次迁移的旧版部署。请确认传入目录是否正确，或先在对应目录执行 docker compose down 后重试。"
  fi
fi

# ---------------- 4. 检查 --to 目标目录 ----------------
if [ -n "$TO_DIR" ]; then
  command -v rsync >/dev/null 2>&1 || die "使用 --to 需要安装 rsync"
  if [ -e "$TO_DIR" ] && [ -n "$(ls -A "$TO_DIR" 2>/dev/null)" ]; then
    die "目标目录已存在且非空: ${TO_DIR}"
  fi
  case "$DATA_PATH_V" in
    /*) die "DATA_PATH 为绝对路径（${DATA_PATH_V}），不支持 --to 复制，请直接原地迁移" ;;
  esac
fi

if [ "$SNAPSHOT" -eq 1 ]; then
  check_snapshot_layout "$LEGACY_ABS"
  USED_KB=$(du -sk "$LEGACY_ABS/data" | awk '{print $1}') || die "无法读取数据目录，请检查权限"
  check_disk_space "$LEGACY_ABS" "$(( (USED_KB + 1048575) / 1048576 ))" strict
fi

# ---------------- 5. 磁盘空间检查 ----------------
case "$DATA_PATH_V" in
  /*) DISK_CHECK_PATH="$DATA_PATH_V" ;;
  *)  DISK_CHECK_PATH="${LEGACY_ABS}/${DATA_PATH_V}" ;;
esac
if [ -n "$TO_DIR" ]; then
  USED_KB=$(du -sk "$DISK_CHECK_PATH" 2>/dev/null | awk '{print $1}')
  [ -n "$USED_KB" ] || die "无法统计数据目录大小: ${DISK_CHECK_PATH}"
  NEED_GIB=$(( (USED_KB + 1048575) / 1024 / 1024 + $(vector_disk_recommended 1) ))
  log_info "目标目录磁盘检查：当前数据约 $(( USED_KB / 1024 / 1024 ))GiB，建议剩余 ≥ ${NEED_GIB}GiB"
  check_disk_space "$TO_DIR" "$NEED_GIB" confirm
else
  check_disk_space "$DISK_CHECK_PATH" "$(vector_disk_recommended 1)" confirm
fi

# ---------------- 6. 迁移摘要与确认 ----------------
echo
echo "${bold}----- 迁移摘要 -----${reset}"
echo "  当前部署: 旧版 Docker v${LEGACY_VERSION:-未知}（${LEGACY_ABS}）"
echo "  目标版本: docker-v2 v${TARGET_VERSION}（$([ -n "$TO_DIR" ] && echo "$TO_DIR" || echo "原地迁移")）"
echo "  端口    : ${EXPOSE_PORT_V}    数据目录: ${DATA_PATH_V}"
echo "  数据服务: 全部本机部署（沿用原有凭据与数据目录）"
echo "  业务副本: server/auth/house/next ×1，cloud ×1（迁移后可在 .env 中调整）"
echo
log_warn "迁移期间服务将短暂中断（通常为数分钟）"
confirm_or_die "确认开始迁移?"

# ---------------- 7. 提前拉取目标版本镜像 ----------------
PREPULL_DIR=$(mktemp -d) || die "创建临时目录失败"
# shellcheck disable=SC2064
trap "rm -rf '${PREPULL_DIR}'" EXIT
cp -f "${SCRIPT_DIR}/docker-compose.yaml" "${PREPULL_DIR}/"
cp -R "${SCRIPT_DIR}/config" "${PREPULL_DIR}/config"
cp "${SCRIPT_DIR}/.env.example" "${PREPULL_DIR}/.env"
env_set COMPOSE_PROJECT_NAME "$PROJECT_NAME" "${PREPULL_DIR}/.env"
env_set SWANLAB_VERSION "$TARGET_VERSION" "${PREPULL_DIR}/.env"
env_set COMPOSE_PROFILES "postgres,redis,clickhouse,minio" "${PREPULL_DIR}/.env"
env_set SS_STORAGE_TYPE "local" "${PREPULL_DIR}/.env"
env_set POSTGRES_PASSWORD "$PG_PASS" "${PREPULL_DIR}/.env"
env_set CLICKHOUSE_PASSWORD "$CH_PASS" "${PREPULL_DIR}/.env"
env_set MINIO_ROOT_PASSWORD "$MINIO_PASS" "${PREPULL_DIR}/.env"
render_vector_compose "${PREPULL_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" 1 \
  || die "生成临时拉取配置失败（旧版服务未受影响）"
log_info "正在提前拉取 docker-v2 镜像（v${TARGET_VERSION}，旧版服务正常运行中）..."
pull_images "$PREPULL_DIR" "$OFFLINE" \
  || die "镜像拉取失败，迁移已中止（旧版服务未受影响）。请检查网络或镜像仓库权限；离线环境请参考 scripts/pull-images.sh"
rm -rf "$PREPULL_DIR"
trap - EXIT

# ---------------- 8. 备份旧版配置 ----------------
BACKUP_DIR="${LEGACY_ABS}/backups/pre-migrate-$(date +%Y%m%d%H%M%S)"
mkdir -p "$LEGACY_ABS/backups" && mkdir -m 700 "$BACKUP_DIR" || die "无法创建迁移备份"
for file in fluent-bit.conf docker-compose.override.yaml; do
  if [ -f "$LEGACY_ABS/$file" ]; then
    cp "$LEGACY_ABS/$file" "$BACKUP_DIR/" || die "备份 $file 失败"
  fi
done
cp "$LEGACY_COMPOSE" "$LEGACY_ENV" "$BACKUP_DIR/" \
  || die "备份配置失败（${BACKUP_DIR}），旧版部署未受影响"
{
  echo "date=$(date '+%Y-%m-%dT%H:%M:%S%z')"
  echo "from=docker(fluent-bit) v${LEGACY_VERSION:-unknown}"
  echo "to=docker-v2 v${TARGET_VERSION}"
  echo "dir=${LEGACY_ABS}"
  echo "hostname=$(hostname 2>/dev/null)"
} > "$BACKUP_DIR/metadata.txt"
cp "$LEGACY_COMPOSE" "${LEGACY_ABS}/docker-compose.legacy.yaml.bak"
cp "$LEGACY_ENV" "${LEGACY_ABS}/.env.legacy.bak"
log_ok "已备份旧版配置到 ${BACKUP_DIR}（仅配置文件，不含数据库数据备份）"

# 新版默认开启 Redis AOF，若旧版未开启则先在线开启并等待持久化完成，避免重启后空库启动
legacy_redis_cli() {
  docker exec swanlab-redis redis-cli --raw "$@" 2>/dev/null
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

# 等待 ClickHouse 写入落盘（行数连续稳定即认为写完）
drain_poll() {
  local last="" cur stable=0 failures=0 deadline=$((SECONDS + 150))
  log_info "正在等待 ClickHouse 写入完成（最长 150s）..."
  while [ $SECONDS -lt $deadline ]; do
    cur=$(docker exec swanlab-clickhouse clickhouse-client \
            --user swanlab --password "$CH_PASS" \
            --query "SELECT sum(rows) FROM system.parts WHERE active AND database = 'app'" 2>/dev/null)
    if [ -z "$cur" ]; then
      failures=$((failures + 1))
      [ "$failures" -ge 3 ] && return 1
    else
      failures=0
      if [ "$cur" = "$last" ]; then
        stable=$((stable + 1))
        [ "$stable" -ge 2 ] && { log_ok "ClickHouse 数据已全部落盘（当前行数: ${cur}）"; return 0; }
      else
        stable=0
      fi
      last="$cur"
    fi
    sleep 5
  done
  return 1
}

# ---------------- 9. 准备 Redis AOF ----------------
prepare_legacy_redis_aof \
  || die "Redis AOF 准备失败，旧版服务仍在运行，请检查 Redis 日志与磁盘空间后重试"

# ---------------- 10. 停止数据写入服务 ----------------
log_info "正在停止数据写入服务（swanlab-house / swanlab-server）..."
(cd "$LEGACY_DIR" && docker compose stop swanlab-house swanlab-server) \
  || die "停止服务失败，请在 ${LEGACY_ABS} 执行 docker compose ps 检查后重试"

abort_restore() {
  log_warn "迁移中止，正在恢复旧版服务..."
  (cd "$LEGACY_DIR" && docker compose start swanlab-house swanlab-server) \
    || log_err "恢复失败，请手动执行: (cd ${LEGACY_ABS} && docker compose start swanlab-house swanlab-server)"
  die "迁移已中止，旧版服务已恢复运行（数据未受影响）"
}

save_legacy_redis_rdb || abort_restore

# ---------------- 11. 等待 ClickHouse 写入完成 ----------------
drain_poll || abort_restore

# ---------------- 12. 停止旧版容器 ----------------
log_info "正在停止旧版容器（数据目录会保留）..."
(cd "$LEGACY_DIR" && docker compose down) \
  || die "停止旧版容器失败，请在 ${LEGACY_ABS} 执行 docker compose ps 检查（数据未受影响）"

if [ "$SNAPSHOT" -eq 1 ]; then
  log_info "正在复制停机数据到 $BACKUP_DIR/data"
  if ! cp -a "$LEGACY_ABS/data" "$BACKUP_DIR/data" || ! echo 'snapshot=complete' >> "$BACKUP_DIR/metadata.txt"; then
    (cd "$LEGACY_ABS" && docker compose up -d) || log_err "旧版重启失败，请手动检查"
    die "数据快照失败，迁移已中止"
  fi
fi

# ---------------- 13. 准备目标目录 ----------------
if [ -n "$TO_DIR" ]; then
  mkdir -p "$TO_DIR"
  TO_ABS=$(cd "$TO_DIR" && pwd -P)
  mkdir -p "${TO_ABS}/${DATA_PATH_V}"
  log_info "正在复制数据目录 ${DISK_CHECK_PATH} → ${TO_ABS}/${DATA_PATH_V} ..."
  rsync -a "${DISK_CHECK_PATH}/" "${TO_ABS}/${DATA_PATH_V}/" \
    || die "复制数据失败（旧目录未改动），排查后可清理 ${TO_ABS} 重试"
  log_ok "数据复制完成（旧目录已保留: ${LEGACY_ABS}）"
  DEST_DIR="$TO_ABS"
else
  DEST_DIR="$LEGACY_DIR"
fi

# ---------------- 14. 生成新配置文件 ----------------
log_info "正在生成 docker-v2 配置文件到 ${DEST_DIR} ..."
cp -f "${SCRIPT_DIR}/docker-compose.yaml" "${DEST_DIR}/" || die "复制 docker-compose.yaml 失败"
rm -rf "${DEST_DIR}/config"
cp -R "${SCRIPT_DIR}/config" "${DEST_DIR}/config" || die "复制 config 目录失败"

# 基于 .env.example 合并旧版 .env 中的非空配置
LEGACY_ENV_SRC="${BACKUP_DIR}/.env"
ENV_FILE="${DEST_DIR}/.env"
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
env_set COMPOSE_PROFILES        "postgres,redis,clickhouse,minio" "$ENV_FILE"
env_set SS_STORAGE_TYPE         "local"                "$ENV_FILE"
env_set EXPOSE_PORT             "$EXPOSE_PORT_V"       "$ENV_FILE"
env_set DATA_PATH               "$DATA_PATH_V"         "$ENV_FILE"
env_set POSTGRES_PASSWORD       "$PG_PASS"             "$ENV_FILE"
env_set CLICKHOUSE_PASSWORD     "$CH_PASS"             "$ENV_FILE"
env_set MINIO_ROOT_PASSWORD     "$MINIO_PASS"          "$ENV_FILE"
log_ok "已生成配置文件 ${ENV_FILE}（沿用原有凭据、端口与数据目录）"
render_vector_compose "${DEST_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$(vector_replicas "$ENV_FILE")" \
  || die "生成 Vector 配置失败"

# ---------------- 15. 校验配置与本地镜像 ----------------
validate_env "$ENV_FILE" || die "生成的 .env 校验失败（旧版容器已停止，可按下方提示回滚）"
render_check "$DEST_DIR"

rollback_hint() {
  if [ "$SNAPSHOT" -eq 1 ]; then
    printf '恢复旧版及迁移前数据: %q %q --rollback %q\n' "$SCRIPT_DIR/upgrade.sh" "$LEGACY_ABS" "$BACKUP_DIR"
  else
    echo "本次仅备份配置。回到旧版需要另行恢复迁移前的数据，请勿直接用旧版服务加载新版数据。"
  fi
}

verify_local_images "$DEST_DIR" \
  || { log_err "本地镜像不完整（旧版容器已停止）"; rollback_hint; exit 1; }

# ---------------- 16. 启动服务并校验 ----------------
log_info "正在启动 docker-v2 服务..."
compose_up "$DEST_DIR" || { log_err "服务启动失败"; rollback_hint; exit 1; }
wait_services_healthy "$DEST_DIR" || { log_err "部分服务未能就绪"; rollback_hint; exit 1; }
verify_migrated_redis "$DEST_DIR" "$LEGACY_REDIS_DBSIZE" \
  || { log_err "Redis 数据校验失败"; rollback_hint; exit 1; }

log_info "正在为 ClickHouse 已有系统日志表设置 7 天保留期..."
apply_system_log_ttl "$DEST_DIR"

# ---------------- 17. 迁移完成 ----------------
echo
echo "${green}${bold}迁移完成: 旧版 Docker v${LEGACY_VERSION:-未知} → docker-v2 v${TARGET_VERSION}${reset}"
print_access_urls "$EXPOSE_PORT_V"
if [ -n "$TO_DIR" ]; then
  echo "📁 运行目录: ${DEST_DIR}（数据目录 ${DATA_PATH_V}，已复制到新目录）"
else
  echo "📁 运行目录: ${DEST_DIR}（数据目录 ${DATA_PATH_V}，原地保留）"
fi
echo "🧰 迁移备份: ${BACKUP_DIR}"
echo
echo "${bold}----- 后续操作 -----${reset}"
echo "  1. 状态检查:     ${SCRIPT_DIR}/check.sh ${DEST_DIR}"
echo "  2. 切换外部服务: ${SCRIPT_DIR}/configure.sh ${DEST_DIR}（如需改用外部数据库或对象存储）"
echo "  3. 稳定运行后可清理旧版遗留数据卷:"
echo "       docker volume rm swanlab-house fluent-bit"
[ -n "$TO_DIR" ] && echo "  4. 旧目录 ${LEGACY_ABS} 已原样保留（如需切回旧版，请先在 ${DEST_DIR} 执行 docker compose down）"
echo
echo "${bold}----- 回滚方法（如需恢复旧版）-----${reset}"
rollback_hint
