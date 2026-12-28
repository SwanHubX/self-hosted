# 旧版 Docker 单实例部署（已停止安装）

[English](./README_EN.md)

`docker/` 中的旧版单实例部署方式已停止维护，不再提供安装脚本或默认部署入口。请勿再使用旧教程安装新实例。

- **全新部署**：从 [`docker-v2/install.sh`](../docker-v2/install.sh) 开始，步骤见 [docker-v2 部署说明](../docker-v2/README.md)。
- **3.7.0 之前版本的已有运行目录**（包含 `.env`、`docker-compose.yaml` 和 `data/`）：迁移会停止旧服务，请先安排维护窗口，再从仓库的 `docker-v2` 目录执行：

  ```bash
  ./migrate.sh /path/to/old-swanlab
  ```

  `migrate.sh` 会备份旧配置、处理 Redis 持久化并切换到 docker-v2。迁移范围、前置条件和回滚边界见 [3.7.0 之前版本迁移说明](../docker-v2/README.md#7-旧版-docker-部署实例迁移)。

本目录保留的旧版文件仅用于识别、迁移和兼容旧安装，不是新的部署入口。
