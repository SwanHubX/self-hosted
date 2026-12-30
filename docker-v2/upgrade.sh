#!/bin/bash
# SwanLab Self-Hosted（docker-v2）升级脚本
#
# 用法: ./upgrade.sh [运行目录] [选项]
#   运行目录省略时，仅在仓库约定位置找到唯一 docker-v2 部署后才自动选择。
#   (默认)              预拉镜像 → 备份配置 → 更新模板 → 重启服务 → 等待就绪
#   --check             仅执行升级前检查（版本、磁盘、配置与容器状态），不做修改
#   --version X.Y.Z     指定目标版本（默认取模板 .env.example 中的 SWANLAB_VERSION）
#   --offline | -o      离线模式：跳过拉取，仅校验本地镜像
#   --rollback <dir>    v2 同架构回滚仅从备份读取业务版本
#
# 注意：升级会短暂中断服务，请在维护窗口执行。
# 自定义配置（如覆盖镜像）请写入运行目录的 docker-compose.override.yaml，同架构升级会保留，跨架构迁移和回滚不支持。
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/transition.sh"

has_external_data_services() {
  local dir="$1" active
  grep -q '^    profiles:' "$dir/docker-compose.yaml" 2>/dev/null || return 1
  if grep -Eq '^[[:space:]]*(export[[:space:]]+)?(DATABASE_URL|DATABASE_URL_REPLICA|REDIS_URL|CLICKHOUSE_HOST|S3_PUBLIC_ENDPOINT|S3_PRIVATE_ENDPOINT)[[:space:]]*=.+' "$dir/.env" 2>/dev/null; then
    return 0
  fi
  if [ "$(env_get SS_STORAGE_TYPE "$dir/.env")" = "remote" ]; then
    return 0
  fi
  active=$(cd "$dir" && docker compose config --services 2>/dev/null) || return 1
  [ "$(grep -Ec '^(postgres|redis|clickhouse|minio)$' <<< "$active")" -lt 4 ]
}

TARGET_DIR=""
CHECK_ONLY=0
ROLLBACK_DIR=""
TARGET_VERSION=""
OFFLINE=0

POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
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
  if legacy_target_version "$TARGET_VERSION"; then
    [ "$UPGRADE_STATE" = legacy ] || die "docker-v2 不支持低于 3.7.0 的镜像，请使用 --rollback 指定迁移前备份"
    [ -f "$SCRIPT_DIR/internal/legacy-upgrade.sh" ] || die "缺少旧版升级脚本，请使用完整仓库"
    source "${SCRIPT_DIR}/internal/legacy-upgrade.sh"
    exit 0
  fi
  if [ "$UPGRADE_STATE" = "legacy" ]; then
    check_no_cross_arch_override "$TARGET_DIR"
    MIGRATE_ARGS=("$TARGET_DIR" --version "$TARGET_VERSION")
    if [ "$CHECK_ONLY" -eq 1 ]; then MIGRATE_ARGS+=(--check); fi
    [ "$OFFLINE" -eq 0 ] || MIGRATE_ARGS+=(--offline)
    log_info "检测到旧版 Docker（包括 3.7.0 之前的部署），目标为 docker-v2 v${TARGET_VERSION}"
    "${SCRIPT_DIR}/internal/migrate.sh" "${MIGRATE_ARGS[@]}" || die "迁移失败，已停止后续升级"
    exit 0
  fi
fi

require_compose_v5

# 升级和首次从外接切换到本地的回滚共用同一份本地模板。
prepare_local_template() {
  local OLD_VECTOR_SERVICES REPLICAS NEW_VECTOR_SERVICES LOST_VECTOR svc key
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

  stage_transition
  cp "$SCRIPT_DIR/docker-compose.yaml" "$TARGET_DIR/.env" "$STAGE/"
  cp -a "$SCRIPT_DIR/config" "$STAGE/config"
  if [ -n "$OVERRIDE_FILE" ]; then cp "$OVERRIDE_FILE" "$STAGE/"; fi
  if [ "$EXTERNAL_DATA_DETECTED" -eq 1 ]; then
    for key in "${DATA_PASSWORD_KEYS[@]}"; do
      if [ -z "$(env_get "$key" "$STAGE/.env")" ]; then
        env_set "$key" "$(random_password)" "$STAGE/.env"
        log_info "外接切换至本地数据服务：已为 ${key} 生成随机密码"
      fi
    done
  fi
  env_set SWANLAB_VERSION "$1" "$STAGE/.env"
  env_set VECTOR_REPLICAS "$REPLICAS" "$STAGE/.env"
  render_vector_services "$STAGE" "$SCRIPT_DIR/docker-compose.vector.yaml.tpl"
  NEW_VECTOR_SERVICES=$(vector_services "$STAGE") || die "无法解析新版本服务列表"
  [ -n "$NEW_VECTOR_SERVICES" ] || die "新版本配置中缺少 Vector 服务"
  LOST_VECTOR=""
  for svc in $OLD_VECTOR_SERVICES; do
    case " $(printf '%s' "$NEW_VECTOR_SERVICES" | tr '\n' ' ') " in
      *" $svc "*) ;;
      *) LOST_VECTOR="${LOST_VECTOR} ${svc}" ;;
    esac
  done
  if [ -n "$LOST_VECTOR" ]; then
    log_err "新配置中缺少以下 Vector 服务:${LOST_VECTOR}"
    log_err "本次操作会覆盖 ${TARGET_DIR}/docker-compose.yaml，请将自定义服务迁移到 ${TARGET_DIR}/docker-compose.override.yaml 后重试。"
    exit 1
  fi
}

EXTERNAL_DATA_DETECTED=0
if has_external_data_services "$TARGET_DIR"; then
  EXTERNAL_DATA_DETECTED=1
fi
OVERRIDE_FILE=$(compose_override_file "$TARGET_DIR" || true)

# ---------------- --rollback 分支 ----------------
if [ -n "$ROLLBACK_DIR" ]; then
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
  set -e
  if [ "$EXTERNAL_DATA_DETECTED" -eq 1 ]; then
    ROLLBACK_MODE=v2
    log_warn "当前部署使用外接数据服务。回滚将切换到本地数据服务，原外接数据不会被删除或自动导入。"
    prepare_local_template "$ROLLBACK_VERSION"
    PROMPT="将切换到本地数据服务并回滚业务版本至 ${ROLLBACK_VERSION}。"
  else
    ROLLBACK_MODE=app_version
    stage_transition
    for f in "${transition_files[@]}" config; do
      if [ -e "$TARGET_DIR/$f" ]; then cp -a "$TARGET_DIR/$f" "$STAGE/"; fi
    done
    env_set SWANLAB_VERSION "$ROLLBACK_VERSION" "$STAGE/.env"
    PROMPT="回滚将暂停写入，仅回滚业务版本至 ${ROLLBACK_VERSION}，保留当前配置和本地数据服务。"
  fi
  preflight_transition "$STAGE" v2
  log_info "运行目录: ${TARGET_DIR}"
  log_info "回滚备份: ${ROLLBACK_DIR}"
  read -r -p "${PROMPT}继续? (y/N): " CONFIRM || die "已取消"
  [[ "$CONFIRM" =~ ^[Yy]$ ]] || die "已取消"

  backup_transition "$TARGET_DIR" rollback
  run_transition "$TARGET_DIR" "$STAGE" "$ROLLBACK_MODE"
  log_ok "回滚完成，操作前配置备份位于 $BACKUP_DIR"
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

# 检测是否配置了外接数据服务
if [ "$EXTERNAL_DATA_DETECTED" -eq 1 ]; then
  log_warn "检测到当前部署配置了外接数据服务。执行升级后将切换为本地数据服务，不再连接现有的外接数据服务。"
  log_warn "原有外接数据不会被删除；升级完成后，可将原有数据重新导入升级后的本地数据服务。"
fi

# 配置校验
if [ "$EXTERNAL_DATA_DETECTED" -eq 0 ]; then
  validate_env "${TARGET_DIR}/.env" || die "当前 .env 配置校验未通过，请先修正再升级"
fi
render_check "${TARGET_DIR}"

[ -n "$OVERRIDE_FILE" ] && log_info "检测到自定义覆盖文件: ${OVERRIDE_FILE}（升级时将保留）"
if [ -z "$OVERRIDE_FILE" ] && [ -f "${TARGET_DIR}/docker-compose.override.yml" ]; then
  log_warn "检测到 docker-compose.override.yml；升级备份仅识别 .yaml 后缀，建议重命名为 docker-compose.override.yaml"
fi

set -e
prepare_local_template "$TARGET_VERSION"

# 检查数据目录磁盘空间
DATA_PATH_V=$(env_get DATA_PATH "$STAGE/.env")
[ -z "$DATA_PATH_V" ] && DATA_PATH_V="./data"
case "$DATA_PATH_V" in
  /*) CHECK_PATH="$DATA_PATH_V" ;;
  *)  CHECK_PATH="${TARGET_DIR}/${DATA_PATH_V}" ;;
esac
check_disk_space "$CHECK_PATH" \
  "$(vector_disk_recommended "$(vector_replicas "$STAGE/.env")" "$STAGE/.env")" \
  warn \
  "$(vector_disk_per_instance_gib "$STAGE/.env")"

if [ "$CHECK_ONLY" -eq 0 ]; then require_docker; fi
preflight_transition "$STAGE" v2
# 容器状态概览
(cd "${TARGET_DIR}" && docker compose ps) || true

if [ "$CHECK_ONLY" -eq 1 ]; then
  log_ok "升级前检查完成，未做任何修改"
  exit 0
fi

if [ "$EXTERNAL_DATA_DETECTED" -eq 1 ]; then
  log_warn "注意：继续升级后将不再连接现有的外接数据服务，改用本地数据服务（原外接数据可于升级后重新导入）。"
fi
read -r -p "升级将重启服务（${CURRENT_VERSION:-?} → ${TARGET_VERSION}），继续? (y/N): " CONFIRM
[[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "已取消"; exit 1; }

backup_transition "$TARGET_DIR" upgrade
run_transition "$TARGET_DIR" "$STAGE" v2

# 检查新模板是否有新增配置项
MISSING_KEYS=""
while IFS='=' read -r key _; do
  case "$key" in ''|'#'*) continue ;; esac
  grep -qE "^${key}=" "${TARGET_DIR}/.env" || MISSING_KEYS="${MISSING_KEYS} ${key}"
done < "${SCRIPT_DIR}/.env.example"
[ -n "$MISSING_KEYS" ] && log_warn "新版本有新增配置项（当前使用默认值）:${MISSING_KEYS}，如需自定义可参考 ${SCRIPT_DIR}/.env.example"

log_info "正在为 ClickHouse 已有系统日志表设置 7 天保留期..."
apply_system_log_ttl "${TARGET_DIR}"

# ---------------- 6. 完成 ----------------
log_ok "升级完成: ${CURRENT_VERSION:-?} → ${TARGET_VERSION}"
echo "💡 如需回滚，可执行: ./upgrade.sh ${TARGET_DIR} --rollback ${BACKUP_DIR}"
