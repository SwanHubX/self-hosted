#!/bin/bash
# 由 upgrade.sh 加载。仅处理恢复到 Fluent Bit 的备份。
set -e

# 以同一运行目录解析相对挂载。若新旧配置会改变任何数据服务，停服前中止。
data_service_hashes() {
  docker compose --project-directory "$1" --env-file "$2/.env" -f "$2/docker-compose.yaml" config --hash '*' |
    awk '/^(postgres|redis|clickhouse|minio) / { print; n++ } END { if (n != 4) exit 1 }' | sort
}

# 只替换业务层。数据服务沿用运行目录的定义和 Compose 项目名。
prepare_legacy_app() {
  local current="$1" backup="$2" out="$3" key
  cp "$backup/.env" "$out/.env"
  for key in COMPOSE_PROJECT_NAME DATA_PATH "${DATA_PASSWORD_KEYS[@]}"; do
    env_set "$key" "$(env_get "$key" "$current/.env")" "$out/.env"
  done
  # 旧网关使用 minio-host 中间件，转发到现有 MinIO 容器发布的服务。
  # 直接启动旧业务进程，不向当前数据库重复应用旧版迁移。
  awk '
    /^  [a-zA-Z0-9_-]+:/ { svc=$1 }
    /^[^ #]/ { svc="" }
    FNR==NR {
      if (svc ~ /^(postgres|redis|clickhouse|minio):$/) data[svc]=data[svc] $0 "\n"
      next
    }
    /^  [a-zA-Z0-9_-]+:/ || /^[^ #]/ {
      skip=(svc in data || svc=="create-buckets:")
      if (svc in data) { printf "%s", data[svc]; seen[svc]=1 }
    }
    skip { next }
    svc=="traefik:" && /^    container_name:/ {
      print
      print "    labels:"
      print "      - \"traefik.http.routers.legacy-storage.rule=PathPrefix(`/swanlab-public`) || PathPrefix(`/swanlab-private`)\""
      print "      - \"traefik.http.routers.legacy-storage.middlewares=minio-host@file\""
      print "      - \"traefik.http.routers.legacy-storage.service=swanlab-s3@docker\""
      route=1
      next
    }
    svc=="swanlab-server:" && /^    command:/ {
      print "    command: [\"pm2-runtime\", \"app.js\"]"
      server=1
      next
    }
    /- DATABASE_URL(_REPLICA)?=/ { sub(/swanlab:[^@]*@postgres/, "swanlab:${POSTGRES_PASSWORD}@postgres") }
    /- SH_DATABASE_URL=/ { sub(/swanlab:[^@]*@clickhouse/, "swanlab:${CLICKHOUSE_PASSWORD}@clickhouse") }
    /- (SH_MINIO_SECRET_KEY|SECRET_KEY)=/ { sub(/=.*/, "=${MINIO_ROOT_PASSWORD}") }
    /CLICKHOUSE_PASS:/ { sub(/CLICKHOUSE_PASS:.*/, "CLICKHOUSE_PASS: ${CLICKHOUSE_PASSWORD}") }
    { print }
    END {
      if (!route || !server || !seen["postgres:"] || !seen["redis:"] || !seen["clickhouse:"] || !seen["minio:"]) exit 1
    }
  ' "$current/docker-compose.yaml" "$backup/docker-compose.yaml" > "$out/docker-compose.yaml" \
    || die "无法从旧版备份生成业务配置，当前服务未修改"
}

switch_to_legacy_app() {
  local dir="$1" vectors root svc running
  local -a apps=(gateway gateway-plugins server-migrate minio-init swanlab-server swanlab-auth swanlab-house swanlab-cloud swanlab-next vector-route-ready) vector_list=()
  local pending=0
  vectors=$(vector_services "$dir") || die "无法读取 Vector 服务"
  [ -n "$vectors" ] || die "缺少 Vector 配置"
  root=$(resolve_deployment_data_root "$dir" "$(env_get DATA_PATH "$dir/.env")")
  # 新版可能尚未启动。只要有容器或磁盘缓冲，就必须确认已发送完成。
  for svc in $vectors; do
    vector_list+=("$svc")
    running=$(cd "$dir" && docker compose ps -aq "$svc") || die "无法查询 $svc"
    if [ -n "$running" ] || [ -d "$root/$svc" ]; then pending=1; fi
  done
  if [ "$pending" -gt 0 ]; then
    running=$(cd "$dir" && docker compose ps --status running -q swanlab-house) || die "无法查询写入服务"
    if [ -n "$running" ]; then pause_house "$dir" || die "暂停写入失败"; fi
    if ! (cd "$dir" && docker compose up -d --no-recreate --pull never --wait --wait-timeout 180 "${vector_list[@]}") ||
       ! wait_vector_buffers_drained "$dir"; then
      if [ -n "$running" ]; then resume_house "$dir" || log_warn "请手动恢复 swanlab-house"; fi
      die "无法确认指标已写入，已中止回滚。请检查 Vector 和 ClickHouse 后重试"
    fi
  fi
  (cd "$dir" && docker compose stop "${apps[@]}" "${vector_list[@]}" && docker compose rm -f "${apps[@]}" "${vector_list[@]}") \
    || die "停止或移除新版业务容器失败，当前配置仍保留"
}

validate_legacy_deployment "$ROLLBACK_DIR"
CURRENT_STATE=$(detect_deployment_state "$TARGET_DIR")
RESTORE_DIR="$ROLLBACK_DIR"
START_ARGS=()
case "$CURRENT_STATE" in
  legacy)
    validate_legacy_deployment "$TARGET_DIR"
    if grep -q 'legacy-storage.service=swanlab-s3' "$TARGET_DIR/docker-compose.yaml" &&
       ! grep -q 'legacy-storage.service=swanlab-s3' "$ROLLBACK_DIR/docker-compose.yaml"; then
      die "不能使用旧数据服务配置覆盖当前数据服务，请使用回滚后的业务配置备份"
    fi
    ;;
  v2)
    [ "${ROLLBACK_DIR%/*}" = "$TARGET_DIR/backups" ] &&
      grep -Fxq "dir=$TARGET_DIR" "$ROLLBACK_DIR/metadata.txt" &&
      grep -Fq 'from=docker(fluent-bit)' "$ROLLBACK_DIR/metadata.txt" \
      || die "请使用本部署的 backups/pre-migrate-<时间戳> 备份"
    check_no_cross_arch_override "$TARGET_DIR"
    check_no_cross_arch_override "$ROLLBACK_DIR"
    validate_env "$TARGET_DIR/.env" || die "当前配置无效"
    RESTORE_DIR=$(mktemp -d)
    trap 'rm -rf "$RESTORE_DIR"' EXIT
    prepare_legacy_app "$TARGET_DIR" "$ROLLBACK_DIR" "$RESTORE_DIR"
    before=$(data_service_hashes "$TARGET_DIR" "$TARGET_DIR") || die "无法解析当前数据服务"
    after=$(data_service_hashes "$TARGET_DIR" "$RESTORE_DIR") || die "无法解析回滚后的数据服务"
    [ "$before" = "$after" ] || die "回滚会改变当前数据服务配置，已中止，当前服务未修改"
    START_ARGS+=(--no-recreate)
    ;;
  *) die "无法识别当前部署架构" ;;
esac
if grep -q 'fluent-bit.conf:/conf/' "$ROLLBACK_DIR/docker-compose.yaml"; then
  [ -f "$ROLLBACK_DIR/fluent-bit.conf" ] || die "备份缺少 fluent-bit.conf"
fi
(cd "$RESTORE_DIR" && docker compose config --quiet) || die "旧版备份配置无效"
log_info "运行目录: $TARGET_DIR"
log_info "旧版备份: $ROLLBACK_DIR"
if [ "$CURRENT_STATE" = v2 ]; then
  log_warn "回滚期间网页和实验上传会中断，请先暂停上报。"
  log_warn "只回退业务版本，保留当前数据库、实验、指标和文件。已删除的数据不会恢复。"
  log_warn "旧版可能无法显示新版创建的部分图表和指标，包含这些图表的分组也可能无法加载。"
  log_warn "访问端口和业务配置将恢复到升级前的设置。新版的域名、网关、实例数量和指标采集设置将不再生效。"
else
  log_warn "将重启服务并恢复旧版配置，不会回退数据库。"
fi
if [ "$CURRENT_STATE" = legacy ] && [ -f "$ROLLBACK_DIR/fluent-bit.conf" ]; then
  log_warn "实验指标将按备份时的规则采集，之后修改的采集规则不再生效。"
fi
read -r -p "确认回滚? (y/N): " CONFIRM || die "已取消"
[[ "$CONFIRM" =~ ^[Yy]$ ]] || die "已取消"
pull_images "$RESTORE_DIR" "$OFFLINE" || die "旧版镜像不可用"

PRE_ROLLBACK="$TARGET_DIR/backups/pre-rollback-$(date +%Y%m%d%H%M%S)"
mkdir -p "$TARGET_DIR/backups"
mkdir -m 700 "$PRE_ROLLBACK" || die "无法创建回滚前备份，请稍后重试"
cp "$TARGET_DIR/docker-compose.yaml" "$TARGET_DIR/.env" "$PRE_ROLLBACK/"
for file in docker-compose.vector.yaml docker-compose.override.yaml fluent-bit.conf config; do
  if [ -e "$TARGET_DIR/$file" ]; then cp -a "$TARGET_DIR/$file" "$PRE_ROLLBACK/"; fi
done
log_info "回滚前备份: $PRE_ROLLBACK"
if [ "$CURRENT_STATE" = v2 ]; then
  switch_to_legacy_app "$TARGET_DIR"
  rm -f "$TARGET_DIR/docker-compose.vector.yaml"
fi
cp "$RESTORE_DIR/docker-compose.yaml" "$RESTORE_DIR/.env" "$TARGET_DIR/"
for file in fluent-bit.conf docker-compose.override.yaml; do
  if [ -f "$ROLLBACK_DIR/$file" ]; then
    cp "$ROLLBACK_DIR/$file" "$TARGET_DIR/"
  elif [ "$file" = docker-compose.override.yaml ]; then
    rm -f "$TARGET_DIR/$file"
  fi
done
start_legacy_services "$TARGET_DIR" "${START_ARGS[@]}" || die "旧版启动失败，回滚前备份位于 $PRE_ROLLBACK"
log_ok "旧版 Docker 已恢复，回滚前备份位于 $PRE_ROLLBACK"
