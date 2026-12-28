#!/bin/bash
# SwanLab Self-Hosted（docker-v2）配置调整脚本
#
# 用法: ./configure.sh [运行目录(默认 ./swanlab)] [--status] [--vector N]
#   --status    仅查看当前数据服务模式与 Vector 实例数，不做变更
#   --vector N  仅调整 Vector 实例数（请勿使用 docker compose --scale）
#
# 支持按项切换数据服务（本机容器 ↔ 外部实例），仅修改连接配置，不迁移已有数据。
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

PROFILES=$(env_get COMPOSE_PROFILES "$ENV_FILE")
has_profile() {
  case ",${PROFILES}," in *",$1,"*) return 0 ;; esac
  return 1
}

CUR_VECTOR=$(vector_replicas "$ENV_FILE")

changed_keys=""

# 记录变更项
mark_change() { changed_keys="${changed_keys}${changed_keys:+ }$1"; }

# ---------------- 当前配置 ----------------
pg_mode="本机容器";    has_profile postgres    || pg_mode="外部实例"
redis_mode="本机容器"; has_profile redis       || redis_mode="外部实例"
ch_mode="本机容器";    has_profile clickhouse  || ch_mode="外部实例"
sst=$(env_get SS_STORAGE_TYPE "$ENV_FILE")
[ "$sst" = "remote" ] && s3_mode="外部对象存储" || s3_mode="本机 MinIO"

echo "${bold}----- 当前配置 -----${reset}"
echo "  PostgreSQL : ${pg_mode}"
echo "  Redis      : ${redis_mode}"
echo "  ClickHouse : ${ch_mode}"
echo "  对象存储 S3: ${s3_mode}（${sst}）"
echo "  Vector 实例: ${CUR_VECTOR} 个"
echo "  本机服务   : ${PROFILES:-无}"

if [ "$STATUS_ONLY" -eq 1 ]; then
  echo
  echo "（只读模式，未做变更；完整连接信息请查看 ${ENV_FILE}）"
  exit 0
fi

if [ ! -t 0 ]; then
  die "configure.sh 需要交互终端；非交互环境请直接编辑 ${ENV_FILE} 后执行 docker compose up -d"
fi

# 变更操作需要 Docker 服务运行
require_docker
require_compose_v5

# 变更前备份 .env
BACKUP_DIR="${TARGET_DIR}/backups/pre-configure-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"
cp "$ENV_FILE" "$BACKUP_DIR/.env"

# ---------------- 调整项 ----------------
RECONFIG=0
if [ -z "$VECTOR_NEW" ]; then
  read -r -p "是否调整数据服务配置（PostgreSQL / Redis / ClickHouse / S3）? (y/N): " ANS_RECONFIG
  [[ "${ANS_RECONFIG:-}" =~ ^[Yy]$ ]] && RECONFIG=1
fi

if [ -z "$VECTOR_NEW" ]; then
  echo "  每个 Vector 实例约需 $(vector_disk_per_instance_gib "$ENV_FILE") GiB 缓冲空间，扩容前请确认磁盘余量"
  read -r -p "Vector 实例数 [${CUR_VECTOR}]（直接回车保持不变）: " ANS_VECTOR
  VECTOR_NEW="${ANS_VECTOR:-$CUR_VECTOR}"
fi
VECTOR_NEW=$(printf '%s' "$VECTOR_NEW" | tr -d '[:space:]')
case "$VECTOR_NEW" in *[!0-9]*) die "Vector 实例数必须为整数（当前: '${VECTOR_NEW}'）" ;; esac
[ "$VECTOR_NEW" -ge 1 ] || die "Vector 实例数至少为 1"

if [ "$RECONFIG" -eq 0 ] && [ "$VECTOR_NEW" -eq "$CUR_VECTOR" ]; then
  echo "未做任何变更"
  rm -rf "$BACKUP_DIR"
  exit 0
fi

# ---------------- 数据服务切换 ----------------
configure_data_layer() {
# ---- PostgreSQL ----
echo
echo "1. PostgreSQL 当前: ${pg_mode}"
read -r -p "   切换到 (1=本机容器 2=外部实例, 回车保持不变): " ANS
case "$ANS" in
  1)
    if ! has_profile postgres; then
      log_warn "切回本机 PostgreSQL 将使用空数据库（不会迁移外部数据），启动时会自动初始化表结构"
      read -r -p "   确认继续? (y/N): " C
      [[ "$C" =~ ^[Yy]$ ]] || { echo "   已跳过 PostgreSQL"; ANS=""; }
    fi
    if [ "$ANS" = "1" ]; then
      PROFILES=$(profile_add "$PROFILES" postgres)
      [ -z "$(env_get POSTGRES_PASSWORD "$ENV_FILE")" ] && { POSTGRES_PASSWORD=$(random_password); env_set POSTGRES_PASSWORD "$POSTGRES_PASSWORD" "$ENV_FILE"; mark_change "POSTGRES_PASSWORD"; }
      env_set DATABASE_URL "" "$ENV_FILE"
      env_set DATABASE_URL_REPLICA "" "$ENV_FILE"
      mark_change "DATABASE_URL DATABASE_URL_REPLICA"
      echo "   ✅ PostgreSQL → 本机容器"
    fi
    ;;
  2)
    if has_profile postgres; then
      log_warn "切换为外部 PostgreSQL，本机原有数据目录将保留不会被删除"
    fi
    read -r -p "   PostgreSQL 连接串 DATABASE_URL: " V
    [ -z "$V" ] && die "外接 PostgreSQL 必须提供 DATABASE_URL"
    read -r -p "   只读副本连接串 DATABASE_URL_REPLICA (回车同主库): " V2
    [ -z "$V2" ] && V2="$V"
    PROFILES=$(profile_remove "$PROFILES" postgres)
    env_set DATABASE_URL "$V" "$ENV_FILE"
    env_set DATABASE_URL_REPLICA "$V2" "$ENV_FILE"
    mark_change "DATABASE_URL DATABASE_URL_REPLICA"
    echo "   ✅ PostgreSQL → 外部实例"
    ;;
esac

# ---- Redis ----
echo
echo "2. Redis 当前: ${redis_mode}"
read -r -p "   切换到 (1=本机容器 2=外部实例, 回车保持不变): " ANS
case "$ANS" in
  1)
    if ! has_profile redis; then
      log_warn "切回本机 Redis 将使用空实例（不会迁移外部缓存与会话数据）"
      read -r -p "   确认继续? (y/N): " C
      [[ "$C" =~ ^[Yy]$ ]] || ANS=""
    fi
    if [ "$ANS" = "1" ]; then
      PROFILES=$(profile_add "$PROFILES" redis)
      env_set REDIS_URL "" "$ENV_FILE"
      mark_change "REDIS_URL"
      echo "   ✅ Redis → 本机容器"
    fi
    ;;
  2)
    read -r -p "   Redis 连接串 REDIS_URL (如 redis://default:pass@host:6379): " V
    [ -z "$V" ] && die "外接 Redis 必须提供 REDIS_URL"
    PROFILES=$(profile_remove "$PROFILES" redis)
    env_set REDIS_URL "$V" "$ENV_FILE"
    mark_change "REDIS_URL"
    echo "   ✅ Redis → 外部实例"
    ;;
esac

# ---- ClickHouse ----
echo
echo "3. ClickHouse 当前: ${ch_mode}"
read -r -p "   切换到 (1=本机容器 2=外部实例, 回车保持不变): " ANS
case "$ANS" in
  1)
    if ! has_profile clickhouse; then
      log_warn "切回本机 ClickHouse 将使用空数据库（不会迁移外部数据），启动时会自动初始化表结构"
      read -r -p "   确认继续? (y/N): " C
      [[ "$C" =~ ^[Yy]$ ]] || ANS=""
    fi
    if [ "$ANS" = "1" ]; then
      PROFILES=$(profile_add "$PROFILES" clickhouse)
      [ -z "$(env_get CLICKHOUSE_PASSWORD "$ENV_FILE")" ] && { env_set CLICKHOUSE_PASSWORD "$(random_password)" "$ENV_FILE"; mark_change "CLICKHOUSE_PASSWORD"; }
      # 清空外接配置，恢复本机默认
      env_set CLICKHOUSE_HOST "" "$ENV_FILE"
      env_set CLICKHOUSE_USER "" "$ENV_FILE"
      env_set CLICKHOUSE_DATABASE "" "$ENV_FILE"
      env_set CLICKHOUSE_HTTP_PORT "" "$ENV_FILE"
      env_set CLICKHOUSE_TCP_PORT "" "$ENV_FILE"
      mark_change "CLICKHOUSE_HOST CLICKHOUSE_USER CLICKHOUSE_DATABASE CLICKHOUSE_HTTP_PORT CLICKHOUSE_TCP_PORT"
      echo "   ✅ ClickHouse → 本机容器"
    fi
    ;;
  2)
    read -r -p "   ClickHouse 主机 CLICKHOUSE_HOST: " V_HOST
    [ -z "$V_HOST" ] && die "外接 ClickHouse 必须提供 CLICKHOUSE_HOST"
    read -r -p "   HTTP 端口 [8123]: " V_HTTP; [ -z "$V_HTTP" ] && V_HTTP="8123"
    read -r -p "   TCP  端口 [9000]: " V_TCP;  [ -z "$V_TCP" ] && V_TCP="9000"
    read -r -p "   数据库名 [app]: " V_DB;     [ -z "$V_DB" ] && V_DB="app"
    read -r -p "   用户名 CLICKHOUSE_USER: " V_USER
    [ -z "$V_USER" ] && die "外接 ClickHouse 必须提供用户名"
    read -r -p "   密码 CLICKHOUSE_PASSWORD: " V_PASS
    [ -z "$V_PASS" ] && die "外接 ClickHouse 必须提供密码"
    PROFILES=$(profile_remove "$PROFILES" clickhouse)
    env_set CLICKHOUSE_HOST "$V_HOST" "$ENV_FILE"
    env_set CLICKHOUSE_HTTP_PORT "$V_HTTP" "$ENV_FILE"
    env_set CLICKHOUSE_TCP_PORT "$V_TCP" "$ENV_FILE"
    env_set CLICKHOUSE_DATABASE "$V_DB" "$ENV_FILE"
    env_set CLICKHOUSE_USER "$V_USER" "$ENV_FILE"
    env_set CLICKHOUSE_PASSWORD "$V_PASS" "$ENV_FILE"
    mark_change "CLICKHOUSE_*"
    echo "   ✅ ClickHouse → 外部实例"
    ;;
esac

# ---- S3 对象存储 ----
echo
echo "4. 对象存储 S3 当前: ${s3_mode}"
read -r -p "   切换到 (1=本机 MinIO 2=外部对象存储, 回车保持不变): " ANS
case "$ANS" in
  1)
    if [ "$sst" = "remote" ]; then
      log_warn "切回本机 MinIO 将使用空存储桶（不会迁移外部对象存储中的数据）"
      read -r -p "   确认继续? (y/N): " C
      [[ "$C" =~ ^[Yy]$ ]] || ANS=""
    fi
    if [ "$ANS" = "1" ]; then
      PROFILES=$(profile_add "$PROFILES" minio)
      [ -z "$(env_get MINIO_ROOT_PASSWORD "$ENV_FILE")" ] && { env_set MINIO_ROOT_PASSWORD "$(random_password)" "$ENV_FILE"; mark_change "MINIO_ROOT_PASSWORD"; }
      env_set SS_STORAGE_TYPE "local" "$ENV_FILE"
      # 清空外接配置，恢复本机默认
      env_set S3_PUBLIC_ENDPOINT "" "$ENV_FILE";  env_set S3_PRIVATE_ENDPOINT "" "$ENV_FILE"
      env_set S3_PUBLIC_REGION "" "$ENV_FILE";    env_set S3_PRIVATE_REGION "" "$ENV_FILE"
      env_set S3_PUBLIC_DOMAIN "" "$ENV_FILE";    env_set S3_ACCESS_KEY "" "$ENV_FILE"
      env_set S3_SECRET_KEY "" "$ENV_FILE"
      env_set S3_PUBLIC_PORT "9000" "$ENV_FILE";  env_set S3_PRIVATE_PORT "9000" "$ENV_FILE"
      env_set S3_PUBLIC_USE_SSL "false" "$ENV_FILE"; env_set S3_PRIVATE_USE_SSL "false" "$ENV_FILE"
      env_set S3_PUBLIC_PATH_STYLE "true" "$ENV_FILE"; env_set S3_PRIVATE_PATH_STYLE "true" "$ENV_FILE"
      env_set S3_PUBLIC_BUCKET "swanlab-public" "$ENV_FILE"; env_set S3_PRIVATE_BUCKET "swanlab-private" "$ENV_FILE"
      mark_change "SS_STORAGE_TYPE S3_*"
      echo "   ✅ S3 → 本机 MinIO（启动时自动创建存储桶）"
    fi
    ;;
  2)
    if [ "$sst" != "remote" ]; then
      log_warn "切换为外部对象存储，请确保已预先创建公开桶（公共读）和私有桶（私有）"
    fi
    read -r -p "   公开桶 Endpoint (如 s3.example.com): " V_EP
    [ -z "$V_EP" ] && die "外接 S3 必须提供 Endpoint"
    read -r -p "   私有桶 Endpoint (回车同公开桶): " V_EPP
    [ -z "$V_EPP" ] && V_EPP="$V_EP"
    cur_bucket_pub=$(env_get S3_PUBLIC_BUCKET "$ENV_FILE"); [ -n "$cur_bucket_pub" ] || cur_bucket_pub="swanlab-public"
    cur_bucket_priv=$(env_get S3_PRIVATE_BUCKET "$ENV_FILE"); [ -n "$cur_bucket_priv" ] || cur_bucket_priv="swanlab-private"
    read -r -p "   公开桶名称 [${cur_bucket_pub}]（直接回车保持不变）: " V_BUCKET_PUB
    [ -z "$V_BUCKET_PUB" ] && V_BUCKET_PUB="$cur_bucket_pub"
    read -r -p "   私有桶名称 [${cur_bucket_priv}]（直接回车保持不变）: " V_BUCKET_PRIV
    [ -z "$V_BUCKET_PRIV" ] && V_BUCKET_PRIV="$cur_bucket_priv"
    validate_s3_bucket "$V_BUCKET_PUB" "公开桶名"
    validate_s3_bucket "$V_BUCKET_PRIV" "私有桶名"
    read -r -p "   AccessKey: " V_AK
    [ -z "$V_AK" ] && die "外接 S3 必须提供 AccessKey"
    read -r -p "   SecretKey: " V_SK
    [ -z "$V_SK" ] && die "外接 S3 必须提供 SecretKey"
    read -r -p "   Region (如 cn-north-1 / us-east-1): " V_REGION
    [ -z "$V_REGION" ] && die "外接 S3 必须提供 Region"
    read -r -p "   公开桶访问域名 (如 https://cdn.example.com): " V_DOMAIN
    [ -z "$V_DOMAIN" ] && die "外接 S3 必须提供公开桶访问域名"
    read -r -p "   启用 SSL? (Y/n): " ANS_SSL
    if [ -n "$ANS_SSL" ] && [[ ! "$ANS_SSL" =~ ^[Yy]$ ]]; then V_SSL="false"; else V_SSL="true"; fi
    V_DPORT=443; [ "$V_SSL" = "false" ] && V_DPORT=80
    read -r -p "   端口 [${V_DPORT}]: " V_PORT
    [ -z "$V_PORT" ] && V_PORT="$V_DPORT"
    cur_path_style="false"; [ "$sst" = "remote" ] && cur_path_style=$(env_get S3_PUBLIC_PATH_STYLE "$ENV_FILE")
    read -r -p "   使用 path-style 寻址? (y/N，MinIO 兼容存储选 y) [${cur_path_style:-false}]: " ANS_PS
    V_PATH_STYLE="${ANS_PS:-${cur_path_style:-false}}"
    case "$V_PATH_STYLE" in [Yy]|true|TRUE) V_PATH_STYLE="true" ;; *) V_PATH_STYLE="false" ;; esac
    PROFILES=$(profile_remove "$PROFILES" minio)
    env_set SS_STORAGE_TYPE "remote" "$ENV_FILE"
    env_set S3_PUBLIC_ENDPOINT "$V_EP" "$ENV_FILE"
    env_set S3_PRIVATE_ENDPOINT "$V_EPP" "$ENV_FILE"
    env_set S3_PUBLIC_REGION "$V_REGION" "$ENV_FILE"
    env_set S3_PRIVATE_REGION "$V_REGION" "$ENV_FILE"
    env_set S3_PUBLIC_DOMAIN "$V_DOMAIN" "$ENV_FILE"
    env_set S3_ACCESS_KEY "$V_AK" "$ENV_FILE"
    env_set S3_SECRET_KEY "$V_SK" "$ENV_FILE"
    env_set S3_PUBLIC_PORT "$V_PORT" "$ENV_FILE"
    env_set S3_PRIVATE_PORT "$V_PORT" "$ENV_FILE"
    env_set S3_PUBLIC_USE_SSL "$V_SSL" "$ENV_FILE"
    env_set S3_PRIVATE_USE_SSL "$V_SSL" "$ENV_FILE"
    env_set S3_PUBLIC_BUCKET "$V_BUCKET_PUB" "$ENV_FILE"
    env_set S3_PRIVATE_BUCKET "$V_BUCKET_PRIV" "$ENV_FILE"
    env_set S3_PUBLIC_PATH_STYLE "$V_PATH_STYLE" "$ENV_FILE"
    env_set S3_PRIVATE_PATH_STYLE "$V_PATH_STYLE" "$ENV_FILE"
    mark_change "SS_STORAGE_TYPE S3_*"
    echo "   ✅ S3 → 外部对象存储（桶: ${V_BUCKET_PUB} / ${V_BUCKET_PRIV}，path-style=${V_PATH_STYLE}）"
    ;;
esac
}

if [ "$RECONFIG" -eq 1 ]; then
  configure_data_layer
fi

# ---------------- 写回配置并按需生效 ----------------
SCALE_DOWN=0
if [ "$VECTOR_NEW" -ne "$CUR_VECTOR" ]; then
  env_set VECTOR_REPLICAS "$VECTOR_NEW" "$ENV_FILE"
  mark_change "VECTOR_REPLICAS(${CUR_VECTOR}→${VECTOR_NEW})"
  [ "$VECTOR_NEW" -lt "$CUR_VECTOR" ] && SCALE_DOWN=1
fi

if [ -z "$changed_keys" ]; then
  echo
  log_info "未发生任何变更"
  rm -rf "$BACKUP_DIR"
  exit 0
fi

if [ "$RECONFIG" -eq 1 ]; then
  env_set COMPOSE_PROFILES "$PROFILES" "$ENV_FILE"
fi

echo
echo "${bold}----- 变更汇总 -----${reset}"
echo "  变更配置项: ${changed_keys}"
[ "$RECONFIG" -eq 1 ] && echo "  本机服务  : ${PROFILES:-无}"
echo "  Vector 实例: ${CUR_VECTOR} → ${VECTOR_NEW}"

echo
validate_env "$ENV_FILE" || die "配置校验未通过，请根据上方提示修正后重试（原配置备份于 ${BACKUP_DIR}/.env）"

if [ "$SCALE_DOWN" -eq 1 ]; then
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

render_vector_services "$TARGET_DIR" "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" \
  || die "生成 Vector 配置失败，请检查模板文件与 ${ENV_FILE}"
render_check "$TARGET_DIR"

echo
[ "$RECONFIG" -eq 1 ] && log_warn "提示：切换仅修改连接配置，不会自动迁移已有数据"
read -r -p "是否立即执行 docker compose up -d 使配置生效? (Y/n): " ANS_UP
if [[ -z "$ANS_UP" || "$ANS_UP" =~ ^[Yy]$ ]]; then
  log_info "正在应用配置并重建受影响服务..."
  # 清理容器前确认没有其他目录部署的同名项目，避免误删
  if [ "$RECONFIG" -eq 1 ] || [ "$SCALE_DOWN" -eq 1 ]; then
    proj=$(env_get COMPOSE_PROJECT_NAME "$ENV_FILE")
    if [ -n "$proj" ] && foreign_project_container "$TARGET_DIR" "$proj"; then
      die "项目 ${proj} 存在其他目录创建的容器: ${FOREIGN_CONTAINER}（${FOREIGN_WD}），请先停止该部署后重试"
    fi
  fi
  if [ "$SCALE_DOWN" -eq 1 ]; then
    compose_up "${TARGET_DIR}" --remove-orphans \
      || die "服务启动失败，新配置已写入 ${ENV_FILE}，排查后可手动执行 docker compose up -d"
  else
    compose_up "${TARGET_DIR}" \
      || die "服务启动失败，新配置已写入 ${ENV_FILE}，排查后可手动执行 docker compose up -d"
  fi
  # 停止并移除已切换为外部实例的本机数据容器
  if [ "$RECONFIG" -eq 1 ]; then
    stale_services=()
    has_profile postgres   || stale_services+=(postgres)
    has_profile redis      || stale_services+=(redis)
    has_profile clickhouse || stale_services+=(clickhouse)
    [ "$(env_get SS_STORAGE_TYPE "$ENV_FILE")" = "remote" ] && stale_services+=(minio minio-init)
    if [ ${#stale_services[@]} -gt 0 ]; then
      log_info "正在清理已切换为外部实例的本机容器: ${stale_services[*]}"
      (cd "${TARGET_DIR}" && docker compose rm -f -s "${stale_services[@]}") \
        || log_warn "旧容器清理失败，可手动执行: cd ${TARGET_DIR} && docker compose rm -f -s ${stale_services[*]}"
    fi
  fi
  wait_services_healthy "${TARGET_DIR}" || exit 1
  log_ok "配置已生效（原配置备份于 ${BACKUP_DIR}）"
else
  log_info "已跳过立即生效；配置已写入 ${ENV_FILE}，可手动执行 cd ${TARGET_DIR} && docker compose up -d"
  [ "$RECONFIG" -eq 1 ] && log_warn "切往外部后，不再使用的本机容器需手动清理: cd ${TARGET_DIR} && docker compose rm -f -s <服务名>"
  [ "$SCALE_DOWN" -eq 1 ] && log_warn "提示：数据写入服务当前处于暂停状态，执行上述命令后会自动恢复"
fi
