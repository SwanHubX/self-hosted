#!/bin/bash
# 部署与存量数据识别（由 lib/common.sh 加载）

# 解析运行目录使用的数据根目录。相对路径始终相对于运行目录。
resolve_deployment_data_root() {
  local run_dir="$1" data_path="${2:-./data}"
  [ -n "$data_path" ] || data_path="./data"
  case "$data_path" in
    /*) printf '%s\n' "${data_path%/}" ;;
    *)  printf '%s/%s\n' "${run_dir%/}" "${data_path#./}" ;;
  esac
}

# 只认真实数据库/对象存储文件，避免把预先创建的空目录当成存量数据。
deployment_data_root_has_data() {
  local root="$1" path
  [ -f "${root}/postgres/data/PG_VERSION" ] && return 0
  for path in redis/dump.rdb redis/appendonly.aof redis/appendonlydir; do
    [ -e "${root}/${path}" ] && return 0
  done
  for path in clickhouse minio; do
    [ -d "${root}/${path}" ] || continue
    [ -n "$(find "${root}/${path}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] && return 0
  done
  return 1
}

compose_is_docker_v2() {
  local compose="$1"
  grep -q 'docker-compose.vector.yaml' "$compose" 2>/dev/null && return 0
  grep -Eq '^  gateway:' "$compose" 2>/dev/null \
    && grep -q 'SwanLab Self-Hosted（docker-v2）' "$compose" 2>/dev/null
}

compose_is_legacy_docker() {
  grep -q 'swanlab-fluentbit' "$1" 2>/dev/null
}

# 自动查找运行目录。优先当前目录及其 swanlab 子目录，再检查脚本目录附近的常见目录。
# 返回第一个包含 .env 和可识别 Compose 文件的绝对路径。
discover_deployment_dir() {
  local wanted="${1:-any}" root candidate state
  local here parent grandparent
  here=$(pwd -P)
  parent=$(cd "$here/.." 2>/dev/null && pwd -P) || parent="$here"
  grandparent=$(cd "$parent/.." 2>/dev/null && pwd -P) || grandparent="$parent"
  local -a roots=("$here" "$parent" "$grandparent")
  for root in "${roots[@]}"; do
    for candidate in "$root" "$root/swanlab"; do
      [ -f "$candidate/.env" ] && [ -f "$candidate/docker-compose.yaml" ] || continue
      state=$(detect_deployment_state "$candidate" "$(env_get DATA_PATH "$candidate/.env")")
      if [ "$wanted" = any ] || [ "$state" = "$wanted" ]; then
        (cd "$candidate" && pwd -P)
        return 0
      fi
    done
  done
  return 1
}

# 输出 fresh | legacy | v2 | data-only | unknown。
# 存在编排文件时绝不回退成 fresh，防止安装脚本覆盖无法识别的存量部署。
detect_deployment_state() {
  local run_dir="${1%/}" data_path="${2:-./data}" compose data_root
  compose="${run_dir}/docker-compose.yaml"
  if [ -e "$compose" ] || [ -L "$compose" ]; then
    [ -f "$compose" ] || { printf '%s\n' unknown; return 0; }
    if compose_is_legacy_docker "$compose"; then
      printf '%s\n' legacy
    elif compose_is_docker_v2 "$compose"; then
      printf '%s\n' v2
    else
      printf '%s\n' unknown
    fi
    return 0
  fi

  data_root=$(resolve_deployment_data_root "$run_dir" "$data_path")
  if deployment_data_root_has_data "$data_root"; then
    printf '%s\n' data-only
  else
    printf '%s\n' fresh
  fi
}
