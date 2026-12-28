#!/bin/bash
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT_DIR="${REPO_ROOT}/docker-v2"
RUN_DIR=$(mktemp -d)
ISOLATED_ROOT=$(mktemp -d)
ISOLATED_SCRIPT_DIR="$ISOLATED_ROOT/docker-v2"
cp -R "$SCRIPT_DIR/." "$ISOLATED_SCRIPT_DIR"
trap 'rm -rf "$RUN_DIR" "$ISOLATED_ROOT"' EXIT

cat > "$RUN_DIR/.env" <<'ENV'
COMPOSE_PROFILES=postgres,redis,clickhouse
VECTOR_REPLICAS=2
SS_STORAGE_TYPE=local
ENV
cat > "$RUN_DIR/docker-compose.yaml" <<'COMPOSE'
# SwanLab Self-Hosted（docker-v2）
services:
  gateway:
    image: example
  vector:
    image: timberio/vector
COMPOSE

status_output=$("$SCRIPT_DIR/configure.sh" "$RUN_DIR" --status)
grep -q 'Vector 实例: 2 个' <<<"$status_output"
grep -q '只读模式，未做变更' <<<"$status_output"

# When the path is omitted, the unique repository-default deployment is selected.
ln -s "$RUN_DIR" "$ISOLATED_SCRIPT_DIR/swanlab"
auto_output=$("$ISOLATED_SCRIPT_DIR/configure.sh" --status)
grep -q '已找到运行目录:' <<<"$auto_output"
grep -q 'Vector 实例: 2 个' <<<"$auto_output"

echo 'configure tests passed'
