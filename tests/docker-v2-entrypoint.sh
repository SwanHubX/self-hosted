#!/usr/bin/env bash
# docker-v2 部署入口与存量部署识别测试（不依赖 Docker）
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# 在独立副本中运行真实入口脚本，只替换迁移执行器，便于观察入口如何分派。
APP="${TMP_DIR}/app"
cp -R "${REPO_ROOT}/docker-v2" "${APP}"
cat > "${APP}/migrate.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "${MIGRATE_CAPTURE:?}"
printf '%s\n' -- >> "${MIGRATE_CAPTURE:?}"
EOF
chmod +x "${APP}/migrate.sh"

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
  fluent-bit:
    container_name: swanlab-fluentbit
  postgres:
    image: postgres:16.1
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

echo "== 1b. 从 docker-v2 工作目录自动发现运行目录 =="
DISCOVER_ROOT="${TMP_DIR}/workspace/docker-v2"
mkdir -p "${DISCOVER_ROOT}"
cp -R "${LEGACY}" "${DISCOVER_ROOT}/swanlab"
[ "$(discover_state "${DISCOVER_ROOT}" legacy)" = "$(cd "${DISCOVER_ROOT}/swanlab" && pwd -P)" ] \
  || fail "未从 docker-v2 工作目录找到旧版运行目录"

echo "== 2. install.sh 对旧版目录安全中止并提示显式迁移 =="
MIGRATE_CAPTURE="${TMP_DIR}/install-migrate.args"
export MIGRATE_CAPTURE
: > "${MIGRATE_CAPTURE}"
install_output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/install.sh" "${LEGACY}" -s -o 2>&1) \
  && fail "install.sh 应拒绝旧版部署，即使使用免交互选项"
grep -E "will not stop|不会停止|不會停止" <<<"${install_output}" >/dev/null || fail "install.sh 未说明旧服务不会被停止"
grep -F "migrate.sh ${LEGACY}" <<<"${install_output}" >/dev/null || fail "install.sh 未提示显式迁移命令"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "install.sh 不应调用迁移执行器"

echo "== 3. install.sh 不覆盖 docker-v2、未知编排或独立存量数据 =="
assert_install_rejects() {
  local dir="$1" expected="$2" output
  if output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/install.sh" "${dir}" -s -o 2>&1); then
    fail "install.sh 应拒绝 ${dir}"
  fi
  grep -F "${expected}" <<<"${output}" >/dev/null || fail "拒绝 ${dir} 时缺少提示: ${expected}；实际输出: ${output}"
}

: > "${MIGRATE_CAPTURE}"
assert_install_rejects "${V2}" "upgrade.sh"
assert_install_rejects "${UNKNOWN}" "Unrecognized docker-compose.yaml"
assert_install_rejects "${DATA_ONLY}" "Existing data"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "拒绝分支不应调用迁移"

echo "== 4. upgrade.sh 对旧版部署中止并提示显式迁移；--check 只报告 =="
: > "${MIGRATE_CAPTURE}"
upgrade_output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" -o -y 2>&1) \
  && fail "upgrade.sh 应拒绝旧版部署，即使使用免交互选项"
grep -E "will not stop|不会停止|不會停止" <<<"${upgrade_output}" >/dev/null \
  || fail "upgrade.sh 未说明不会自动停止或迁移服务"
grep -F "migrate.sh" <<<"${upgrade_output}" >/dev/null || fail "upgrade.sh 未提示显式迁移命令"
grep -F "legacy space" <<<"${upgrade_output}" >/dev/null || fail "upgrade.sh 未传递旧版运行目录"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "upgrade.sh 不应调用迁移执行器"

: > "${MIGRATE_CAPTURE}"
check_output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" --check 2>&1) \
  || fail "upgrade.sh --check 不应修改旧版部署"
grep -F "旧版" <<<"${check_output}" >/dev/null || fail "upgrade.sh --check 未明确报告旧版部署"
grep -F "migrate.sh" <<<"${check_output}" >/dev/null || fail "upgrade.sh --check 未给出迁移入口"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "upgrade.sh --check 不应调用迁移"

echo "docker-v2 deployment entrypoint tests passed"
