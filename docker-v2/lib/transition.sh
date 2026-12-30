#!/bin/bash
# upgrade.sh 和迁移执行器共用。切换只管理部署配置，绝不复制或替换 data。
transition_files=(.env docker-compose.yaml docker-compose.vector.yaml docker-compose.override.yaml fluent-bit.conf)

stage_transition() {
  STAGE=$(mktemp -d) || die "无法创建配置临时目录"
  trap 'rm -rf "$STAGE"' EXIT
}

preflight_transition() {
  local dir="$1" kind="$2"
  if [ "$kind" = v2 ]; then
    validate_env "$dir/.env" || die "目标配置无效，当前服务未修改"
    [ -d "$dir/config" ] && [ -f "$dir/docker-compose.vector.yaml" ] || die "目标配置不完整"
  else
    validate_legacy_deployment "$dir"
    if grep -q 'fluent-bit.conf:/conf/' "$dir/docker-compose.yaml"; then
      [ -f "$dir/fluent-bit.conf" ] || die "目标配置缺少 fluent-bit.conf"
    fi
  fi
  render_check "$dir"
  if [ "${CHECK_ONLY:-0}" = 0 ]; then
    pull_images "$dir" "$OFFLINE" || die "目标镜像不可用，当前服务未修改"
  fi
}

backup_transition() {
  local dir="$1" action="$2" f
  mkdir -p "$dir/backups"
  BACKUP_DIR="$dir/backups/pre-$action-$(date +%Y%m%d%H%M%S)"
  if [ -e "$BACKUP_DIR" ]; then BACKUP_DIR="$BACKUP_DIR-$$"; fi
  mkdir -m 700 "$BACKUP_DIR"
  for f in "${transition_files[@]}" config; do
    if [ -e "$dir/$f" ]; then cp -a "$dir/$f" "$BACKUP_DIR/"; fi
  done
  if [ "$action" = upgrade ] && compose_is_docker_v2 "$dir/docker-compose.yaml"; then
    {
      echo "date=$(date '+%Y-%m-%dT%H:%M:%S%z')"
      echo "from_version=$(env_get SWANLAB_VERSION "$dir/.env")"
      echo "to_version=$TARGET_VERSION"
      echo "compose_override=$([ -f "$dir/docker-compose.override.yaml" ] && echo yes || echo no)"
      echo "hostname=$(hostname)"
    } > "$BACKUP_DIR/metadata.txt"
  fi
  log_info "已备份当前配置到 $BACKUP_DIR"
}

apply_transition() {
  local src="$1" dir="$2" f
  for f in "${transition_files[@]}"; do
    if [ -f "$src/$f" ]; then
      cp "$src/$f" "$dir/$f" || return 1
    else
      rm -f "$dir/$f" || return 1
    fi
  done
  # 旧业务仍然需要当前 ClickHouse 的配置。
  if [ -d "$src/config" ]; then
    rm -rf "$dir/config" || return 1
    cp -a "$src/config" "$dir/config" || return 1
  fi
}

# 只在有写入服务运行时暂停。失败时由切换事务恢复。
drain_transition() {
  local dir="$1" running
  running=$(cd "$dir" && docker compose ps --status running -q swanlab-house) || die "无法查询写入服务"
  if [ -n "$running" ]; then
    phase=paused
    pause_house "$dir" || die "暂停写入失败"
  fi
  if [ "$#" -gt 1 ]; then
    shift
    (cd "$dir" && docker compose up -d --no-recreate --pull never --wait --wait-timeout 180 "$@") || die "无法启动 Vector"
  fi
  wait_vector_buffers_drained "$dir" || die "指标未排空，已中止切换"
}

# 外接部署切换到本地后，仅更新常驻业务容器，跳过数据库迁移和数据服务。
start_versioned_apps() {
  compose_up "$1" --pull never --no-deps swanlab-server swanlab-auth swanlab-house swanlab-cloud swanlab-next &&
    wait_services_healthy "$1"
}

recover_transition() {
  local restore="$BACKUP_DIR"
  case "$phase" in
    paused) resume_house "$dir"; return ;;
    legacy_paused)
      (cd "$dir" && docker compose start fluent-bit swanlab-house swanlab-server "${rotation[@]}")
      return ;;
  esac
  if [ "$phase" = starting ]; then
    case "$mode" in
      to_legacy)
        (cd "$dir" && docker compose rm -sf traefik fluent-bit logrotate swanlab-server swanlab-house swanlab-next swanlab-cloud) || return 1 ;;
      migrate)
        # 新版可能已写入数据，不能再启动备份里的旧 Redis 和 MinIO。
        restore="$BACKUP_DIR/recovery"
        stop_v2_apps "$dir" || return 1 ;;
    esac
  fi
  if [ "$mode" = app_version ]; then
    cp "$restore/.env" "$dir/.env" && start_versioned_apps "$dir"
    return
  fi
  apply_transition "$restore" "$dir" || return 1
  if [ "$mode" = legacy ]; then
    start_legacy_services "$dir"
  elif [ "$mode" = migrate ]; then
    start_legacy_services "$dir" --no-recreate
  else
    (cd "$dir" && docker compose up -d --pull never) && wait_services_healthy "$dir"
  fi
}

transition_failed() {
  local status="$1"
  trap - EXIT INT TERM
  if [ "$status" -eq 0 ] || [ "$phase" = ready ]; then exit "$status"; fi
  log_warn "切换未完成，正在恢复原服务。已执行的数据库变更不会撤销。"
  if (recover_transition); then
    log_ok "已恢复原服务，原配置备份位于 $BACKUP_DIR"
  else
    log_err "自动恢复失败，配置备份位于 $BACKUP_DIR。请检查容器状态和日志："
    printf 'cd %q && docker compose ps -a && docker compose logs --tail 100\n' "$dir" >&2
    local src="$BACKUP_DIR"
    if [ "$mode" = migrate ] && [ "$phase" = starting ]; then
      log_err "请先检查新版 Vector 和 ClickHouse，确认缓冲排空后再恢复旧业务，勿直接移除 Vector。"
      exit "$status"
    fi
    log_err "排除故障后，使用以下命令按原业务配置启动："
    printf 'cd %q && docker compose --project-directory %q --env-file %q -f %q' "$dir" "$dir" "$src/.env" "$src/docker-compose.yaml" >&2
    if [ -f "$src/docker-compose.override.yaml" ]; then printf ' -f %q' "$src/docker-compose.override.yaml" >&2; fi
    printf ' up -d --pull never\n' >&2
  fi
  exit "$status"
}

v2_apps=(gateway gateway-plugins server-migrate minio-init swanlab-server swanlab-auth swanlab-house swanlab-cloud swanlab-next vector-route-ready)

# 独立子 shell 隔离退出钩子。调用方须直接调用，不要用 if/|| 关闭 errexit。
run_transition() (
  set -e
  dir="$1" target="$2" mode="$3" phase=ready
  trap 'transition_failed "$?"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  case "$mode" in
    migrate)
      [ -n "$(vector_services "$target")" ] || die "缺少 Vector 服务"
      prepare_legacy_redis_aof || die "Redis AOF 准备失败"
      rotation=()
      if grep -q '^  logrotate:' "$dir/docker-compose.yaml" &&
         [ -n "$(cd "$dir" && docker compose ps --status running -q logrotate)" ]; then
        rotation=(logrotate)
      fi
      phase=legacy_paused
      (cd "$dir" && docker compose stop swanlab-house swanlab-server "${rotation[@]}")
      save_legacy_redis_rdb
      drain_poll || die "无法确认 Fluent Bit 已排空，已中止迁移"
      phase=switching
      (cd "$dir" && docker compose down) ;;
    to_legacy) stop_v2_apps "$dir" ;;
    legacy) : ;;
    app_version)
      drain_transition "$dir"
      phase=switching
      cp "$target/.env" "$dir/.env"
      phase=starting
      start_versioned_apps "$dir" || die "业务版本回滚失败"
      trap - EXIT INT TERM
      exit 0 ;;
    v2)
      drain_transition "$dir"
      phase=switching
      stop_vector_services "$dir" ;;
    *) die "未知切换方式 $mode" ;;
  esac
  phase=switching
  apply_transition "$target" "$dir"
  phase=starting
  case "$mode" in
    legacy) start_legacy_services "$dir" || die "旧版服务启动失败" ;;
    to_legacy) start_legacy_services "$dir" --no-recreate || die "旧版服务启动失败" ;;
    *)
      compose_up "$dir" --pull never || die "目标服务启动失败"
      wait_services_healthy "$dir" || die "目标服务未通过健康检查"
      if [ "$mode" = migrate ]; then verify_migrated_redis "$dir" "$LEGACY_REDIS_DBSIZE"; fi ;;
  esac
  trap - EXIT INT TERM
)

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
  local routed=0
  if grep -q 'legacy-storage.service=swanlab-s3' "$backup/docker-compose.yaml"; then routed=1; fi
  awk -v route="$routed" '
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
    !route && svc=="traefik:" && /^    container_name:/ {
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

stop_v2_apps() {
  local dir="$1" vectors root svc running
  local -a vector_list=()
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
    drain_transition "$dir" "${vector_list[@]}"
  fi
  phase=switching
  (cd "$dir" && docker compose stop "${v2_apps[@]}" "${vector_list[@]}" && docker compose rm -f "${v2_apps[@]}" "${vector_list[@]}") \
    || die "停止或移除新版业务容器失败，当前配置仍保留"
}
