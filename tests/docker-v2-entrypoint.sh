#!/usr/bin/env bash
# docker-v2 部署入口与存量部署识别测试（安装用例只需 Compose CLI，无需 Docker 守护进程）
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# 在独立副本中运行真实 upgrade.sh，只替换其迁移执行器，观察升级入口如何分派。
APP="${TMP_DIR}/app"
mkdir -p "$TMP_DIR/docker"
cp "$REPO_ROOT/docker/fluent-bit.conf" "$TMP_DIR/docker/"
cp -R "${REPO_ROOT}/docker-v2" "${APP}"
# 测试环境没有交互终端。删掉升级入口的终端保护，让用例可通过 stdin 提供确认。
python3 - "${APP}/upgrade.sh" <<'PY_UPGRADE_TEST'
from pathlib import Path
import sys
path = Path(sys.argv[1])
content = path.read_text()
old = 'if [ "$CHECK_ONLY" -eq 0 ] && [ ! -t 0 ]; then\n  die "upgrade.sh 必须在交互终端中运行并人工确认；非交互环境只能使用 --check"\nfi\n'
if old not in content:
    raise SystemExit("upgrade.sh terminal guard changed; update test fixture")
path.write_text(content.replace(old, "", 1))
PY_UPGRADE_TEST
cp "${APP}/internal/migrate.sh" "${APP}/internal/migrate-real.sh"
cat > "${APP}/internal/migrate.sh" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *" --check "* ]]; then exec "$(dirname "$0")/migrate-real.sh" "$@"; fi
printf '%s\n' "$@" >> "${MIGRATE_CAPTURE:?}"
printf '%s\n' '---' >> "${MIGRATE_CAPTURE:?}"
EOF
chmod +x "${APP}/internal/migrate.sh"

make_legacy() {
  mkdir -p "$1/data/postgres/data"
  printf '16\n' > "$1/data/postgres/data/PG_VERSION"
  cat > "$1/.env" <<'EOF'
POSTGRES_PASSWORD=legacy-pg
CLICKHOUSE_PASSWORD=legacy-ch
MINIO_ROOT_PASSWORD=legacy-minio
DATA_PATH=./data
EXPOSE_PORT=8000
EOF
  cat > "$1/docker-compose.yaml" <<'EOF'
services:
  traefik:
    container_name: swanlab-traefik
  swanlab-server:
    command: pm2-runtime app.js
    image: repo.swanlab.cn/self-hosted/swanlab-server:v3.5.0
  fluent-bit:
    container_name: swanlab-fluentbit
  postgres:
    image: postgres:16.1
  redis: {}
  clickhouse: {}
  minio: {}
EOF
}

make_v2() {
  mkdir -p "$1"
  cat > "$1/.env" <<'EOF'
SWANLAB_VERSION=3.7.0
DATA_PATH=./data
EOF
  cat > "$1/docker-compose.yaml" <<'EOF'
include:
  - docker-compose.vector.yaml
services:
  gateway:
    image: traefik:3.6
EOF
}

make_data_only() {
  mkdir -p "$1/data/postgres/data" "$1/data/clickhouse/store"
  printf '16\n' > "$1/data/postgres/data/PG_VERSION"
  printf 'part\n' > "$1/data/clickhouse/store/part.dat"
}

state_of() {
  bash -c '
    set -o pipefail
    source "$1/lib/common.sh"
    detect_deployment_state "$2" "$3"
  ' _ "${APP}" "$1" "${2:-./data}"
}

discover_state() {
  (cd "$1" && bash -c 'source "$1/lib/common.sh"; discover_deployment_dir "$2"' _ "${APP}" "${2:-any}")
}

echo "== 1. 识别空目录、旧版部署、docker-v2、仅存量数据与未知编排 =="
FRESH="${TMP_DIR}/fresh"
mkdir -p "${FRESH}"
[ "$(state_of "${FRESH}")" = "fresh" ] || fail "空目录应识别为 fresh"

LEGACY="${TMP_DIR}/legacy space"
make_legacy "${LEGACY}"
[ "$(state_of "${LEGACY}")" = "legacy" ] || fail "旧版 fluent-bit 编排应识别为 legacy"

V2="${TMP_DIR}/v2"
make_v2 "${V2}"
[ "$(state_of "${V2}")" = "v2" ] || fail "包含 Vector 的编排应识别为 v2"

DATA_ONLY="${TMP_DIR}/data-only"
make_data_only "${DATA_ONLY}"
[ "$(state_of "${DATA_ONLY}")" = "data-only" ] || fail "缺少部署文件但存在数据库文件时应识别为 data-only"

UNKNOWN="${TMP_DIR}/unknown"
mkdir -p "${UNKNOWN}"
printf 'services:\n  custom:\n    image: example/custom:1\n' > "${UNKNOWN}/docker-compose.yaml"
[ "$(state_of "${UNKNOWN}")" = "unknown" ] || fail "未知编排应识别为 unknown"

# 只有空目录不算存量数据，已有 .env 仍可在全新安装流程中作为配置输入。
EMPTY_DATA="${TMP_DIR}/empty-data"
mkdir -p "${EMPTY_DATA}/data/postgres/data"
printf 'DATA_PATH=./data\n' > "${EMPTY_DATA}/.env"
[ "$(state_of "${EMPTY_DATA}")" = "fresh" ] || fail "空数据目录和仅 .env 不应被误判为存量数据"

echo "== 1b. 从脚本仓库锚点发现唯一部署，不依赖当前目录 =="
REPO_ROOT_FOR_APP="$(dirname "${APP}")"
mkdir -p "${APP}/swanlab" "${REPO_ROOT_FOR_APP}/docker/swanlab"
make_v2 "${APP}/swanlab"
cp -R "${LEGACY}/." "${REPO_ROOT_FOR_APP}/docker/swanlab/"
DISCOVERED_V2=$(cd "${TMP_DIR}" && discover_state "${TMP_DIR}" v2)
[ "${DISCOVERED_V2}" = "$(cd "${APP}/swanlab" && pwd -P)" ] \
  || fail "从其他工作目录未能定位脚本仓库内的唯一 v2 部署"
DISCOVERED_LEGACY=$(cd "${TMP_DIR}" && discover_state "${TMP_DIR}" legacy)
[ "${DISCOVERED_LEGACY}" = "$(cd "${REPO_ROOT_FOR_APP}/docker/swanlab" && pwd -P)" ] \
  || fail "未能从旧版默认目录定位唯一 legacy 部署"

echo "== 1c. 多个同类型候选必须报歧义，不得选第一个 =="
mkdir -p "${REPO_ROOT_FOR_APP}/swanlab"
make_v2 "${REPO_ROOT_FOR_APP}/swanlab"
if (cd "${TMP_DIR}" && discover_state "${TMP_DIR}" v2) >"${TMP_DIR}/ambiguous.out" 2>&1; then
  fail "多个 v2 候选时发现函数应失败"
fi
grep -F "${APP}/swanlab" "${TMP_DIR}/ambiguous.out" >/dev/null || fail "歧义提示未列出第一个候选"
grep -F "${REPO_ROOT_FOR_APP}/swanlab" "${TMP_DIR}/ambiguous.out" >/dev/null || fail "歧义提示未列出第二个候选"
upgrade_ambiguous_output=$(cd "${TMP_DIR}" && bash "${APP}/upgrade.sh" --check 2>&1) \
  && fail "upgrade.sh 遇到多个 v2 候选时应中止"
grep -F "多个 docker-v2 运行目录" <<<"${upgrade_ambiguous_output}" >/dev/null \
  || fail "upgrade.sh 未说明 v2 候选存在歧义"

# Keep the existing v2 candidates to verify they take precedence over legacy discovery.
make_legacy "${REPO_ROOT_FOR_APP}/docker/swanlab"
rm -rf "${APP}/swanlab" "${REPO_ROOT_FOR_APP}/swanlab"
# Remove the remaining v2 candidate so upgrade.sh reaches legacy auto-discovery.
rm -rf "${REPO_ROOT_FOR_APP}/docker/swanlab"
mkdir -p "${APP}/swanlab" "${REPO_ROOT_FOR_APP}/swanlab"
make_legacy "${APP}/swanlab"
LEGACY_DISCOVERY_OTHER="${REPO_ROOT_FOR_APP}/swanlab"
make_legacy "${LEGACY_DISCOVERY_OTHER}"
upgrade_legacy_ambiguous_output=$(cd "${TMP_DIR}" && bash "${APP}/upgrade.sh" 2>&1) \
  && fail "upgrade.sh 遇到多个旧版候选时应中止"
grep -F "多个旧版运行目录" <<<"${upgrade_legacy_ambiguous_output}" >/dev/null \
  || fail "upgrade.sh 未说明旧版候选存在歧义"
rm -rf "${APP}/swanlab" "${LEGACY_DISCOVERY_OTHER}"

echo "== 2. install.sh 对旧版目录安全中止并提示显式迁移 =="
MIGRATE_CAPTURE="${TMP_DIR}/install-migrate.args"
export MIGRATE_CAPTURE
: > "${MIGRATE_CAPTURE}"
install_output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/install.sh" "${LEGACY}" -s -o 2>&1) \
  && fail "install.sh 应拒绝旧版部署，即使使用免交互选项"
grep -E "will not stop|不会停止|不會停止" <<<"${install_output}" >/dev/null || fail "install.sh 未说明旧服务不会被停止"
grep -F "upgrade.sh ${LEGACY}" <<<"${install_output}" >/dev/null || fail "install.sh 未提示通过 upgrade.sh 迁移"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "install.sh 不应调用迁移执行器"

echo "== 3. install.sh 不覆盖 docker-v2、未知编排或独立存量数据 =="
assert_install_rejects() {
  local dir="$1" expected="$2" output
  shift 2
  if output=$(env LC_ALL=en_US.UTF-8 bash "${APP}/install.sh" "${dir}" -s -o "$@" 2>&1); then
    fail "install.sh 应拒绝 ${dir}"
  fi
  grep -F "${expected}" <<<"${output}" >/dev/null || fail "拒绝 ${dir} 时缺少提示: ${expected}；实际输出: ${output}"
}

: > "${MIGRATE_CAPTURE}"
assert_install_rejects "${V2}" "upgrade.sh"
assert_install_rejects "${UNKNOWN}" "Unrecognized docker-compose.yaml"
# 数据目录检查在环境检查之后，仅跳过守护进程和版本检查，使用真实 Compose 解析配置。
cp "${APP}/lib/common.sh" "${TMP_DIR}/common.orig"
cat >> "${APP}/lib/common.sh" <<'EOF'
require_docker() { :; }
require_compose_v5() { :; }
require_project_name_free() { :; }
resolve_docker_socket_path() { DOCKER_SOCKET_PATH=/var/run/docker.sock; }
EOF
assert_install_rejects "${DATA_ONLY}" "Existing data"
assert_install_rejects "${FRESH}" "Existing data" -d "${DATA_ONLY}/data"
printf 'DATA_PATH=../data-only/data/\n' > "${TMP_DIR}/seed.env"
assert_install_rejects "${FRESH}" "Existing data" --env-file "${TMP_DIR}/seed.env"
for value in '"../data-only/data"' "'../data-only/data'" '"${ROOT}/data" # existing'; do
  printf 'ROOT=../data-only\nDATA_PATH=%s\n' "$value" > "${TMP_DIR}/seed.env"
  assert_install_rejects "${FRESH}" "Existing data" --env-file "${TMP_DIR}/seed.env"
done
assert_install_rejects "${TMP_DIR}/new-run" "Existing data" --env-file "${TMP_DIR}/seed.env"
[ ! -e "${TMP_DIR}/new-run/.env" ] || fail "新运行目录不应写入配置"
[ ! -e "${FRESH}/.env" ] || fail "存量数据检查应早于配置写入"
mv "${TMP_DIR}/common.orig" "${APP}/lib/common.sh"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "拒绝分支不应调用迁移"

echo "== 4. upgrade.sh 对旧版部署要求交互确认并自动迁移；--check 只报告 =="
: > "${MIGRATE_CAPTURE}"
grep -F '"${SCRIPT_DIR}/internal/migrate.sh" "${MIGRATE_ARGS[@]}"' "${APP}/upgrade.sh" >/dev/null \
  || fail "upgrade.sh 未调用迁移执行器"

cat >> "${APP}/lib/common.sh" <<'EOF'
docker() {
  case "$*" in
    "compose version --short") echo "${TEST_COMPOSE_VERSION:-5.0.0}" ;;
    "compose config --quiet") return 0 ;;
    info) return "${TEST_DOCKER_STATUS:-0}" ;;
    "compose ps --status running -q "*)
      if [ "$6" != "${TEST_STOPPED:-}" ]; then echo "$6"; fi ;;
    "ps -a --filter label=com.docker.compose.project=swanlab"*) echo "${TEST_PROJECT_ID:-}" ;;
    inspect*working_dir*) echo /other ;;
    inspect*com.docker.compose.service*) echo "${TEST_SERVICE:-gateway}" ;;
    inspect*) echo /other-container ;;
    *) return 1 ;;
  esac
}
EOF

# 旧版 .env 不包含 docker-v2 新变量，升级入口应先授权再直接分派迁移。
# 捕获分派参数，确认不跳过执行器的交互确认。
: > "${MIGRATE_CAPTURE}"
printf 'y\n' | env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" -o \
  >"${TMP_DIR}/upgrade-legacy-confirmed.out" 2>&1 \
  || fail "旧版部署确认后应直接迁移，不应被 docker-v2 .env 校验拦截"
grep -F "${LEGACY}" "${MIGRATE_CAPTURE}" >/dev/null || fail "确认后未调用迁移执行器"
if grep -Fx -- "--yes" "$MIGRATE_CAPTURE"; then fail "迁移前应由执行器在预检后确认"; fi
if grep -F "SWANLAB_VERSION 不能为空" "${TMP_DIR}/upgrade-legacy-confirmed.out" >/dev/null; then
  fail "旧版 .env 不应进入 docker-v2 配置校验"
fi

: > "${MIGRATE_CAPTURE}"
assert_legacy_check_fails() {
  local expected="$1" output
  if output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" --check 2>&1); then
    fail "旧版预检应失败: ${expected}"
  fi
  grep -F "$expected" <<<"$output" >/dev/null || fail "预检未报告 ${expected}: ${output}"
}
mv "${LEGACY}/.env" "${LEGACY}/.env.orig"
assert_legacy_check_fails "缺少 .env"
grep -v '^MINIO_ROOT_PASSWORD=' "${LEGACY}/.env.orig" > "${LEGACY}/.env"
assert_legacy_check_fails "MINIO_ROOT_PASSWORD"
mv "${LEGACY}/.env.orig" "${LEGACY}/.env"
TEST_COMPOSE_VERSION=2.0.0 assert_legacy_check_fails "docker compose >= v5.0"
TEST_DOCKER_STATUS=1 assert_legacy_check_fails "无法连接 Docker"

for override in {docker-compose,compose}.override.{yaml,yml}; do
  touch "$LEGACY/$override"
  assert_legacy_check_fails "$override"
  if printf 'y\n' | bash "$APP/upgrade.sh" "$LEGACY" > "$TMP_DIR/override.out" 2>&1; then
    fail "携带 $override 不应进入迁移"
  fi
  grep -F "$override" "$TMP_DIR/override.out" >/dev/null || fail "未提示移出覆盖文件"
  mv "$LEGACY/$override" "$TMP_DIR/$override"
done

TEST_STOPPED=swanlab-server assert_legacy_check_fails "swanlab-server 未运行"
TEST_PROJECT_ID=foreign assert_legacy_check_fails "其他目录存在同名项目"
TEST_PROJECT_ID=moved TEST_SERVICE=postgres bash "$APP/upgrade.sh" "$LEGACY" --check >/dev/null \
  || fail "旧版运行目录移动后应允许预检"

check_output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" --check 2>&1) \
  || fail "upgrade.sh --check 不应修改旧版部署"
grep -F "3.7.0 之前" <<<"${check_output}" >/dev/null || fail "upgrade.sh --check 未明确报告旧版部署"
grep -F "docker-v2" <<<"${check_output}" >/dev/null || fail "upgrade.sh --check 未报告将迁移到 docker-v2"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "upgrade.sh --check 不应调用迁移"

echo "== 5. 旧版架构内升级 =="
cp "$REPO_ROOT/docker/docker-compose.yaml" "$LEGACY/docker-compose.yaml"
sed -i.bak 's/3\.7\.0/3.5.0/g' "$LEGACY/docker-compose.yaml"
cp "$REPO_ROOT/docker/fluent-bit.conf" "$LEGACY/"
output=$(bash "$APP/upgrade.sh" "$LEGACY" --check --version 3.6.4)
grep -F '3.6.4' <<<"$output" || fail "旧版预检未报告目标版本"
[ ! -d "$LEGACY/backups" ] || fail "预检不应写备份"
cat >> "$APP/lib/common.sh" <<'EOF'
require_docker() { :; }
docker() {
  case "$*" in
    "compose version --short") echo 5.0.0 ;;
    "compose config --images") echo repo.swanlab.cn/self-hosted/swanlab-server:v3.6.4 ;;
    "compose pull") exit 1 ;;
    "compose ps -aq "*) echo fake-container ;;
    "compose up "*"--wait"*) return 1 ;; # create-buckets 成功后正常退出
    "inspect "*) echo "running healthy" ;;
  esac
  return 0
}
EOF
printf 'y\n' | bash "$APP/upgrade.sh" "$LEGACY" -o --version 3.6.4
[ ! -s "$MIGRATE_CAPTURE" ] || fail "旧版内升级不应迁移"
grep -F 'swanlab-server:v3.6.4' "$LEGACY/docker-compose.yaml" || fail "未更新镜像"
grep -F 'VERSION=3.6.4' "$LEGACY/docker-compose.yaml" || fail "未更新 VERSION"
grep -F 'swanlab-server:v3.5.0' "$LEGACY"/backups/pre-upgrade-*/docker-compose.yaml || fail "缺少旧版备份"

printf 'y\n' | bash "$APP/upgrade.sh" "$LEGACY" --rollback "$LEGACY"/backups/pre-upgrade-* -o
grep -F 'swanlab-server:v3.5.0' "$LEGACY/docker-compose.yaml" || fail "未恢复旧版编排"

echo "== 6. 外接数据服务部署升级提示 =="
EXT_APP="${TMP_DIR}/ext-app"
cp -R "${REPO_ROOT}/docker-v2" "${EXT_APP}"
python3 - "${EXT_APP}/upgrade.sh" <<'PY_EXT_TEST'
from pathlib import Path
import sys
path = Path(sys.argv[1])
content = path.read_text()
old = 'if [ "$CHECK_ONLY" -eq 0 ] && [ ! -t 0 ]; then\n  die "upgrade.sh 必须在交互终端中运行并人工确认；非交互环境只能使用 --check"\nfi\n'
if old not in content:
    raise SystemExit("upgrade.sh terminal guard changed; update test fixture")
path.write_text(content.replace(old, "", 1))
PY_EXT_TEST
cat >> "${EXT_APP}/lib/common.sh" <<'EOF'
require_docker() { :; }
check_disk_space() { echo "disk_gib=$2"; }
pull_images() { :; }
wait_vector_buffers_drained() { :; }
wait_services_healthy() { :; }
apply_system_log_ttl() { :; }
docker() {
  case "$*" in
    "compose version"*) echo 5.0.0 ;;
    "compose config"*) command docker "$@" ;;
    "compose up "*) echo "$*" >> "$PWD/up.log" ;;
    *) return 0 ;;
  esac
}
EOF

EXT_DIR="${TMP_DIR}/ext-deploy"
mkdir -p "${EXT_DIR}"
cp -R "${EXT_APP}/config" "${EXT_DIR}/"
cp "${EXT_APP}/.env.example" "${EXT_DIR}/.env"
bash -c '
  source "$1/lib/common.sh"
  env_set SWANLAB_VERSION 3.7.0 "$2/.env"
  env_set CLICKHOUSE_PASSWORD chpass "$2/.env"
  env_set MINIO_ROOT_PASSWORD miniopass "$2/.env"
  env_set DATABASE_URL "postgresql://remote:pw@db.example.com:5432/app" "$2/.env"
  env_set VECTOR_REPLICAS 3 "$2/.env"
  awk '\''
    /^  postgres:$/ { print; print "    profiles: [\"postgres\"]"; next }
    /^      postgres:$/ { print; print "        required: false"; next }
    { print }
  '\'' "$1/docker-compose.yaml" > "$2/docker-compose.yaml"
  render_vector_services "$2" "$1/docker-compose.vector.yaml.tpl"
' _ "${EXT_APP}" "${EXT_DIR}"

ext_check=$(bash "${EXT_APP}/upgrade.sh" "${EXT_DIR}" --check --version 3.8.0 2>&1) \
  || fail "外接数据服务部署 --check 失败: ${ext_check}"
grep -Fxq "disk_gib=130" <<<"$ext_check" || fail "3 个 Vector 实例应建议预留 130 GiB: $ext_check"
grep -F "不再连接现有的外接数据服务" <<<"${ext_check}" >/dev/null \
  || fail "外接数据服务 --check 未提示不再连接外接数据服务: ${ext_check}"
grep -F "重新导入升级后的本地数据服务" <<<"${ext_check}" >/dev/null \
  || fail "外接数据服务 --check 未提示可重新导入本地数据服务: ${ext_check}"
[ ! -d "${EXT_DIR}/backups" ] || fail "外接数据服务 --check 不应生成备份"

ext_upgrade=$(printf 'y\n' | bash "${EXT_APP}/upgrade.sh" "${EXT_DIR}" -o --version 3.8.0 2>&1) \
  || fail "外接数据服务部署升级失败: ${ext_upgrade}"
grep -F "不再连接现有的外接数据服务" <<<"${ext_upgrade}" >/dev/null \
  || fail "外接数据服务升级未提示不再连接外接数据服务: ${ext_upgrade}"
grep -q '^POSTGRES_PASSWORD=.\+' "${EXT_DIR}/.env" || fail "升级切换本地服务后未补齐空的 POSTGRES_PASSWORD"
grep -q '^SWANLAB_VERSION=3.8.0$' "${EXT_DIR}/.env" || fail "升级后未更新 SWANLAB_VERSION"
! grep -q '^    profiles:' "${EXT_DIR}/docker-compose.yaml" || fail "升级后仍包含旧 profiles 配置"
grep -q '^DATABASE_URL=' "${EXT_DIR}"/backups/pre-upgrade-*/.env || fail "升级前备份未保留原外接配置"

post_check=$(bash "${EXT_APP}/upgrade.sh" "${EXT_DIR}" --check --version 3.8.0 2>&1) \
  || fail "切换本地后再次 --check 失败: ${post_check}"
if grep -F "不再连接现有的外接数据服务" <<<"${post_check}" >/dev/null; then
  fail "切换本地后再次 --check 不应重复提示外接数据服务"
fi

echo "== 7. 外接切换本地后仅回滚业务版本 =="
cp "$EXT_DIR/.env" "$TMP_DIR/before.env"
cat >> "$EXT_APP/lib/common.sh" <<'EOF'
wait_services_healthy() {
  [ "${FAIL_ROLLBACK:-0}" != 1 ] || grep -qx 'SWANLAB_VERSION=3.8.0' "$1/.env"
}
EOF
: > "$EXT_DIR/up.log"
if printf 'y\n' | FAIL_ROLLBACK=1 bash "$EXT_APP/upgrade.sh" "$EXT_DIR" --rollback "$EXT_DIR"/backups/pre-upgrade-* -o; then
  fail "健康检查失败时应中止回滚"
fi
cmp "$TMP_DIR/before.env" "$EXT_DIR/.env"
[ "$(grep -c -- '--no-deps' "$EXT_DIR/up.log")" -eq 2 ] || fail "回滚失败后应仅恢复业务服务"
sed 's/^SWANLAB_VERSION=.*/SWANLAB_VERSION=3.7.0/' "$EXT_DIR/.env" > "$TMP_DIR/expected.env"
cp "$EXT_DIR/docker-compose.yaml" "$TMP_DIR/local.yaml"
: > "$EXT_DIR/up.log"
printf 'y\n' | bash "$EXT_APP/upgrade.sh" "$EXT_DIR" --rollback "$EXT_DIR"/backups/pre-upgrade-* -o
cmp "$TMP_DIR/expected.env" "$EXT_DIR/.env"
cmp "$TMP_DIR/local.yaml" "$EXT_DIR/docker-compose.yaml"
grep -Fx 'compose up -d --pull never --no-deps swanlab-server swanlab-auth swanlab-house swanlab-cloud swanlab-next' "$EXT_DIR/up.log" || fail "应仅启动业务服务"

echo "== 8. 当前外接时首次回滚切换本地，后续升级和回滚沿用本地服务 =="
FIRST="$TMP_DIR/rollback-first"
cp -R "$EXT_DIR"/backups/pre-upgrade-* "$FIRST"
sed -i.bak 's/^SWANLAB_VERSION=.*/SWANLAB_VERSION=3.8.0/' "$FIRST/.env"
# 本地备份中的密码不能覆盖当前部署。
sed -i.bak 's/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=backup-only/' "$EXT_DIR/.env"
printf 'y\n' | bash "$EXT_APP/upgrade.sh" "$FIRST" --rollback "$EXT_DIR" -o
grep -qx 'SWANLAB_VERSION=3.7.0' "$FIRST/.env"
grep -E '^POSTGRES_PASSWORD=.+' "$FIRST/.env" | grep -vq 'backup-only' || fail "未生成独立的本地密码"
cmp "$TMP_DIR/local.yaml" "$FIRST/docker-compose.yaml"
cp "$FIRST/.env" "$TMP_DIR/first-local.env"
printf 'y\n' | bash "$EXT_APP/upgrade.sh" "$FIRST" --version 3.9.0 -o
printf 'y\n' | bash "$EXT_APP/upgrade.sh" "$FIRST" --rollback "$FIRST"/backups/pre-rollback-* -o
sed 's/^SWANLAB_VERSION=.*/SWANLAB_VERSION=3.8.0/' "$TMP_DIR/first-local.env" | cmp - "$FIRST/.env"
cmp "$TMP_DIR/local.yaml" "$FIRST/docker-compose.yaml"

echo "docker-v2 deployment entrypoint tests passed"
