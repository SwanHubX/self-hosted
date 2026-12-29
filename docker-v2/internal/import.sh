#!/bin/bash
# 由 localize.sh 加载。客户端使用本地模板的镜像，外接凭据仅通过环境变量传入。
import_image() {
  awk -v name="$1:" '/^  [a-z-]+:/ {svc=$1} svc==name && /^    image:/ {print $2; exit}' "$LOCAL_BASE/docker-compose.yaml"
}

source_value() {
  env_get "$1" "$STAGE/external.env"
}

# 过滤 Prisma 专用参数，保留 libpq 参数的原始编码（包括 sslmode）。
postgres_source() {
  local url item query="" SOURCE_URL
  url=$(source_value DATABASE_URL)
  SOURCE_URL=${url%%\?*}
  if [[ "$url" == *\?* ]]; then
    local -a options
    IFS='&' read -r -a options <<< "${url#*\?}"
    for item in "${options[@]}"; do
      case "$item" in
        schema=public|connection_limit=*|pool_timeout=*) continue ;;
        schema=*) return 1 ;;
        *) query="${query:+$query&}$item" ;;
      esac
    done
    SOURCE_URL="${SOURCE_URL}${query:+?$query}"
  fi
  export SOURCE_URL
  docker run --rm --pull never --network swanlab-net -e SOURCE_URL -e PGCONNECT_TIMEOUT=15 --entrypoint sh "$(import_image postgres)" \
    -ec 'exec "$@" --dbname="$SOURCE_URL"' pg "$@"
}

import_postgres() {
  local cid="${1:-}" result
  if [ -z "$cid" ]; then
    postgres_source pg_dump --schema-only --file=/dev/null || return 1
    postgres_source psql -XAt -c 'SELECT pg_database_size(current_database())'
    return
  fi
  postgres_source pg_dump --no-owner --no-acl -Fc |
    docker exec -i "$cid" pg_restore --single-transaction --exit-on-error --no-owner --no-acl -U swanlab -d app || return 1
  result=$(docker exec -i "$cid" psql -XAt -U swanlab -d app -c "SELECT to_regclass('public._prisma_migrations')") || return 1
  [ -n "$result" ]
}

import_redis() {
  local cid="${1:-}" SOURCE_URL
  SOURCE_URL=$(source_value REDIS_URL)
  export SOURCE_URL
  if [ -z "$cid" ]; then
    docker run --rm --pull never --network swanlab-net -e SOURCE_URL --entrypoint sh "$(import_image redis)" \
      -ec 'redis-cli -e -u "$SOURCE_URL" SCAN 0 COUNT 1 >/dev/null' || return 1
    echo 0
    return
  fi
  # 在临时实例内执行。DUMP 的二进制数据只经过文件，不能放入 shell 变量。
  docker exec -i -e SOURCE_URL "$cid" sh -e <<'REDIS'
src() { redis-cli -e --raw -u "$SOURCE_URL" "$@"; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src --scan > "$tmp/keys"
while IFS= read -r key; do
  src -D "" DUMP "$key" > "$tmp/value"
  [ -s "$tmp/value" ] || continue
  ttl=$(src PTTL "$key")
  case "$ttl" in -2|0) continue ;; -1) ttl=0 ;; esac
  tag=__dump__
  if [ "$key" = "$tag" ]; then tag=__value__; fi
  redis-cli -e -X "$tag" RESTORE "$key" "$ttl" "$tag" REPLACE < "$tmp/value" >/dev/null
done < "$tmp/keys"
# 不可用行表示的键或扫描遗漏不能静默通过。
expected=$(src DBSIZE)
actual=$(redis-cli -e DBSIZE)
[ "$expected" = "$actual" ]
redis-cli -e SAVE >/dev/null
REDIS
}

ch_source() {
  docker run --rm --pull never --network swanlab-net -e CLICKHOUSE_PASSWORD --entrypoint sh "$(import_image clickhouse)" \
    -ec 'exec clickhouse-client --password "$CLICKHOUSE_PASSWORD" "$@"' source \
    --host "$(source_value CLICKHOUSE_HOST)" --port "$ch_port" --user "$(source_value CLICKHOUSE_USER)" \
    --database "$ch_db" --query "$1"
}

ch_target() {
  docker exec -i "$cid" sh -ec 'exec clickhouse-client --user swanlab --password "$CLICKHOUSE_PASSWORD" --query "$1"' local "$1"
}

import_clickhouse() {
  local cid="${1:-}" ch_db ch_port CLICKHOUSE_PASSWORD tables name engine ddl before after
  ch_db=$(source_value CLICKHOUSE_DATABASE)
  ch_db=${ch_db:-app}
  ch_port=$(source_value CLICKHOUSE_TCP_PORT)
  ch_port=${ch_port:-9000}
  CLICKHOUSE_PASSWORD=$(source_value CLICKHOUSE_PASSWORD)
  export CLICKHOUSE_PASSWORD
  [[ "$ch_db" =~ ^[A-Za-z_][A-Za-z_0-9]*$ ]] || return 1
  tables=$(ch_source "SELECT name, engine FROM system.tables WHERE database=currentDatabase() ORDER BY engine IN ('View','MaterializedView'), name FORMAT TSV") || return 1
  [ -n "$tables" ] || return 1
  if [ -n "$cid" ]; then ch_target 'CREATE DATABASE IF NOT EXISTS app' </dev/null || return 1; fi
  # 先导入物理表，最后创建视图，避免重复触发物化视图写入。
  while IFS=$'\t' read -r name engine; do
    [[ "$name" =~ ^[A-Za-z_][A-Za-z_0-9]*$ ]] || return 1
    case "$engine" in
      MergeTree|ReplacingMergeTree|SummingMergeTree|AggregatingMergeTree|CollapsingMergeTree|View|MaterializedView) ;;
      *) return 1 ;;
    esac
    [ -n "$cid" ] || continue
    ddl=$(ch_source "SELECT create_table_query FROM system.tables WHERE database=currentDatabase() AND name='$name' FORMAT TSVRaw") || return 1
    ddl=$(sed -E 's/(^|[^[:alnum:]_])`?'"$ch_db"'`?\./\1app./g' <<< "$ddl") || return 1
    [[ "$ddl" =~ ^CREATE\ (TABLE|VIEW|MATERIALIZED\ VIEW)\ app\. ]] || return 1
    ch_target "$ddl" </dev/null || return 1
    [[ "$engine" == *View ]] && continue
    ch_source "SELECT * FROM $name FORMAT Native" | ch_target "INSERT INTO app.$name FORMAT Native" || return 1
    before=$(ch_source "SELECT count() FROM $name") || return 1
    after=$(ch_target "SELECT count() FROM app.$name" </dev/null) || return 1
    [[ "$before" =~ ^[0-9]+$ && "$before" = "$after" ]] || return 1
  done <<< "$tables"
  if [ -z "$cid" ]; then
    ch_source "SELECT sum(bytes_on_disk) FROM system.parts WHERE active AND database=currentDatabase()"
  fi
}

# mc du 输出单行统计，只取对象数和字节数。
bucket_stats() {
  awk -F '[,{}]' '{
    for(i=1;i<=NF;i++){
      gsub(/[[:space:]]/,"",$i)
      if ($i=="\"status\":\"success\"") ok=1
      if ($i~/^"objects":[0-9]+$/) objects=substr($i,11)
      if ($i~/^"size":[0-9]+$/) size=substr($i,8)
    }
  } END { if(NR!=1 || !ok || objects=="" || size=="") exit 1; print objects, size }'
}

import_minio() {
  local cid="${1:-}" scope scheme port network=swanlab-net stats first last total=0
  local KEY SECRET PASSWORD TARGET STYLE ENDPOINT BUCKET
  KEY=$(source_value S3_ACCESS_KEY)
  SECRET=$(source_value S3_SECRET_KEY)
  PASSWORD=$(env_get MINIO_ROOT_PASSWORD "$LOCAL_BASE/.env")
  export KEY SECRET PASSWORD TARGET STYLE ENDPOINT BUCKET
  if [ -n "$cid" ]; then network="container:$cid"; fi
  for scope in PUBLIC PRIVATE; do
    if [ "$scope" = PUBLIC ]; then TARGET=swanlab-public; else TARGET=swanlab-private; fi
    scheme=http
    if [ "$(source_value S3_${scope}_USE_SSL)" = true ]; then scheme=https; fi
    port=$(source_value "S3_${scope}_PORT")
    ENDPOINT="$scheme://$(source_value "S3_${scope}_ENDPOINT"):${port:-9000}"
    BUCKET=$(source_value "S3_${scope}_BUCKET")
    BUCKET=${BUCKET:-$TARGET}
    STYLE=on
    if [ "$(source_value S3_${scope}_PATH_STYLE)" = false ]; then STYLE=off; fi
    stats=$(docker run --rm --pull never --network "$network" -e KEY -e SECRET -e PASSWORD -e TARGET -e STYLE -e ENDPOINT -e BUCKET \
      --entrypoint sh "$(import_image minio-init)" -ec '
        mc alias set src "$ENDPOINT" "$KEY" "$SECRET" --path "$STYLE" >/dev/null
        mc du --json "src/$BUCKET"
        [ -n "$1" ] || exit 0
        mc alias set dst http://127.0.0.1:9000 swanlab "$PASSWORD" >/dev/null
        mc mb "dst/$TARGET" >/dev/null
        mc mirror --quiet "src/$BUCKET" "dst/$TARGET" >/dev/null
        diff=$(mc diff "src/$BUCKET" "dst/$TARGET")
        test -z "$diff"
        mc du --json "dst/$TARGET"
      ' mc "$cid") || return 1
    first=$(bucket_stats <<< "${stats%%$'\n'*}") || return 1
    if [ -n "$cid" ]; then
      [[ "$stats" == *$'\n'* ]] || return 1
      last=$(bucket_stats <<< "${stats#*$'\n'}") || return 1
      [ "$first" = "$last" ] || return 1
    fi
    total=$((total + ${first#* }))
  done
  echo "$total"
}
