#!/usr/bin/env bash
# Exercise both entry points with real Compose interpolation and a simulated daemon.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
APP="$TMP/docker-v2"
cp -R "$ROOT/docker-v2" "$APP"
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
export EVENTS="$TMP/events"
mkdir "$TMP/bin"
cat > "$TMP/bin/docker" <<'MOCK'
#!/bin/bash
case "$*" in
  "compose config"*) exec "$REAL_DOCKER" "$@" ;;
  "compose version"*) echo 5.0.0 ;;
  "compose stop"*|"compose up"*|"compose start"*) echo "$*" >> "$EVENTS" ;;
  "compose ps --status running"*) echo house ;;
  "compose ps"*|"ps "*) ;;
  "run "*" -d "*) echo temporary ;;
  "run "*" SCAN "*) echo '[0,[]]' ;;
  "exec -i temporary redis-cli ping") echo PONG ;;
  "exec -e SOURCE_URL temporary "*) echo copy >> "$EVENTS"; exit 1 ;;
  "stop -t 60 temporary"|"rm temporary") ;;
  *) echo "Unexpected command: $*" >&2; exit 2 ;;
esac
MOCK
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH"
python3 - "$APP/upgrade.sh" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('&& [ ! -t 0 ]', '&& false'))
PY
cat >> "$APP/lib/common.sh" <<'MOCK'
require_docker() { :; }
check_disk_space() { :; }
pull_images() { :; }
wait_vector_buffers_drained() { echo drain >> "$EVENTS"; }
wait_services_healthy() {
  echo "healthy $(env_get SWANLAB_VERSION "$1/.env")" >> "$EVENTS"
  [ "$(env_get SWANLAB_VERSION "$1/.env")" != "${FAIL_VERSION:-}" ]
}
apply_system_log_ttl() { :; }
MOCK
source "$APP/lib/common.sh"
fixture="$TMP/original"
mkdir "$fixture"
cp -R "$APP/config" "$fixture/"
cp "$APP/.env.example" "$fixture/.env"
for key in "${DATA_PASSWORD_KEYS[@]}"; do env_set "$key" localpass "$fixture/.env"; done
env_set SWANLAB_VERSION 3.7.0 "$fixture/.env"
env_set REDIS_URL redis://remote:6379/2 "$fixture/.env"
env_set VECTOR_REPLICAS 2 "$fixture/.env"
# Simulate the earlier mixed deployment with Redis disabled in Compose.
python3 - "$APP/docker-compose.yaml" "$fixture/docker-compose.yaml" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
s = s.replace('  redis:\n    <<:', '  redis:\n    profiles: ["redis"]\n    <<:')
s = s.replace('      redis:\n        condition: service_healthy', '      redis:\n        required: false\n        condition: service_healthy')
Path(sys.argv[2]).write_text(s.replace('redis://default@redis:6379', '${REDIS_URL}'))
PY
render_vector_services "$fixture" "$APP/docker-compose.vector.yaml.tpl"
cp -R "$fixture" "$TMP/backup"
env_set SWANLAB_VERSION 3.7.1 "$TMP/backup/.env"
for mode in upgrade rollback failure; do
  : > "$EVENTS"
  dir="$TMP/$mode"
  cp -R "$fixture" "$dir"
  mkdir -p "$dir/data/postgres/data"
  echo untouched > "$dir/data/postgres/data/marker"
  args=(--version 3.8.0)
  if [ "$mode" = rollback ]; then args=(--rollback "$TMP/backup"); fi
  if [ "$mode" = upgrade ]; then
    bash "$APP/upgrade.sh" "$dir" --check
    [ ! -s "$EVENTS" ] && [ ! -e "$dir/backups" ] || exit 1
    cmp "$fixture/.env" "$dir/.env"
  fi
  if [ "$mode" = failure ]; then
    if printf 'y\ny\n' | FAIL_VERSION=3.8.0 bash "$APP/upgrade.sh" "$dir" "${args[@]}" > "$TMP/out" 2>&1; then exit 1; fi
    grep '已恢复原服务' "$TMP/out"
    grep '^SWANLAB_VERSION=3.7.0$' "$dir/.env"
  else
    printf 'y\ny\n' | bash "$APP/upgrade.sh" "$dir" "${args[@]}" > "$TMP/out" 2>&1 || { cat "$TMP/out"; exit 1; }
  fi
  grep 'redis：复制或校验失败' "$TMP/out"
  grep '^copy$' "$EVENTS"
  grep '^healthy 3.7.0$' "$EVENTS"
  grep 'compose stop --timeout 60 vector-1 vector-2' "$EVENTS"
  grep '^POSTGRES_PASSWORD=localpass$' "$dir/.env"
  grep '^SWANLAB_LOCALIZED=1$' "$dir/.env"
  grep '^REDIS_URL=' "$dir/backups"/pre-localize-*/.env
  action=upgrade
  if [ "$mode" = rollback ]; then action=rollback; fi
  grep '^SWANLAB_LOCALIZED=1$' "$dir/backups/pre-$action-"*/.env
  ! grep -q '^REDIS_URL=' "$dir/.env" || exit 1
  grep untouched "$dir/data/postgres/data/marker"
  if [ "$mode" = upgrade ]; then
    printf 'y\n' | bash "$APP/upgrade.sh" "$dir" --rollback "$TMP/backup"
    [ "$(grep -c '^copy$' "$EVENTS")" = 1 ]
    grep '^SWANLAB_VERSION=3.7.1$' "$dir/.env"
    # Backups created after localization retain their own configuration.
    printf 'y\n' | bash "$APP/upgrade.sh" "$dir" --rollback "$dir/backups"/pre-upgrade-*
    cmp "$dir/backups"/pre-upgrade-*/.env "$dir/.env"
    [ "$(grep -c '^copy$' "$EVENTS")" = 1 ]
  fi
done
echo 'docker-v2 localization tests passed'
