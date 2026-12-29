#!/bin/bash
# SwanLab Self-Hosted（docker-v2）升级脚本
#
# 用法: ./upgrade.sh [运行目录] [选项]
#   运行目录省略时，仅在仓库约定位置找到唯一 docker-v2 部署后才自动选择。
#   (默认)              预拉镜像 → 备份配置 → 更新模板 → 重启服务 → 等待就绪
#   --check             仅执行升级前检查（版本、磁盘、配置与容器状态），不做修改
#   --version X.Y.Z     指定目标版本（默认取模板 .env.example 中的 SWANLAB_VERSION）
#   --offline | -o      离线模式：跳过拉取，仅校验本地镜像
#   --snapshot          迁移前停服复制本地 data，允许跨架构恢复
#   --rollback <dir>    同架构恢复配置；跨架构同时恢复迁移前数据
#
# 注意：升级会短暂中断服务，请在维护窗口执行。
# 自定义配置（如覆盖镜像）请写入运行目录的 docker-compose.override.yaml，同架构升级会保留，跨架构迁移和回滚不支持。
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TARGET_DIR=""
CHECK_ONLY=0
ROLLBACK_DIR=""
TARGET_VERSION=""
OFFLINE=0
SNAPSHOT=0

POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --snapshot) SNAPSHOT=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --rollback) [ -n "${2:-}" ] || die "--rollback 需要备份目录"; ROLLBACK_DIR="$2"; shift 2 ;;
    --version) [ -n "${2:-}" ] || die "--version 需要版本号"; TARGET_VERSION="$2"; shift 2 ;;
    --offline|-o) OFFLINE=1; shift ;;
    -*) die "未知选项: $1" ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
[ ${#POSITIONAL[@]} -gt 0 ] && TARGET_DIR="${POSITIONAL[0]}"
if [ -z "$TARGET_DIR" ]; then
  if TARGET_DIR=$(discover_deployment_dir v2); then
    :
  else
    discovery_status=$?
    [ "$discovery_status" -ne 2 ] || die "自动发现到多个 docker-v2 运行目录，请通过位置参数明确指定其中一个"
    if TARGET_DIR=$(discover_deployment_dir legacy); then
      :
    else
      discovery_status=$?
      [ "$discovery_status" -ne 2 ] || die "自动发现到多个旧版运行目录，请通过位置参数明确指定其中一个"
      if [ -t 0 ]; then
        read -r -p "未自动找到运行目录，请输入已部署的运行目录: " TARGET_DIR
      fi
    fi
  fi
  [ -n "$TARGET_DIR" ] || die "未找到已部署的运行目录。请在交互终端输入路径，或以参数传入运行目录"
  log_info "已找到运行目录: ${TARGET_DIR}"
fi

echo "${bold}===== SwanLab Self-Hosted（docker-v2）升级 =====${reset}"

[ "$CHECK_ONLY" -eq 0 ] || [ -z "$ROLLBACK_DIR" ] || die "--check 与 --rollback 不能同时使用"
if [ "$CHECK_ONLY" -eq 0 ] && [ ! -t 0 ]; then
  die "upgrade.sh 必须在交互终端中运行并人工确认；非交互环境只能使用 --check"
fi
[ -d "$TARGET_DIR" ] && TARGET_DIR=$(cd "$TARGET_DIR" && pwd -P)

[ -z "$ROLLBACK_DIR" ] || [ -z "$TARGET_VERSION" ] || die "--rollback 与 --version 不能同时使用"
if [ -z "$ROLLBACK_DIR" ]; then
  TEMPLATE_VERSION=$(env_get SWANLAB_VERSION "${SCRIPT_DIR}/.env.example")
  [ -n "$TEMPLATE_VERSION" ] || die "模板 .env.example 缺少 SWANLAB_VERSION"
  TARGET_VERSION=${TARGET_VERSION:-$TEMPLATE_VERSION}
  validate_target_version "$TARGET_VERSION"
  UPGRADE_DATA_PATH=$(env_get DATA_PATH "${TARGET_DIR}/.env")
  [ -n "$UPGRADE_DATA_PATH" ] || UPGRADE_DATA_PATH="./data"
  UPGRADE_STATE=$(detect_deployment_state "$TARGET_DIR" "$UPGRADE_DATA_PATH")
  if [ "$SNAPSHOT" -eq 1 ]; then
    [ "$UPGRADE_STATE" = legacy ] && ! legacy_target_version "$TARGET_VERSION" || die "--snapshot 仅适用于旧版迁移到 docker-v2"
    check_snapshot_layout "$TARGET_DIR"
    log_warn "迁移停服期间将完整复制 data，请预留足够空间和时间"
  fi
  if legacy_target_version "$TARGET_VERSION"; then
    [ "$UPGRADE_STATE" = legacy ] || die "docker-v2 不支持低于 3.7.0 的镜像，请使用 --rollback 指定迁移前备份"
    [ -f "$SCRIPT_DIR/internal/legacy-upgrade.sh" ] || die "缺少旧版升级脚本，请使用完整仓库"
    source "${SCRIPT_DIR}/internal/legacy-upgrade.sh"
    exit 0
  fi
  if [ "$UPGRADE_STATE" = "legacy" ]; then
    check_no_cross_arch_override "$TARGET_DIR"
    if [ "$CHECK_ONLY" -eq 1 ]; then
      validate_legacy_deployment "$TARGET_DIR"
      require_compose_v5
      docker info >/dev/null 2>&1 || die "无法连接 Docker，请检查 Docker 服务是否运行及当前用户权限"
      check_legacy_migration_runtime "$TARGET_DIR" swanlab
      log_info "检测到旧版 Docker 架构（包括 3.7.0 之前的部署）；正式升级时会先迁移到 docker-v2 v${TARGET_VERSION}。迁移会停止服务"
      exit 0
    fi
    read -r -p "检测到旧版 Docker 架构（包括 3.7.0 之前的部署）。此次更新会先原地迁移到 docker-v2 v${TARGET_VERSION} 并停止服务，继续? (y/N): " CONFIRM_MIGRATE
    [[ "$CONFIRM_MIGRATE" =~ ^[Yy]$ ]] || die "已取消"
    require_compose_v5
    require_docker
    MIGRATE_ARGS=("$TARGET_DIR" --yes --version "$TARGET_VERSION")
    [ "$SNAPSHOT" -eq 0 ] || MIGRATE_ARGS+=(--snapshot)
    [ "$OFFLINE" -eq 0 ] || MIGRATE_ARGS+=(--offline)
    log_info "正在迁移旧版 Docker 到 docker-v2 v${TARGET_VERSION}..."
    "${SCRIPT_DIR}/internal/migrate.sh" "${MIGRATE_ARGS[@]}" || die "迁移失败，已停止后续升级"
    exit 0
  fi
fi

require_compose_v5

# ---------------- --rollback 分支 ----------------
if [ -n "$ROLLBACK_DIR" ]; then
  [ "$SNAPSHOT" -eq 0 ] || die "--snapshot 与 --rollback 不能同时使用"
  [ -d "$ROLLBACK_DIR" ] || die "回滚目录不存在: ${ROLLBACK_DIR}"
  ROLLBACK_DIR=$(cd "$ROLLBACK_DIR" && pwd -P)
  { [ -f "${ROLLBACK_DIR}/docker-compose.yaml" ] && [ -f "${ROLLBACK_DIR}/.env" ]; } \
    || die "回滚目录缺少 docker-compose.yaml 或 .env（应为 backups/pre-upgrade-<时间戳>/）"
  [ -f "${TARGET_DIR}/.env" ] || die "目标目录未安装（缺少 ${TARGET_DIR}/.env），请先运行 install.sh"

  require_docker
  if compose_is_legacy_docker "$ROLLBACK_DIR/docker-compose.yaml"; then
    [ -f "$SCRIPT_DIR/internal/legacy-rollback.sh" ] || die "缺少旧版回滚脚本，请使用完整仓库"
    source "$SCRIPT_DIR/internal/legacy-rollback.sh"
    exit 0
  fi
  compose_is_docker_v2 "$TARGET_DIR/docker-compose.yaml" && compose_is_docker_v2 "$ROLLBACK_DIR/docker-compose.yaml" \
    || die "当前部署与 docker-v2 备份不匹配"
  ROLLBACK_VERSION=$(env_get SWANLAB_VERSION "$ROLLBACK_DIR/.env")
  validate_target_version "$ROLLBACK_VERSION"
  if legacy_target_version "$ROLLBACK_VERSION"; then die "旧版本需要旧版 Docker 备份"; fi
  validate_env "${ROLLBACK_DIR}/.env" || die "备份的 .env 校验失败，当前配置未修改"
  ROLLBACK_OVERRIDE="${ROLLBACK_DIR}/docker-compose.override.yaml"
  ROLLBACK_COMPOSE=(-f "${ROLLBACK_DIR}/docker-compose.yaml")
  [ -f "$ROLLBACK_OVERRIDE" ] && ROLLBACK_COMPOSE+=(-f "$ROLLBACK_OVERRIDE")
  (cd "$TARGET_DIR" && docker compose --project-directory "$TARGET_DIR" --env-file "${ROLLBACK_DIR}/.env" \
    "${ROLLBACK_COMPOSE[@]}" config --quiet) \
    || die "备份的 Compose 配置校验失败，当前配置未修改"
  log_info "运行目录: ${TARGET_DIR}"
  log_info "回滚备份: ${ROLLBACK_DIR}"
  read -r -p "回滚将暂停写入、恢复配置和镜像版本并重启服务，不会回退数据库。继续? (y/N): " CONFIRM || die "已取消"
  [[ "$CONFIRM" =~ ^[Yy]$ ]] || die "已取消"

  log_info "正在暂停数据写入，确认 Vector 缓冲发送完成后执行回滚..."
  pause_house "$TARGET_DIR" || die "暂停数据写入失败，当前配置未修改"
  wait_vector_buffers_drained "$TARGET_DIR" \
    || die "缓冲数据尚未发送完成，回滚已中止；当前配置与缓冲数据均已保留"
  stop_vector_services "$TARGET_DIR" || die "停止 Vector 失败，当前配置未修改"

  # 回滚前先备份当前状态
  PRE_ROLLBACK="${TARGET_DIR}/backups/pre-rollback-$(date +%Y%m%d%H%M%S)"
  mkdir -p "$PRE_ROLLBACK"
  cp "${TARGET_DIR}/docker-compose.yaml" "${TARGET_DIR}/.env" "$PRE_ROLLBACK/"
  [ -f "${TARGET_DIR}/docker-compose.vector.yaml" ] \
    && cp "${TARGET_DIR}/docker-compose.vector.yaml" "$PRE_ROLLBACK/"
  [ -f "${TARGET_DIR}/docker-compose.override.yaml" ] \
    && cp "${TARGET_DIR}/docker-compose.override.yaml" "$PRE_ROLLBACK/"
  [ -d "${TARGET_DIR}/config" ] && cp -R "${TARGET_DIR}/config" "$PRE_ROLLBACK/"
  log_ok "已备份当前配置到 ${PRE_ROLLBACK}"

  # 还原配置文件
  cp -f "${ROLLBACK_DIR}/docker-compose.yaml" "${ROLLBACK_DIR}/.env" "${TARGET_DIR}/"
  if [ -f "${ROLLBACK_DIR}/docker-compose.vector.yaml" ]; then
    cp -f "${ROLLBACK_DIR}/docker-compose.vector.yaml" "${TARGET_DIR}/"
  else
    log_warn "备份中不含 docker-compose.vector.yaml，将按 VECTOR_REPLICAS 重新生成"
    render_vector_compose "${TARGET_DIR}/docker-compose.vector.yaml" \
      "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$(vector_replicas "${TARGET_DIR}/.env")" \
      || die "生成 Vector 配置失败（原配置已备份于 ${PRE_ROLLBACK}）"
  fi
  if [ -f "$ROLLBACK_OVERRIDE" ]; then
    cp -f "$ROLLBACK_OVERRIDE" "${TARGET_DIR}/docker-compose.override.yaml"
  elif [ -f "${TARGET_DIR}/docker-compose.override.yaml" ]; then
    rm -f "${TARGET_DIR}/docker-compose.override.yaml"
    log_warn "备份中不含 docker-compose.override.yaml，已移除当前覆盖文件（原文件已备份于 ${PRE_ROLLBACK}）"
  fi
  if [ -d "${ROLLBACK_DIR}/config" ]; then
    rm -rf "${TARGET_DIR}/config"
    cp -R "${ROLLBACK_DIR}/config" "${TARGET_DIR}/"
  fi

  validate_env "${TARGET_DIR}/.env" || die "还原后的 .env 校验失败（原配置已备份于 ${PRE_ROLLBACK}）"
  render_check "${TARGET_DIR}"

  require_docker
  log_info "正在按回滚配置重启服务..."
  (cd "${TARGET_DIR}" && docker compose up -d) || die "回滚启动失败（原配置已备份于 ${PRE_ROLLBACK}）"
  wait_services_healthy "${TARGET_DIR}" || exit 1

  log_ok "回滚完成（仅恢复配置与镜像版本，未改动数据库；回滚前备份位于 ${PRE_ROLLBACK}）"
  exit 0
fi

# ---------------- 通用前置检查 ----------------
{ [ -f "${TARGET_DIR}/.env" ] && [ -f "${TARGET_DIR}/docker-compose.yaml" ]; } \
  || die "${TARGET_DIR} 不是有效的运行目录（缺少 .env 或 docker-compose.yaml），请先运行 install.sh"

CURRENT_VERSION=$(env_get SWANLAB_VERSION "${TARGET_DIR}/.env")
# ---------------- 升级前检查 ----------------
echo "${bold}----- 升级前检查 -----${reset}"
echo "  当前版本: ${CURRENT_VERSION:-未知}"
echo "  目标版本: ${TARGET_VERSION}（模板版本: ${TEMPLATE_VERSION}）"
if [ "$CURRENT_VERSION" = "$TARGET_VERSION" ]; then
  log_warn "当前版本与目标版本相同，将继续重新部署"
fi

# 若旧 .env 未设置 VECTOR_REPLICAS，则按当前实例数补齐
OLD_VECTOR_SERVICES=$(vector_services "$TARGET_DIR") || die "无法解析当前配置中的 Vector 服务"
REPLICAS=$(env_get VECTOR_REPLICAS "${TARGET_DIR}/.env")
if [ -z "$REPLICAS" ]; then
  REPLICAS=$(printf '%s\n' "$OLD_VECTOR_SERVICES" | awk 'NF {n++} END {print n+0}')
  [ "$REPLICAS" -ge 1 ] || REPLICAS=1
  log_info "将在 .env 中补充 VECTOR_REPLICAS=${REPLICAS}"
fi
case "$REPLICAS" in *[!0-9]*) die "VECTOR_REPLICAS 必须为正整数（当前: '${REPLICAS}'）" ;; esac
[ "$REPLICAS" -ge 1 ] || die "VECTOR_REPLICAS 至少为 1（当前: ${REPLICAS}）"
echo "  Vector 实例: ${REPLICAS}"

# 检查数据目录磁盘空间
DATA_PATH_V=$(env_get DATA_PATH "${TARGET_DIR}/.env")
[ -z "$DATA_PATH_V" ] && DATA_PATH_V="./data"
case "$DATA_PATH_V" in
  /*) CHECK_PATH="$DATA_PATH_V" ;;
  *)  CHECK_PATH="${TARGET_DIR}/${DATA_PATH_V}" ;;
esac
check_disk_space "$CHECK_PATH" \
  "$(vector_disk_recommended "$REPLICAS" "${TARGET_DIR}/.env")" \
  warn \
  "$(vector_disk_per_instance_gib "${TARGET_DIR}/.env")"

# 配置校验
validate_env "${TARGET_DIR}/.env" || die "当前 .env 配置校验未通过，请先修正再升级"
render_check "${TARGET_DIR}"

OVERRIDE_FILE=$(compose_override_file "$TARGET_DIR" || true)
[ -n "$OVERRIDE_FILE" ] && log_info "检测到自定义覆盖文件: ${OVERRIDE_FILE}（升级时将保留）"
if [ -z "$OVERRIDE_FILE" ] && [ -f "${TARGET_DIR}/docker-compose.override.yml" ]; then
  log_warn "检测到 docker-compose.override.yml；升级备份仅识别 .yaml 后缀，建议重命名为 docker-compose.override.yaml"
fi

# 预检新版本编排模板
PRECHECK_DIR=$(mktemp -d) || die "创建临时目录失败"
cp "${SCRIPT_DIR}/docker-compose.yaml" "${PRECHECK_DIR}/" || die "复制模板失败"
render_vector_compose "${PRECHECK_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$REPLICAS" || die "生成新版本 Vector 配置失败"
NEW_COMPOSE=(-f "${PRECHECK_DIR}/docker-compose.yaml")
[ -n "$OVERRIDE_FILE" ] && NEW_COMPOSE+=(-f "$OVERRIDE_FILE")
(cd "$TARGET_DIR" && docker compose --project-directory "$TARGET_DIR" --env-file "${TARGET_DIR}/.env" \
  "${NEW_COMPOSE[@]}" config --quiet) \
  || { rm -rf "$PRECHECK_DIR"; die "新版本配置校验失败，升级已中止，当前服务未受影响"; }
NEW_VECTOR_SERVICES=$( (cd "$TARGET_DIR" && docker compose --project-directory "$TARGET_DIR" \
  --env-file "${TARGET_DIR}/.env" "${NEW_COMPOSE[@]}" config --services) ) \
  || { rm -rf "$PRECHECK_DIR"; die "无法解析新版本服务列表，升级已中止"; }
rm -rf "$PRECHECK_DIR"
NEW_VECTOR_SERVICES=$(printf '%s\n' "$NEW_VECTOR_SERVICES" | awk '/^vector-[0-9]+$/ {print}' | sort)
[ -n "$NEW_VECTOR_SERVICES" ] || die "新版本配置中缺少 Vector 服务，升级已中止"
LOST_VECTOR=""
for svc in $OLD_VECTOR_SERVICES; do
  case " $(printf '%s' "$NEW_VECTOR_SERVICES" | tr '\n' ' ') " in
    *" $svc "*) ;;
    *) LOST_VECTOR="${LOST_VECTOR} ${svc}" ;;
  esac
done
if [ -n "$LOST_VECTOR" ]; then
  log_err "新配置中缺少以下 Vector 服务:${LOST_VECTOR}"
  log_err "升级会覆盖 ${TARGET_DIR}/docker-compose.yaml，请将自定义服务迁移到 ${TARGET_DIR}/docker-compose.override.yaml 后重试。"
  exit 1
fi

# 容器状态概览
(cd "${TARGET_DIR}" && docker compose ps) || true

if [ "$CHECK_ONLY" -eq 1 ]; then
  log_ok "升级前检查完成，未做任何修改"
  exit 0
fi

# 正式升级需要 Docker 服务运行
require_docker

# ---------------- 确认 ----------------
read -r -p "升级将拉取镜像并重启服务（${CURRENT_VERSION:-?} → ${TARGET_VERSION}），继续? (y/N): " CONFIRM
[[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "已取消"; exit 1; }

# ---------------- 1. 提前拉取目标版本镜像 ----------------
PREPULL_DIR=$(mktemp -d)
# shellcheck disable=SC2064
trap "rm -rf '${PREPULL_DIR}'" EXIT
cp -f "${SCRIPT_DIR}/docker-compose.yaml" "${PREPULL_DIR}/"
cp -R "${SCRIPT_DIR}/config" "${PREPULL_DIR}/config"
cp "${TARGET_DIR}/.env" "${PREPULL_DIR}/.env"
if [ -n "$OVERRIDE_FILE" ]; then
  cp "$OVERRIDE_FILE" "${PREPULL_DIR}/docker-compose.override.yaml"
fi
env_set SWANLAB_VERSION "$TARGET_VERSION" "${PREPULL_DIR}/.env"
env_set VECTOR_REPLICAS "$REPLICAS" "${PREPULL_DIR}/.env"
render_vector_compose "${PREPULL_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$REPLICAS" \
  || die "生成临时拉取配置失败（当前服务未受影响）"
log_info "正在拉取目标版本镜像（${CURRENT_VERSION:-?} → ${TARGET_VERSION}）..."
pull_images "$PREPULL_DIR" "$OFFLINE" \
  || die "镜像拉取失败，升级已中止（当前服务未受影响）。请检查网络或镜像仓库权限；离线环境请参考 scripts/pull-images.sh"
rm -rf "$PREPULL_DIR"
trap - EXIT

# ---------------- 2. 备份当前配置 ----------------
BACKUP_DIR="${TARGET_DIR}/backups/pre-upgrade-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"
BACKUP_DIR=$(cd "$BACKUP_DIR" && pwd)
cp "${TARGET_DIR}/docker-compose.yaml" "${TARGET_DIR}/.env" "$BACKUP_DIR/" \
  || die "备份配置文件失败（${BACKUP_DIR}）"
if [ -f "${TARGET_DIR}/docker-compose.vector.yaml" ]; then
  cp "${TARGET_DIR}/docker-compose.vector.yaml" "$BACKUP_DIR/" \
    || die "备份 docker-compose.vector.yaml 失败（${BACKUP_DIR}）"
fi
if [ -n "$OVERRIDE_FILE" ]; then
  cp "$OVERRIDE_FILE" "$BACKUP_DIR/" || die "备份覆盖文件失败（${BACKUP_DIR}）"
fi
cp -R "${TARGET_DIR}/config" "$BACKUP_DIR/" \
  || die "备份 config 目录失败（${BACKUP_DIR}）"
{
  echo "date=$(date '+%Y-%m-%dT%H:%M:%S%z')"
  echo "from_version=${CURRENT_VERSION}"
  echo "to_version=${TARGET_VERSION}"
  echo "compose_override=$([ -n "$OVERRIDE_FILE" ] && echo yes || echo no)"
  echo "hostname=$(hostname 2>/dev/null)"
} > "$BACKUP_DIR/metadata.txt"
log_ok "已备份当前配置到 ${BACKUP_DIR}"

# 替换配置前先停止写入与 Vector
log_info "正在暂停数据写入并停止 Vector（数据目录会保留）..."
pause_house "$TARGET_DIR" || die "暂停数据写入失败，升级已中止"
stop_vector_services "$TARGET_DIR" || die "停止 Vector 失败，升级已中止（尚未替换配置）"

# ---------------- 3. 更新配置文件与版本号 ----------------
cp -f "${SCRIPT_DIR}/docker-compose.yaml" "${TARGET_DIR}/"
rm -rf "${TARGET_DIR}/config"
cp -R "${SCRIPT_DIR}/config" "${TARGET_DIR}/config"
env_set SWANLAB_VERSION "$TARGET_VERSION" "${TARGET_DIR}/.env"
env_set VECTOR_REPLICAS "$REPLICAS" "${TARGET_DIR}/.env"
render_vector_compose "${TARGET_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$REPLICAS" \
  || die "生成 Vector 配置失败。如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"

# 检查新模板是否有新增配置项
MISSING_KEYS=""
while IFS='=' read -r key _; do
  case "$key" in ''|'#'*) continue ;; esac
  grep -qE "^${key}=" "${TARGET_DIR}/.env" || MISSING_KEYS="${MISSING_KEYS} ${key}"
done < "${SCRIPT_DIR}/.env.example"
[ -n "$MISSING_KEYS" ] && log_warn "新版本有新增配置项（当前使用默认值）:${MISSING_KEYS}，如需自定义可参考 ${SCRIPT_DIR}/.env.example"

# ---------------- 4. 校验配置与本地镜像 ----------------
validate_env "${TARGET_DIR}/.env" || die "更新后的 .env 校验失败。如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"
render_check "${TARGET_DIR}"

verify_local_images "${TARGET_DIR}" \
  || die "本地镜像不完整。如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"

# ---------------- 5. 启动服务 ----------------
# 先确认旧缓冲数据发送完成，再启动全部服务
VECTOR_SERVICES=$(vector_services "$TARGET_DIR") \
  || die "无法解析新配置中的 Vector 服务（备份位于 ${BACKUP_DIR}）"
[ -n "$VECTOR_SERVICES" ] \
  || die "新配置中缺少 Vector 服务（备份位于 ${BACKUP_DIR}）"
log_info "正在启动网关与 Vector，等待旧缓冲数据发送完成..."
# shellcheck disable=SC2086
(cd "$TARGET_DIR" && docker compose up -d --wait --wait-timeout 180 gateway $VECTOR_SERVICES) \
  || die "网关或 Vector 启动失败（配置备份与缓冲数据均已保留）"
wait_vector_buffers_drained "$TARGET_DIR" \
  || die "旧缓冲数据尚未发送完成，请检查 ClickHouse 后重试升级"

log_info "正在启动全部服务..."
compose_up "${TARGET_DIR}" \
  || die "服务启动失败。如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"
wait_services_healthy "${TARGET_DIR}" || {
  log_err "部分服务未能就绪。如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"
  exit 1
}

log_info "正在为 ClickHouse 已有系统日志表设置 7 天保留期..."
apply_system_log_ttl "${TARGET_DIR}"

# ---------------- 6. 完成 ----------------
log_ok "升级完成: ${CURRENT_VERSION:-?} → ${TARGET_VERSION}"
echo "💡 如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"
