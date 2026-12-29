#!/bin/bash
# 由 upgrade.sh 加载。沿用旧 docker/upgrade.sh 的编排兼容处理，仅修改临时副本。
set -e
validate_legacy_deployment "$TARGET_DIR"
require_compose_v5
docker info >/dev/null 2>&1 || die "无法连接 Docker"
log_info "旧版 Docker 升级到 v${TARGET_VERSION}，保留 Fluent Bit，不迁移架构"
[ "$CHECK_ONLY" -eq 0 ] || exit 0
read -r -p "升级将重启 ${TARGET_DIR} 的服务，继续? (y/N): " CONFIRM || die "已取消"
[[ "$CONFIRM" =~ ^[Yy]$ ]] || die "已取消"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
COMPOSE_FILE="$WORK_DIR/docker-compose.yaml"
cp "$TARGET_DIR/docker-compose.yaml" "$TARGET_DIR/.env" "$WORK_DIR/"
if [ -f "$TARGET_DIR/docker-compose.override.yaml" ]; then
  cp "$TARGET_DIR/docker-compose.override.yaml" "$WORK_DIR/"
fi

# 在指定服务的已有列表中插入一项，或创建缺少的配置块。
insert_setting() {
  awk -v svc="$1" -v key="$2" -v value="$3" -v create="$4" '
    /^  [^ ]/ { active = ($1 == svc ":") }
    { print }
    active && create && $1 == "image:" { print "    " key ":"; print "      " value }
    active && !create && $1 == key ":" { print "      " value }
  ' "$COMPOSE_FILE" > "$WORK_DIR/updated"
  mv "$WORK_DIR/updated" "$COMPOSE_FILE"
}
add_new_var() { insert_setting "$@" 0; }
add_new_key_with_value() { insert_setting "$@" 1; }

add_replica_env() {
    sed -i.bak -E '
    /^[[:space:]]*swanlab-server:/,/^$/ {
        /environment:/,/^[[:space:]]*- / {
            /^[[:space:]]*- DATABASE_URL=/ {
                p
                s/DATABASE_URL=/DATABASE_URL_REPLICA=/
            }
        }
    }
    ' "$COMPOSE_FILE"
}

# 为指定 service 添加 traefik 端口 label
add_traefik_port_label() {
  local service=$1
  local port=$2
  add_new_var "$service" "labels" "- \"traefik.http.services.${service}.loadbalancer.server.port=${port}\""
}
# 为服务添加健康检查
add_health_check(){
  local service=$1
  local port=$2

  add_new_key_with_value "$service" "healthcheck" "start_period: 5s"
  add_new_var "$service" "healthcheck" "retries: 5"
  add_new_var "$service" "healthcheck" "timeout: 3s"
  add_new_var "$service" "healthcheck" "interval: 5s"
  add_new_var "$service" "healthcheck" "test: [\"CMD\", \"wget\", \"--spider\", \"-q\", \"0.0.0.0:${port}\"]"
}

# update swanlab-server command config
update_server_command() {
    sed -i.bak '
    /^[[:space:]]*command: bash -c "npx prisma migrate deploy && pm2-runtime app.js"/ {
        s/&& pm2-runtime app.js"/\&\& node migrate.js \&\& pm2-runtime app.js"/
    }
    ' "$COMPOSE_FILE"
}

migrate_registry() {
    # NOTE: legacy logrotate is identified by the "v1" tag; the current layout is
    # "logrotate:1.0", so matching bare "logrotate:" would false-positive forever.
    if ! grep -qE 'ccr\.ccs\.tencentyun\.com|repo\.swanlab\.cn/self-hosted/((redis-stack-server|clickhouse|minio|minio-mc):|logrotate:v1)' "$COMPOSE_FILE"; then
        return 0
    fi

    echo "🔁 Detected legacy image layout, migrating to repo.swanlab.cn ..."

    sed -i.bak -E \
        -e 's|ccr\.ccs\.tencentyun\.com/self-hosted/|repo.swanlab.cn/self-hosted/|g' \
        -e 's|repo\.swanlab\.cn/self-hosted/redis-stack-server:[^[:space:]]+|repo.swanlab.cn/self-hosted/redis-stack:7.2.0-v15|' \
        -e 's|repo\.swanlab\.cn/self-hosted/clickhouse:[^[:space:]]+|repo.swanlab.cn/self-hosted/clickhouse-server:24.3|' \
        -e 's|repo\.swanlab\.cn/self-hosted/minio-mc:[^[:space:]]+|repo.swanlab.cn/self-hosted/minio/mc:RELEASE.2025-04-08T15-39-49Z|' \
        -e 's|repo\.swanlab\.cn/self-hosted/minio:[^[:space:]]+|repo.swanlab.cn/self-hosted/minio/minio:RELEASE.2025-02-28T09-55-16Z|' \
        -e 's|repo\.swanlab\.cn/self-hosted/logrotate:v[^[:space:]]+|repo.swanlab.cn/self-hosted/logrotate:1.0|' \
        "$COMPOSE_FILE"

    if grep -qE 'ccr\.ccs\.tencentyun\.com|repo\.swanlab\.cn/self-hosted/((redis-stack-server|clickhouse|minio|minio-mc):|logrotate:v1)' "$COMPOSE_FILE"; then
        echo "❌ Registry migration incomplete, please check ${COMPOSE_FILE} manually."
        exit 1
    fi
    echo "✅ Registry migrated to repo.swanlab.cn"
}

migrate_registry
sed -i.bak -E "
  /^[[:space:]]+image: .*swanlab-(server|house|cloud|next):v/ s/:v[^:]+$/:v${TARGET_VERSION}/
  /^[[:space:]]*- VERSION=/ s/VERSION=.*/VERSION=${TARGET_VERSION}/
  /^[[:space:]]+image: .*fluent-bit:/ s/:[^:]+$/:3.1/
  /^[[:space:]]+image: .*traefik:/ s/:[^:]+$/:v3.1/
" "$COMPOSE_FILE"
# update DATABASE_URL_REPLICA
if ! grep -q "DATABASE_URL_REPLICA" "$COMPOSE_FILE"; then
  add_replica_env
fi

# update traefik port label
if ! grep -q "traefik.http.services.swanlab-server.loadbalancer.server.port=3000" "$COMPOSE_FILE"; then
  add_traefik_port_label "swanlab-server" 3000
  add_traefik_port_label "swanlab-house" 3000
  add_traefik_port_label "swanlab-next" 3000

  #  为指定 service 添加 traefik.enable=false
  add_new_key_with_value "postgres" "labels" "- \"traefik.enable=false\""
  add_new_key_with_value "redis" "labels" "- \"traefik.enable=false\""
  add_new_key_with_value "clickhouse" "labels" "- \"traefik.enable=false\""
  add_new_key_with_value "fluent-bit" "labels" "- \"traefik.enable=false\""
  add_new_key_with_value "create-buckets" "labels" "- \"traefik.enable=false\""
  add_new_key_with_value "swanlab-cloud" "labels" "- \"traefik.enable=false\""
fi

# update swanlab-server command
if ! grep -q "node migrate.js" "$COMPOSE_FILE"; then
   update_server_command
fi

# add new variable for containers config, it only can be added once and can not be update existing
# add swanlab-house environment variable
if ! grep -q "SH_DISTRIBUTED_ENABLE" "$COMPOSE_FILE"; then
  add_new_var "swanlab-house" "environment" "- SH_DISTRIBUTED_ENABLE=true"
fi
if ! grep -q "SH_REDIS_URL" "$COMPOSE_FILE"; then
  add_new_var "swanlab-house" "environment" "- SH_REDIS_URL=redis://default@redis:6379"
fi
# add swanlab-server environment variable
if ! grep -q "^ *- VERSION=" "$COMPOSE_FILE"; then
  add_new_var "swanlab-server" "environment" "- VERSION=${TARGET_VERSION}"
fi

# 从 docker-v2 回滚后，由旧网关转发至保留的 MinIO 服务。
if ! grep -q 'legacy-storage.service=swanlab-s3' "$COMPOSE_FILE"; then
  # add missing minio middleware if needed
  if ! grep -q "traefik.http.routers.minio2.middlewares=minio-host@file" "$COMPOSE_FILE"; then
    add_new_var "minio" "labels" "- \"traefik.http.routers.minio2.middlewares=minio-host@file\""
  fi
  if ! grep -q 'traefik.http.routers.minio2.rule=PathPrefix(`/swanlab-private`)' "$COMPOSE_FILE"; then
    add_new_var "minio" "labels" "- \"traefik.http.routers.minio2.rule=PathPrefix(\`/swanlab-private\`)\""
  fi
  # delete old minio labels if exists
  if grep -q 'traefik.http.routers.minio2.rule=PathPrefix(`/swanlab-private/exports`)' "$COMPOSE_FILE"; then
    sed -i.bak '\|traefik\.http\.routers\.minio2\.rule=PathPrefix(`/swanlab-private/exports`)|d' "$COMPOSE_FILE"
  fi
  if grep -q 'traefik.http.routers.minio3.rule=PathPrefix(`/swanlab-private`)' "$COMPOSE_FILE"; then
    sed -i.bak '\|traefik\.http\.routers\.minio3\.rule=PathPrefix(`/swanlab-private`)|d' "$COMPOSE_FILE"
  fi
  # delete minio ports mapping
  # 删除以 'ports:' 开头，并且下一行包含 9000:9000 的两行
  sed -i.bak '/^[[:space:]]*ports:[[:space:]]*$/{
  N
  /"9000:9000"/d
  }' "$COMPOSE_FILE"
fi
# add healthcheck for swanlab-cloud
if ! grep -A 10 'swanlab-cloud:' "$COMPOSE_FILE" | grep -q '^    healthcheck:'; then
  add_health_check "swanlab-cloud" 80
fi
# add healthcheck for swanlab-next
if ! grep -A 10 'swanlab-next:' "$COMPOSE_FILE" | grep -q '^    healthcheck:'; then
  add_health_check "swanlab-next" 3000
fi
# 确保 fluent-bit 使用内置配置（含 histogram 分流）
cp "$SCRIPT_DIR/../docker/fluent-bit.conf" "$WORK_DIR/"
if ! grep -q 'fluent-bit.conf:/conf/fluent-bit.conf' "$COMPOSE_FILE"; then
  add_new_var fluent-bit volumes '- ./fluent-bit.conf:/conf/fluent-bit.conf:ro'
fi
grep -Fq "swanlab-server:v${TARGET_VERSION}" "$COMPOSE_FILE" || die "无法更新旧版镜像"
(cd "$WORK_DIR" && docker compose config --quiet)
pull_images "$WORK_DIR" "$OFFLINE" || die "目标镜像不可用"

BACKUP_DIR="$TARGET_DIR/backups/pre-upgrade-$(date +%Y%m%d%H%M%S)"
mkdir -p "$TARGET_DIR/backups"
mkdir -m 700 "$BACKUP_DIR"
cp "$TARGET_DIR/docker-compose.yaml" "$TARGET_DIR/.env" "$BACKUP_DIR/"
for file in fluent-bit.conf docker-compose.override.yaml; do
  if [ -f "$TARGET_DIR/$file" ]; then cp "$TARGET_DIR/$file" "$BACKUP_DIR/"; fi
done
log_info "升级前配置已备份到 $BACKUP_DIR"
cp "$COMPOSE_FILE" "$WORK_DIR/fluent-bit.conf" "$TARGET_DIR/"
start_legacy_services "$TARGET_DIR" || die "启动失败，请使用 --rollback $BACKUP_DIR"
log_ok "旧版 Docker 已升级至 v${TARGET_VERSION}"
