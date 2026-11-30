#!/bin/bash
# SwanLab Self-Hosted（docker-v2 架构）内外接配置切换脚本
#
# 用法: ./configure.sh [运行目录(默认 ./swanlab)] [--status] [--vector N]
#   --status    只读显示当前数据层形态、Vector 实例数与外接配置，不做任何变更
#   --vector N  只调整 Vector 实例数（每个实例独占一个缓冲目录，禁止 --scale）
#
# 数据层逐项切换 本机容器 ↔ 外部实例：
#   交互更新 .env → 备份 → 配置校验 → 渲染 → 按需 up -d 生效
#
# 切换修改连接指向，不迁移数据：
#   - 外接 → 本机：连接本机实例，外部数据不迁移
#   - 本机 → 外接：外部实例需预先就绪
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TARGET_DIR="swanlab"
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

echo "${bold}===== SwanLab Self-Hosted（docker-v2）配置切换 =====${reset}"

ENV_FILE="${TARGET_DIR}/.env"
{ [ -f "$ENV_FILE" ] && [ -f "${TARGET_DIR}/docker-compose.yaml" ]; } \
  || die "${TARGET_DIR} 不是已安装的运行目录（缺少 .env / docker-compose.yaml），请先运行 install.sh"

PROFILES=$(env_get COMPOSE_PROFILES "$ENV_FILE")
has_profile() {
  case ",${PROFILES}," in *",$1,"*) return 0 ;; esac
  return 1
}

CUR_VECTOR=$(vector_replicas "$ENV_FILE")

changed_keys=""

# 记录一次变更（供收尾汇总）
mark_change() { changed_keys="${changed_keys}${changed_keys:+ }$1"; }

# ---------------- 形态总览 ----------------
pg_mode="本机容器";    has_profile postgres    || pg_mode="外部实例"
redis_mode="本机容器"; has_profile redis       || redis_mode="外部实例"
ch_mode="本机容器";    has_profile clickhouse  || ch_mode="外部实例"
sst=$(env_get SS_STORAGE_TYPE "$ENV_FILE")
[ "$sst" = "remote" ] && s3_mode="外部对象存储" || s3_mode="本机 MinIO"

echo "${bold}----- 当前数据层形态 -----${reset}"
echo "  PostgreSQL : ${pg_mode}"
echo "  Redis      : ${redis_mode}"
echo "  ClickHouse : ${ch_mode}"
echo "  对象存储 S3: ${s3_mode}（SS_STORAGE_TYPE=${sst}）"
echo "  Vector 实例: ${CUR_VECTOR} 个（vector-1..vector-${CUR_VECTOR}，各独占缓冲目录）"
echo "  COMPOSE_PROFILES=${PROFILES:-<空>}"

if [ "$STATUS_ONLY" -eq 1 ]; then
  echo
  echo "（--status 只读模式，未做变更；连接串等敏感值请查看 ${ENV_FILE}）"
  exit 0
fi

if [ ! -t 0 ]; then
  die "configure.sh 需要交互终端（非交互环境请编辑 ${ENV_FILE} 后执行 docker compose up -d，并用 docker compose rm -f -s 清理切换前的本机数据容器）"
fi

# 变更操作需要 docker；--status 只读路径已在上方退出，不受 daemon 状态门控
require_docker
require_compose_v224

# 变更前备份 .env 文件
BACKUP_DIR="${TARGET_DIR}/backups/pre-configure-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"
cp "$ENV_FILE" "$BACKUP_DIR/.env"

# ---------------- 调整项 ----------------
RECONFIG=0
if [ -z "$VECTOR_NEW" ]; then
  read -r -p "是否重新配置数据层? (y/N): " ANS_RECONFIG
  [[ "${ANS_RECONFIG:-}" =~ ^[Yy]$ ]] && RECONFIG=1
fi

if [ -z "$VECTOR_NEW" ]; then
  echo "  每个实例独占一个缓冲目录（约 40 GiB），扩容前请确认磁盘余量"
  read -r -p "Vector 实例数 [${CUR_VECTOR}]（输入数字，回车=保持当前值）: " ANS_VECTOR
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

# ---------------- 数据层逐项切换 ----------------
configure_data_layer() {
# ---- PostgreSQL ----
echo
echo "1. PostgreSQL 当前: ${pg_mode}"
read -r -p "   切换到 (1=本机容器 2=外部实例, 回车=保持): " ANS
case "$ANS" in
  1)
    if ! has_profile postgres; then
      log_warn "外接 → 本机：将连接全新空库（外部库数据不导回），首次启动由 server 自动建表"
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
      log_warn "本机 → 外接：本机 postgres 数据保留在数据目录，不会被删除"
    fi
    read -r -p "   PostgreSQL 连接串 DATABASE_URL: " V
    [ -z "$V" ] && die "外接 postgres 必须提供 DATABASE_URL"
    read -r -p "   只读副本连接串 DATABASE_URL_REPLICA (回车 = 同主库): " V2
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
read -r -p "   切换到 (1=本机容器 2=外部实例, 回车=保持): " ANS
case "$ANS" in
  1)
    if ! has_profile redis; then
      log_warn "外接 → 本机：将连接全新空 Redis（会话/缓存数据不导回）"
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
    [ -z "$V" ] && die "外接 redis 必须提供 REDIS_URL"
    PROFILES=$(profile_remove "$PROFILES" redis)
    env_set REDIS_URL "$V" "$ENV_FILE"
    mark_change "REDIS_URL"
    echo "   ✅ Redis → 外部实例"
    ;;
esac

# ---- ClickHouse ----
echo
echo "3. ClickHouse 当前: ${ch_mode}"
read -r -p "   切换到 (1=本机容器 2=外部实例, 回车=保持): " ANS
case "$ANS" in
  1)
    if ! has_profile clickhouse; then
      log_warn "外接 → 本机：将连接全新空库（外部指标数据不导回），scalar/media/histogram/log 表由 house 启动自动创建"
      read -r -p "   确认继续? (y/N): " C
      [[ "$C" =~ ^[Yy]$ ]] || ANS=""
    fi
    if [ "$ANS" = "1" ]; then
      PROFILES=$(profile_add "$PROFILES" clickhouse)
      [ -z "$(env_get CLICKHOUSE_PASSWORD "$ENV_FILE")" ] && { env_set CLICKHOUSE_PASSWORD "$(random_password)" "$ENV_FILE"; mark_change "CLICKHOUSE_PASSWORD"; }
      # 清空外接指向，恢复本机默认配置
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
    [ -z "$V_HOST" ] && die "外接 clickhouse 必须提供 CLICKHOUSE_HOST"
    read -r -p "   HTTP 端口 [8123]: " V_HTTP; [ -z "$V_HTTP" ] && V_HTTP="8123"
    read -r -p "   TCP  端口 [9000]: " V_TCP;  [ -z "$V_TCP" ] && V_TCP="9000"
    read -r -p "   数据库名 [app]: " V_DB;     [ -z "$V_DB" ] && V_DB="app"
    read -r -p "   用户名 CLICKHOUSE_USER: " V_USER
    [ -z "$V_USER" ] && die "外接 clickhouse 必须提供用户名"
    read -r -p "   密码 CLICKHOUSE_PASSWORD: " V_PASS
    [ -z "$V_PASS" ] && die "外接 clickhouse 必须提供密码"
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
read -r -p "   切换到 (1=本机 MinIO 2=外部对象存储, 回车=保持): " ANS
case "$ANS" in
  1)
    if [ "$sst" = "remote" ]; then
      log_warn "外接 → 本机：应用将连接本机 MinIO 的空桶（外部桶对象不再被引用，数据仍在外部存储）"
      read -r -p "   确认继续? (y/N): " C
      [[ "$C" =~ ^[Yy]$ ]] || ANS=""
    fi
    if [ "$ANS" = "1" ]; then
      PROFILES=$(profile_add "$PROFILES" minio)
      [ -z "$(env_get MINIO_ROOT_PASSWORD "$ENV_FILE")" ] && { env_set MINIO_ROOT_PASSWORD "$(random_password)" "$ENV_FILE"; mark_change "MINIO_ROOT_PASSWORD"; }
      env_set SS_STORAGE_TYPE "local" "$ENV_FILE"
      # 清空外接配置，恢复本机默认配置
      env_set S3_PUBLIC_ENDPOINT "" "$ENV_FILE";  env_set S3_PRIVATE_ENDPOINT "" "$ENV_FILE"
      env_set S3_PUBLIC_REGION "" "$ENV_FILE";    env_set S3_PRIVATE_REGION "" "$ENV_FILE"
      env_set S3_PUBLIC_DOMAIN "" "$ENV_FILE";    env_set S3_ACCESS_KEY "" "$ENV_FILE"
      env_set S3_SECRET_KEY "" "$ENV_FILE"
      env_set S3_PUBLIC_PORT "9000" "$ENV_FILE";  env_set S3_PRIVATE_PORT "9000" "$ENV_FILE"
      env_set S3_PUBLIC_USE_SSL "false" "$ENV_FILE"; env_set S3_PRIVATE_USE_SSL "false" "$ENV_FILE"
      env_set S3_PUBLIC_PATH_STYLE "true" "$ENV_FILE"; env_set S3_PRIVATE_PATH_STYLE "true" "$ENV_FILE"
      env_set S3_PUBLIC_BUCKET "swanlab-public" "$ENV_FILE"; env_set S3_PRIVATE_BUCKET "swanlab-private" "$ENV_FILE"
      mark_change "SS_STORAGE_TYPE S3_*"
      echo "   ✅ S3 → 本机 MinIO（桶由 minio-init 幂等创建）"
    fi
    ;;
  2)
    if [ "$sst" != "remote" ]; then
      log_warn "本机 → 外接：需预先在外部存储创建公开桶（公共读）与私有桶（私有）"
    fi
    read -r -p "   公开桶 endpoint S3_PUBLIC_ENDPOINT (如 s3.example.com): " V_EP
    [ -z "$V_EP" ] && die "外接 S3 必须提供 endpoint"
    read -r -p "   私有桶 endpoint (回车 = 同公开桶): " V_EPP
    [ -z "$V_EPP" ] && V_EPP="$V_EP"
    cur_bucket_pub=$(env_get S3_PUBLIC_BUCKET "$ENV_FILE"); [ -n "$cur_bucket_pub" ] || cur_bucket_pub="swanlab-public"
    cur_bucket_priv=$(env_get S3_PRIVATE_BUCKET "$ENV_FILE"); [ -n "$cur_bucket_priv" ] || cur_bucket_priv="swanlab-private"
    read -r -p "   公开桶名称 [${cur_bucket_pub}]（回车=保持 .env 当前值）: " V_BUCKET_PUB
    [ -z "$V_BUCKET_PUB" ] && V_BUCKET_PUB="$cur_bucket_pub"
    read -r -p "   私有桶名称 [${cur_bucket_priv}]（回车=保持 .env 当前值）: " V_BUCKET_PRIV
    [ -z "$V_BUCKET_PRIV" ] && V_BUCKET_PRIV="$cur_bucket_priv"
    validate_s3_bucket "$V_BUCKET_PUB" "公开桶名"
    validate_s3_bucket "$V_BUCKET_PRIV" "私有桶名"
    read -r -p "   AccessKey: " V_AK
    [ -z "$V_AK" ] && die "外接 S3 必须提供 AccessKey"
    read -r -p "   SecretKey: " V_SK
    [ -z "$V_SK" ] && die "外接 S3 必须提供 SecretKey"
    # S3 参数配置
    read -r -p "   Region (如 cn-north-1 / us-east-1): " V_REGION
    [ -z "$V_REGION" ] && die "外接 S3 必须提供 region"
    read -r -p "   公开桶访问域名 S3_PUBLIC_DOMAIN (如 https://cdn.example.com): " V_DOMAIN
    [ -z "$V_DOMAIN" ] && die "外接 S3 必须提供公开桶访问域名"
    read -r -p "   启用 SSL? (Y/n): " ANS_SSL
    if [ -n "$ANS_SSL" ] && [[ ! "$ANS_SSL" =~ ^[Yy]$ ]]; then V_SSL="false"; else V_SSL="true"; fi
    V_DPORT=443; [ "$V_SSL" = "false" ] && V_DPORT=80
    read -r -p "   端口 [${V_DPORT}]: " V_PORT
    [ -z "$V_PORT" ] && V_PORT="$V_DPORT"
    cur_path_style="false"; [ "$sst" = "remote" ] && cur_path_style=$(env_get S3_PUBLIC_PATH_STYLE "$ENV_FILE")
    read -r -p "   使用 path-style 寻址? (y/N，MinIO 兼容存储选 y) [${cur_path_style:-false}]（回车=保持）: " ANS_PS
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

# ---------------- 收尾：写回配置 + 校验 + 渲染 + 按需生效 ----------------
SCALE_DOWN=0
if [ "$VECTOR_NEW" -ne "$CUR_VECTOR" ]; then
  env_set VECTOR_REPLICAS "$VECTOR_NEW" "$ENV_FILE"
  mark_change "VECTOR_REPLICAS(${CUR_VECTOR}→${VECTOR_NEW})"
  [ "$VECTOR_NEW" -lt "$CUR_VECTOR" ] && SCALE_DOWN=1
fi

if [ -z "$changed_keys" ]; then
  echo
  log_info "未发生任何变更"
  rm -rf "$BACKUP_DIR"   # 无变更，清理刚才的备份
  exit 0
fi

if [ "$RECONFIG" -eq 1 ]; then
  env_set COMPOSE_PROFILES "$PROFILES" "$ENV_FILE"
fi

echo
echo "${bold}----- 变更汇总 -----${reset}"
echo "  变更键: ${changed_keys}"
[ "$RECONFIG" -eq 1 ] && echo "  COMPOSE_PROFILES: ${PROFILES:-<空>}"
echo "  Vector 实例: ${CUR_VECTOR} → ${VECTOR_NEW}"

echo
validate_env "$ENV_FILE" || die "配置校验未通过：请检查上方报错，修正后重跑（或对照 ${BACKUP_DIR}/.env 还原）"

if [ "$SCALE_DOWN" -eq 1 ]; then
  log_info "缩减实例前暂停 House 并排空 Vector 缓冲（数据目录保留，不会丢指标）..."
  pause_house "$TARGET_DIR" || die "暂停 House 失败：实例数未生效，请排查后重跑"
  if ! wait_vector_buffers_drained "$TARGET_DIR"; then
    log_warn "各 sink 当前积压："
    vector_buffer_report "$TARGET_DIR" || true
    log_warn "恢复 House（Vector 配置未变更）..."
    resume_house "$TARGET_DIR" \
      || log_err "恢复 House 失败，请手动执行: cd ${TARGET_DIR} && docker compose start swanlab-house"
    die "实例数未变更；请检查 ClickHouse 可用性与 Vector 日志后重试"
  fi
fi

render_vector_services "$TARGET_DIR" "${SCRIPT_DIR}/docker-compose.vector.yaml.tpl" \
  || die "渲染 Vector 服务失败：请检查 ${SCRIPT_DIR}/docker-compose.vector.yaml.tpl 与 ${ENV_FILE}"
render_check "$TARGET_DIR"

echo
[ "$RECONFIG" -eq 1 ] && log_warn "注意：切换只改连接指向，不迁移数据（外接→本机 = 空库/空桶起步）"
read -r -p "是否执行 docker compose up -d 使配置生效? (Y/n): " ANS_UP
if [[ -z "$ANS_UP" || "$ANS_UP" =~ ^[Yy]$ ]]; then
  log_info "重建服务（docker compose up -d）..."
  # 需要清理容器时，先确认项目内没有其他目录的部署，避免误删
  if [ "$RECONFIG" -eq 1 ] || [ "$SCALE_DOWN" -eq 1 ]; then
    proj=$(env_get COMPOSE_PROJECT_NAME "$ENV_FILE")
    if [ -n "$proj" ] && foreign_project_container "$TARGET_DIR" "$proj"; then
      die "项目 ${proj} 存在其他目录创建的容器: ${FOREIGN_CONTAINER}（${FOREIGN_WD}）；请先停止该部署后重试"
    fi
  fi
  if [ "$SCALE_DOWN" -eq 1 ]; then
    (cd "${TARGET_DIR}" && docker compose up -d --remove-orphans) \
      || die "up -d 失败：配置已写入 ${ENV_FILE}，可手动排查后重试"
  else
    (cd "${TARGET_DIR}" && docker compose up -d) \
      || die "up -d 失败：配置已写入 ${ENV_FILE}，可手动排查后重试"
  fi
  # 切到外部的数据服务不再受 profile 管理，up 不会动它们的旧容器，需显式停止并删除
  if [ "$RECONFIG" -eq 1 ]; then
    stale_services=()
    has_profile postgres   || stale_services+=(postgres)
    has_profile redis      || stale_services+=(redis)
    has_profile clickhouse || stale_services+=(clickhouse)
    [ "$(env_get SS_STORAGE_TYPE "$ENV_FILE")" = "remote" ] && stale_services+=(minio minio-init)
    if [ ${#stale_services[@]} -gt 0 ]; then
      log_info "清理已切换到外部的本机容器: ${stale_services[*]}"
      (cd "${TARGET_DIR}" && docker compose rm -f -s "${stale_services[@]}") \
        || log_warn "旧容器清理失败，可手动执行: cd ${TARGET_DIR} && docker compose rm -f -s ${stale_services[*]}"
    fi
  fi
  wait_services_healthy "${TARGET_DIR}" || exit 1
  log_ok "配置已生效（变更前 .env 备份于 ${BACKUP_DIR}）"
else
  log_info "已跳过生效步骤：配置已写入 ${ENV_FILE}，可执行 cd ${TARGET_DIR} && docker compose up -d 生效"
  [ "$RECONFIG" -eq 1 ] && log_warn "切换外接后本机数据容器不会自动删除，可执行 cd ${TARGET_DIR} && docker compose rm -f -s <已切换的服务名> 清理"
  [ "$SCALE_DOWN" -eq 1 ] && log_warn "注意：House 已被暂停，执行上面命令后会重新启动"
fi
