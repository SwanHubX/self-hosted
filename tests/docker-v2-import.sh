#!/usr/bin/env bash
# Run the production functions against fixtures without external databases.
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")/../docker-v2" && pwd)
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/internal/localize.sh"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
export LOCAL_BASE=$SCRIPT_DIR
export TARGET_DIR=$STAGE
export BACKUP_DIR=$STAGE
LOCAL_ROOT="$STAGE/data path"
events="$STAGE/events"
cat > "$STAGE/source.env" <<'ENV'
DATABASE_URL=postgresql://u:p%40ss@pg/app?schema=public&sslmode=require&connection_limit=4
REDIS_URL=redis://remote:6379/3
CLICKHOUSE_HOST=ch
CLICKHOUSE_DATABASE=custom
S3_PUBLIC_ENDPOINT=storage
S3_PRIVATE_ENDPOINT=storage
S3_PUBLIC_BUCKET=avatars
S3_PRIVATE_BUCKET=files
ENV
docker() {
  case "$*" in
    "compose config --environment") cat "$STAGE/source.env" ;;
    "compose config --services") echo gateway ;;
    "run "*pg_dump*) echo "$SOURCE_URL" ;;
    "run "*"mc alias"*)
      echo "$BUCKET $TARGET" >> "$events"
      echo '{"status":"success","objects":2,"size":42}'
      echo "{\"status\":\"success\",\"objects\":2,\"size\":${SIZE:-42}}" ;;
    "compose run "*)
      mkdir -p "$DATA_PATH/${!#}"
      touch "$DATA_PATH/${!#}/marker"
      echo temporary ;;
    "exec temporary pg_isready"*|"stop -t 60 temporary"|"rm temporary") ;;
    "exec temporary wget "*|"exec temporary curl "*) ;;
    *) echo "unexpected: $*" >&2; return 1 ;;
  esac
}
plan_imports
[ "$LOCAL_SERVICES" = 'postgres redis clickhouse minio' ]
[ "$(postgres_source pg_dump)" = 'postgresql://u:p%40ss@pg/app?sslmode=require' ]
for svc in postgres redis clickhouse minio-init; do
  image=$(import_image "$svc")
  [ -n "$image" ]
  grep -Fq "$image" "$SCRIPT_DIR/../scripts/pull-images.sh"
done
import_minio temporary >/dev/null
grep -Fx 'avatars swanlab-public' "$events"
grep -Fx 'files swanlab-private' "$events"
if SIZE=41 import_minio temporary; then exit 1; fi

ch_source() {
  case "$1" in
    'SELECT name,'*) printf 'scalar\tMergeTree\nmv\tMaterializedView\n' ;;
    *"name='scalar'"*) echo 'CREATE TABLE custom.scalar' ;;
    *"name='mv'"*) echo 'CREATE MATERIALIZED VIEW custom.mv' ;;
    'SELECT * FROM scalar FORMAT Native') printf 'a\0b' ;;
    'SELECT count()'*) echo 12 ;;
    *) return 1 ;;
  esac
}
ch_target() {
  case "$1" in
    'SELECT count()'*) echo "${ROWS:-12}" ;;
    'INSERT INTO app.scalar FORMAT Native')
      cmp - "$STAGE/native" || return 1
      echo insert >> "$events" ;;
    'CREATE MATERIALIZED VIEW app.mv') echo view >> "$events" ;;
    'CREATE DATABASE '*|'CREATE TABLE app.scalar') ;;
    *) return 1 ;;
  esac
}
printf 'a\0b' > "$STAGE/native"
import_clickhouse temporary
[ "$(tail -2 "$events")" = "$(printf 'insert\nview')" ]
if ROWS=11 import_clickhouse temporary; then exit 1; fi

# Only successfully imported services are promoted. A shared Redis is skipped.
import_postgres() { :; }
import_clickhouse() { return 1; }
copy_external_data no
[ -f "$LOCAL_ROOT/postgres/marker" ]
[ -f "$LOCAL_ROOT/minio/marker" ]
[ ! -e "$LOCAL_ROOT/clickhouse" ]
[ ! -e "$LOCAL_ROOT/redis" ]
grep 'clickhouse：复制或校验失败' "$LOCAL_REPORT"
grep 'redis：未确认独占' "$LOCAL_REPORT"
if (check_import_paths) 2>/dev/null; then exit 1; fi
echo 'docker-v2 import tests passed'
