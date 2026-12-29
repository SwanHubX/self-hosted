#!/bin/bash
# 由 upgrade.sh 加载。仅处理曾支持外接服务的 docker-v2 部署。
LOCAL_BASE=""
LOCAL_SERVICES=""
LOCAL_REPORT=""
source "$SCRIPT_DIR/internal/import.sh" || die "缺少数据导入脚本"

has_external_settings() {
  grep -Eq '^[[:space:]]*(export[[:space:]]+)?(DATABASE_URL|REDIS_URL|CLICKHOUSE_HOST|S3_PUBLIC_ENDPOINT|S3_PRIVATE_ENDPOINT)[[:space:]]*=.+' "$1/.env"
}

# 只保留本地模板认识的配置。回滚时数据目录、凭据和项目名始终来自当前部署。
build_local_bundle() {
  local source="$1" data="$2" out="$3" key value service
  mkdir -p "$out"
  cp "$SCRIPT_DIR/docker-compose.yaml" "$out/"
  cp -R "$SCRIPT_DIR/config" "$out/config"
  cp "$SCRIPT_DIR/.env.example" "$out/.env"
  while IFS='=' read -r key _; do
    case "$key" in ''|'#'*) continue ;; esac
    value=$(env_get "$key" "$source/.env")
    if [ -n "$value" ]; then env_set "$key" "$value" "$out/.env"; fi
  done < "$SCRIPT_DIR/.env.example"
  for key in DATA_PATH COMPOSE_PROJECT_NAME "${DATA_PASSWORD_KEYS[@]}"; do
    value=$(env_get "$key" "$data/.env")
    case "$key" in
      POSTGRES_PASSWORD) service=postgres ;;
      CLICKHOUSE_PASSWORD) service=clickhouse ;;
      MINIO_ROOT_PASSWORD) service=minio ;;
      *) service=- ;;
    esac
    if [[ " $LOCAL_SERVICES " == *" $service "* ]]; then value=$(random_password); fi
    env_set "$key" "$value" "$out/.env"
  done
  env_set SWANLAB_LOCALIZED 1 "$out/.env"
  render_vector_services "$out" "$SCRIPT_DIR/docker-compose.vector.yaml.tpl"
}

# 只保留旧模板需要的插值结果，不执行 .env 中的内容。
external_config() {
  (cd "$TARGET_DIR" && docker compose config --environment) |
    grep -E '^(DATA_PATH|DATABASE_URL|REDIS_URL|CLICKHOUSE_(HOST|USER|DATABASE|TCP_PORT|PASSWORD)|S3_[A-Z_]+)='
}

plan_imports() {
  local active service key endpoint
  active=$(cd "$TARGET_DIR" && docker compose config --services) || die "无法读取当前服务"
  external_config > "$STAGE/external.env" || die "无法解析外接配置"
  for service in postgres redis clickhouse minio; do
    case "$service" in
      postgres) key=DATABASE_URL ;;
      redis) key=REDIS_URL ;;
      clickhouse) key=CLICKHOUSE_HOST ;;
      minio) key=S3_PUBLIC_ENDPOINT ;;
    esac
    endpoint=$(source_value "$key")
    if grep -Fxq "$service" <<< "$active"; then
      [ -z "$endpoint" ] || die "$service 同时配置了本地和外接服务，请检查 COMPOSE_PROFILES"
    else
      [ -n "$endpoint" ] || die "$service 未启用且缺少外接地址"
      LOCAL_SERVICES="${LOCAL_SERVICES:+$LOCAL_SERVICES }$service"
    fi
  done
}

check_import_paths() {
  local service path contents
  for service in $LOCAL_SERVICES; do
    path="$LOCAL_ROOT/$service"
    [ ! -L "$path" ] || die "不能将数据导入符号链接 $path"
    [ -e "$path" ] || continue
    [ -d "$path" ] || die "目标不是目录 $path"
    contents=$(find "$path" -mindepth 1 -maxdepth 1 -print -quit) || die "无法检查 $path"
    [ -z "$contents" ] || die "$path 已有数据，不能覆盖"
  done
}

check_imports() {
  local path target_path service bytes free total=0
  path=$(source_value DATA_PATH)
  target_path=$(cd "$LOCAL_BASE" && docker compose config --environment | awk '/^DATA_PATH=/{print substr($0,11)}') || die "无法确认本地数据目录"
  [ "${path:-./data}" = "${target_path:-./data}" ] || die "本地化将改变数据目录，已中止"
  LOCAL_ROOT=$(resolve_deployment_data_root "$TARGET_DIR" "${path:-./data}")
  [ -n "$LOCAL_ROOT" ] || die "无法确认本地数据目录"
  check_import_paths
  path=$LOCAL_ROOT
  while [ ! -d "$path" ]; do path=$(dirname "$path"); done
  free=$(df -kP "$path" | awk 'NR==2 {print $4}') || die "无法读取磁盘容量"
  [[ "$free" =~ ^[0-9]+$ ]] || die "无法读取磁盘容量"
  for service in $LOCAL_SERVICES; do
    if bytes=$("import_$service" 2>/dev/null) && [[ "$bytes" =~ ^[0-9]+$ ]]; then
      total=$((total + bytes))
      log_ok "$service 源端读取检查通过"
    else
      log_warn "$service 源端检查未通过或本机缺少客户端镜像。正式操作会重试，失败则启用空实例。"
    fi
  done
  log_info "本地数据目录 ${LOCAL_ROOT}，可用 $((free / 1024)) MiB，已统计源数据 $((total / 1048576)) MiB（不含 Redis、未能读取的服务和导入临时空间）"
  [ "$total" -lt "$((free * 1024))" ] || die "本机可用空间不足，请先扩容"
}

# 复用模板的镜像、挂载、凭据和启动参数。一次性容器不发布端口和服务别名。
import_one() (
  local service="$1" work="$2" cid attempt
  cid=$(cd "$LOCAL_BASE" && DATA_PATH="$work" docker compose run --no-deps --pull never -d \
    -l traefik.enable=false "$service")
  [ -n "$cid" ] || die "无法创建临时 $service"
  trap 'docker stop -t 60 "$cid" >/dev/null && docker rm "$cid" >/dev/null || exit 1' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  local -a probe
  case "$service" in
    # initdb 期间临时 PostgreSQL 只监听 Unix socket。
    postgres) probe=(pg_isready -h 127.0.0.1 -U swanlab -d app) ;;
    redis) probe=(redis-cli -e ping) ;;
    clickhouse) probe=(wget --spider -q 127.0.0.1:8123/ping) ;;
    minio) probe=(curl -f http://127.0.0.1:9000/minio/health/live) ;;
  esac
  for ((attempt=0; attempt<90; attempt++)); do
    if docker exec "$cid" "${probe[@]}" >/dev/null 2>&1; then break; fi
    sleep 2
  done
  [ "$attempt" -lt 90 ] || die "临时 $service 实例无法启动"
  if "import_$service" "$cid" >/dev/null 2>&1; then
    touch "$work/.$service.ok"
  else
    echo "${service}：复制或校验失败，需手动迁移。未启用的临时数据位于 $work/$service" >> "$LOCAL_REPORT"
    log_warn "$service 将启用空实例"
  fi
)

copy_external_data() {
  local copy_redis="$1" service work
  LOCAL_REPORT="$BACKUP_DIR/manual-migration.txt"
  external_config | cmp -s - "$STAGE/external.env" || die "外接配置已改变，请重新执行"
  mkdir -p "$LOCAL_ROOT"
  check_import_paths
  work=$(mktemp -d "$LOCAL_ROOT/.localize-XXXXXXXX")
  for service in $LOCAL_SERVICES; do
    if [ "$service" = redis ] && [ "$copy_redis" != yes ]; then
      echo "redis：未确认独占，需手动迁移本部署的键。" >> "$LOCAL_REPORT"
      continue
    fi
    log_info "正在迁移 $service"
    import_one "$service" "$work"
  done
  check_import_paths
  for service in $LOCAL_SERVICES; do
    [ -f "$work/.$service.ok" ] || continue
    if [ -d "$LOCAL_ROOT/$service" ]; then rmdir "$LOCAL_ROOT/$service"; fi
    mv "$work/$service" "$LOCAL_ROOT/$service"
    rm "$work/.$service.ok"
  done
  if [ -z "$(find "$work" -mindepth 1 -maxdepth 1 -print -quit)" ]; then rmdir "$work"; fi
}

prepare_localization() {
  if ! has_external_settings "$TARGET_DIR"; then
    # A profile can also be disabled through the calling environment.
    grep -q '^    profiles:' "$TARGET_DIR/docker-compose.yaml" || return 0
    local active
    active=$(cd "$TARGET_DIR" && docker compose config --services) || die "无法读取当前服务"
    if [ "$(grep -Ec '^(postgres|redis|clickhouse|minio)$' <<< "$active")" = 4 ]; then return 0; fi
  fi
  check_no_cross_arch_override "$TARGET_DIR"
  plan_imports
  [ -n "$LOCAL_SERVICES" ] || return 0
  LOCAL_BASE="$STAGE/local"
  build_local_bundle "$TARGET_DIR" "$TARGET_DIR" "$LOCAL_BASE"
  preflight_transition "$LOCAL_BASE" v2
  if [ "$CHECK_ONLY" = 1 ]; then require_docker; fi
  log_warn "将先把外接服务迁到本机：${LOCAL_SERVICES}。请暂停所有上报，确保数据库和桶仅供本部署使用。"
  log_warn "复制失败的服务将启用空的本地实例，历史数据需手动迁移。不会删除外接源数据。"
  check_imports
}

localize_before_switch() {
  [ -n "$LOCAL_BASE" ] || return 0
  local answer copy_redis=no
  if [[ " $LOCAL_SERVICES " == *" redis "* ]]; then
    read -r -p "外接 Redis 所选逻辑库是否仅供本部署使用？仅确认后复制，否则使用空本地 Redis (y/N): " answer || die "已取消"
    if [[ "$answer" =~ ^[Yy]$ ]]; then copy_redis=yes; fi
  fi
  backup_transition "$TARGET_DIR" localize
  run_transition "$TARGET_DIR" "$LOCAL_BASE" localize "$copy_redis"
  LOCAL_REPORT="$BACKUP_DIR/manual-migration.txt"
  trap 'report_localization; rm -rf "$STAGE"' EXIT
  log_ok "已在原业务版本验证本地服务，接下来备份本地配置"
}

report_localization() {
  if [ -n "$LOCAL_REPORT" ] && [ -s "$LOCAL_REPORT" ]; then
    log_warn "以下服务使用新建的本地实例，请在恢复上报前手动迁移外接数据并核对关联记录。原连接配置保存在 ${LOCAL_REPORT%/*}/.env"
    cat "$LOCAL_REPORT" >&2
  fi
}
