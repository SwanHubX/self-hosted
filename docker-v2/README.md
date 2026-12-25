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

首次部署从第 2 节开始；已部署实例的日常调整、版本升级和旧版迁移分别见第 5、6、7 节。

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
| **磁盘可用空间**   | **建议 `>= 50 GiB`** | `DATA_PATH` 所在分区；默认 1 个 Vector 实例建议预留 40 GiB 缓冲（4 × 10 GiB）和 10 GiB 运行余量；实例数或 `VECTOR_BUFFER_MAX_SIZE` 改变后按相同公式重新计算 |
| **网络端口**       | 默认 `8000`      | Web 网关入口，可通过 `-p` 自定义                                                                                                  |

磁盘空间不足时，首次交互安装会让你确认是否继续，`-s` 会警告后继续；`check.sh` 会报告不足，`upgrade.sh` 只给出警告。脚本不会仅因空间低于建议值就始终阻止部署或扩容，执行前请确认目标分区的实际余量。

---

## 2. 快速部署

> **⚠️ 注意**：`docker-v2/` 是模板目录，请勿直接在此执行 `docker compose up -d`。请通过 `install.sh` 生成运行目录（默认 `./swanlab`）。

### 2.1 执行安装

```bash
git clone https://github.com/SwanHubX/self-hosted.git

cd self-hosted/docker-v2

# 交互式安装（推荐：按提示设置版本、端口、数据目录、域名和 Vector 缓冲）
./install.sh
```

**参数说明：**

| 参数                    | 默认值      | 说明                                                                                     |
| :---------------------- | :---------- | :--------------------------------------------------------------------------------------- |
| `[运行目录]`            | `./swanlab` | 第一个位置参数，存放生成的 `.env`、`docker-compose.yaml` 与 `docker-compose.vector.yaml` |
| `-d <路径>`             | `./data`    | 数据持久化目录（相对运行目录或绝对路径）                                                 |
| `-p <端口>`             | `8000`      | 网关暴露端口                                                                             |
| `-s`                    | 关闭        | 跳过交互和已有配置的确认；数据服务按 `.env` 中的连接变量决定，没有 `.env` 时全部本机部署 |
| `-e, --env-file <文件>` | 自动识别    | 指定本次安装读取的 `.env`；原文件保留，最终配置写入运行目录。未指定时依次查找 `docker-v2/.env`、运行目录中已有的 `.env` 和 `.env.example` |
| `-o, --offline`         | 关闭        | 离线模式：跳过 `pull`，仅校验本地镜像                                                    |

非交互终端（例如 CI 或管道）会自动跳过提问和确认。需要明确指定配置时请使用 `-e`；如果只是跳过交互且信任当前 `.env`，可使用 `-s`。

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
├── backups/                      # 升级、迁移与配置变更的配置备份（不含数据库或对象存储快照）
└── data/                         # postgres / redis / clickhouse / minio / vector-1..vector-N
```

### 2.3 安装时选择参数与外接服务

没有现成 `.env` 时，`install.sh` 会依次询问 `SWANLAB_VERSION`、`EXPOSE_PORT`、`DATA_PATH`、`PUBLIC_HOST` 和 `VECTOR_BUFFER_MAX_SIZE`，直接回车保留当前值；随后询问是否外接数据库或对象存储：

```bash
./install.sh
```

- **选择不外接**：脚本继续校验配置、检查磁盘、拉取镜像并启动服务，不会再请求一次整体确认。
- **选择需要外接**：脚本把五项基础参数写入 `docker-v2/.env` 后退出，这一次不会拉取镜像或启动服务。按 [4.2 外接数据库服务](#42-外接数据库服务postgresql--redis--clickhouse--s3) 填好连接变量，再运行 `./install.sh`。
- **已有 `.env` 时重跑**：交互安装会先校验配置。校验通过后，脚本显示五项基础参数和外接配置并要求确认；连接串中的认证信息和独立密码会隐藏。校验失败则列出问题并在拉取镜像前退出；确认时输入 `n` 也会停止，修改 `.env` 后可再次运行。
- **最终保留哪份配置**：安装成功且所有服务就绪后，自动识别的 `docker-v2/.env` 会从原位置删除，只保留运行目录中的 `.env`（默认 `./swanlab/.env`）。用 `-e` 指定的输入文件始终保留，最终生效的是写入运行目录的副本。
- **校验覆盖什么**：脚本检查必填项、端口、数据库连接串、访问地址、S3 桶名与布尔值等，并自动重算 `COMPOSE_PROFILES` 和 `SS_STORAGE_TYPE`。它不会测试外部服务是否可达、凭据是否有效或桶是否已创建。`VECTOR_BUFFER_MAX_SIZE` 不得小于 `268435488` 字节（256 MiB + 32 字节，Vector 0.61 的磁盘缓冲下限）。
- **省略配置项**：缺少的键会从 `.env.example` 补齐，命令行传入的 `-d` / `-p` 优先于 `.env`。留空的本机密码会自动生成；`DOCKER_SOCKET_PATH` 留空或路径无效时自动探测。
- **无人值守安装**：`-s` 会跳过提问和已有配置的确认，直接按 `.env` 安装；没有 `.env` 时使用模板中的本机配置。确认命令、路径和配置后再使用。

---

## 3. 离线环境部署

1. **在联网环境下拉取并打包镜像**：

```bash
cd self-hosted/scripts
./pull-images.sh --v2 --save   # 生成 swanlab_images.tar
```

2. **传输到目标机器**：上传 `self-hosted` 仓库与 `swanlab_images.tar` 到目标机器
3. **加载镜像并安装**：确保目标机器已安装 Docker 和 Docker Compose ≥ v5.0。镜像版本需与安装时使用的 `SWANLAB_VERSION` 一致，然后加载离线镜像并添加 `-o`：

```bash
docker load -i swanlab_images.tar
cd self-hosted/docker-v2
./install.sh -o
```

如果安装时改用其他 `SWANLAB_VERSION`，联网机器上的 `pull-images.sh --v2` 当前打包的固定版本可能不包含该版本镜像；请使用对应版本的镜像包。

---

## 4. 环境变量配置

### 4.1 常用环境变量

配置位于运行目录的 `.env` 中。修改端口、业务副本数等普通配置后，进入运行目录执行 `docker compose up -d` 使配置生效。安装阶段如何选择这些值见 [2.3 安装时选择参数与外接服务](#23-安装时选择参数与外接服务)。

数据源切换和 `VECTOR_REPLICAS` 不能只改 `.env`：前者还需要维护 Compose profile 和清理旧服务，后者需要重新渲染 Vector 编排文件。请分别使用 [4.2 的 `configure.sh`](#42-外接数据库服务postgresql--redis--clickhouse--s3) 和 [5. 的 Vector 扩缩容命令](#5-日常运维与扩缩容)。

| 变量名                   | 默认值        | 说明                                                                           |
| :----------------------- | :------------ | :----------------------------------------------------------------------------- |
| `SWANLAB_VERSION`        | `3.7.0`       | 业务镜像版本号（随每次发版同步）                                               |
| `EXPOSE_PORT`            | `8000`        | 网关暴露端口                                                                   |
| `DATA_PATH`              | `./data`      | 数据目录路径                                                                   |
| `PUBLIC_HOST`            | 空            | 对外访问地址，必须带 `http://` 或 `https://`（如 `https://swanlab.example.com`） |
| `SERVER_REPLICAS` 等     | `1`           | 各 SwanLab 业务服务副本数；需单独设置 `SERVER_REPLICAS`、`AUTH_REPLICAS`、`HOUSE_REPLICAS`、`NEXT_REPLICAS`、`CLOUD_REPLICAS` |
| `VECTOR_REPLICAS`        | `1`           | Vector 实例数（每个实例独占缓冲目录，改后需用 `configure.sh` 重新渲染）        |
| `VECTOR_BUFFER_MAX_SIZE` | `10737418240` | 单个 ClickHouse sink 的磁盘缓冲上限（字节，最小 `268435488`；默认 10 GiB）。每个实例有 4 个 sink，因此默认共预留约 40 GiB |
| `DOCKER_SOCKET_PATH`     | 自动探测      | Docker Socket 路径（自动适配标准 Docker / Rootless / OrbStack）                |

### 4.2 外接数据库服务（PostgreSQL / Redis / ClickHouse / S3）

SwanLab 依赖的 PostgreSQL、Redis、ClickHouse 和 S3 可以分别使用本机容器或外部实例，也可以混用。

**安装时配置：** 运行 `./install.sh`，在“是否需要外接”处回答 `y`。脚本会生成 `docker-v2/.env` 并退出。只需填写下表对应的连接变量；安装脚本会根据已填写的连接识别本机或外接形态，并重算 `COMPOSE_PROFILES` 和 `SS_STORAGE_TYPE`，无需手工调整这两个值。保存后重新运行 `./install.sh`，脚本会先校验，再列出配置供确认。

| 服务       | 需要填写的内容                                                                                                                                                                                               |
| ---------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| PostgreSQL | `DATABASE_URL`；`DATABASE_URL_REPLICA` 可不填，若填写必须是有效的只读副本连接串                                                                                                                              |
| Redis      | `REDIS_URL`                                                                                                                                                                                                  |
| ClickHouse | `CLICKHOUSE_HOST`（只填主机名或 IP，不含协议、端口或路径）、`CLICKHOUSE_USER`、`CLICKHOUSE_PASSWORD`；按实际服务修改 `CLICKHOUSE_HTTP_PORT`、`CLICKHOUSE_TCP_PORT`、`CLICKHOUSE_DATABASE`（模板默认 `8123`、`9000`、`app`） |
| S3         | `S3_PUBLIC_ENDPOINT`、`S3_PRIVATE_ENDPOINT`（只填主机名或 IP，不含协议、端口或路径）、`S3_PUBLIC_REGION`、`S3_PRIVATE_REGION`、`S3_PUBLIC_DOMAIN`（带 `http://` 或 `https://` 的访问地址）、`S3_ACCESS_KEY`、`S3_SECRET_KEY`；按实际服务设置 `S3_PUBLIC_PORT` / `S3_PRIVATE_PORT`、`S3_PUBLIC_USE_SSL` / `S3_PRIVATE_USE_SSL`、`S3_PUBLIC_PATH_STYLE` / `S3_PRIVATE_PATH_STYLE` 和两个桶名。模板默认使用端口 `9000`、不启用 SSL、启用 path-style，桶名为 `swanlab-public` / `swanlab-private` |

部署前请确认容器能够访问这些地址、账号可登录；外部数据库的账号和权限应已准备好，公开桶（公共读）与私有桶需提前创建。配置校验只检查格式和必填关系，不会连接外部服务，也不检查凭据或桶是否存在；连接不可用通常会在启动阶段表现为健康检查失败。

**安装后切换：** 使用 `configure.sh` 查看或修改数据源。变更前会备份运行目录的 `.env`；如果选择立即生效，脚本会重建受影响的服务，并在切往外接后删除不再使用的本机数据容器。

```bash
./configure.sh ./swanlab --status   # 查看当前部署形态
./configure.sh ./swanlab            # 交互式切换（自动备份 .env 并按需重建受影响容器）
./configure.sh ./swanlab --vector 2 # 只调整 Vector 实例数
```

**交互约定：**

- `configure.sh` 会逐项询问 PostgreSQL、Redis、ClickHouse 和 S3 要切换到 `1=本机容器` 还是 `2=外部实例`，直接回车保持当前形态。Vector 实例数先单独询问，输入 ≥ `1` 的整数。
- 提示中带 `[]` 的值是当前值，直接回车保持。需要切换连接时仍要输入新的连接信息或密钥，脚本不会显示已有密钥供回车复用。
- 外接 S3 会依次询问公开桶 Endpoint、私有桶 Endpoint（直接回车与公开桶相同）、两个桶名、AccessKey、SecretKey、Region、公开桶访问域名、是否启用 SSL、端口和 path-style。MinIO 兼容存储通常需要启用 path-style。
- 确认立即生效时，脚本运行 `docker compose up -d`，再停止并删除已切到外部的本机数据容器；宿主机数据目录会保留。选择不立即生效时，新配置和 `.env` 已经写入，但容器不会自动重建或清理。
- **切换不会搬运数据。** 切到外部实例后，服务读取外部数据源中的数据，原本机数据仍在原目录但不会自动导入。切回本机时会重新使用保留下来的本机数据；外部服务中新增的数据不会随连接切换复制回来。外部数据库和 S3 桶请在切换前准备好。

> 📌 **注意**：`COMPOSE_PROFILES` 表示本机启用的数据服务。初次安装使用 `install.sh`、运行中变更使用 `configure.sh` 时，脚本会自动维护它；不要把它当作连接开关手工修改。

---

## 5. 日常运维与扩缩容

- **状态巡检**：`./check.sh ./swanlab`（退出码 `0`=没有 FAIL，可同时有 WARN；`1`=存在 FAIL；`2`=运行目录不存在）
- **查看日志**：`cd ./swanlab && docker compose logs -f <service>`
- **业务副本扩缩容**：修改 `.env` 中的 `SERVER_REPLICAS` / `AUTH_REPLICAS` / `HOUSE_REPLICAS` / `NEXT_REPLICAS` / `CLOUD_REPLICAS`，然后在该运行目录执行 `docker compose up -d`
- **Vector 实例扩缩容**：每个实例独占一个缓冲目录，**禁止使用 `--scale`**。实例数由 `.env` 的 `VECTOR_REPLICAS` 决定，
  但容器定义需要先渲染到 `docker-compose.vector.yaml`，因此请通过 `configure.sh` 调整（不要只改 `.env`）：

  ```bash
  ./configure.sh ./swanlab --vector 2   # 扩到 2 个实例
  ./configure.sh ./swanlab              # 交互式，可同时改数据层与实例数
  ./configure.sh ./swanlab --status     # 查看当前实例数
  ```

  - 扩容：新实例带独立缓冲目录启动，网关自动纳入负载均衡
  - 缩容：脚本先暂停 House，并检查所有 Vector 实例的 4 个 ClickHouse 写入通道是否还有积压；只有确认发送完成后，才重新渲染配置并删除多余实例。无法读取指标或 ClickHouse 不可达时，本次应用会中止并尝试恢复 House。此时脚本已把新的 `VECTOR_REPLICAS` 写入 `.env`，但容器和 Vector 编排仍未改变。若只恢复原状，把 `.env` 中的值改回原值即可；若要重试缩容，先改回原值，再运行 `configure.sh --vector <目标值>`，让脚本重新检测到数量变化。保留的 `data/vector-N` 目录不会自动删除
  - 每个实例的缓冲空间按“单 sink 上限 × 4”估算。默认上限为 10 GiB，所以每个实例约占 40 GiB，另外建议留 10 GiB 运行余量；扩容前请用 `df -h` 确认数据分区余量。脚本会估算空间，但 `configure.sh` 不会在余量低于建议值时阻止扩容

---

## 6. 升级与回滚

升级会短暂中断服务，请在维护窗口执行，并提前通知使用中的用户。

升级脚本和 Compose 模板来自当前 `self-hosted` 工作副本。请先把仓库更新到目标版本，再运行脚本；`--version` 只指定目标镜像版本，仍会使用当前工作副本中的模板和配置。

```bash
# 1. 升级前只读体检
./upgrade.sh ./swanlab --check

# 2. 执行升级（备份配置、等待 Vector 把缓冲的指标发送完、执行数据库迁移；VECTOR_REPLICAS 沿用升级前的值）
./upgrade.sh ./swanlab
./upgrade.sh ./swanlab -o              # 离线模式：需先加载与目标版本一致的镜像
./upgrade.sh ./swanlab --version 3.7.0 # 指定目标镜像版本（模板仍来自当前仓库）

# 3. 手动回滚（恢复配置与镜像版本，不还原数据库）
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<时间戳>/
```

> 升级失败时不会自动回滚。若失败发生在停止服务之后，服务可能仍处于部分停止状态；按脚本输出的提示检查日志，再决定修复后继续还是回滚。
>
> **回滚不等于恢复整个应用。** `pre-upgrade-*` 只备份 Compose 文件、Vector 编排、`.env`、`config/`，以及存在且按 `.yaml` 命名的 `docker-compose.override.yaml`。回滚命令会先确认 Vector 缓冲发送完成，再恢复这些文件和其中的镜像版本，**不会撤销数据库迁移或恢复数据库数据**。旧版本镜像能否使用升级后的数据库结构需要由对应版本保证；需要可靠回退时，请在升级前单独备份数据库，并一并恢复到升级前状态。

---

## 7. 旧版 Docker 部署实例迁移

将旧版 `docker/`（`fluent-bit` 架构）平滑迁移至 `docker-v2`。

- **前提**：旧版容器实例运行状态健康；如需外接，请**先执行 `migrate.sh` 原地迁移，再执行 `configure.sh` 切换外接数据库配置**。
- **参数**：传入旧版实例安装生成的**运行目录**（一般是 `swanlab`，目录下包含 `.env`、`docker-compose.yaml`、`data/`），而非仓库中的 `docker/` 模板目录。
- **迁移边界**：仅支持「旧版全本机部署 → docker-v2 全本机部署」；数据层在旧版就是外接形态时不支持自动迁移，迁移完成后可再用 `configure.sh` 切换外接。
- **Redis 持久化转换**：脚本会在旧实例在线时执行 `CONFIG GET appendonly`；若为 RDB-only，会在停机前在线启用 AOF 并等待初始 rewrite 完成。停止 House/server 后再执行 `SAVE`，新栈启动后检查 Redis DB0 键数，防止以空库启动。初始 rewrite 可能增加磁盘 I/O 与内存占用，请在维护窗口执行并预留资源。
- **回滚边界**：迁移备份只包含配置文件，不包含 PostgreSQL、ClickHouse、MinIO 或 Redis 数据快照。新栈启动后可能执行数据库迁移，Redis 也可能被启用 AOF；恢复旧 compose/.env 不会撤销这些变化，也不会还原数据库结构、数据或 Redis 持久化配置。需要回退时请准备对应的数据备份并验证旧版本兼容性。

```bash
./migrate.sh <path_to_swanlab>                            # 原地迁移（数据库相关文件原地保留）
./migrate.sh <path_to_swanlab>  --to <new_swanlab_path>   # 跨目录迁移（自动拷贝数据，旧目录保留）
```

确认稳定运行后，可清理旧版遗留数据卷：

```bash
docker volume rm swanlab-house fluent-bit
```
