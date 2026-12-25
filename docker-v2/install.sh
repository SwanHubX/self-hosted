#!/bin/bash
# SwanLab Self-Hosted（docker-v2）安装脚本
#
# 用法: ./install.sh [运行目录(默认 ./swanlab)] [-d 数据路径] [-p 暴露端口] [-e .env] [-s 跳过交互] [-o|--offline]
# 示例:
#   ./install.sh                          # 交互式安装到 ./swanlab
#   ./install.sh -s                       # 免交互安装（全部本机部署）
#   ./install.sh /opt/swanlab -d /data -p 80
#   ./install.sh /opt/swanlab -o          # 离线安装
#   cp .env.example .env && ./install.sh  # 确认 docker-v2/.env 中的参数后安装
#   ./install.sh -e /opt/my.env /opt/swanlab
#
# 配置来源：.env.example 是模板，.env 才是生效配置。install.sh 读取一份 .env 作为输入，
#           生成最终配置到运行目录的 .env；使用 docker-v2/.env 安装时会自动移入运行目录，
#           避免同时维护两份 .env；运行期只读取运行目录的 .env（docker compose 自动加载）
# 流程：环境检查 → 读取 .env 输入 → 收集配置 → 校验配置与镜像 → 写入运行目录 → 启动并等待就绪 → 移入 .env
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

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
    -d) [ -n "${2:-}" ] || die "选项 -d 需要参数"; DATA_PATH="$2"; DATA_PATH_SET=1; shift 2 ;;
    -p) [ -n "${2:-}" ] || die "选项 -p 需要参数"; EXPOSE_PORT="$2"; EXPOSE_PORT_SET=1; shift 2 ;;
    -e|--env-file) [ -n "${2:-}" ] || die "选项 $1 需要参数"; ENV_INPUT="$2"; shift 2 ;;
    -s) SKIP_INPUT=1; shift ;;
    -o|--offline) OFFLINE=1; shift ;;
    -*) die "无效选项: $1" ;;
    *)  RUN_DIR="$1"; shift ;;
  esac
done

SKIP_INPUT_REQUESTED="$SKIP_INPUT"
if [ ! -t 0 ]; then
  SKIP_INPUT=1
fi

echo "${bold}===== SwanLab Self-Hosted（docker-v2）安装 =====${reset}"

# ---- 1. 环境检查 ----
require_docker
require_compose_v5
# 检查项目名占用情况
require_project_name_free "${RUN_DIR}"

# ---- 2. 运行目录与 .env 输入解析 ----
RUN_ENV_EXISTS=0
[ -f "${RUN_DIR}/.env" ] && RUN_ENV_EXISTS=1
if [ -e "${RUN_DIR}/docker-compose.yaml" ]; then
  die "${RUN_DIR} 已存在部署文件，请使用 upgrade.sh 升级或指定其他运行目录"
fi

# 优先级: -e <文件> > docker-v2/.env > 运行目录中已存在的 .env（尚未部署时）> docker-v2/.env.example
ENV_TEMPLATE="${SCRIPT_DIR}/.env.example"
[ -f "$ENV_TEMPLATE" ] || die "缺少配置模板: ${ENV_TEMPLATE}"
ENV_FILE=""
SEED_FROM_ENV=0
ENV_SHOULD_MOVE=0
RESUME_CONFIRM=0
if [ -n "$ENV_INPUT" ]; then
  [ -f "$ENV_INPUT" ] || die "指定的 .env 不存在: ${ENV_INPUT}"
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
    log_info "配置输入: ${ENV_FILE}（确认参数后安装；安装成功后将移入 ${RUN_DIR}/.env）"
  else
    log_info "配置输入: ${ENV_FILE}（确认参数后安装；最终写入 ${RUN_DIR}/.env）"
  fi
else
  log_info "配置输入: ${ENV_FILE}（模板，无自定义 .env）"
fi

seed_get() { env_get "$1" "$ENV_FILE"; }
seed_or() { local v; v=$(seed_get "$1"); printf '%s' "${v:-$2}"; }

# Docker socket 路径：.env 中填写了可用路径就使用，留空或路径无效时自动探测
SEED_SOCKET=$(seed_get DOCKER_SOCKET_PATH)
if [ -n "$SEED_SOCKET" ] && [ -S "$SEED_SOCKET" ]; then
  SOCKET_PATH="$SEED_SOCKET"
  log_ok "Docker socket（来自 .env）: ${SOCKET_PATH}"
else
  if [ -n "$SEED_SOCKET" ]; then
    log_warn "配置中的 Docker socket 路径不可用（${SEED_SOCKET}），改为自动探测"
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
[ -n "$SWANLAB_VERSION" ] || die "配置中缺少 SWANLAB_VERSION（${ENV_FILE} 与 ${ENV_TEMPLATE} 均为空）"

prompt_config_value() {
  local label="$1" current="$2" display="$2" answer
  [ -n "$display" ] || display="未设置"
  read -r -p "${label} [${display}]: " answer
  printf '%s' "${answer:-$current}"
}

print_config_summary() {
  echo "   SWANLAB_VERSION: ${SWANLAB_VERSION}"
  echo "   EXPOSE_PORT: ${EXPOSE_PORT}"
  echo "   DATA_PATH: ${DATA_PATH}"
  echo "   PUBLIC_HOST: ${PUBLIC_HOST:-<未设置>}"
  echo "   VECTOR_BUFFER_MAX_SIZE: ${VECTOR_BUFFER_MAX_SIZE} 字节"

  if [ "${1:-0}" -eq 1 ]; then
    local key value
    echo "   外接数据存储配置（来自 ${ENV_FILE}）:"
    for key in \
      DATABASE_URL DATABASE_URL_REPLICA REDIS_URL \
      CLICKHOUSE_HOST CLICKHOUSE_HTTP_PORT CLICKHOUSE_TCP_PORT CLICKHOUSE_DATABASE CLICKHOUSE_USER CLICKHOUSE_PASSWORD \
      SS_STORAGE_TYPE \
      S3_PUBLIC_ENDPOINT S3_PUBLIC_REGION S3_PUBLIC_PORT S3_PUBLIC_USE_SSL S3_PUBLIC_PATH_STYLE S3_PUBLIC_BUCKET S3_PUBLIC_DOMAIN \
      S3_PRIVATE_ENDPOINT S3_PRIVATE_REGION S3_PRIVATE_PORT S3_PRIVATE_USE_SSL S3_PRIVATE_PATH_STYLE S3_PRIVATE_BUCKET \
      S3_ACCESS_KEY S3_SECRET_KEY; do
      value=$(seed_get "$key")
      case "$key" in
        CLICKHOUSE_PASSWORD|S3_ACCESS_KEY|S3_SECRET_KEY)
          [ -n "$value" ] && value="<已设置，已隐藏>" || value="<未设置>"
          ;;
        *)
          if [ -n "$value" ]; then
            value=$(printf '%s' "$value" | sed -E \
              -e 's#(://[^:/@]+:)[^/@[:space:]]+@#\1***@#g' \
              -e 's#(://)[^:/@[:space:]]+@#\1***@#g' \
              -e 's#([?&]([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt])=)[^&[:space:]]*#\1***#g')
          else
            value="<未设置>"
          fi
          ;;
      esac
      echo "     ${key}: ${value}"
    done
  fi
}

# ---- 3. 交互收集配置 ----
PG_EXTERNAL=0; REDIS_EXTERNAL=0; CH_EXTERNAL=0; S3_EXTERNAL=0
PREPARE_EXTERNAL=0

if [ "$SKIP_INPUT" -eq 0 ]; then
  echo "请设置安装参数，直接回车保留当前值。"
  SWANLAB_VERSION=$(prompt_config_value "1. SwanLab 版本 SWANLAB_VERSION" "$SWANLAB_VERSION")
  EXPOSE_PORT=$(prompt_config_value "2. 对外端口 EXPOSE_PORT" "$EXPOSE_PORT")
  DATA_PATH=$(prompt_config_value "3. 数据目录 DATA_PATH" "$DATA_PATH")
  PUBLIC_HOST=$(prompt_config_value "4. 对外访问域名 PUBLIC_HOST" "$PUBLIC_HOST")
  echo "5. Vector 负责接收并缓冲实验指标，再批量写入 ClickHouse"
  echo "以下是每个写入通道的磁盘缓冲上限，共 4 个写入通道，单位为字节"
  VECTOR_BUFFER_MAX_SIZE=$(prompt_config_value "Vector 缓冲上限 VECTOR_BUFFER_MAX_SIZE（字节）" "$VECTOR_BUFFER_MAX_SIZE")

  # 去除路径末尾多余斜杠
  # shellcheck disable=SC2001
  DATA_PATH=$(echo "$DATA_PATH" | sed 's:/*$::')
  [ -n "$DATA_PATH" ] || DATA_PATH="./data"
  [ -n "$EXPOSE_PORT" ] || EXPOSE_PORT="8000"
  [ -n "$SWANLAB_VERSION" ] || die "SWANLAB_VERSION 不能为空"
  case "$EXPOSE_PORT" in
    ''|*[!0-9]*) die "EXPOSE_PORT 必须为 1 到 65535 的整数（当前: '${EXPOSE_PORT}'）" ;;
  esac
  [ "${#EXPOSE_PORT}" -le 5 ] && [ "$EXPOSE_PORT" -ge 1 ] && [ "$EXPOSE_PORT" -le 65535 ] \
    || die "EXPOSE_PORT 必须为 1 到 65535 的整数（当前: '${EXPOSE_PORT}'）"
  case "$VECTOR_BUFFER_MAX_SIZE" in
    ''|*[!0-9]*) die "VECTOR_BUFFER_MAX_SIZE 必须为正整数，单位为字节（当前: '${VECTOR_BUFFER_MAX_SIZE}'）" ;;
  esac
  awk -v size="$VECTOR_BUFFER_MAX_SIZE" -v min="$VECTOR_BUFFER_MIN_BYTES" 'BEGIN { exit !(size >= min) }' \
    || die "VECTOR_BUFFER_MAX_SIZE 不得小于 ${VECTOR_BUFFER_MIN_BYTES} 字节（256 MiB + 32 字节）"

  echo "   本次安装参数:"
  print_config_summary
  read -r -p "6. 是否需要外接数据库或对象存储? (y/N): " ANS
  [[ "$ANS" =~ ^[Yy]$ ]] && PREPARE_EXTERNAL=1
elif [ "$SEED_FROM_ENV" -eq 1 ]; then
  if [ "$RESUME_CONFIRM" -eq 1 ]; then
    log_info "检测到已有 .env，将先校验配置，再显示参数供确认"
  fi
  log_info "数据服务形态按 ${ENV_FILE} 中的连接配置确定（本机 / 外接）"
else
  log_info "免交互模式：数据服务默认全部本机部署"
fi

if [ "$PREPARE_EXTERNAL" -eq 1 ]; then
  [ ! -e "${SCRIPT_DIR}/.env" ] || die "配置文件已存在: ${SCRIPT_DIR}/.env，请修改该文件后重新执行 install.sh"
  cp "$ENV_TEMPLATE" "${SCRIPT_DIR}/.env" || die "创建 ${SCRIPT_DIR}/.env 失败"
  chmod 600 "${SCRIPT_DIR}/.env"
  env_apply SWANLAB_VERSION "$SWANLAB_VERSION" "${SCRIPT_DIR}/.env"
  env_apply EXPOSE_PORT "$EXPOSE_PORT" "${SCRIPT_DIR}/.env"
  env_apply DATA_PATH "$DATA_PATH" "${SCRIPT_DIR}/.env"
  env_apply PUBLIC_HOST "$PUBLIC_HOST" "${SCRIPT_DIR}/.env"
  env_apply VECTOR_BUFFER_MAX_SIZE "$VECTOR_BUFFER_MAX_SIZE" "${SCRIPT_DIR}/.env"
  env_apply DOCKER_SOCKET_PATH "$SOCKET_PATH" "${SCRIPT_DIR}/.env"
  log_ok "已生成配置文件 ${SCRIPT_DIR}/.env"
  echo "请在 .env 中填写外接服务配置（DATABASE_URL、REDIS_URL、CLICKHOUSE_*、S3_*），保存后重新执行 ./install.sh。"
  exit 0
fi

# ---- 3.5 磁盘空间检查 ----
case "$DATA_PATH" in
  /*) DISK_CHECK_PATH="$DATA_PATH" ;;
  *)  DISK_CHECK_PATH="${RUN_DIR}/${DATA_PATH}" ;;
esac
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

# 收集外部服务参数（非交互从 .env 输入读取；交互模式按用户选择逐项收集）
if [ "$SKIP_INPUT" -eq 1 ]; then
  DATABASE_URL=$(seed_or DATABASE_URL "")
  DATABASE_URL_REPLICA=$(seed_or DATABASE_URL_REPLICA "")
  REDIS_URL=$(seed_or REDIS_URL "")
  CH_HOST=$(seed_or CLICKHOUSE_HOST "")
  CH_HTTP_PORT=$(seed_or CLICKHOUSE_HTTP_PORT "8123")
  CH_TCP_PORT=$(seed_or CLICKHOUSE_TCP_PORT "9000")
  CH_DATABASE=$(seed_or CLICKHOUSE_DATABASE "app")
  CH_USER=$(seed_or CLICKHOUSE_USER "")
  SS_STORAGE_TYPE=$(seed_or SS_STORAGE_TYPE "")
  S3_PUBLIC_ENDPOINT=$(seed_or S3_PUBLIC_ENDPOINT "")
  S3_PRIVATE_ENDPOINT=$(seed_or S3_PRIVATE_ENDPOINT "")
  S3_ACCESS_KEY=$(seed_or S3_ACCESS_KEY "")
  S3_SECRET_KEY=$(seed_or S3_SECRET_KEY "")
  S3_REGION=$(seed_or S3_PUBLIC_REGION "")
  S3_PUBLIC_DOMAIN=$(seed_or S3_PUBLIC_DOMAIN "")
  S3_USE_SSL=$(seed_or S3_PUBLIC_USE_SSL "false")
  S3_PORT=$(seed_or S3_PUBLIC_PORT "9000")
  S3_PUBLIC_BUCKET=$(seed_or S3_PUBLIC_BUCKET "swanlab-public")
  S3_PRIVATE_BUCKET=$(seed_or S3_PRIVATE_BUCKET "swanlab-private")
  S3_PATH_STYLE=$(seed_or S3_PUBLIC_PATH_STYLE "true")
else
  DATABASE_URL=""; DATABASE_URL_REPLICA=""; REDIS_URL=""
  CH_HOST=""; CH_HTTP_PORT="8123"; CH_TCP_PORT="9000"; CH_DATABASE="app"; CH_USER=""
  SS_STORAGE_TYPE=""
  S3_PUBLIC_ENDPOINT=""; S3_PRIVATE_ENDPOINT=""; S3_ACCESS_KEY=""; S3_SECRET_KEY=""
  S3_REGION=""; S3_PUBLIC_DOMAIN=""; S3_USE_SSL="false"; S3_PORT="9000"
  S3_PUBLIC_BUCKET="swanlab-public"; S3_PRIVATE_BUCKET="swanlab-private"
  S3_PATH_STYLE="true"
fi

if [ "$PG_EXTERNAL" -eq 1 ] && [ "$SKIP_INPUT" -eq 0 ]; then
  read -r -p "   PostgreSQL 连接串 DATABASE_URL: " DATABASE_URL
  [ -z "$DATABASE_URL" ] && die "外接 PostgreSQL 必须提供 DATABASE_URL"
  read -r -p "   只读副本连接串 DATABASE_URL_REPLICA (回车同主库): " DATABASE_URL_REPLICA
  [ -z "$DATABASE_URL_REPLICA" ] && DATABASE_URL_REPLICA="$DATABASE_URL"
fi
if [ "$REDIS_EXTERNAL" -eq 1 ] && [ "$SKIP_INPUT" -eq 0 ]; then
  read -r -p "   Redis 连接串 REDIS_URL (如 redis://default:pass@host:6379): " REDIS_URL
  [ -z "$REDIS_URL" ] && die "外接 Redis 必须提供 REDIS_URL"
fi
if [ "$CH_EXTERNAL" -eq 1 ] && [ "$SKIP_INPUT" -eq 0 ]; then
  read -r -p "   ClickHouse 主机 CLICKHOUSE_HOST: " CH_HOST
  [ -z "$CH_HOST" ] && die "外接 ClickHouse 必须提供 CLICKHOUSE_HOST"
  read -r -p "   HTTP 端口 [8123]: " CH_HTTP_PORT
  [ -z "$CH_HTTP_PORT" ] && CH_HTTP_PORT="8123"
  read -r -p "   TCP  端口 [9000]: " CH_TCP_PORT
  [ -z "$CH_TCP_PORT" ] && CH_TCP_PORT="9000"
  read -r -p "   数据库名 [app]: " CH_DATABASE
  [ -z "$CH_DATABASE" ] && CH_DATABASE="app"
  read -r -p "   用户名 CLICKHOUSE_USER: " CH_USER
  [ -z "$CH_USER" ] && die "外接 ClickHouse 必须提供用户名"
fi
if [ "$S3_EXTERNAL" -eq 1 ] && [ "$SKIP_INPUT" -eq 0 ]; then
  read -r -p "   公开桶 Endpoint (如 s3.example.com): " S3_PUBLIC_ENDPOINT
  [ -z "$S3_PUBLIC_ENDPOINT" ] && die "外接 S3 必须提供 Endpoint"
  read -r -p "   私有桶 Endpoint (回车同公开桶): " S3_PRIVATE_ENDPOINT
  [ -z "$S3_PRIVATE_ENDPOINT" ] && S3_PRIVATE_ENDPOINT="$S3_PUBLIC_ENDPOINT"
  read -r -p "   公开桶名称 [swanlab-public]: " S3_PUBLIC_BUCKET
  [ -z "$S3_PUBLIC_BUCKET" ] && S3_PUBLIC_BUCKET="swanlab-public"
  read -r -p "   私有桶名称 [swanlab-private]: " S3_PRIVATE_BUCKET
  [ -z "$S3_PRIVATE_BUCKET" ] && S3_PRIVATE_BUCKET="swanlab-private"
  validate_s3_bucket "$S3_PUBLIC_BUCKET" "公开桶名"
  validate_s3_bucket "$S3_PRIVATE_BUCKET" "私有桶名"
  read -r -p "   AccessKey: " S3_ACCESS_KEY
  [ -z "$S3_ACCESS_KEY" ] && die "外接 S3 必须提供 AccessKey"
  read -r -p "   SecretKey: " S3_SECRET_KEY
  [ -z "$S3_SECRET_KEY" ] && die "外接 S3 必须提供 SecretKey"
  read -r -p "   Region (如 cn-north-1 / us-east-1): " S3_REGION
  [ -z "$S3_REGION" ] && die "外接 S3 必须提供 Region"
  read -r -p "   公开桶访问域名 (如 https://cdn.example.com): " S3_PUBLIC_DOMAIN
  [ -z "$S3_PUBLIC_DOMAIN" ] && die "外接 S3 必须提供公开桶访问域名"
  read -r -p "   启用 SSL? (Y/n): " ANS_SSL
  if [ -n "$ANS_SSL" ] && [[ ! "$ANS_SSL" =~ ^[Yy]$ ]]; then S3_USE_SSL="false"; else S3_USE_SSL="true"; fi
  S3_DEFAULT_PORT=443; [ "$S3_USE_SSL" = "false" ] && S3_DEFAULT_PORT=80
  read -r -p "   端口 [${S3_DEFAULT_PORT}]: " S3_PORT
  [ -z "$S3_PORT" ] && S3_PORT="$S3_DEFAULT_PORT"
  read -r -p "   使用 path-style 寻址? (y/N，MinIO 兼容存储选 y): " ANS_PS
  if [[ "${ANS_PS:-}" =~ ^[Yy]$ ]]; then S3_PATH_STYLE="true"; else S3_PATH_STYLE="false"; fi
  log_warn "请确保已在外部对象存储中提前创建桶：${S3_PUBLIC_BUCKET}（公共读）和 ${S3_PRIVATE_BUCKET}（私有）"
fi

# ---- 4. 数据服务形态：以最终连接配置为准 ----
PG_EXTERNAL=0; [ -n "$DATABASE_URL" ] && PG_EXTERNAL=1
REDIS_EXTERNAL=0; [ -n "$REDIS_URL" ] && REDIS_EXTERNAL=1
CH_EXTERNAL=0; [ -n "$CH_HOST" ] && CH_EXTERNAL=1
S3_EXTERNAL=0
if [ "$SS_STORAGE_TYPE" = "remote" ] || [ -n "$S3_PUBLIC_ENDPOINT" ] || [ -n "$S3_PRIVATE_ENDPOINT" ]; then
  S3_EXTERNAL=1
fi
case "$SS_STORAGE_TYPE" in
  ""|local|remote)
    if [ "$S3_EXTERNAL" -eq 1 ]; then
      if [ "$SEED_FROM_ENV" -eq 1 ] && [ "$SS_STORAGE_TYPE" = "local" ]; then
        log_warn "检测到外接 S3 配置，已自动将 SS_STORAGE_TYPE 从 local 调整为 remote"
      fi
      SS_STORAGE_TYPE="remote"
    else
      SS_STORAGE_TYPE="local"
    fi
    ;;
  *)
    # 保留非法值，交由 validate_env 统一报错
    ;;
esac

# ---- 4.5 组装 profiles 与凭据 ----
PROFILE_LIST=""
append_profile() { PROFILE_LIST="${PROFILE_LIST:+${PROFILE_LIST},}$1"; }
[ "$PG_EXTERNAL" -eq 0 ] && append_profile postgres
[ "$REDIS_EXTERNAL" -eq 0 ] && append_profile redis
[ "$CH_EXTERNAL" -eq 0 ] && append_profile clickhouse
[ "$S3_EXTERNAL" -eq 0 ] && append_profile minio

SEED_PROFILES=$(seed_get COMPOSE_PROFILES)
if [ "$SEED_FROM_ENV" -eq 1 ] && [ -n "$SEED_PROFILES" ] && [ "$SEED_PROFILES" != "$PROFILE_LIST" ]; then
  log_warn "COMPOSE_PROFILES=${SEED_PROFILES} 与连接配置不一致，按连接配置重算为 ${PROFILE_LIST:-<空>}"
fi
SEED_PROJECT=$(seed_get COMPOSE_PROJECT_NAME)
if [ -n "$SEED_PROJECT" ] && [ "$SEED_PROJECT" != "swanlab" ]; then
  log_warn "COMPOSE_PROJECT_NAME 固定为 swanlab（忽略 .env 中的 ${SEED_PROJECT}）"
fi

POSTGRES_PASSWORD=$(seed_or POSTGRES_PASSWORD "")
CLICKHOUSE_PASSWORD=$(seed_or CLICKHOUSE_PASSWORD "")
MINIO_ROOT_PASSWORD=$(seed_or MINIO_ROOT_PASSWORD "")
if [ "$CH_EXTERNAL" -eq 1 ] && [ "$SKIP_INPUT" -eq 0 ] && [ -z "$CLICKHOUSE_PASSWORD" ]; then
  read -r -p "   密码 CLICKHOUSE_PASSWORD: " CLICKHOUSE_PASSWORD
  [ -z "$CLICKHOUSE_PASSWORD" ] && die "外接 ClickHouse 必须提供密码"
fi
[ "$PG_EXTERNAL" -eq 0 ] && [ -z "$POSTGRES_PASSWORD" ] && POSTGRES_PASSWORD=$(random_password)
[ "$CH_EXTERNAL" -eq 0 ] && [ -z "$CLICKHOUSE_PASSWORD" ] && CLICKHOUSE_PASSWORD=$(random_password)
[ "$S3_EXTERNAL" -eq 0 ] && [ -z "$MINIO_ROOT_PASSWORD" ] && MINIO_ROOT_PASSWORD=$(random_password)

# 版本：以交互输入或 .env 为准，为空时回落到模板；落后于模板时提示
[ -n "$SWANLAB_VERSION" ] || die "配置中缺少 SWANLAB_VERSION（${ENV_FILE} 与 ${ENV_TEMPLATE} 均为空）"
if [ "$SEED_FROM_ENV" -eq 1 ] && [ -n "$TEMPLATE_VERSION" ] && [ "$SWANLAB_VERSION" != "$TEMPLATE_VERSION" ]; then
  log_warn "SWANLAB_VERSION=${SWANLAB_VERSION} 与当前模板版本 ${TEMPLATE_VERSION} 不同，本次按 .env 中的版本安装"
fi

# ---- 5. 在临时目录生成配置并预检（校验与镜像准备通过后再落盘到运行目录）----
STAGE_DIR=$(mktemp -d) || die "创建临时目录失败"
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
env_apply COMPOSE_PROFILES "$PROFILE_LIST" "$STAGE_ENV"
env_apply SS_STORAGE_TYPE "$SS_STORAGE_TYPE" "$STAGE_ENV"

# 凭据（.env 已提供时保持不变，仍为空的本机部署项随机生成）
env_apply POSTGRES_PASSWORD "$POSTGRES_PASSWORD" "$STAGE_ENV"
env_apply CLICKHOUSE_PASSWORD "$CLICKHOUSE_PASSWORD" "$STAGE_ENV"
env_apply MINIO_ROOT_PASSWORD "$MINIO_ROOT_PASSWORD" "$STAGE_ENV"

# 外接数据库连接（交互收集或 .env 提供）
env_apply DATABASE_URL "$DATABASE_URL" "$STAGE_ENV"
env_apply DATABASE_URL_REPLICA "$DATABASE_URL_REPLICA" "$STAGE_ENV"
env_apply REDIS_URL "$REDIS_URL" "$STAGE_ENV"
env_apply CLICKHOUSE_HOST "$CH_HOST" "$STAGE_ENV"
env_apply CLICKHOUSE_HTTP_PORT "$CH_HTTP_PORT" "$STAGE_ENV"
env_apply CLICKHOUSE_TCP_PORT "$CH_TCP_PORT" "$STAGE_ENV"
env_apply CLICKHOUSE_DATABASE "$CH_DATABASE" "$STAGE_ENV"
env_apply CLICKHOUSE_USER "$CH_USER" "$STAGE_ENV"

# 外接 S3：仅交互模式回写；.env 提供时保留原值（公开/私有桶可分别配置）
if [ "$SKIP_INPUT" -eq 0 ]; then
  env_apply S3_PUBLIC_ENDPOINT "$S3_PUBLIC_ENDPOINT" "$STAGE_ENV"
  env_apply S3_PUBLIC_REGION "$S3_REGION" "$STAGE_ENV"
  env_apply S3_PUBLIC_PORT "$S3_PORT" "$STAGE_ENV"
  env_apply S3_PUBLIC_USE_SSL "$S3_USE_SSL" "$STAGE_ENV"
  env_apply S3_PUBLIC_PATH_STYLE "$S3_PATH_STYLE" "$STAGE_ENV"
  env_apply S3_PUBLIC_BUCKET "$S3_PUBLIC_BUCKET" "$STAGE_ENV"
  env_apply S3_PUBLIC_DOMAIN "$S3_PUBLIC_DOMAIN" "$STAGE_ENV"
  env_apply S3_PRIVATE_ENDPOINT "$S3_PRIVATE_ENDPOINT" "$STAGE_ENV"
  env_apply S3_PRIVATE_REGION "$S3_REGION" "$STAGE_ENV"
  env_apply S3_PRIVATE_PORT "$S3_PORT" "$STAGE_ENV"
  env_apply S3_PRIVATE_USE_SSL "$S3_USE_SSL" "$STAGE_ENV"
  env_apply S3_PRIVATE_PATH_STYLE "$S3_PATH_STYLE" "$STAGE_ENV"
  env_apply S3_PRIVATE_BUCKET "$S3_PRIVATE_BUCKET" "$STAGE_ENV"
  env_apply S3_ACCESS_KEY "$S3_ACCESS_KEY" "$STAGE_ENV"
  env_apply S3_SECRET_KEY "$S3_SECRET_KEY" "$STAGE_ENV"
fi

cp "${SCRIPT_DIR}/docker-compose.yaml" "${STAGE_DIR}/docker-compose.yaml"
VECTOR_REPLICAS=$(vector_replicas "$STAGE_ENV")
render_vector_compose "${STAGE_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$VECTOR_REPLICAS"

# ---- 6. 配置校验 ----
validate_env "$STAGE_ENV" || die "配置校验未通过，请修正 ${ENV_FILE} 后重试"
render_check "$STAGE_DIR" "${ENV_FILE}"

if [ "$RESUME_CONFIRM" -eq 1 ]; then
  echo "检测到已有 .env 配置，校验通过。请确认本次安装参数："
  print_config_summary 1
  read -r -p "以上配置确认无误并继续安装? (Y/n): " ANS
  if [ -n "$ANS" ] && [[ ! "$ANS" =~ ^[Yy]$ ]]; then
    log_info "已停止安装。修改 ${ENV_FILE} 后重新执行 install.sh 即可继续。"
    exit 0
  fi
fi

# ---- 7. 拉取镜像 ----
pull_images "${STAGE_DIR}" "${OFFLINE}" \
  || die "镜像不可用。离线环境请先使用 scripts/pull-images.sh --v2 --save 打包，在目标机 docker load 后加 -o 重试"

# ---- 8. 写入运行目录 ----
log_info "生成运行目录配置 ${RUN_DIR}/.env（来源: ${ENV_FILE}）"
mkdir -p "${RUN_DIR}"
chmod 600 "$STAGE_ENV"
mv "$STAGE_ENV" "${RUN_DIR}/.env"
chmod 600 "${RUN_DIR}/.env"
mv "${STAGE_DIR}/docker-compose.yaml" "${RUN_DIR}/docker-compose.yaml"
mv "${STAGE_DIR}/docker-compose.vector.yaml" "${RUN_DIR}/docker-compose.vector.yaml"
rm -rf "${RUN_DIR}/config"
cp -r "${SCRIPT_DIR}/config" "${RUN_DIR}/config"
rm -rf "$STAGE_DIR"
trap - EXIT
log_ok "已生成配置文件到 ${RUN_DIR}（Vector 实例数: ${VECTOR_REPLICAS}）"

# ---- 9. 启动服务 ----
log_info "正在启动服务..."
compose_up "${RUN_DIR}" || die "服务启动失败（docker compose up -d）"
wait_services_healthy "${RUN_DIR}" || exit 1

# 服务正常后再删除安装时使用的 .env 文件
ENV_MOVED=0
if [ "$ENV_SHOULD_MOVE" -eq 1 ] && [ -f "$ENV_FILE" ] && ! [ "$ENV_FILE" -ef "${RUN_DIR}/.env" ]; then
  if rm -f "$ENV_FILE"; then
    ENV_MOVED=1
    log_ok "已将 ${ENV_FILE} 移入 ${RUN_DIR}/.env（原位置不再保留，后续请直接修改 ${RUN_DIR}/.env）"
  else
    log_warn "未能删除 ${ENV_FILE}，请自行删除，避免同时保留两份配置"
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
echo "📁 运行目录: ${RUN_DIR}（配置: ${RUN_DIR}/.env，数据: ${DATA_PATH}）"
if [ "$ENV_MOVED" -eq 1 ]; then
  echo "🧾 配置来源: 原 ${ENV_FILE} 已移入 ${RUN_DIR}/.env（日常调整请直接修改 ${RUN_DIR}/.env）"
elif [ "$SEED_FROM_ENV" -eq 1 ]; then
  echo "🧾 配置输入: ${ENV_FILE}（仅安装时读取，已写入 ${RUN_DIR}/.env；日常调整请改运行目录的 .env）"
fi
echo "🔧 常用操作:"
echo "   - 调整业务副本数: 修改 ${RUN_DIR}/.env 中的 *_REPLICAS 后执行 docker compose up -d"
echo "   - 调整 Vector 实例数: ${SCRIPT_DIR}/configure.sh ${RUN_DIR} --vector <N>"
echo "   - 升级版本: ${SCRIPT_DIR}/upgrade.sh ${RUN_DIR}"
echo "   - 状态检查: ${SCRIPT_DIR}/check.sh ${RUN_DIR}"
echo "   - 旧版迁移: ${SCRIPT_DIR}/migrate.sh <旧版运行目录>"
echo "💡 Vector 当前运行 ${VECTOR_REPLICAS} 个实例；扩缩容请使用 configure.sh --vector <N>，请勿使用 --scale"
if [ "$CH_EXTERNAL" -eq 0 ]; then
  echo "🗒️  本机 ClickHouse 系统日志已默认关闭（崩溃日志保留 7 天）"
fi
