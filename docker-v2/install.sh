#!/bin/bash
# SwanLab Self-Hosted（docker-v2）安装脚本
#
# 用法: ./install.sh [运行目录(默认 ./swanlab)] [-d 数据路径] [-p 暴露端口] [-s 跳过交互] [-o|--offline]
# 示例:
#   ./install.sh                          # 交互式安装到 ./swanlab
#   ./install.sh -s                       # 免交互安装（全部本机部署）
#   ./install.sh /opt/swanlab -d /data -p 80
#   ./install.sh /opt/swanlab -o          # 离线安装
#
# 流程：环境检查 → 收集配置 → 生成 .env 与模板文件 → 校验配置 → 拉取镜像 → 启动并等待就绪
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

RUN_DIR="swanlab"
DATA_PATH="./data"
EXPOSE_PORT="8000"
SKIP_INPUT=0
OFFLINE=0

# 解析命令行参数
while [ $# -gt 0 ]; do
  case "$1" in
    -d) [ -n "${2:-}" ] || die "选项 -d 需要参数"; DATA_PATH="$2"; shift 2 ;;
    -p) [ -n "${2:-}" ] || die "选项 -p 需要参数"; EXPOSE_PORT="$2"; shift 2 ;;
    -s) SKIP_INPUT=1; shift ;;
    -o|--offline) OFFLINE=1; shift ;;
    -*) die "无效选项: $1" ;;
    *)  RUN_DIR="$1"; shift ;;
  esac
done

echo "${bold}===== SwanLab Self-Hosted（docker-v2）安装 =====${reset}"

# ---- 1. 环境检查 ----
require_docker
require_compose_v224
resolve_docker_socket_path
SOCKET_PATH="${DOCKER_SOCKET_PATH}"
# 检查项目名占用情况
require_project_name_free "${RUN_DIR}"

# ---- 2. 运行目录 ----
if [ -e "${RUN_DIR}/.env" ] || [ -e "${RUN_DIR}/docker-compose.yaml" ]; then
  die "${RUN_DIR} 已存在部署文件，请使用 upgrade.sh 升级或指定其他运行目录"
fi
mkdir -p "${RUN_DIR}"

# ---- 3. 交互收集配置 ----
PG_EXTERNAL=0; REDIS_EXTERNAL=0; CH_EXTERNAL=0; S3_EXTERNAL=0

if [ "$SKIP_INPUT" -eq 0 ]; then
  read -r -p "1. 数据目录使用默认值 (${bold}${DATA_PATH}${reset}) ? (y/n): " USE_DEFAULT
  if [[ -n "$USE_DEFAULT" && ! "$USE_DEFAULT" =~ ^[Yy]$ ]]; then
    read -r -p "   输入自定义路径: " DATA_PATH
  fi
  # 去除路径末尾多余斜杠
  # shellcheck disable=SC2001
  DATA_PATH=$(echo "$DATA_PATH" | sed 's:/*$::')
  echo "   数据目录: ${green}${DATA_PATH}${reset}"

  read -r -p "2. 暴露端口使用默认值 (${bold}${EXPOSE_PORT}${reset}) ? (y/n): " USE_DEFAULT
  if [[ -n "$USE_DEFAULT" && ! "$USE_DEFAULT" =~ ^[Yy]$ ]]; then
    read -r -p "   输入自定义端口: " EXPOSE_PORT
  fi
  echo "   暴露端口: ${green}${EXPOSE_PORT}${reset}"

  echo "   请选择各数据服务的部署方式（直接回车默认本机容器）："
  read -r -p "3. PostgreSQL 使用本机容器? (Y/n): " ANS; [[ "$ANS" =~ ^[Nn]$ ]] && PG_EXTERNAL=1
  read -r -p "4. Redis      使用本机容器? (Y/n): " ANS; [[ "$ANS" =~ ^[Nn]$ ]] && REDIS_EXTERNAL=1
  read -r -p "5. ClickHouse 使用本机容器? (Y/n): " ANS; [[ "$ANS" =~ ^[Nn]$ ]] && CH_EXTERNAL=1
  read -r -p "6. 对象存储(S3) 使用本机 MinIO? (Y/n): " ANS; [[ "$ANS" =~ ^[Nn]$ ]] && S3_EXTERNAL=1
else
  log_info "免交互模式：数据服务默认全部本机部署"
fi

# ---- 3.5 磁盘空间检查 ----
case "$DATA_PATH" in
  /*) DISK_CHECK_PATH="$DATA_PATH" ;;
  *)  DISK_CHECK_PATH="${RUN_DIR}/${DATA_PATH}" ;;
esac
if [ "$SKIP_INPUT" -eq 1 ]; then
  check_disk_space "$DISK_CHECK_PATH" "$(vector_disk_recommended 1)" warn
else
  check_disk_space "$DISK_CHECK_PATH" "$(vector_disk_recommended 1)" confirm
fi

# 收集外部服务参数
DATABASE_URL=""; DATABASE_URL_REPLICA=""; REDIS_URL=""
CH_HOST=""; CH_HTTP_PORT="8123"; CH_TCP_PORT="9000"; CH_DATABASE="app"; CH_USER=""
S3_PUBLIC_ENDPOINT=""; S3_PRIVATE_ENDPOINT=""; S3_ACCESS_KEY=""; S3_SECRET_KEY=""
S3_REGION=""; S3_PUBLIC_DOMAIN=""; S3_USE_SSL="false"; S3_PORT="9000"
S3_PUBLIC_BUCKET="swanlab-public"; S3_PRIVATE_BUCKET="swanlab-private"
S3_PATH_STYLE="true"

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

# ---- 4. 组装配置与凭据 ----
PROFILE_LIST=""
append_profile() { PROFILE_LIST="${PROFILE_LIST:+${PROFILE_LIST},}$1"; }
[ "$PG_EXTERNAL" -eq 0 ] && append_profile postgres
[ "$REDIS_EXTERNAL" -eq 0 ] && append_profile redis
[ "$CH_EXTERNAL" -eq 0 ] && append_profile clickhouse
[ "$S3_EXTERNAL" -eq 0 ] && append_profile minio

SS_STORAGE_TYPE="local"
[ "$S3_EXTERNAL" -eq 1 ] && SS_STORAGE_TYPE="remote"

POSTGRES_PASSWORD=""; CLICKHOUSE_PASSWORD=""; MINIO_ROOT_PASSWORD=""
[ "$PG_EXTERNAL" -eq 0 ] && POSTGRES_PASSWORD=$(random_password)
[ "$CH_EXTERNAL" -eq 0 ] && CLICKHOUSE_PASSWORD=$(random_password)
[ "$S3_EXTERNAL" -eq 0 ] && MINIO_ROOT_PASSWORD=$(random_password)
if [ "$CH_EXTERNAL" -eq 1 ] && [ "$SKIP_INPUT" -eq 0 ]; then
  read -r -p "   密码 CLICKHOUSE_PASSWORD: " CLICKHOUSE_PASSWORD
  [ -z "$CLICKHOUSE_PASSWORD" ] && die "外接 ClickHouse 必须提供密码"
fi

SWANLAB_VERSION=$(env_get SWANLAB_VERSION "${SCRIPT_DIR}/.env.example")
[ -n "$SWANLAB_VERSION" ] || die "模板 .env.example 缺少 SWANLAB_VERSION"

# ---- 5. 生成 .env ----
log_info "生成配置文件 ${RUN_DIR}/.env"
cat > "${RUN_DIR}/.env" <<EOF
# SwanLab Self-Hosted（docker-v2）配置 — 由 install.sh 生成于 $(date '+%Y-%m-%d %H:%M:%S')
# 修改后执行 docker compose up -d 生效；升级请使用 upgrade.sh

# ---- 基础配置 ----
COMPOSE_PROJECT_NAME=swanlab
SWANLAB_VERSION=${SWANLAB_VERSION}
EXPOSE_PORT=${EXPOSE_PORT}
DATA_PATH=${DATA_PATH}
DOCKER_SOCKET_PATH=${SOCKET_PATH}
PUBLIC_HOST=
MAX_METRICS_PER_COPY=20000
COMPOSE_PROFILES=${PROFILE_LIST}

# ---- 业务副本数（单机资源紧张可调为 1）----
# Vector 实例数（请通过 configure.sh --vector N 调整，勿使用 --scale）
VECTOR_REPLICAS=1
# Vector 单个 ClickHouse sink 的磁盘缓冲上限（字节），默认 10 GiB；每个实例有 4 个 sink
VECTOR_BUFFER_MAX_SIZE=${VECTOR_BUFFER_MAX_SIZE:-10737418240}
SERVER_REPLICAS=2
AUTH_REPLICAS=2
HOUSE_REPLICAS=2
NEXT_REPLICAS=2
CLOUD_REPLICAS=1

# ---- 对象存储模式（local: 本机 MinIO / remote: 外部 S3）----
SS_STORAGE_TYPE=${SS_STORAGE_TYPE}

# ---- 数据服务凭据（本机部署时自动生成，外接时填写外部凭据）----
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD}
MINIO_ROOT_PASSWORD=${MINIO_ROOT_PASSWORD}

# ---- 外部服务配置（留空表示使用本机默认配置）----
DATABASE_URL=${DATABASE_URL}
DATABASE_URL_REPLICA=${DATABASE_URL_REPLICA}
REDIS_URL=${REDIS_URL}
CLICKHOUSE_HOST=${CH_HOST}
CLICKHOUSE_HTTP_PORT=${CH_HTTP_PORT}
CLICKHOUSE_TCP_PORT=${CH_TCP_PORT}
CLICKHOUSE_DATABASE=${CH_DATABASE}
CLICKHOUSE_USER=${CH_USER}
S3_PUBLIC_ENDPOINT=${S3_PUBLIC_ENDPOINT}
S3_PUBLIC_REGION=${S3_REGION}
S3_PUBLIC_PORT=${S3_PORT}
S3_PUBLIC_USE_SSL=${S3_USE_SSL}
S3_PUBLIC_PATH_STYLE=${S3_PATH_STYLE}
S3_PUBLIC_BUCKET=${S3_PUBLIC_BUCKET}
S3_PUBLIC_DOMAIN=${S3_PUBLIC_DOMAIN}
S3_PRIVATE_ENDPOINT=${S3_PRIVATE_ENDPOINT}
S3_PRIVATE_REGION=${S3_REGION}
S3_PRIVATE_PORT=${S3_PORT}
S3_PRIVATE_USE_SSL=${S3_USE_SSL}
S3_PRIVATE_PATH_STYLE=${S3_PATH_STYLE}
S3_PRIVATE_BUCKET=${S3_PRIVATE_BUCKET}
S3_ACCESS_KEY=${S3_ACCESS_KEY}
S3_SECRET_KEY=${S3_SECRET_KEY}
EOF
chmod 600 "${RUN_DIR}/.env"

# ---- 6. 复制编排与配置文件 ----
cp "${SCRIPT_DIR}/docker-compose.yaml" "${RUN_DIR}/"
rm -rf "${RUN_DIR}/config"
cp -r "${SCRIPT_DIR}/config" "${RUN_DIR}/config"
VECTOR_REPLICAS=$(vector_replicas "${RUN_DIR}/.env")
render_vector_compose "${RUN_DIR}/docker-compose.vector.yaml" \
  "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" "$VECTOR_REPLICAS"
log_ok "已生成配置文件到 ${RUN_DIR}（Vector 实例数: ${VECTOR_REPLICAS}）"

# ---- 7. 配置校验 ----
validate_env "${RUN_DIR}/.env" || die "配置校验未通过，请修正 ${RUN_DIR}/.env 后重试"
render_check "${RUN_DIR}"

# ---- 8. 拉取镜像 ----
pull_images "${RUN_DIR}" "${OFFLINE}" \
  || die "镜像不可用。离线环境请先使用 scripts/pull-images.sh --v2 --save 打包，在目标机 docker load 后加 -o 重试"

# ---- 9. 启动服务 ----
log_info "正在启动服务..."
(cd "${RUN_DIR}" && docker compose up -d) || die "服务启动失败（docker compose up -d）"
wait_services_healthy "${RUN_DIR}" || exit 1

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
echo "🔧 常用操作:"
echo "   - 调整业务副本数: 修改 ${RUN_DIR}/.env 中的 *_REPLICAS 后执行 docker compose up -d"
echo "   - 调整 Vector 实例数: ${SCRIPT_DIR}/configure.sh ${RUN_DIR} --vector <N>"
echo "   - 升级版本: ${SCRIPT_DIR}/upgrade.sh ${RUN_DIR}"
echo "   - 状态检查: ${SCRIPT_DIR}/check.sh ${RUN_DIR}"
echo "   - 旧版迁移: ${SCRIPT_DIR}/migrate.sh <旧版运行目录>"
echo "💡 Vector 默认运行 1 个实例；扩缩容请使用 configure.sh --vector <N>，请勿使用 --scale"
if [ "$CH_EXTERNAL" -eq 0 ]; then
  echo "🗒️  本机 ClickHouse 系统日志已默认关闭（崩溃日志保留 7 天）"
fi
