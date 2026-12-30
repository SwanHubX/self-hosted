#!/bin/bash
# SwanLab Self-Hosted（docker-v2）状态检查脚本
#
# 用法: ./check.sh [运行目录]
# 未传运行目录时，依次检查 docker-v2/swanlab 和 docker/swanlab（存在才检查）。
#
# 只读检查：环境版本、文件完整性、配置校验、项目冲突、Vector 实例、容器状态与磁盘空间
# 退出码: 0 = 通过（允许有警告）；1 = 存在异常；2 = 运行目录不存在
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "${SCRIPT_DIR}/.." && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh" || exit 1

if [ $# -eq 0 ]; then
  CHECK_DIRS=()
  for candidate in "${REPO_ROOT}/docker-v2/swanlab" "${REPO_ROOT}/docker/swanlab"; do
    [ -d "$candidate" ] || continue
    CHECK_DIRS+=("$candidate")
  done
  if [ "${#CHECK_DIRS[@]}" -eq 0 ]; then
    log_err "未找到运行目录，请传入运行目录，或准备 docker-v2/swanlab、docker/swanlab"
    exit 2
  fi
  overall_status=0
  for candidate in "${CHECK_DIRS[@]}"; do
    "${BASH_SOURCE[0]}" "$candidate" || overall_status=1
  done
  exit "$overall_status"
fi

TARGET_DIR="$1"

echo "${bold}===== SwanLab Self-Hosted（docker-v2）状态检查 =====${reset}"
echo "目标目录: ${TARGET_DIR}"

if [ ! -d "$TARGET_DIR" ]; then
  log_err "运行目录不存在: ${TARGET_DIR}"
  exit 2
fi

PASS=0; WARN=0; FAIL=0
pass_() { PASS=$((PASS + 1)); echo "[PASS] $*"; }
warn_() { WARN=$((WARN + 1)); echo "${yellow}[WARN]${reset} $*"; }
fail_() { FAIL=$((FAIL + 1)); echo "${red}[FAIL]${reset} $*"; }

ENV_FILE="${TARGET_DIR}/.env"

# ---------------- 1. 环境 ----------------
echo "${bold}----- 1. 环境 -----${reset}"
if command -v docker >/dev/null 2>&1; then
  if docker info >/dev/null 2>&1; then
    pass_ "Docker 服务运行中"
  else
    fail_ "Docker 服务未运行"
  fi
  ver=$(docker compose version --short 2>/dev/null | sed 's/^v//' | cut -d- -f1)
  if compose_version_ok; then
    pass_ "docker compose ${ver} >= 5.0"
  else
    fail_ "docker compose ${ver:-不可用}，需要 >= 5.0（include 合并同名 service）"
  fi
else
  fail_ "未安装 Docker"
fi

# ---------------- 2. 运行目录 ----------------
echo "${bold}----- 2. 运行目录 -----${reset}"
for f in ".env" "docker-compose.yaml" "docker-compose.vector.yaml" \
  "config/traefik/traefik.yaml" "config/traefik/dynamic/middlewares.yaml" \
  "config/vector/vector.yaml" "config/vector/render.sh" \
  "config/clickhouse/system-logs.xml"; do
  if [ -e "${TARGET_DIR}/${f}" ]; then
    pass_ "${f} 存在"
  else
    fail_ "缺少 ${f}（可运行 upgrade.sh 重新生成配置文件）"
  fi
done

if [ -f "$ENV_FILE" ]; then
  perm=$(stat -c %a "$ENV_FILE" 2>/dev/null || stat -f %Lp "$ENV_FILE" 2>/dev/null)
  if [ "$perm" = "600" ]; then
    pass_ ".env 权限为 600"
  else
    warn_ ".env 权限为 ${perm}（建议设为 600）"
  fi
fi

SOCKET_V=$(env_get DOCKER_SOCKET_PATH "$ENV_FILE")
[ -n "$SOCKET_V" ] || SOCKET_V="/var/run/docker.sock"
if [ -S "$SOCKET_V" ]; then
  pass_ "Docker socket 存在: ${SOCKET_V}"
else
  warn_ "未找到 Docker socket: ${SOCKET_V}（网关可能无法发现容器，请检查 .env 中的 DOCKER_SOCKET_PATH）"
fi

# ---------------- 3. 配置校验 ----------------
echo "${bold}----- 3. 配置校验 -----${reset}"
if [ -f "$ENV_FILE" ]; then
  if validate_env "$ENV_FILE" 2>&1; then
    :
  else
    fail_ "配置校验未通过（详见上方提示）"
  fi
fi

# ---------------- 4. Compose 配置 ----------------
echo "${bold}----- 4. Compose 配置 -----${reset}"
if [ -f "${TARGET_DIR}/docker-compose.yaml" ]; then
  if (cd "$TARGET_DIR" && docker compose config --quiet 2>/dev/null); then
    pass_ "Compose 配置检查通过"
  else
    fail_ "Compose 配置检查失败，可执行 cd ${TARGET_DIR} && docker compose config 查看详情"
  fi
fi

# ---------------- 5. 项目冲突 ----------------
echo "${bold}----- 5. 项目冲突 -----${reset}"
if foreign_project_container "$TARGET_DIR"; then
  fail_ "检测到其他目录存在同名项目（swanlab）的容器: ${FOREIGN_CONTAINER}（目录: ${FOREIGN_WD}）。请先迁移旧部署，或在对应目录执行 docker compose down"
else
  pass_ "无同名项目冲突"
fi

# ---------------- 6. Vector 实例 ----------------
echo "${bold}----- 6. Vector 实例 -----${reset}"
EXPECT_VECTOR=$(vector_replicas "$ENV_FILE")
vector_service_list=$(vector_services "$TARGET_DIR") || vector_service_list=""
if [ -z "$vector_service_list" ]; then
  fail_ "未找到 Vector 服务配置，请执行 ./configure.sh ${TARGET_DIR} 重新生成"
else
  vector_service_n=$(printf '%s\n' "$vector_service_list" | awk 'NF {n++} END {print n+0}')
  if [ "$vector_service_n" -ne "$EXPECT_VECTOR" ]; then
    fail_ "配置文件中有 ${vector_service_n} 个 Vector 服务，与 .env 中的 VECTOR_REPLICAS=${EXPECT_VECTOR} 不一致（可执行 ./configure.sh ${TARGET_DIR} --vector ${EXPECT_VECTOR} 修复）"
  fi
  VECTOR_SOURCES=()
  for vector_service in $vector_service_list; do
    if ! vector_n=$(vector_replica_count "$TARGET_DIR" "$vector_service"); then
      fail_ "无法查询 ${vector_service} 状态，请检查当前部署配置"
      continue
    fi
    if [ "$vector_n" -eq 0 ]; then
      warn_ "未发现 ${vector_service} 容器"
    elif [ "$vector_n" -ne 1 ]; then
      fail_ "${vector_service} 存在 ${vector_n} 个容器；每个实例须独立部署，请勿使用 --scale"
    else
      vector_id=$(cd "$TARGET_DIR" && docker compose ps -aq "$vector_service")
      vector_source=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/lib/vector"}}{{.Source}}{{end}}{{end}}' "$vector_id")
      if [ -z "$vector_source" ]; then
        fail_ "${vector_service} 未挂载 /var/lib/vector"
      else
        pass_ "${vector_service} 缓冲目录正常: ${vector_source}"
        VECTOR_SOURCES+=("$vector_source")
      fi
    fi
  done
  vector_mount_conflict=0
  for ((i = 0; i < ${#VECTOR_SOURCES[@]}; i++)); do
    for ((j = i + 1; j < ${#VECTOR_SOURCES[@]}; j++)); do
      if [ "${VECTOR_SOURCES[i]}" = "${VECTOR_SOURCES[j]}" ] || [ "${VECTOR_SOURCES[i]}" -ef "${VECTOR_SOURCES[j]}" ]; then
        fail_ "多个 Vector 实例挂载了同一缓冲目录（${VECTOR_SOURCES[i]}），请停止服务并修正挂载配置"
        vector_mount_conflict=1
      fi
    done
  done
  if [ "$vector_mount_conflict" -eq 0 ] && [ "${#VECTOR_SOURCES[@]}" -ge 2 ] && [ "${#VECTOR_SOURCES[@]}" -eq "$vector_service_n" ]; then
    pass_ "各 Vector 实例缓冲目录相互独立"
  fi
fi

# ---------------- 7. 容器状态 ----------------
echo "${bold}----- 7. 容器状态 -----${reset}"
ids=$( (cd "$TARGET_DIR" && docker compose ps -aq 2>/dev/null) )
if [ -z "$ids" ]; then
  warn_ "未发现运行中的容器（服务可能未启动）"
else
  for id in $ids; do
    name=$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')
    svc=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id" 2>/dev/null)
    # 一次性初始化任务，不参与健康状态判定
    case "$svc" in gateway-plugins|minio-init|server-migrate|vector-route-ready) continue ;; esac
    state=$(docker inspect --format '{{.State.Status}}' "$id" 2>/dev/null)
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null)
    case "$state":$health in
      running:healthy)   pass_ "${name}: 正常" ;;
      running:starting)  warn_ "${name}: 启动中" ;;
      running:unhealthy) fail_ "${name}: 异常（可执行 docker logs ${name} 查看日志）" ;;
      running:none)      warn_ "${name}: 运行中（无健康检查）" ;;
      exited:*)          warn_ "${name}: 已退出（可执行 docker logs ${name} 查看日志）" ;;
      created:*)         warn_ "${name}: 已创建未启动" ;;
      *)                 warn_ "${name}: 状态 ${state:-未知}（健康状态: ${health:-未知}）" ;;
    esac
  done
fi

# ---------------- 8. 磁盘空间 ----------------
echo "${bold}----- 8. 磁盘 -----${reset}"
DATA_PATH_V=$(env_get DATA_PATH "$ENV_FILE")
[ -z "$DATA_PATH_V" ] && DATA_PATH_V="./data"
case "$DATA_PATH_V" in
  /*) CHECK_PATH="$DATA_PATH_V" ;;
  *)  CHECK_PATH="${TARGET_DIR}/${DATA_PATH_V}" ;;
esac
p="$CHECK_PATH"
while [ ! -d "$p" ] && [ "$p" != "/" ]; do p=$(dirname "$p"); done
avail_kb=$(df -kP "$p" 2>/dev/null | awk 'NR==2{print $4}')
if [ -n "$avail_kb" ]; then
  avail_gib=$((avail_kb / 1024 / 1024))
  vector_disk_recommended_gib=$(vector_disk_recommended "$EXPECT_VECTOR" "$ENV_FILE")
  if [ "$avail_gib" -ge "$vector_disk_recommended_gib" ]; then
    pass_ "磁盘剩余 ${avail_gib}GiB（满足 ${EXPECT_VECTOR} 个 Vector 实例建议余量 ${vector_disk_recommended_gib}GiB）"
  elif [ "$avail_gib" -ge "$VECTOR_DISK_MIN_FREE_GIB" ]; then
    warn_ "磁盘剩余 ${avail_gib}GiB（低于建议余量 ${vector_disk_recommended_gib}GiB）"
  else
    fail_ "磁盘剩余 ${avail_gib}GiB（低于最低要求 ${VECTOR_DISK_MIN_FREE_GIB}GiB）"
  fi
else
  warn_ "无法检测 ${p} 的磁盘剩余空间"
fi

# ---------------- 汇总 ----------------
echo
echo "${bold}----- 汇总 -----${reset}"
echo "  ${PASS} PASS / ${WARN} WARN / ${FAIL} FAIL"
if [ "$FAIL" -gt 0 ]; then
  log_err "检查发现 ${FAIL} 项异常，请先处理"
  exit 1
fi
log_ok "检查完成，无异常项"
exit 0
