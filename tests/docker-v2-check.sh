#!/usr/bin/env bash
# docker-v2/check.sh 路径回归测试（不依赖 Docker）
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

echo "== check.sh 从脚本目录加载共用函数并从仓库根目录查找默认部署 =="
CHECK_REPO="${TMP_DIR}/check repo"
CHECK_APP="${CHECK_REPO}/docker-v2"
mkdir -p "${CHECK_APP}/lib" "${TMP_DIR}/check-bin"
cp "${REPO_ROOT}/docker-v2/check.sh" "${CHECK_APP}/check.sh"
cp -R "${REPO_ROOT}/docker-v2/lib/." "${CHECK_APP}/lib/"
# 使用模拟 Docker，确保检查不会连接真实 Docker 服务。
cat > "${TMP_DIR}/check-bin/docker" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "${TMP_DIR}/check-bin/docker"

assert_check() {
  local expected_status="$1" output status=0
  shift
  output=$(cd "${TMP_DIR}" && LC_ALL=C PATH="${TMP_DIR}/check-bin:${PATH}" "${CHECK_APP}/check.sh" "$@" 2>&1) || status=$?
  [ "${status}" -eq "${expected_status}" ] || fail "check.sh 退出码应为 ${expected_status}，实际为 ${status}: ${output}"
  if grep -E 'No such file or directory|command not found' <<<"${output}" >/dev/null; then
    fail "check.sh 未正确加载共用函数: ${output}"
  fi
  printf '%s\n' "${output}"
}

check_output=$(assert_check 2) || exit 1
grep -F "未找到运行目录" <<<"${check_output}" >/dev/null || fail "check.sh 缺少默认部署不存在的提示"
check_output=$(assert_check 2 "${CHECK_REPO}/missing") || exit 1
grep -F "运行目录不存在: ${CHECK_REPO}/missing" <<<"${check_output}" >/dev/null || fail "check.sh 缺少显式路径不存在的提示"

# 空的运行目录应被检查并报告异常；两个默认路径均需检查。
mkdir -p "${CHECK_APP}/swanlab" "${CHECK_REPO}/docker/swanlab"
check_output=$(assert_check 1) || exit 1
grep -F "目标目录: ${CHECK_APP}/swanlab" <<<"${check_output}" >/dev/null || fail "check.sh 未检查新版默认目录"
grep -F "目标目录: ${CHECK_REPO}/docker/swanlab" <<<"${check_output}" >/dev/null || fail "check.sh 未检查旧版默认目录"

echo "docker-v2 check tests passed"
