#!/bin/bash
# shellcheck disable=SC2016
# 启动 Vector 前将模板中的环境变量占位符替换为实际值
set -euo pipefail

SRC=${VECTOR_CONFIG_TEMPLATE:-/etc/vector/vector.yaml}
DST=${VECTOR_CONFIG_RENDERED:-/tmp/vector.yaml}

: "${CLICKHOUSE_HOST?CLICKHOUSE_HOST 未设置}"
: "${CLICKHOUSE_PORT?CLICKHOUSE_PORT 未设置}"
: "${CLICKHOUSE_USER?CLICKHOUSE_USER 未设置}"
: "${CLICKHOUSE_DB?CLICKHOUSE_DB 未设置}"
: "${CLICKHOUSE_PASSWORD?CLICKHOUSE_PASSWORD 未设置}"
: "${VECTOR_BUFFER_MAX_SIZE:=10737418240}"
if [[ ! "$VECTOR_BUFFER_MAX_SIZE" =~ ^[1-9][0-9]*$ ]]; then
  echo "VECTOR_BUFFER_MAX_SIZE 必须为正整数，单位为字节（当前: '${VECTOR_BUFFER_MAX_SIZE}'）" >&2
  exit 1
fi
if (( VECTOR_BUFFER_MAX_SIZE < 268435488 )); then
  echo "VECTOR_BUFFER_MAX_SIZE 不得小于 268435488 字节（256 MiB + 32 字节，当前: '${VECTOR_BUFFER_MAX_SIZE}'）" >&2
  exit 1
fi

# 输出可直接放入 YAML 双引号字符串的值（供 bash 参数替换使用）
escape() {
  local v=$1
  # YAML 双引号字符串的转义
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//$'\n'/\\n}
  v=${v//$'\r'/\\r}
  v=${v//$'\t'/\\t}
  # bash 参数替换的编码：反斜杠加倍、& 转义
  v=${v//\\/\\\\}
  v=${v//&/\\&}
  printf '%s' "$v"
}

E_HOST=$(escape "$CLICKHOUSE_HOST")
E_PORT=$(escape "$CLICKHOUSE_PORT")
E_USER=$(escape "$CLICKHOUSE_USER")
E_PASSWORD=$(escape "$CLICKHOUSE_PASSWORD")
E_DB=$(escape "$CLICKHOUSE_DB")

while IFS= read -r line || [ -n "$line" ]; do
  line=${line//'${CLICKHOUSE_HOST}'/$E_HOST}
  line=${line//'${CLICKHOUSE_PORT}'/$E_PORT}
  line=${line//'${CLICKHOUSE_USER}'/$E_USER}
  line=${line//'${CLICKHOUSE_DB}'/$E_DB}
  line=${line//'${VECTOR_BUFFER_MAX_SIZE}'/$VECTOR_BUFFER_MAX_SIZE}
  # 密码最后替换，避免密码中恰好包含其他占位符时被二次替换
  line=${line//'${CLICKHOUSE_PASSWORD}'/$E_PASSWORD}
  printf '%s\n' "$line"
done <"$SRC" >"$DST"

exec /usr/bin/vector --config "$DST" "$@"
