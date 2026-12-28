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

echo "== 2. install.sh 对旧版目录直接发起原地或跨目录迁移 =="
MIGRATE_CAPTURE="${TMP_DIR}/install-migrate.args"
export MIGRATE_CAPTURE
: > "${MIGRATE_CAPTURE}"
env SWANLAB_SCRIPT_LANG=zh bash "${APP}/install.sh" "${LEGACY}" -s -o >/dev/null \
  || fail "install.sh 未将旧版部署交给迁移执行器"
grep -Fx "${LEGACY}" "${MIGRATE_CAPTURE}" >/dev/null || fail "install.sh 未传入旧版运行目录"
grep -Fx -- "--offline" "${MIGRATE_CAPTURE}" >/dev/null || fail "install.sh 未传递离线模式"
grep -Fx -- "--yes" "${MIGRATE_CAPTURE}" >/dev/null || fail "install.sh 未传递免确认选项"

: > "${MIGRATE_CAPTURE}"
TO_DIR="${TMP_DIR}/new swanlab"
env SWANLAB_SCRIPT_LANG=zh bash "${APP}/install.sh" "${LEGACY}" --to "${TO_DIR}" -s >/dev/null \
  || fail "install.sh 未支持旧版跨目录迁移"
grep -Fx -- "--to" "${MIGRATE_CAPTURE}" >/dev/null || fail "跨目录迁移缺少 --to"
grep -Fx "${TO_DIR}" "${MIGRATE_CAPTURE}" >/dev/null || fail "跨目录迁移目标未传递"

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

echo "== 4. upgrade.sh 将旧版部署交给唯一安装入口；--check 只报告不执行 =="
: > "${MIGRATE_CAPTURE}"
env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" -o -y >/dev/null \
  || fail "upgrade.sh 未将旧版部署交给 install.sh 迁移"
grep -Fx -- "--offline" "${MIGRATE_CAPTURE}" >/dev/null || fail "upgrade.sh 未保留离线选项"
grep -Fx -- "--yes" "${MIGRATE_CAPTURE}" >/dev/null || fail "upgrade.sh 未保留免确认选项"

: > "${MIGRATE_CAPTURE}"
check_output=$(env SWANLAB_SCRIPT_LANG=zh bash "${APP}/upgrade.sh" "${LEGACY}" --check 2>&1) \
  || fail "upgrade.sh --check 不应修改旧版部署"
grep -F "旧版" <<<"${check_output}" >/dev/null || fail "upgrade.sh --check 未明确报告旧版部署"
grep -F "install.sh" <<<"${check_output}" >/dev/null || fail "upgrade.sh --check 未给出安装入口"
[ ! -s "${MIGRATE_CAPTURE}" ] || fail "upgrade.sh --check 不应调用迁移"

echo "docker-v2 deployment entrypoint tests passed"
