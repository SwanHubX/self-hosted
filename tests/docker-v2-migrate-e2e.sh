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
  upgrade_args+=(--version "$EXPECTED_VERSION")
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
  run) echo complete ;;
  logs) echo "[engine] service has stopped (${PENDING:-0} pending tasks)" ;;
  info) exit 0 ;;
  context) exit 0 ;;
  ps) exit 0 ;;
  compose)
    joined=" $* "
    case "${joined}" in
      *" ps --status running -q "*) echo fake-container ;;
      *" version --short "*) printf '5.0.0\n' ;;
      *" config --images "*) printf 'repo.swanlab.cn/self-hosted/swanlab-server:v%s\n' "$EXPECTED_VERSION" ;;
      *" config --services "*) printf 'vector-1\n' ;;
      *" config --hash "*)
        echo 'postgres pg'
        echo 'redis redis'
        echo 'minio minio'
        echo 'clickhouse ch' ;;
      *" ps -aq vector-1 "*) if [ -z "${NO_VECTOR:-}" ]; then echo fake-container; fi ;;
      *" ps -aq "*) printf 'fake-container\n' ;;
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
      *".State.ExitCode"*) echo 'exited 0' ;;
      *".State.StartedAt"*) echo '2026-01-01T00:00:00Z' ;;
      *".Image"*) echo 'clickhouse' ;;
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
executor = script.parent / "internal/migrate.sh"
executor.write_text(executor.read_text().replace("if [ ! -t 0 ]; then", "if false; then"))
PY
  if [ "$entrypoint" = roundtrip ]; then
    cp "$RUN_DIR/.env" "$TMP_DIR/valid.env"
    echo 'VECTOR_BUFFER_MAX_SIZE=1' >> "$RUN_DIR/.env"
    for option in --check --offline; do
      if printf 'y\n' | PATH="$TMP_DIR/bin:$PATH" bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" "$option" > "$TMP_DIR/invalid" 2>&1; then
        fail "无效的最终配置应阻止迁移"
      fi
      grep -F VECTOR_BUFFER_MAX_SIZE "$TMP_DIR/invalid" || fail "未校验继承的配置"
    done
    if grep -E 'compose (stop|down|pull)|CONFIG SET' "$DOCKER_CALLS"; then fail "无效配置不应改变部署"; fi
    mv "$TMP_DIR/valid.env" "$RUN_DIR/.env"
    if printf 'y\n' | PATH="$TMP_DIR/bin:$PATH" PENDING=1 bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" -o > "$TMP_DIR/pending" 2>&1; then
      fail "Fluent Bit 有积压时不应迁移"
    fi
    grep -F '无法确认 Fluent Bit 已排空' "$TMP_DIR/pending"
    grep -F 'compose start fluent-bit swanlab-house swanlab-server' "$DOCKER_CALLS"
    if grep -F 'compose down' "$DOCKER_CALLS"; then fail "积压未排空不能 down"; fi
    mv "$FAKE_REDIS_AOF_STATE" "$TMP_DIR/pending-aof"
    mv "$RUN_DIR/backups" "$TMP_DIR/pending-backup"
    : > "$DOCKER_CALLS"
    # 模拟新业务启动失败，恢复旧版时不能降级已启动的数据服务。
    cp -R "$RUN_DIR" "$TMP_DIR/fail-migrate"
    cat >> "$APP/lib/common.sh" <<'MOCK'
if [ "${FAIL_MIGRATE:-0}" = 1 ]; then
  compose_up() { return 1; }
  wait_vector_buffers_drained() { echo drain >> "$DOCKER_CALLS"; return "${DRAIN_RESULT:-0}"; }
fi
MOCK
    if printf 'y\n' | PATH="$TMP_DIR/bin:$PATH" FAIL_MIGRATE=1 bash "$ENTRYPOINT_SCRIPT" "$TMP_DIR/fail-migrate" -o > "$TMP_DIR/recovered" 2>&1; then
      fail "失败的迁移不应返回成功"
    fi
    grep -Fx drain "$DOCKER_CALLS"
    cp -R "$RUN_DIR" "$TMP_DIR/blocked"
    : > "$DOCKER_CALLS"
    if printf 'y\n' | PATH="$TMP_DIR/bin:$PATH" FAIL_MIGRATE=1 DRAIN_RESULT=1 bash "$ENTRYPOINT_SCRIPT" "$TMP_DIR/blocked" -o > "$TMP_DIR/blocked.log" 2>&1; then
      fail "Vector 排空失败时不能恢复旧版"
    fi
    grep -Fx drain "$DOCKER_CALLS"
    if grep -E 'compose rm .*vector-' "$DOCKER_CALLS"; then fail "不可移除有积压的 Vector"; fi
    grep -F 'docker-compose.vector.yaml' "$TMP_DIR/blocked/docker-compose.yaml"
    grep -F '已恢复原服务' "$TMP_DIR/recovered" || { cat "$TMP_DIR/recovered"; fail "未恢复旧版业务"; }
    grep -F 'swanlab-server:v3.5.0' "$TMP_DIR/fail-migrate/docker-compose.yaml"
    grep -F 'redis-stack:7.4.0-v8' "$TMP_DIR/fail-migrate/docker-compose.yaml"
    grep -Fx legacy-redis-marker "$TMP_DIR/fail-migrate/data/redis/dump.rdb"
    mv "$FAKE_REDIS_AOF_STATE" "$TMP_DIR/failed-aof"
    : > "$DOCKER_CALLS"
  fi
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
  'exec -T redis redis-cli --raw CONFIG SET appendonly yes' \
  'exec -T redis redis-cli --raw SAVE' \
  'compose stop swanlab-house swanlab-server' \
  'compose up -d'; do
  grep -F "${expected}" "${DOCKER_CALLS}" >/dev/null || fail "迁移流程缺少关键步骤: ${expected}"
done

if [ "$entrypoint" = roundtrip ]; then
  backup=$(dirname "$metadata_backup")
  export PATH="${TMP_DIR}/bin:${PATH}"
  printf 'after migration\n' > "$DATA_DIR/redis/dump.rdb"
  cat >> "$APP/lib/common.sh" <<'MOCK'
wait_vector_buffers_drained() { echo drain >> "$DOCKER_CALLS"; return "${DRAIN_RESULT:-0}"; }
MOCK
  # 同架构回滚：排空失败恢复写入；健康检查失败只恢复一次。
  cp -R "$RUN_DIR" "$TMP_DIR/v2-target"
  cp -R "$RUN_DIR" "$TMP_DIR/v2-backup"
  echo 'SWANLAB_VERSION=3.7.0' >> "$TMP_DIR/v2-backup/.env"
  cat >> "$APP/lib/common.sh" <<'MOCK'
if [ -n "${FAIL_HEALTH:-}" ]; then
  wait_services_healthy() {
    echo health >> "$DOCKER_CALLS"
    [ "$FAIL_HEALTH" = target ] && [ "$(env_get SWANLAB_VERSION "$1/.env")" = "$EXPECTED_VERSION" ]
  }
fi
MOCK
  for failure in drain target both; do
    : > "$DOCKER_CALLS"
    result=0
    if [ "$failure" = drain ]; then result=1; fi
    if printf 'y\n' | DRAIN_RESULT="$result" FAIL_HEALTH="$failure" bash "$ENTRYPOINT_SCRIPT" "$TMP_DIR/v2-target" --rollback "$TMP_DIR/v2-backup" -o > "$TMP_DIR/status" 2>&1; then
      fail "失败的回滚返回成功"
    fi
    cmp "$RUN_DIR/.env" "$TMP_DIR/v2-target/.env"
    case "$failure" in
      drain) grep -Fx 'compose start swanlab-house' "$DOCKER_CALLS" ;;
      target) grep -F '已恢复原服务' "$TMP_DIR/status" ;;
      both)
        grep -F '自动恢复失败' "$TMP_DIR/status"
        grep -F ' up -d --pull never' "$TMP_DIR/status"
        [ "$(grep -cx health "$DOCKER_CALLS")" = 2 ] || fail "恢复次数错误" ;;
    esac
  done
  : > "$DOCKER_CALLS"
  [ ! -e "$backup/data" ] || fail "迁移不应复制数据目录"
  touch "$RUN_DIR/docker-compose.override.yml"
  if printf 'y\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup"; then
    fail "携带覆盖文件不应跨架构回滚"
  fi
  mv "$RUN_DIR/docker-compose.override.yml" "$TMP_DIR/"
  # 镜像校验失败时，新版还没有创建任何 Vector 实例或缓冲目录。
  cp -R "$RUN_DIR" "$TMP_DIR/before-start"
  printf 'y\n' | NO_VECTOR=1 bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" -o
  if grep -Fx drain "$DOCKER_CALLS"; then fail "首次启动前不应依赖 Vector"; fi
  grep -Fx 'after migration' "$DATA_DIR/redis/dump.rdb"
  mv "$RUN_DIR" "$TMP_DIR/restored"
  mv "$TMP_DIR/before-start" "$RUN_DIR"
  : > "$DOCKER_CALLS"
  mkdir -p "$DATA_DIR/vector-1"
  echo pending > "$DATA_DIR/vector-1/buffer"
  cp "$RUN_DIR/.env" "$TMP_DIR/v2.env"
  cp "$RUN_DIR/docker-compose.vector.yaml" "$TMP_DIR/v2.vector"
  if printf 'n\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" > "$TMP_DIR/warnings" 2>&1; then
    fail "取消回滚应中止"
  fi
  for item in 实验上传 保留当前数据库 文件 指标 端口 实例数量 无法加载; do
    grep -F "$item" "$TMP_DIR/warnings" >/dev/null || fail "确认前未说明 $item"
  done
  if grep -E 'compose (stop|down)'  "$DOCKER_CALLS"; then fail "确认前不应停止服务"; fi
  if printf 'y\n' | DRAIN_RESULT=1 bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" -o; then
    fail "指标未排空时不应切换"
  fi
  grep -Fx 'compose start swanlab-house' "$DOCKER_CALLS"
  if grep -E 'compose (down|rm)' "$DOCKER_CALLS"; then fail "排空失败后不应移除容器"; fi
  cmp "$RUN_DIR/.env" "$TMP_DIR/v2.env"
  mv "$RUN_DIR"/backups/pre-rollback-* "$TMP_DIR/drain-failed"
  cat >> "$APP/lib/common.sh" <<'MOCK'
if [ "${FAIL_LEGACY:-0}" = 1 ]; then start_legacy_services() { return 1; }; fi
MOCK
  if printf 'y\n' | FAIL_LEGACY=1 bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" -o > "$TMP_DIR/failed" 2>&1; then
    fail "回滚失败后仍应返回失败"
  fi
  grep -F '已恢复原服务' "$TMP_DIR/failed" || { cat "$TMP_DIR/failed"; fail "未恢复新版"; }
  cmp "$RUN_DIR/.env" "$TMP_DIR/v2.env"
  cmp "$RUN_DIR/docker-compose.vector.yaml" "$TMP_DIR/v2.vector"
  grep -Fx 'compose up -d --pull never' "$DOCKER_CALLS"
  mv "$RUN_DIR"/backups/pre-rollback-* "$TMP_DIR/aborted"
  : > "$DOCKER_CALLS"
  printf 'y\n' | bash "$ENTRYPOINT_SCRIPT" "$RUN_DIR" --rollback "$backup" -o
  grep -Fx 'after migration' "$DATA_DIR/redis/dump.rdb"
  grep -Fx 'drain' "$DOCKER_CALLS"
  grep -Fx 'compose up -d --pull never --no-recreate' "$DOCKER_CALLS"
  if grep -E 'compose down|compose (stop|rm) .* (redis|clickhouse|minio|postgres)( |$)' "$DOCKER_CALLS"; then
    fail "回滚不应停止或移除数据服务"
  fi
  grep -F 'swanlab-server:v3.5.0' "$RUN_DIR/docker-compose.yaml"
  grep -F 'redis-stack:7.4.0-v8' "$RUN_DIR/docker-compose.yaml"
  grep -F 'minio/minio:RELEASE.2025-09-07' "$RUN_DIR/docker-compose.yaml"
  if grep -q 'prisma migrate' "$RUN_DIR/docker-compose.yaml"; then fail "回滚不应运行旧版数据库迁移"; fi
  grep -Fx pending "$DATA_DIR/vector-1/buffer"
  cmp "$TMP_DIR/v2.env" "$RUN_DIR"/backups/pre-rollback-*/.env
  cmp "$TMP_DIR/v2.vector" "$RUN_DIR"/backups/pre-rollback-*/docker-compose.vector.yaml
  [ ! -e "$RUN_DIR/docker-compose.vector.yaml" ] || fail "残留 Vector 编排"
  mkdir "$TMP_DIR/before-repeat"
  cp "$RUN_DIR"/backups/pre-rollback-*/{docker-compose.yaml,.env} "$TMP_DIR/before-repeat/"
  # 用第一次回滚的输出再次生成旧版配置，路由只能出现一次。
  bash -c 'source "$1/lib/common.sh"; source "$1/lib/transition.sh"
    mkdir "$3/again"
    prepare_legacy_app "$3" "$2" "$3/again"
    [ "$(grep -c "legacy-storage.service=" "$3/again/docker-compose.yaml")" = 1 ]' _ "$APP" "$RUN_DIR" "$TMP_DIR/before-repeat" || fail "重复生成回滚配置失败"
fi
echo "docker-v2 legacy migration end-to-end test passed"
