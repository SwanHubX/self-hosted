#!/bin/bash
# SwanLab Self-Hosted（docker-v2）安装脚本
#
# 用法: ./install.sh [运行目录(默认 ./swanlab)] [-d 数据路径] [-p 暴露端口] [-e .env] [-s 跳过交互] [-o|--offline]
# 示例:
#   ./install.sh                          # 交互式安装到 ./swanlab
#   ./install.sh -s                       # 免交互安装（全部本机部署）
#   ./install.sh ./swanlab -d /data -p 80
#   ./install.sh ./swanlab -o             # 离线安装
#   cp .env.example .env && ./install.sh  # 确认 docker-v2/.env 中的参数后安装
#   ./install.sh -e .env ./swanlab
#
# 配置来源：.env.example 是模板，.env 才是生效配置。install.sh 读取一份 .env 作为输入，
#           生成最终配置到运行目录的 .env；使用 docker-v2/.env 安装时会自动移入运行目录，
#           避免同时维护两份 .env；运行期只读取运行目录的 .env（docker compose 自动加载）
# 流程：环境检查 → 读取 .env 输入 → 收集配置 → 校验配置与镜像 → 写入运行目录 → 启动并等待就绪 → 移入 .env
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
detect_script_language

RUN_DIR="swanlab"
DATA_PATH="./data"
EXPOSE_PORT="8000"
DATA_PATH_SET=0
EXPOSE_PORT_SET=0
SKIP_INPUT=0
OFFLINE=0
ENV_INPUT=""

# 解析命令行参数
while [ $# -gt 0 ]; do
  case "$1" in
    -d) [ -n "${2:-}" ] || die "$(swanlab_msg "选项 -d 需要参数" "Option -d requires an argument")"; DATA_PATH="$2"; DATA_PATH_SET=1; shift 2 ;;
    -p) [ -n "${2:-}" ] || die "$(swanlab_msg "选项 -p 需要参数" "Option -p requires an argument")"; EXPOSE_PORT="$2"; EXPOSE_PORT_SET=1; shift 2 ;;
    -e|--env-file) [ -n "${2:-}" ] || die "$(swanlab_msg "选项 $1 需要参数" "Option $1 requires an argument")"; ENV_INPUT="$2"; shift 2 ;;
    -s) SKIP_INPUT=1; shift ;;
    -y|--yes) SKIP_INPUT=1; shift ;;
    -o|--offline) OFFLINE=1; shift ;;
    -*) die "$(swanlab_msg "无效选项: $1" "Invalid option: $1")" ;;
    *)  RUN_DIR="$1"; shift ;;
  esac
done

SKIP_INPUT_REQUESTED="$SKIP_INPUT"
if [ ! -t 0 ]; then
  SKIP_INPUT=1
fi

echo "${bold}$(swanlab_msg "===== SwanLab Self-Hosted（docker-v2）安装 =====" "===== SwanLab Self-Hosted (docker-v2) Installation =====")${reset}"

# ---- 0. 识别目标目录：全新安装或已有部署 ----
if [ -e "${RUN_DIR}/docker-compose.yaml" ] || [ -L "${RUN_DIR}/docker-compose.yaml" ]; then
  DEPLOYMENT_STATE=$(detect_deployment_state "$RUN_DIR")
  case "$DEPLOYMENT_STATE" in
    legacy)
      die "$(swanlab_msg "检测到旧版 Docker 部署。install.sh 只用于全新部署，不会停止或迁移现有服务。请在维护窗口明确执行：${SCRIPT_DIR}/upgrade.sh ${RUN_DIR}" "Legacy Docker deployment detected. install.sh is for fresh deployments and will not stop or migrate existing services. During a maintenance window, explicitly run: ${SCRIPT_DIR}/upgrade.sh ${RUN_DIR}")"
      ;;
    v2)
      die "$(swanlab_msg "${RUN_DIR} 已是 docker-v2 运行目录，请使用 upgrade.sh 升级；install.sh 不会覆盖已有部署" "${RUN_DIR} is already a docker-v2 run directory. Use upgrade.sh to upgrade; install.sh will not overwrite an existing deployment.")"
      ;;
    unknown)
      die "$(swanlab_msg "${RUN_DIR} 中存在无法识别的 docker-compose.yaml；为避免覆盖存量部署，安装已中止" "Unrecognized docker-compose.yaml in ${RUN_DIR}; installation stopped to avoid overwriting an existing deployment.")"
      ;;
  esac
fi
# ---- 1. 环境检查 ----
require_docker
require_compose_v5
# 检查项目名占用情况
require_project_name_free "${RUN_DIR}"

# ---- 2. 运行目录与 .env 输入解析 ----
RUN_ENV_EXISTS=0
[ -f "${RUN_DIR}/.env" ] && RUN_ENV_EXISTS=1
if [ -e "${RUN_DIR}/docker-compose.yaml" ]; then
  die "$(swanlab_msg "${RUN_DIR} 已存在部署文件，请使用 upgrade.sh 升级或指定其他运行目录" "Deployment files already exist in ${RUN_DIR}. Use upgrade.sh to upgrade or specify another run directory.")"
fi

# 优先级: -e <文件> > docker-v2/.env > 运行目录中已存在的 .env（尚未部署时）> docker-v2/.env.example
ENV_TEMPLATE="${SCRIPT_DIR}/.env.example"
[ -f "$ENV_TEMPLATE" ] || die "$(swanlab_msg "缺少配置模板: ${ENV_TEMPLATE}" "Missing configuration template: ${ENV_TEMPLATE}")"
ENV_FILE=""
SEED_FROM_ENV=0
ENV_SHOULD_MOVE=0
RESUME_CONFIRM=0
if [ -n "$ENV_INPUT" ]; then
  [ -f "$ENV_INPUT" ] || die "$(swanlab_msg "指定的 .env 不存在: ${ENV_INPUT}" "The specified .env file does not exist: ${ENV_INPUT}")"
  ENV_FILE="$ENV_INPUT"; SEED_FROM_ENV=1
elif [ -f "${SCRIPT_DIR}/.env" ]; then
  ENV_FILE="${SCRIPT_DIR}/.env"; SEED_FROM_ENV=1
elif [ "$RUN_ENV_EXISTS" -eq 1 ]; then
  ENV_FILE="${RUN_DIR}/.env"; SEED_FROM_ENV=1
else
  ENV_FILE="$ENV_TEMPLATE"
fi

# 只有直接读取 docker-v2/.env（没有用 -e 指定）时，安装成功后才把它移入运行目录，避免同时保留两份配置
if [ "$SEED_FROM_ENV" -eq 1 ] && [ -z "$ENV_INPUT" ] \
  && [ "$ENV_FILE" -ef "${SCRIPT_DIR}/.env" ] \
  && ! [ "$ENV_FILE" -ef "${RUN_DIR}/.env" ]; then
  ENV_SHOULD_MOVE=1
fi
ENV_INPUT_NOTE=""
[ "$ENV_SHOULD_MOVE" -eq 1 ] && ENV_INPUT_NOTE="，安装成功后原件移入本文件"

if [ "$SEED_FROM_ENV" -eq 1 ]; then
  if [ "$SKIP_INPUT_REQUESTED" -eq 0 ] && [ -t 0 ]; then
    RESUME_CONFIRM=1
  fi
  SKIP_INPUT=1
  if [ "$ENV_SHOULD_MOVE" -eq 1 ]; then
    log_info "$(swanlab_msg "配置输入: ${ENV_FILE}（确认参数后安装；安装成功后将移入 ${RUN_DIR}/.env）" "Configuration input: ${ENV_FILE} (confirm the settings to install; this file will be moved to ${RUN_DIR}/.env after a successful installation)")"
  else
    log_info "$(swanlab_msg "配置输入: ${ENV_FILE}（确认参数后安装；最终写入 ${RUN_DIR}/.env）" "Configuration input: ${ENV_FILE} (confirm the settings to install; the result will be written to ${RUN_DIR}/.env)")"
  fi
else
  log_info "$(swanlab_msg "配置输入: ${ENV_FILE}（模板，无自定义 .env）" "Configuration input: ${ENV_FILE} (template; no custom .env)")"
fi

seed_get() { env_get "$1" "$ENV_FILE"; }
seed_or() { local v; v=$(seed_get "$1"); printf '%s' "${v:-$2}"; }

# Docker socket 路径：.env 中填写了可用路径就使用，留空或路径无效时自动探测
SEED_SOCKET=$(seed_get DOCKER_SOCKET_PATH)
if [ -n "$SEED_SOCKET" ] && [ -S "$SEED_SOCKET" ]; then
  SOCKET_PATH="$SEED_SOCKET"
  log_ok "$(swanlab_msg "Docker socket（来自 .env）: ${SOCKET_PATH}" "Docker socket (from .env): ${SOCKET_PATH}")"
else
  if [ -n "$SEED_SOCKET" ]; then
    log_warn "$(swanlab_msg "配置中的 Docker socket 路径不可用（${SEED_SOCKET}），改为自动探测" "The configured Docker socket path is unavailable (${SEED_SOCKET}); detecting it automatically")"
  fi
  resolve_docker_socket_path
  SOCKET_PATH="${DOCKER_SOCKET_PATH}"
fi

# 命令行参数优先，其次 .env 输入，最后默认值
[ "$DATA_PATH_SET" -eq 1 ] || DATA_PATH=$(seed_or DATA_PATH "./data")
[ "$EXPOSE_PORT_SET" -eq 1 ] || EXPOSE_PORT=$(seed_or EXPOSE_PORT "8000")
TEMPLATE_VERSION=$(env_get SWANLAB_VERSION "$ENV_TEMPLATE")
SWANLAB_VERSION=$(seed_or SWANLAB_VERSION "$TEMPLATE_VERSION")
PUBLIC_HOST=$(seed_or PUBLIC_HOST "")
VECTOR_BUFFER_MAX_SIZE=$(seed_or VECTOR_BUFFER_MAX_SIZE "10737418240")
# 去除路径末尾多余斜杠
# shellcheck disable=SC2001
DATA_PATH=$(echo "$DATA_PATH" | sed 's:/*$::')
[ -n "$DATA_PATH" ] || DATA_PATH="./data"
[ -n "$EXPOSE_PORT" ] || EXPOSE_PORT="8000"
[ -n "$SWANLAB_VERSION" ] || die "$(swanlab_msg "配置中缺少 SWANLAB_VERSION（${ENV_FILE} 与 ${ENV_TEMPLATE} 均为空）" "SWANLAB_VERSION is missing from the configuration (both ${ENV_FILE} and ${ENV_TEMPLATE} are empty)")"

prompt_config_value() {
  local label="$1" current="$2" display="$2" answer
  [ -n "$display" ] || display=$(swanlab_msg "未设置" "not set")
  read -r -p "${label} [${display}]: " answer
  printf '%s' "${answer:-$current}"
}

print_config_summary() {
  echo "   SWANLAB_VERSION: ${SWANLAB_VERSION}"
  echo "   EXPOSE_PORT: ${EXPOSE_PORT}"
  echo "   DATA_PATH: ${DATA_PATH}"
  echo "   PUBLIC_HOST: ${PUBLIC_HOST:-$(swanlab_msg "<未设置>" "<not set>")}"
  echo "   VECTOR_BUFFER_MAX_SIZE: $(swanlab_msg "${VECTOR_BUFFER_MAX_SIZE} 字节" "${VECTOR_BUFFER_MAX_SIZE} bytes")"
}

# ---- 3. 交互收集配置 ----
if [ "$SKIP_INPUT" -eq 0 ]; then
  echo "$(swanlab_msg "请设置安装参数，直接回车保留当前值。" "Set the installation options below. Press Enter to keep the current value.")"
  SWANLAB_VERSION=$(prompt_config_value "$(swanlab_msg "1. SwanLab 版本 SWANLAB_VERSION" "1. SwanLab version (SWANLAB_VERSION)")" "$SWANLAB_VERSION")
  EXPOSE_PORT=$(prompt_config_value "$(swanlab_msg "2. 对外端口 EXPOSE_PORT" "2. Public port (EXPOSE_PORT)")" "$EXPOSE_PORT")
  DATA_PATH=$(prompt_config_value "$(swanlab_msg "3. 数据目录 DATA_PATH" "3. Data directory (DATA_PATH)")" "$DATA_PATH")
  PUBLIC_HOST=$(prompt_config_value "$(swanlab_msg "4. 对外访问域名 PUBLIC_HOST" "4. Public hostname (PUBLIC_HOST)")" "$PUBLIC_HOST")
  echo "$(swanlab_msg "5. Vector 负责接收并缓冲实验指标，再批量写入 ClickHouse" "5. Vector receives and buffers experiment metrics, then writes them to ClickHouse in batches")"
  echo "$(swanlab_msg "以下是每个写入通道的磁盘缓冲上限，共 4 个写入通道，单位为字节" "Set the on-disk buffer limit for each write channel. There are 4 write channels, and the value is in bytes.")"
  VECTOR_BUFFER_MAX_SIZE=$(prompt_config_value "$(swanlab_msg "Vector 缓冲上限 VECTOR_BUFFER_MAX_SIZE（字节）" "Vector buffer limit (VECTOR_BUFFER_MAX_SIZE, in bytes)")" "$VECTOR_BUFFER_MAX_SIZE")

  # 去除路径末尾多余斜杠
  # shellcheck disable=SC2001
  DATA_PATH=$(echo "$DATA_PATH" | sed 's:/*$::')
  [ -n "$DATA_PATH" ] || DATA_PATH="./data"
  [ -n "$EXPOSE_PORT" ] || EXPOSE_PORT="8000"
  [ -n "$SWANLAB_VERSION" ] || die "$(swanlab_msg "SWANLAB_VERSION 不能为空" "SWANLAB_VERSION cannot be empty")"
  case "$EXPOSE_PORT" in
    ''|*[!0-9]*) die "$(swanlab_msg "EXPOSE_PORT 必须为 1 到 65535 的整数（当前: '${EXPOSE_PORT}'）" "EXPOSE_PORT must be an integer from 1 to 65535 (current: '${EXPOSE_PORT}')")" ;;
  esac
  [ "${#EXPOSE_PORT}" -le 5 ] && [ "$EXPOSE_PORT" -ge 1 ] && [ "$EXPOSE_PORT" -le 65535 ] \
    || die "$(swanlab_msg "EXPOSE_PORT 必须为 1 到 65535 的整数（当前: '${EXPOSE_PORT}'）" "EXPOSE_PORT must be an integer from 1 to 65535 (current: '${EXPOSE_PORT}')")"
  case "$VECTOR_BUFFER_MAX_SIZE" in
    ''|*[!0-9]*) die "$(swanlab_msg "VECTOR_BUFFER_MAX_SIZE 必须为正整数，单位为字节（当前: '${VECTOR_BUFFER_MAX_SIZE}'）" "VECTOR_BUFFER_MAX_SIZE must be a positive integer in bytes (current: '${VECTOR_BUFFER_MAX_SIZE}')")" ;;
  esac
  awk -v size="$VECTOR_BUFFER_MAX_SIZE" -v min="$VECTOR_BUFFER_MIN_BYTES" 'BEGIN { exit !(size >= min) }' \
    || die "$(swanlab_msg "VECTOR_BUFFER_MAX_SIZE 不得小于 ${VECTOR_BUFFER_MIN_BYTES} 字节（256 MiB + 32 字节）" "VECTOR_BUFFER_MAX_SIZE must be at least ${VECTOR_BUFFER_MIN_BYTES} bytes (256 MiB + 32 bytes)")"

  echo "$(swanlab_msg "   本次安装参数:" "   Installation settings:")"
  print_config_summary
elif [ "$RESUME_CONFIRM" -eq 1 ]; then
  log_info "$(swanlab_msg "检测到已有 .env，将先校验配置，再显示参数供确认" "Existing .env file detected. The configuration will be validated first, then displayed for confirmation.")"
fi

SEED_PROJECT=$(seed_get COMPOSE_PROJECT_NAME)
if [ -n "$SEED_PROJECT" ] && [ "$SEED_PROJECT" != "swanlab" ]; then
  log_warn "$(swanlab_msg "COMPOSE_PROJECT_NAME 固定为 swanlab（忽略 .env 中的 ${SEED_PROJECT}）" "COMPOSE_PROJECT_NAME is fixed to swanlab (ignoring ${SEED_PROJECT} in .env)")"
fi

# 版本：以交互输入或 .env 为准，为空时回落到模板；落后于模板时提示
[ -n "$SWANLAB_VERSION" ] || die "$(swanlab_msg "配置中缺少 SWANLAB_VERSION（${ENV_FILE} 与 ${ENV_TEMPLATE} 均为空）" "SWANLAB_VERSION is missing from the configuration (both ${ENV_FILE} and ${ENV_TEMPLATE} are empty)")"
if [ "$SEED_FROM_ENV" -eq 1 ] && [ -n "$TEMPLATE_VERSION" ] && [ "$SWANLAB_VERSION" != "$TEMPLATE_VERSION" ]; then
  log_warn "$(swanlab_msg "SWANLAB_VERSION=${SWANLAB_VERSION} 与当前模板版本 ${TEMPLATE_VERSION} 不同，本次按 .env 中的版本安装" "SWANLAB_VERSION=${SWANLAB_VERSION} differs from the current template version ${TEMPLATE_VERSION}; this installation will use the version specified in .env")"
fi

# ---- 5. 在临时目录生成配置并预检（校验与镜像准备通过后再落盘到运行目录）----
STAGE_DIR=$(mktemp -d) || die "$(swanlab_msg "创建临时目录失败" "Failed to create a temporary directory")"
# shellcheck disable=SC2064
trap "rm -rf '${STAGE_DIR}'" EXIT

STAGE_ENV="${STAGE_DIR}/.env"
{
  echo "# 由 install.sh 生成于 $(date '+%Y-%m-%d %H:%M:%S')（输入: ${ENV_FILE}${ENV_INPUT_NOTE}）"
  awk 'NR==1 && /^# 由 install\.sh 生成于 / { next } { print }' "$ENV_FILE"
} > "$STAGE_ENV"
# 输入文件缺少的键用模板补齐（手工精简的 .env 也能安装）
env_fill_missing "$ENV_TEMPLATE" "$STAGE_ENV"

# 由脚本决定的项
env_apply COMPOSE_PROJECT_NAME "swanlab" "$STAGE_ENV"
env_apply SWANLAB_VERSION "$SWANLAB_VERSION" "$STAGE_ENV"
env_apply EXPOSE_PORT "$EXPOSE_PORT" "$STAGE_ENV"
env_apply DATA_PATH "$DATA_PATH" "$STAGE_ENV"
env_apply PUBLIC_HOST "$PUBLIC_HOST" "$STAGE_ENV"
env_apply VECTOR_BUFFER_MAX_SIZE "$VECTOR_BUFFER_MAX_SIZE" "$STAGE_ENV"
env_apply DOCKER_SOCKET_PATH "$SOCKET_PATH" "$STAGE_ENV"

for key in "${DATA_PASSWORD_KEYS[@]}"; do
  if [ -z "$(env_get "$key" "$STAGE_ENV")" ]; then
    env_set "$key" "$(random_password)" "$STAGE_ENV"
  fi
done

cp "${SCRIPT_DIR}/docker-compose.yaml" "${STAGE_DIR}/docker-compose.yaml"
VECTOR_REPLICAS=$(vector_replicas "$STAGE_ENV")
render_vector_compose "${STAGE_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$VECTOR_REPLICAS"

# ---- 6. 配置校验 ----
validate_env "$STAGE_ENV" || die "$(swanlab_msg "配置校验未通过，请修正 ${ENV_FILE} 后重试" "Configuration validation failed. Fix ${ENV_FILE} and try again.")"
render_check "$STAGE_DIR" "${ENV_FILE}"

# 让 Compose 处理 .env 的引号、注释和变量替换。相对路径按最终运行目录解释。
EFFECTIVE_DATA_PATH=$(cd "$STAGE_DIR" && docker compose config --environment |
  awk '/^DATA_PATH=/ { print substr($0, 11); found=1 } END { if (!found) exit 1 }') \
  || die "$(swanlab_msg "无法解析 Compose 数据目录" "Failed to resolve the Compose data directory")"
# 运行目录必须存在，文件系统才能沿 ../ 检查相邻目录中的数据。
mkdir -p "$RUN_DIR" || die "$(swanlab_msg "无法创建运行目录" "Failed to create run directory")"
DISK_CHECK_PATH=$(resolve_deployment_data_root "$RUN_DIR" "${EFFECTIVE_DATA_PATH:-./data}")
if deployment_data_root_has_data "$DISK_CHECK_PATH"; then
  die "$(swanlab_msg "在 ${DISK_CHECK_PATH} 检测到存量数据，但 ${RUN_DIR} 缺少可识别的旧版部署文件。为避免新凭据无法打开既有数据库或遗漏 Redis 持久化转换，安装已中止；请恢复原 .env 与 docker-compose.yaml 后重试" "Existing data was found at ${DISK_CHECK_PATH}, but ${RUN_DIR} has no recognizable legacy deployment files. Installation stopped to avoid opening existing databases with new credentials or skipping the Redis persistence conversion. Restore the original .env and docker-compose.yaml, then retry.")"
fi

# ---- 6.1 磁盘空间检查 ----
DISK_VECTOR=$(vector_replicas "$ENV_FILE")
if [ "$SKIP_INPUT" -eq 0 ]; then
  DISK_PER_VECTOR=$(awk -v b="$VECTOR_BUFFER_MAX_SIZE" 'BEGIN { g = int((b * 4 + 1073741823) / 1073741824); print (g < 1 ? 1 : g) }')
  DISK_RECOMMENDED=$((DISK_VECTOR * DISK_PER_VECTOR + VECTOR_DISK_MIN_FREE_GIB))
else
  DISK_PER_VECTOR=$(vector_disk_per_instance_gib "$ENV_FILE")
  DISK_RECOMMENDED=$(vector_disk_recommended "$DISK_VECTOR" "$ENV_FILE")
fi
if [ "$SKIP_INPUT" -eq 1 ]; then
  check_disk_space "$DISK_CHECK_PATH" "$DISK_RECOMMENDED" warn "$DISK_PER_VECTOR"
else
  check_disk_space "$DISK_CHECK_PATH" "$DISK_RECOMMENDED" confirm "$DISK_PER_VECTOR"
fi

if [ "$RESUME_CONFIRM" -eq 1 ]; then
  echo "$(swanlab_msg "检测到已有 .env 配置，校验通过。请确认本次安装参数：" "Existing .env configuration detected and validated. Confirm the installation settings:")"
  print_config_summary
  read -r -p "$(swanlab_msg "以上配置确认无误并继续安装? (Y/n): " "Are these settings correct? Continue with installation? (Y/n): ")" ANS
  if [ -n "$ANS" ] && [[ ! "$ANS" =~ ^[Yy]$ ]]; then
    log_info "$(swanlab_msg "已停止安装。修改 ${ENV_FILE} 后重新执行 install.sh 即可继续。" "Installation stopped. Edit ${ENV_FILE} and run install.sh again to continue.")"
    exit 0
  fi
fi

# ---- 7. 拉取镜像 ----
pull_images "${STAGE_DIR}" "${OFFLINE}" \
  || die "$(swanlab_msg "镜像不可用。离线环境请先使用 scripts/pull-images.sh --save 打包，在目标机 docker load 后加 -o 重试" "Images are unavailable. For an offline environment, first package them with scripts/pull-images.sh --save, load them on the target machine with docker load, and try again with -o.")"

# ---- 8. 写入运行目录 ----
log_info "$(swanlab_msg "生成运行目录配置 ${RUN_DIR}/.env（来源: ${ENV_FILE}）" "Generating ${RUN_DIR}/.env from ${ENV_FILE}")"
chmod 600 "$STAGE_ENV"
mv "$STAGE_ENV" "${RUN_DIR}/.env"
chmod 600 "${RUN_DIR}/.env"
mv "${STAGE_DIR}/docker-compose.yaml" "${RUN_DIR}/docker-compose.yaml"
mv "${STAGE_DIR}/docker-compose.vector.yaml" "${RUN_DIR}/docker-compose.vector.yaml"
rm -rf "${RUN_DIR}/config"
cp -R "${SCRIPT_DIR}/config" "${RUN_DIR}/config"
rm -rf "$STAGE_DIR"
trap - EXIT
log_ok "$(swanlab_msg "已生成配置文件到 ${RUN_DIR}（Vector 实例数: ${VECTOR_REPLICAS}）" "Generated configuration files in ${RUN_DIR} (Vector instances: ${VECTOR_REPLICAS})")"

# ---- 9. 启动服务 ----
log_info "$(swanlab_msg "正在启动服务..." "Starting services...")"
compose_up "${RUN_DIR}" || die "$(swanlab_msg "服务启动失败（docker compose up -d）" "Failed to start services (docker compose up -d)")"
wait_services_healthy "${RUN_DIR}" || exit 1

# 服务正常后再删除安装时使用的 .env 文件
ENV_MOVED=0
if [ "$ENV_SHOULD_MOVE" -eq 1 ] && [ -f "$ENV_FILE" ] && ! [ "$ENV_FILE" -ef "${RUN_DIR}/.env" ]; then
  if rm -f "$ENV_FILE"; then
    ENV_MOVED=1
    log_ok "$(swanlab_msg "已将 ${ENV_FILE} 移入 ${RUN_DIR}/.env（原位置不再保留，后续请直接修改 ${RUN_DIR}/.env）" "Moved ${ENV_FILE} to ${RUN_DIR}/.env (the original location is no longer kept; edit ${RUN_DIR}/.env from now on)")"
  else
    log_warn "$(swanlab_msg "未能删除 ${ENV_FILE}，请自行删除，避免同时保留两份配置" "Could not move ${ENV_FILE}. Delete it yourself to avoid keeping two copies of the configuration.")"
  fi
fi

# ---- 10. 完成提示 ----
echo "${green}${bold}"
cat <<'BANNER'
   _____                    _           _
  / ____|                  | |         | |
 | (_____      ____ _ _ __ | |     __ _| |__
  \___ \ \ /\ / / _` | '_ \| |    / _` | '_ \
  ____) \ V  V / (_| | | | | |___| (_| | |_) |
 |_____/ \_/\_/ \__,_|_| |_|______\__,_|_.__/
BANNER
echo " Self-Hosted Docker-V2 v${SWANLAB_VERSION} - @SwanLab"
echo "${reset}"
print_access_urls "$EXPOSE_PORT"
echo "$(swanlab_msg "📁 运行目录: ${RUN_DIR}（配置: ${RUN_DIR}/.env，数据: ${DATA_PATH}）" "📁 Run directory: ${RUN_DIR} (configuration: ${RUN_DIR}/.env, data: ${DATA_PATH})")"
if [ "$ENV_MOVED" -eq 1 ]; then
  echo "$(swanlab_msg "🧾 配置来源: 原 ${ENV_FILE} 已移入 ${RUN_DIR}/.env（日常调整请直接修改 ${RUN_DIR}/.env）" "🧾 Configuration source: the original ${ENV_FILE} was moved to ${RUN_DIR}/.env (edit ${RUN_DIR}/.env for future changes)")"
elif [ "$SEED_FROM_ENV" -eq 1 ]; then
  echo "$(swanlab_msg "🧾 配置输入: ${ENV_FILE}（仅安装时读取，已写入 ${RUN_DIR}/.env；日常调整请改运行目录的 .env）" "🧾 Configuration input: ${ENV_FILE} (read only during installation and written to ${RUN_DIR}/.env; edit the .env file in the run directory for future changes)")"
fi
echo "$(swanlab_msg "🔧 常用操作:" "🔧 Common operations:")"
echo "$(swanlab_msg "   - 调整业务副本数: 修改 ${RUN_DIR}/.env 中的 *_REPLICAS 后执行 docker compose up -d" "   - Change application replicas: update *_REPLICAS in ${RUN_DIR}/.env, then run docker compose up -d")"
echo "$(swanlab_msg "   - 调整 Vector 实例数: ${SCRIPT_DIR}/configure.sh ${RUN_DIR} --vector <N>" "   - Change the number of Vector instances: ${SCRIPT_DIR}/configure.sh ${RUN_DIR} --vector <N>")"
echo "$(swanlab_msg "   - 升级版本: ${SCRIPT_DIR}/upgrade.sh ${RUN_DIR}" "   - Upgrade: ${SCRIPT_DIR}/upgrade.sh ${RUN_DIR}")"
echo "$(swanlab_msg "   - 状态检查: ${SCRIPT_DIR}/check.sh ${RUN_DIR}" "   - Check status: ${SCRIPT_DIR}/check.sh ${RUN_DIR}")"
echo "$(swanlab_msg "💡 Vector 当前运行 ${VECTOR_REPLICAS} 个实例；扩缩容请使用 configure.sh --vector <N>，请勿使用 --scale" "💡 Vector is running ${VECTOR_REPLICAS} instance(s). To scale, use configure.sh --vector <N>; do not use --scale.")"
echo "$(swanlab_msg "🗒️  本机 ClickHouse 系统日志已默认关闭（崩溃日志保留 7 天）" "🗒️  System logs are disabled by default for local ClickHouse (crash logs are kept for 7 days)")"
