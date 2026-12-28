#!/bin/bash
# 拉取 docker-v2 镜像，版本与 docker-v2/.env.example 保持一致。
# --list 仅列出镜像，--save 拉取后打包到 ./swanlab_images.tar。

images=(
  "repo.swanlab.cn/public/traefik:3.6"
  "repo.swanlab.cn/public/swanlab-helper/identify:v2.1"
  "repo.swanlab.cn/public/vector:0.61.0-debian"
  "repo.swanlab.cn/self-hosted/postgres:16.1"
  "repo.swanlab.cn/self-hosted/redis-stack:7.4.0-v8"
  "repo.swanlab.cn/self-hosted/clickhouse-server:24.3"
  "repo.swanlab.cn/self-hosted/minio/minio:RELEASE.2025-09-07T16-13-09Z"
  "repo.swanlab.cn/self-hosted/minio/mc:RELEASE.2025-08-13T08-35-41Z"
  "repo.swanlab.cn/self-hosted/swanlab-server:v3.7.0"
  "repo.swanlab.cn/self-hosted/swanlab-auth:v3.7.0"
  "repo.swanlab.cn/self-hosted/swanlab-house:v3.7.0"
  "repo.swanlab.cn/self-hosted/swanlab-cloud:v3.7.0"
  "repo.swanlab.cn/self-hosted/swanlab-next:v3.7.0"
)

SAVE=0
LIST=0
for arg in "$@"; do
  case "$arg" in
    --v2) : ;; # 兼容旧命令
    --save) SAVE=1 ;;
    --list) LIST=1 ;;
    *)
      echo "未知参数: $arg（仅支持 --v2 / --save / --list）" >&2
      exit 1
      ;;
  esac
done

# --list：输出镜像清单
if [ "$LIST" -eq 1 ]; then
  echo "将拉取以下 ${#images[@]} 个镜像:"
  printf '%s\n' "${images[@]}"
  exit 0
fi

# 下载镜像
for image in "${images[@]}"; do
  docker pull "$image" || exit 1
done

# 保存镜像到文件（仅 --save 时）
if [ "$SAVE" -eq 1 ]; then
  echo "正在打包所有镜像到 swanlab_images.tar..."
  docker save -o ./swanlab_images.tar "${images[@]}" || exit 1
  echo "所有镜像已打包至 swanlab_images.tar"
else
  echo "镜像拉取完成（如需离线打包，请追加 --save 参数）"
fi
