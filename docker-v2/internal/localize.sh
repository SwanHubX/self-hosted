#!/bin/bash
# 由 upgrade.sh 加载。仅处理曾支持外接服务的 docker-v2 部署。
LOCAL_BASE=""
LOCAL_SERVICES=""
LOCAL_REPORT=""
LOCAL_TOOL="$SCRIPT_DIR/internal/localize.py"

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

prepare_localization() {
  if ! has_external_settings "$TARGET_DIR"; then
    # A profile can also be disabled through the calling environment.
    grep -q '^    profiles:' "$TARGET_DIR/docker-compose.yaml" || return 0
    local active
    active=$(cd "$TARGET_DIR" && docker compose config --services) || die "无法读取当前服务"
    if [ "$(grep -Ec '^(postgres|redis|clickhouse|minio)$' <<< "$active")" = 4 ]; then return 0; fi
  fi
  check_no_cross_arch_override "$TARGET_DIR"
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null || die "外接服务迁移需要 Python 3.9+"
  LOCAL_SERVICES=$(python3 "$LOCAL_TOOL" plan "$TARGET_DIR") || die "无法确认外接服务配置"
  [ -n "$LOCAL_SERVICES" ] || return 0
  LOCAL_BASE="$STAGE/local"
  build_local_bundle "$TARGET_DIR" "$TARGET_DIR" "$LOCAL_BASE"
  preflight_transition "$LOCAL_BASE" v2
  if [ "$CHECK_ONLY" = 1 ]; then require_docker; fi
  log_warn "将先把外接服务迁到本机：$LOCAL_SERVICES。请暂停所有上报，确保数据库和桶仅供本部署使用。"
  log_warn "复制失败的服务将启用空的本地实例，历史数据需手动迁移。不会删除外接源数据。"
  python3 "$LOCAL_TOOL" check "$TARGET_DIR" "$LOCAL_BASE" || die "本地化预检未通过"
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
