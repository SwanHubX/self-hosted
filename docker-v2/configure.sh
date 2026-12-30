#!/bin/bash
# SwanLab Self-Hosted（docker-v2）配置调整脚本
#
# 用法: ./configure.sh [运行目录(默认 ./swanlab)] [--status] [--vector N]
#   --status    仅查看 Vector 实例数
#   --vector N  仅调整 Vector 实例数（请勿使用 docker compose --scale）
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TARGET_DIR=""
STATUS_ONLY=0
VECTOR_NEW=""

POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --status) STATUS_ONLY=1; shift ;;
    --vector) [ -n "${2:-}" ] || die "--vector 需要实例数"; VECTOR_NEW="$2"; shift 2 ;;
    -*) die "未知选项: $1" ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
[ ${#POSITIONAL[@]} -gt 0 ] && TARGET_DIR="${POSITIONAL[0]}"
if [ -z "$TARGET_DIR" ]; then
  if TARGET_DIR=$(discover_deployment_dir v2); then
    log_info "已找到运行目录: ${TARGET_DIR}"
  else
    discovery_status=$?
    [ "$discovery_status" -ne 2 ] || die "自动发现到多个 docker-v2 运行目录，请通过位置参数明确指定其中一个"
    TARGET_DIR="${SCRIPT_DIR}/swanlab"
  fi
fi

echo "${bold}===== SwanLab Self-Hosted（docker-v2）配置调整 =====${reset}"

ENV_FILE="${TARGET_DIR}/.env"
{ [ -f "$ENV_FILE" ] && [ -f "${TARGET_DIR}/docker-compose.yaml" ]; } \
  || die "${TARGET_DIR} 不是有效的运行目录（缺少 .env 或 docker-compose.yaml），请先运行 install.sh"

CUR_VECTOR=$(vector_replicas "$ENV_FILE")

echo "${bold}----- 当前配置 -----${reset}"
echo "  Vector 实例: ${CUR_VECTOR} 个"

if [ "$STATUS_ONLY" -eq 1 ]; then
  echo
  echo "（只读模式，未做变更）"
  exit 0
fi

if [ ! -t 0 ]; then
  die "调整 Vector 实例数需要交互终端"
fi

if [ -z "$VECTOR_NEW" ]; then
  echo "  每个 Vector 实例约需 $(vector_disk_per_instance_gib "$ENV_FILE") GiB 缓冲空间，扩容前请确认磁盘余量"
  read -r -p "Vector 实例数 [${CUR_VECTOR}]（直接回车保持不变）: " ANS_VECTOR
  VECTOR_NEW="${ANS_VECTOR:-$CUR_VECTOR}"
fi
VECTOR_NEW=$(printf '%s' "$VECTOR_NEW" | tr -d '[:space:]')
case "$VECTOR_NEW" in *[!0-9]*) die "Vector 实例数必须为整数（当前: '${VECTOR_NEW}'）" ;; esac
[ "$VECTOR_NEW" -ge 1 ] || die "Vector 实例数至少为 1"

if [ "$VECTOR_NEW" -eq "$CUR_VECTOR" ]; then
  echo "未做任何变更"
  exit 0
fi

# 变更操作需要 Docker 服务运行
require_docker
require_compose_v5

# 变更前备份 .env
BACKUP_DIR="${TARGET_DIR}/backups/pre-configure-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"
cp "$ENV_FILE" "$BACKUP_DIR/.env"

echo "  Vector 实例: ${CUR_VECTOR} → ${VECTOR_NEW}"
validate_env "$ENV_FILE" || die "配置校验未通过"
up_args=()
if [ "$VECTOR_NEW" -lt "$CUR_VECTOR" ]; then
  up_args+=(--remove-orphans)
  proj=$(env_get COMPOSE_PROJECT_NAME "$ENV_FILE")
  if [ -n "$proj" ] && foreign_project_container "$TARGET_DIR" "$proj"; then
    die "项目 ${proj} 存在其他目录创建的容器: ${FOREIGN_CONTAINER}（${FOREIGN_WD}），请先停止该部署后重试"
  fi
  log_info "缩减 Vector 实例前，正在暂停写入并等待缓冲数据发送完成..."
  pause_house "$TARGET_DIR" || die "暂停数据写入失败，实例数未变更，请排查后重试"
  if ! wait_vector_buffers_drained "$TARGET_DIR"; then
    log_warn "当前缓冲积压情况："
    vector_buffer_report "$TARGET_DIR" || true
    log_warn "正在恢复数据写入服务（配置未变更）..."
    resume_house "$TARGET_DIR" \
      || log_err "恢复写入服务失败，请手动执行: cd ${TARGET_DIR} && docker compose start swanlab-house"
    die "Vector 实例数未变更，请检查 ClickHouse 状态与 Vector 日志后重试"
  fi
fi

env_set VECTOR_REPLICAS "$VECTOR_NEW" "$ENV_FILE"
render_vector_services "$TARGET_DIR" "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" \
  || die "生成 Vector 配置失败，请检查模板文件与 ${ENV_FILE}"
render_check "$TARGET_DIR"

echo
read -r -p "是否立即执行 docker compose up -d 使配置生效? (Y/n): " ANS_UP
if [[ -z "$ANS_UP" || "$ANS_UP" =~ ^[Yy]$ ]]; then
  log_info "正在应用配置并重建受影响服务..."
  compose_up "$TARGET_DIR" "${up_args[@]}" \
    || die "服务启动失败，新配置已写入 ${ENV_FILE}，排查后可手动执行 docker compose up -d ${up_args[*]}"
  wait_services_healthy "${TARGET_DIR}" || exit 1
  log_ok "配置已生效（原配置备份于 ${BACKUP_DIR}）"
else
  log_info "已跳过立即生效；配置已写入 ${ENV_FILE}，可手动执行 cd ${TARGET_DIR} && docker compose up -d ${up_args[*]}"
  if [ "$VECTOR_NEW" -lt "$CUR_VECTOR" ]; then
    log_warn "提示：数据写入服务当前处于暂停状态，执行上述命令后会自动恢复"
  fi
fi
