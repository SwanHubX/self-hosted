#!/usr/bin/env bash
# migrate.sh 直接迁移和 upgrade.sh 自动迁移端到端测试：运行真实迁移逻辑，仅模拟 Docker CLI。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

APP="${TMP_DIR}/docker-v2"
cp -R "${REPO_ROOT}/docker-v2" "${APP}"
# The migration executor lives in the repository template and is intentionally
# excluded from deployed docker-v2 bundles. Include it in the test fixture.
mkdir -p "${APP}/internal"
cp "${REPO_ROOT}/docker-v2/internal/migrate.sh" "${APP}/internal/migrate.sh"
RUN_DIR="${TMP_DIR}/legacy swanlab"
DATA_DIR="${RUN_DIR}/data"
mkdir -p "${DATA_DIR}/postgres/data" "${DATA_DIR}/redis" "${DATA_DIR}/clickhouse/store" "${DATA_DIR}/minio/swanlab-public"
printf 'legacy-pg-marker\n' > "${DATA_DIR}/postgres/data/PG_VERSION"
printf 'legacy-redis-marker\n' > "${DATA_DIR}/redis/dump.rdb"
printf 'legacy-clickhouse-marker\n' > "${DATA_DIR}/clickhouse/store/part.dat"
printf 'legacy-minio-marker\n' > "${DATA_DIR}/minio/swanlab-public/object.bin"
cat > "${RUN_DIR}/.env" <<'EOF'
POSTGRES_PASSWORD=legacy-pg-pass
CLICKHOUSE_PASSWORD=legacy-ch-pass
MINIO_ROOT_PASSWORD=legacy-minio-pass
DATA_PATH=./data
EXPOSE_PORT=18080
EOF
entrypoint=${1:-migrate}
legacy_compose="${REPO_ROOT}/docker/docker-compose.yaml"
case "$entrypoint" in
  migrate) ;;
  upgrade|roundtrip)
    legacy_compose="${TMP_DIR}/v3.5.0.yaml"
    git -C "$REPO_ROOT" show refs/tags/v3.5.0:docker/docker-compose.yaml > "$legacy_compose"
    ;;
  *) fail "用法: $0 [migrate|upgrade|roundtrip]" ;;
esac
cp "$legacy_compose" "${RUN_DIR}/docker-compose.yaml"
EXPECTED_VERSION=$(sed -n 's/^SWANLAB_VERSION=//p' "${APP}/.env.example")
[ -n "$EXPECTED_VERSION" ] || fail "无法读取目标版本"
upgrade_args=(--offline)
if [ "$entrypoint" = roundtrip ]; then
  EXPECTED_VERSION=3.8.1
  upgrade_args+=(--snapshot --version "$EXPECTED_VERSION")
fi
export EXPECTED_VERSION

mkdir -p "${TMP_DIR}/bin"
cat > "${TMP_DIR}/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${TMP_DIR}/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_CALLS:?}"
command="${1:-}"
shift || true
case "${command}" in
  info) exit 0 ;;
  context) exit 0 ;;
  ps)
    pattern=""
    for arg in "$@"; do
      case "${arg}" in name=^/*) pattern="${arg#name=^/}" ;; esac
    done
    if [ -n "${pattern}" ]; then printf '%s\n' "${pattern%\$}"; fi
    exit 0
    ;;
  compose)
    joined=" $* "
    case "${joined}" in
      *" exec "*" redis-cli "*" DBSIZE "*) printf '3\n' ;;
      *" exec "*" clickhouse-client "*"SELECT sum(rows)"*) printf '42\n' ;;
      *" exec "*" clickhouse-client "*"system.tables"*) : ;;
      *" version --short "*) printf '5.0.0\n' ;;
      *" config --images "*) printf 'repo.swanlab.cn/self-hosted/swanlab-server:v%s\n' "$EXPECTED_VERSION" ;;
      *" config --services "*) printf 'vector-1\n' ;;
      *" ps -aq "*) printf 'fake-container\n' ;;
    esac
    exit 0
    ;;
  exec)
    joined=" $* "
    case "${joined}" in
      *" redis-cli "*" DBSIZE "*) printf '3\n' ;;
      *" redis-cli "*" CONFIG GET appendonly "*)
        if [ -f "${FAKE_REDIS_AOF_STATE:?}" ]; then printf 'appendonly\nyes\n'; else printf 'appendonly\nno\n'; fi
        ;;
      *" redis-cli "*" CONFIG SET appendonly yes "*) : > "${FAKE_REDIS_AOF_STATE:?}"; printf 'OK\n' ;;
      *" redis-cli "*" INFO persistence "*)
        if [ -f "${FAKE_REDIS_AOF_STATE:?}" ]; then
          printf 'aof_enabled:1\naof_rewrite_in_progress:0\naof_rewrite_scheduled:0\naof_last_bgrewrite_status:ok\naof_last_write_status:ok\n'
        else
          printf 'aof_enabled:0\n'
        fi
        ;;
      *" redis-cli "*" SAVE "*) printf 'OK\n' ;;
      *" clickhouse-client "*"SELECT sum(rows)"*) printf '42\n' ;;
      *" clickhouse-client "*"system.tables"*) : ;;
    esac
    exit 0
    ;;
  inspect)
    joined=" $* "
    case "${joined}" in
      *".Name"*) printf '/fake-container\n' ;;
      *".State.Status"*) printf 'running healthy\n' ;;
      *".State.Running"*) printf 'false\n' ;;
    esac
    exit 0
    ;;
  image|stop|rm|volume|network|pull) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "${TMP_DIR}/bin/sleep" "${TMP_DIR}/bin/docker"

export DOCKER_CALLS="${TMP_DIR}/docker.calls"
export FAKE_REDIS_AOF_STATE="${TMP_DIR}/redis-aof-enabled"
: > "${DOCKER_CALLS}"
if [ "$entrypoint" = migrate ]; then
  ENTRYPOINT_SCRIPT="${APP}/internal/migrate.sh"
else
  ENTRYPOINT_SCRIPT="${APP}/upgrade.sh"
fi
if [ "$entrypoint" = migrate ]; then
  PATH="${TMP_DIR}/bin:${PATH}" bash "${ENTRYPOINT_SCRIPT}" "${RUN_DIR}" -y -o \
    || { cat "${DOCKER_CALLS}"; fail "${entrypoint}.sh 未完成旧版存量数据迁移"; }
else
  # CI has no interactive terminal. Skip only the copied script's TTY guard
  # while keeping its explicit migration confirmation in the test.
  python3 - "${ENTRYPOINT_SCRIPT}" <<'PY'
from pathlib import Path
import sys

script = Path(sys.argv[1])
content = script.read_text()
block = '''if [ "$CHECK_ONLY" -eq 0 ] && [ ! -t 0 ]; then
  die "upgrade.sh 必须在交互终端中运行并人工确认；非交互环境只能使用 --check"
fi
'''
if block not in content:
    raise SystemExit("upgrade.sh TTY guard not found")
script.write_text(content.replace(block, "", 1))
PY
  printf 'y\n' | PATH="${TMP_DIR}/bin:${PATH}" bash "${ENTRYPOINT_SCRIPT}" "${RUN_DIR}" "${upgrade_args[@]}" \
    || { cat "${DOCKER_CALLS}"; fail "${entrypoint}.sh 未完成旧版存量数据迁移"; }
fi

# 新编排与旧配置/数据都在原地就绪。
grep -q 'docker-compose.vector.yaml' "${RUN_DIR}/docker-compose.yaml" \
  || fail "未生成 docker-v2 主编排"
[ -f "${RUN_DIR}/docker-compose.vector.yaml" ] || fail "未生成 Vector 编排"
env_value() { awk -v key="$1" 'index($0, key "=") == 1 { print substr($0, length(key) + 2) }' "$2"; }
[ "$(env_value POSTGRES_PASSWORD "${RUN_DIR}/.env")" = "legacy-pg-pass" ] \
  || fail "未继承 PostgreSQL 密码"
[ "$(env_value CLICKHOUSE_PASSWORD "${RUN_DIR}/.env")" = "legacy-ch-pass" ] \
  || fail "未继承 ClickHouse 密码"
[ "$(env_value MINIO_ROOT_PASSWORD "${RUN_DIR}/.env")" = "legacy-minio-pass" ] \
  || fail "未继承 MinIO 密码"
[ "$(env_value SERVER_REPLICAS "${RUN_DIR}/.env")" = "1" ] \
  || fail "迁移后的 Server 默认副本数不是 1"
[ "$(env_value AUTH_REPLICAS "${RUN_DIR}/.env")" = "1" ] \
  || fail "迁移后的 Auth 默认副本数不是 1"
[ "$(env_value HOUSE_REPLICAS "${RUN_DIR}/.env")" = "1" ] \
  || fail "迁移后的 House 默认副本数不是 1"
[ "$(env_value NEXT_REPLICAS "${RUN_DIR}/.env")" = "1" ] \
  || fail "迁移后的 Next 默认副本数不是 1"
[ "$(env_value EXPOSE_PORT "${RUN_DIR}/.env")" = "18080" ] \
  || fail "未继承旧端口"
cmp -s "$legacy_compose" "${RUN_DIR}/docker-compose.legacy.yaml.bak" \
  || fail "缺少旧编排备份"
metadata_backup=$(find "${RUN_DIR}/backups" -path '*/pre-migrate-*/metadata.txt' -print -quit)
[ -n "${metadata_backup}" ] || fail "缺少迁移元数据备份"
[ "$(env_value SWANLAB_VERSION "${RUN_DIR}/.env")" = "$EXPECTED_VERSION" ] \
  || fail "迁移后未升级到 v${EXPECTED_VERSION}"
if [ "$entrypoint" != migrate ]; then
  grep -Fxq 'from=docker(fluent-bit) v3.5.0' "$metadata_backup" || fail "迁移源应为 v3.5.0"
  grep -Fxq "to=docker-v2 v${EXPECTED_VERSION}" "$metadata_backup" || fail "迁移目标版本错误"
fi
for marker in \
  "data/postgres/data/PG_VERSION:legacy-pg-marker" \
  "data/redis/dump.rdb:legacy-redis-marker" \
  "data/clickhouse/store/part.dat:legacy-clickhouse-marker" \
  "data/minio/swanlab-public/object.bin:legacy-minio-marker"; do
  file=${marker%%:*}; expected=${marker#*:}
  grep -F "${expected}" "${RUN_DIR}/${file}" >/dev/null || fail "迁移改动了存量数据: ${file}"
done

# Redis 在线开启 AOF、刷盘、停写、落盘与启动顺序均有调用证据。
for expected in \
  'exec swanlab-redis redis-cli --raw CONFIG SET appendonly yes' \
  'exec swanlab-redis redis-cli --raw SAVE' \
  'compose stop swanlab-house swanlab-server' \
  'compose up -d'; do
  grep -F "${expected}" "${DOCKER_CALLS}" >/dev/null || fail "迁移流程缺少关键步骤: ${expected}"
done

if [ "$entrypoint" = roundtrip ]; then
  backup=$(dirname "$metadata_backup")
  export PATH="${TMP_DIR}/bin:${PATH}"
  printf 'after migration\n' > "$DATA_DIR/redis/dump.rdb"
  cat >> "$APP/lib/common.sh" <<'MOCK'
wait_vector_buffers_drained() { echo drained >> "$DOCKER_CALLS"; return 1; }
MOCK
  : > "$DOCKER_CALLS"
  mv "$backup/data" "$backup/offline"
  if printf 'y\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup"; then
    fail "缺少数据快照时不应跨架构恢复"
  fi
  mv "$backup/offline" "$backup/data"
  touch "$RUN_DIR/docker-compose.override.yml"
  if printf 'y\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup"; then
    fail "携带覆盖文件不应跨架构回滚"
  fi
  mv "$RUN_DIR/docker-compose.override.yml" "$TMP_DIR/"
  mkdir -p "$DATA_DIR/vector-1"
  echo pending > "$DATA_DIR/vector-1/buffer"
  cp "$RUN_DIR/.env" "$TMP_DIR/v2.env"
  cp "$RUN_DIR/docker-compose.vector.yaml" "$TMP_DIR/v2.vector"
  if printf 'n\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" > "$TMP_DIR/warnings" 2>&1; then
    fail "取消回滚应中止"
  fi
  for item in .env docker-compose.yaml docker-compose.vector.yaml config/ pre-rollback 未发送; do
    grep -F "$item" "$TMP_DIR/warnings" >/dev/null || fail "确认前未说明 $item"
  done
  if grep -E 'compose (stop|down)'  "$DOCKER_CALLS"; then fail "确认前不应停止服务"; fi
  printf 'y\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" -o
  cmp "$legacy_compose" "$RUN_DIR/docker-compose.yaml"
  grep -Fx 'legacy-redis-marker' "$DATA_DIR/redis/dump.rdb"
  grep -Fx 'after migration' "$RUN_DIR"/backups/pre-rollback-*/data/redis/dump.rdb
  if grep -E 'drained|compose (stop|exec)' "$DOCKER_CALLS"; then fail "快照恢复不应依赖运行中的服务"; fi
  grep -Fx 'compose down' "$DOCKER_CALLS"
  grep -Fx pending "$RUN_DIR"/backups/pre-rollback-*/data/vector-1/buffer
  cmp "$TMP_DIR/v2.env" "$RUN_DIR"/backups/pre-rollback-*/.env
  cmp "$TMP_DIR/v2.vector" "$RUN_DIR"/backups/pre-rollback-*/docker-compose.vector.yaml
  [ ! -e "$RUN_DIR/docker-compose.vector.yaml" ] || fail "残留 Vector 编排"
fi
echo "docker-v2 legacy migration end-to-end test passed"
