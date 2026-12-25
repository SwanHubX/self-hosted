#!/usr/bin/env bash
# docker-v2/install.sh 的语言选择测试（不依赖 Docker）
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/docker-v2/install.sh"
COMMON_SH="${REPO_ROOT}/docker-v2/lib/common.sh"
BASH_BIN="${BASH:-bash}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_language() {
  local expected="$1" actual
  shift
  actual="$(env -u LC_ALL -u LC_MESSAGES -u LANG "$@" "${BASH_BIN}" -c \
    'source "$1"; detect_script_language; printf "%s" "${SWANLAB_SCRIPT_LANG}"' _ "${COMMON_SH}")"
  [ "${actual}" = "${expected}" ] || fail "expected ${expected}, got ${actual}: $*"
}

assert_language zh LANG=zh_CN.UTF-8
assert_language zh LANG=zh_TW.Big5
assert_language zh LANG=zh_HK.UTF-8
assert_language zh LANG=zh-Hans-CN
assert_language zh LANG=zh-Hant-TW
assert_language zh LANG=en_US.UTF-8 LC_MESSAGES=zh_TW.UTF-8
assert_language zh LANG=en_US.UTF-8 LC_ALL=zh_CN.UTF-8
assert_language en LANG=en_US.UTF-8
assert_language en LANG=fr_FR.UTF-8
assert_language en LANG=C
assert_language en LANG=POSIX
assert_language en LANG=zh_CN.UTF-8 LC_MESSAGES=en_US.UTF-8
assert_language en LANG=zh_CN.UTF-8 LC_ALL=en_US.UTF-8
assert_language en

default_message="$(env SWANLAB_SCRIPT_LANG=en "${BASH_BIN}" -c \
  'source "$1"; swanlab_msg "中文" "English"' _ "${COMMON_SH}")"
[ "${default_message}" = "中文" ] || fail "scripts without language detection should keep Chinese messages"

run_install() {
  local locale="$1"
  env -u LC_ALL -u LC_MESSAGES LANG="${locale}" "${BASH_BIN}" "${INSTALL_SH}" --invalid-option 2>&1 || true
}

case "$(run_install zh_CN.UTF-8)" in
  *"无效选项: --invalid-option"*) ;;
  *) fail "zh_CN.UTF-8 should use Chinese" ;;
esac
case "$(run_install zh_TW.UTF-8)" in
  *"无效选项: --invalid-option"*) ;;
  *) fail "zh_TW.UTF-8 should use Chinese" ;;
esac
for locale in en_US.UTF-8 fr_FR.UTF-8; do
  case "$(run_install "${locale}")" in
    *"Invalid option: --invalid-option"*) ;;
    *) fail "${locale} should use English" ;;
  esac
done

: > "${TMP_DIR}/invalid.env"
validate() {
  local locale="$1"
  env -u LC_ALL -u LC_MESSAGES LANG="${locale}" "${BASH_BIN}" -c \
    'source "$1"; detect_script_language; validate_env "$2"' _ "${COMMON_SH}" "${TMP_DIR}/invalid.env" 2>&1 || true
}

case "$(validate en_US.UTF-8)" in
  *"SWANLAB_VERSION cannot be empty"*) ;;
  *) fail "common validation messages should use English" ;;
esac
case "$(validate zh_CN.UTF-8)" in
  *"SWANLAB_VERSION 不能为空"*) ;;
  *) fail "common validation messages should use Chinese" ;;
esac

echo "docker-v2 install language tests passed"
