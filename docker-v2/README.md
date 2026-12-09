<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../readme_files/swanlab-logo-single-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="../readme_files/swanlab-logo-single.svg">
  <img alt="SwanLab" src="../readme_files/swanlab-logo-single.svg" width="70" height="70">
</picture>

<h1>SwanLab Self-Hosted</h1>

中文 / [English](./README_EN.md)

</div>

`docker-v2` 是新版的 Docker Compose 私有化部署方案。相比[旧版 docker 单实例方案](../docker/README.md) ，支持**业务服务多副本**、**Vector 高性能指标缓冲管道**以及**数据库/对象存储按需外接配置**。

## 目录

- [1. 环境要求](#1-环境要求)
- [2. 快速部署](#2-快速部署)
- [3. 离线环境部署](#3-离线环境部署)
- [4. 环境变量配置](#4-环境变量配置)
- [5. 日常运维与扩缩容](#5-日常运维与扩缩容)
- [6. 升级与回滚](#6-升级与回滚)
- [7. 旧版 Docker 部署实例迁移](#7-旧版-docker-部署实例迁移)

---

## 1. 环境要求

| 项目               | 要求             | 说明                                                                                                                              |
| :----------------- | :--------------- | :-------------------------------------------------------------------------------------------------------------------------------- |
| **Docker Engine**  | `>= 20.10`       | 可通过 [`../scripts/install-docker.sh`](../scripts/install-docker.sh) 安装                                                        |
| **Docker Compose** | **`>= v5.0`**    | 必需；`include` 合并同名 service 需 Compose 5.0+，低版本会报 `conflicts with imported resource`；可通过系统包管理器或 [`../scripts/install-docker-compose.sh`](../scripts/install-docker-compose.sh) 升级 |
| **配置要求**       | **`≥ 4 核 8GB`** | 最低建议配置；高负载或大量并发实验时建议提高 CPU 与内存                                                                           |
| **磁盘可用空间**   | **`>= 50 GiB`**  | 数据分区；默认 1 个 Vector 实例需 40 GiB 缓冲（4 × 10 GiB），每增加 1 个实例多 40 GiB；缓冲大小可用 `VECTOR_BUFFER_MAX_SIZE` 调整 |
| **网络端口**       | 默认 `8000`      | Web 网关入口，可通过 `-p` 自定义                                                                                                  |

---

## 2. 快速部署

> **⚠️ 注意**：`docker-v2/` 是模板目录，请勿直接在此执行 `docker compose up -d`。请通过 `install.sh` 生成运行目录（默认 `./swanlab`）。

### 2.1 执行安装

```bash
git clone https://github.com/SwanHubX/self-hosted.git

cd self-hosted/docker-v2

# 交互式安装（推荐：按提示配置目录、端口及是否外接数据库服务）
./install.sh
```

**参数说明：**

| 参数                    | 默认值      | 说明                                                                                     |
| :---------------------- | :---------- | :--------------------------------------------------------------------------------------- |
| `[运行目录]`            | `./swanlab` | 第一个位置参数，存放生成的 `.env`、`docker-compose.yaml` 与 `docker-compose.vector.yaml` |
| `-d <路径>`             | `./data`    | 数据持久化目录（相对运行目录或绝对路径）                                                 |
| `-p <端口>`             | `8000`      | 网关暴露端口                                                                             |
| `-s`                    | 关闭        | 跳过交互，数据服务全部本机部署                                                           |
| `-e, --env-file <文件>` | 自动识别    | 指定配置用的 `.env` 文件；不指定时有 `docker-v2/.env` 就用它，否则用 `.env.example`      |
| `-o, --offline`         | 关闭        | 离线模式：跳过 `pull`，仅校验本地镜像                                                    |

### 2.2 验证与访问

- **浏览器访问**：`http://<服务器IP>:<端口>`（默认 `http://localhost:8000`）
- **健康巡检**：
  ```bash
  ./check.sh ./swanlab
  ```

**运行目录结构（`swanlab/`）：**

```text
swanlab/
├── .env                          # 环境配置与密钥（权限 600）
├── docker-compose.yaml           # 主编排文件（升级自动覆盖，请勿直接修改）
├── docker-compose.vector.yaml    # Vector 实例（由 VECTOR_REPLICAS 渲染，请勿直接修改）
├── docker-compose.override.yaml  # [可选] 自定义覆盖配置（升级与回滚自动保留）
├── config/                       # Traefik 与 Vector 配置
├── backups/                      # 升级、迁移与配置变更备份
└── data/                         # postgres / redis / clickhouse / minio / vector-1..vector-N
```

### 2.3 安装前修改默认配置

如果想在安装前调整端口、数据目录、副本数、Vector 缓冲上限或外接数据库等配置，可以先复制模板为 `.env`，改完再执行 `install.sh`：

```bash
cp .env.example .env      # 与 install.sh 同目录
vi .env                   # 按需修改，例如调低 Vector 缓冲：VECTOR_BUFFER_MAX_SIZE=2147483648
./install.sh              # 自动读取 .env（跳过交互），完成后将其移入运行目录
```

- 没有 `.env` 时，按 `.env.example` 默认值交互安装；有 `docker-v2/.env`（或用 `-e <文件>` 指定）时，直接按文件配置安装。
- 安装完成后，`docker-v2/.env` 会被移动到运行目录（默认 `./swanlab/.env`），只保留这一份；之后改配置直接改运行目录的 `.env` 即可（用 `-e` 指定的其他路径文件不会被删除）。
- 只需修改关心的项，缺少的配置会自动从 `.env.example` 补齐；命令行传入的 `-d` / `-p` 优先于 `.env`。
- 留空的本机密码会自动生成，`DOCKER_SOCKET_PATH` 留空时自动探测；填了外接数据库或 S3 连接后，会自动关闭对应的本机容器。

---

## 3. 离线环境部署

1. **在联网环境下拉取并打包镜像**：

```bash
cd self-hosted/scripts
./pull-images.sh --v2 --save   # 生成 swanlab_images.tar
```

2. **传输到目标机器**：上传 `self-hosted` 仓库与 `swanlab_images.tar` 到目标机器
3. **加载镜像并安装**： 确保目标机器已安装 Docker，并加载离线镜像:

```bash
docker load -i swanlab_images.tar
cd self-hosted/docker-v2
./install.sh
```

---

## 4. 环境变量配置

### 4.1 常用环境变量

配置位于运行目录的 `.env` 中，修改后执行 `docker compose up -d` 生效；也可以在安装前先改好再安装（见 [2.3 安装前修改默认配置](#23-安装前修改默认配置)）。
例外：`VECTOR_REPLICAS` 需要先渲染 Vector 服务文件，请按 [5. 日常运维与扩缩容](#5-日常运维与扩缩容) 操作。

| 变量名                   | 默认值        | 说明                                                                           |
| :----------------------- | :------------ | :----------------------------------------------------------------------------- |
| `SWANLAB_VERSION`        | `3.7.0`       | 业务镜像版本号（随每次发版同步）                                               |
| `EXPOSE_PORT`            | `8000`        | 网关暴露端口                                                                   |
| `DATA_PATH`              | `./data`      | 数据目录路径                                                                   |
| `PUBLIC_HOST`            | 空            | 对外访问域名（如 `https://swanlab.example.com`）                               |
| `SERVER_REPLICAS` 等     | <number>      | SwanLab 业务服务副本数                                                         |
| `VECTOR_REPLICAS`        | `1`           | Vector 实例数（每个实例独占缓冲目录，改后需用 `configure.sh` 重新渲染）        |
| `VECTOR_BUFFER_MAX_SIZE` | `10737418240` | 单个 ClickHouse sink 的磁盘缓冲上限（字节，默认 10 GiB；每个实例有 4 个 sink） |
| `DOCKER_SOCKET_PATH`     | 自动探测      | Docker Socket 路径（自动适配标准 Docker / Rootless / OrbStack）                |

### 4.2 外接数据库服务（PostgreSQL / Redis / ClickHouse / S3）

SwanLab 依赖的基础设施服务支持本机容器或外接实例的任意组合：

- **安装时配置**：运行 `./install.sh` 按交互提示逐项配置。
- **安装后切换**：使用 `./configure.sh <运行目录>`（`--status` 可只读查看当前形态）。

```bash
./configure.sh ./swanlab --status   # 查看当前部署形态
./configure.sh ./swanlab            # 交互式切换（自动备份 .env 并按需重建受影响容器）
./configure.sh ./swanlab --vector 2 # 只调整 Vector 实例数
```

**交互约定：**

- 每项先选 `1=本机容器` / `2=外部实例`，直接回车保持当前形态，可只切换其中几项
- 提示中的 `[值]` 是 `.env` 中的当前值，回车即保持；Vector 实例数直接输入数字（≥ 1）
- 外接 S3 会依次询问 endpoint、公开/私有桶名、AccessKey/SecretKey、region、公开访问域名、SSL、端口和 path-style（MinIO 兼容存储需要选 `y`）
- 切换只改写 `.env` 并重建受影响容器；已切到外部的本机数据容器会被停止并删除（数据目录保留，可随时切换回本地）
- `COMPOSE_PROFILES` 由脚本自动维护，无需手工增删

**外接时需要填写的变量：**

| 服务       | 变量                                                                                                                                            |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| PostgreSQL | `DATABASE_URL`；`DATABASE_URL_REPLICA`（只读副本，可选）                                                                                        |
| Redis      | `REDIS_URL`                                                                                                                                     |
| ClickHouse | `CLICKHOUSE_HOST`、`CLICKHOUSE_HTTP_PORT`、`CLICKHOUSE_TCP_PORT`、`CLICKHOUSE_DATABASE`、`CLICKHOUSE_USER`、密码                                |
| S3         | `SS_STORAGE_TYPE=remote`；`S3_PUBLIC_*` / `S3_PRIVATE_*`（ENDPOINT、REGION、BUCKET、DOMAIN、ACCESS_KEY、SECRET_KEY、PORT、USE_SSL、PATH_STYLE） |

> 📌 **注意**：`configure.sh` 只调整数据层连接与 Vector 实例数，**不迁移数据**。切往外接前请预先准备外部库表与 S3 存储桶（桶名可自定义，需提前创建）。

---

## 5. 日常运维与扩缩容

- **状态巡检**：`./check.sh ./swanlab`（退出码 `0`=正常，`1`=有故障，`2`=目录不存在）
- **查看日志**：`cd ./swanlab && docker compose logs -f <service>`
- **业务副本扩缩容**：修改 `.env` 中的 `SERVER_REPLICAS` / `AUTH_REPLICAS` / `HOUSE_REPLICAS` / `NEXT_REPLICAS` 后执行 `docker compose up -d`
- **Vector 实例扩缩容**：每个实例独占一个缓冲目录，**禁止使用 `--scale`**。实例数由 `.env` 的 `VECTOR_REPLICAS` 决定，
  但容器定义需要先渲染到 `docker-compose.vector.yaml`，因此请通过 `configure.sh` 调整（不要只改 `.env`）：

  ```bash
  ./configure.sh ./swanlab --vector 2   # 扩到 2 个实例
  ./configure.sh ./swanlab              # 交互式，可同时改数据层与实例数
  ./configure.sh ./swanlab --status     # 查看当前实例数
  ```

  - 扩容：新实例带独立缓冲目录启动，网关自动纳入负载均衡
  - 缩容：脚本会先暂停 House、等待 Vector 把缓冲的指标发送完，再删除多余实例的容器，`data/vector-N` 目录保留，不会丢指标
  - 默认每个实例约占 40 GiB 缓冲（4 × 10 GiB），可用 `VECTOR_BUFFER_MAX_SIZE` 调整单 sink 上限；扩容前请确认磁盘空间充足（`install.sh` / `check.sh` / `upgrade.sh` 会按当前配置检查）

---

## 6. 升级与回滚

升级会短暂中断服务，请在维护窗口执行，并提前通知使用中的用户。

```bash
# 1. 升级前只读体检
./upgrade.sh ./swanlab --check

# 2. 执行升级（备份配置、等待 Vector 把缓冲的指标发送完、执行数据库迁移；VECTOR_REPLICAS 沿用升级前的值）
./upgrade.sh ./swanlab
./upgrade.sh ./swanlab -o              # 离线模式
./upgrade.sh ./swanlab --version 3.7.0 # 指定目标版本

# 3. 手动回滚（恢复配置与镜像版本，不改动数据库）
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<时间戳>/
```

> 升级失败时不会自动回滚：脚本会保留配置备份并退出，是否回滚由你决定。
>
> 回滚只恢复配置与镜像版本，不改动数据库。数据库结构保持前向兼容，回滚后的旧版本仍可正常运行。

---

## 7. 旧版 Docker 部署实例迁移

将旧版 `docker/`（`fluent-bit` 架构）平滑迁移至 `docker-v2`。

- **前提**：旧版容器实例运行状态健康；如需外接，请**先执行 `migrate.sh` 原地迁移，再执行 `configure.sh` 切换外接数据库配置**。
- **参数**：传入旧版实例安装生成的**运行目录**（一般是 `swanlab`，目录下包含 `.env`、`docker-compose.yaml`、`data/`），而非仓库中的 `docker/` 模板目录。
- **迁移边界**：仅支持「旧版全本机部署 → docker-v2 全本机部署」；数据层在旧版就是外接形态时不支持自动迁移，迁移完成后可再用 `configure.sh` 切换外接。
- **Redis 持久化转换**：脚本会在旧实例在线时执行 `CONFIG GET appendonly`；若为 RDB-only，会在停机前在线启用 AOF 并等待初始 rewrite 完成。停止 House/server 后再执行 `SAVE`，新栈启动后检查 Redis DB0 键数，防止以空库启动。初始 rewrite 可能增加磁盘 I/O 与内存占用，请在维护窗口执行并预留资源。
- **回滚边界**：迁移快照只包含配置文件，不包含 PostgreSQL、ClickHouse、MinIO、Redis 数据快照；恢复旧 compose/.env 不会自动还原数据库结构或数据。

```bash
./migrate.sh <path_to_swanlab>                            # 原地迁移（数据库相关文件原地保留）
./migrate.sh <path_to_swanlab>  --to <new_swanlab_path>   # 跨目录迁移（自动拷贝数据，旧目录保留）
```

确认稳定运行后，可清理旧版遗留数据卷：

```bash
docker volume rm swanlab-house fluent-bit
```
