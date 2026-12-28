<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../readme_files/swanlab-logo-single-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="../readme_files/swanlab-logo-single.svg">
  <img alt="SwanLab" src="../readme_files/swanlab-logo-single.svg" width="70" height="70">
</picture>

<h1>SwanLab Self-Hosted</h1>

中文 / [English](./README_EN.md)

</div>

`docker-v2` 使用 Docker Compose 部署 SwanLab 自托管服务。相比[旧版 docker 单实例方案](../docker/README.md)，它支持多个业务服务副本、用 Vector 缓冲待写入 ClickHouse 的指标，也可以按需使用外部数据库和对象存储。

按要完成的操作选择命令：首次部署运行 `install.sh`，更新已部署服务运行 `upgrade.sh`。升级检测到 3.7.0 之前部署的版本时，会先迁移到 docker-v2；交互式执行需确认，非交互式执行需显式添加 `--yes`。也可单独运行 `migrate.sh`。迁移会停止现有服务，请安排维护窗口。首次部署从第 2 节开始；日常调整、版本升级和迁移分别见第 5、6、7 节。

## 目录

- [1. 环境要求](#1-环境要求)
- [2. 快速部署](#2-快速部署)
- [3. 离线环境部署](#3-离线环境部署)
- [4. 环境变量配置](#4-环境变量配置)
- [5. 日常运维与扩缩容](#5-日常运维与扩缩容)
- [6. 升级与回滚](#6-升级与回滚)
- [7. 迁移 3.7.0 之前部署的版本](#7-迁移-370-之前部署的版本)

---

## 1. 环境要求

| 项目               | 要求             | 说明                                                                                                                              |
| :----------------- | :--------------- | :-------------------------------------------------------------------------------------------------------------------------------- |
| **Docker Engine**  | `>= 20.10`       | 可通过 [`../scripts/install-docker.sh`](../scripts/install-docker.sh) 安装                                                        |
| **Docker Compose** | **`>= v5.0`**    | 必需；`include` 合并同名 service 需 Compose 5.0+，低版本会报 `conflicts with imported resource`；可通过系统包管理器或 [`../scripts/install-docker-compose.sh`](../scripts/install-docker-compose.sh) 升级 |
| **资源建议**       | **`≥ 4 核 8GB`** | 最低建议配置；高负载或大量并发实验时，建议增加 CPU 与内存                                                                           |
| **磁盘可用空间**   | **建议 `>= 50 GiB`** | `DATA_PATH` 所在分区；默认 1 个 Vector 实例建议预留 40 GiB 缓冲（4 × 10 GiB）和 10 GiB 运行余量；实例数或 `VECTOR_BUFFER_MAX_SIZE` 改变后按相同公式重新计算 |
| **网络端口**       | 默认 `8000`      | Web 网关入口，可通过 `-p` 自定义                                                                                                  |

如果磁盘可用空间低于建议值，首次交互安装会询问是否继续，`-s` 会给出警告后继续。`check.sh` 会报告空间不足，`upgrade.sh` 只给出警告。脚本不会仅因空间不足就一律阻止部署或扩容，执行前请确认目标分区的实际余量。

---

## 2. 快速部署

> **注意**：`docker-v2/` 是模板目录，请勿直接在此执行 `docker compose up -d`。请通过 `install.sh` 生成运行目录（默认 `./swanlab`）。

后文的 `install.sh`、`configure.sh`、`check.sh` 和 `upgrade.sh` 都在仓库的 `docker-v2/` 目录执行；`docker compose` 命令则在运行目录（默认 `./swanlab`）执行。`migrate.sh` 和 `upgrade.sh` 省略运行目录时，只会检查 `docker-v2/swanlab`、仓库根目录 `swanlab` 与旧版默认目录 `docker/swanlab`。只有唯一匹配时才会自动选择；多个匹配时请显式传入路径。自动发现不依赖当前工作目录。

### 2.1 执行安装

```bash
git clone https://github.com/SwanHubX/self-hosted.git

cd self-hosted/docker-v2

# 交互式安装（推荐：按提示设置版本、端口、数据目录、域名和 Vector 缓冲）
./install.sh
```

安装前，`install.sh` 会先识别目标目录：空目录或只有尚未启用的空数据目录时执行全新安装；目标目录已有部署时会中止并提示下一步命令，不会停止现有服务；有存量数据库文件却缺少可识别的部署文件，或编排无法识别时也会拒绝继续，避免新凭据覆盖或打不开原数据。

**参数说明：**

| 参数                    | 默认值      | 说明                                                                                     |
| :---------------------- | :---------- | :--------------------------------------------------------------------------------------- |
| `[运行目录]`            | `./swanlab` | 第一个位置参数，存放生成的 `.env`、`docker-compose.yaml` 与 `docker-compose.vector.yaml` |
| `-d <路径>`             | `./data`    | 数据持久化目录（相对运行目录或绝对路径）                                                 |
| `-p <端口>`             | `8000`      | 网关暴露端口                                                                             |
| `-s`                    | 关闭        | 跳过交互和已有配置的确认；数据服务按 `.env` 中的连接变量决定，没有 `.env` 时全部本机部署 |
| `-y, --yes`             | 关闭        | 与 `-s` 一样跳过新部署中的交互确认                                                       |
| `-e, --env-file <文件>` | 自动识别    | 指定本次安装读取的 `.env`；原文件保留，最终配置写入运行目录。未指定时依次查找 `docker-v2/.env`、运行目录中已有的 `.env` 和 `.env.example` |
| `-o, --offline`         | 关闭        | 离线模式：跳过 `pull`，仅校验本地镜像                                                    |

非交互终端（例如 CI 或管道）会自动跳过提问和确认。需要明确指定配置时请使用 `-e`；如果只是跳过交互且信任当前 `.env`，可使用 `-s`。

### 2.2 验证与访问

- **浏览器访问**：`http://<服务器IP>:<端口>`，默认是 `http://localhost:8000`。
- **健康巡检**：执行下面的命令，退出码的含义见第 5 节。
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

没有现成 `.env` 时，`install.sh` 会依次询问 `SWANLAB_VERSION`、`EXPOSE_PORT`、`DATA_PATH`、`PUBLIC_HOST` 和 `VECTOR_BUFFER_MAX_SIZE`。每一步按回车都会保留当前值，最后询问是否外接数据库或对象存储：

```bash
./install.sh
```

- **选择不外接**：脚本会继续校验配置、检查磁盘、拉取镜像并启动服务，不会再请求一次整体确认。
- **选择需要外接**：脚本把五项基础参数写入 `docker-v2/.env` 后退出，不会拉取镜像或启动服务。按 [4.2 外接数据库服务](#42-外接数据库服务postgresql--redis--clickhouse--s3) 填好连接变量，再运行 `./install.sh`。
- **已有 `.env` 时重跑**：交互安装会先校验配置。校验通过后，脚本会显示五项基础参数和外接配置，请你确认；连接串中的认证信息和独立密码会隐藏。校验失败时，脚本会列出问题并在拉取镜像前退出。确认时输入 `n` 也会停止，修改 `.env` 后可以再次运行。
- **安装成功后保留哪份 `.env`**：所有服务就绪后，自动识别的 `docker-v2/.env` 会从原位置删除，只保留运行目录中的 `.env`（默认 `./swanlab/.env`）。用 `-e` 指定的输入文件始终保留；最终生效的是写入运行目录的副本。
- **配置校验检查什么**：必填项、端口、数据库连接串、访问地址、S3 桶名和布尔值等都会检查，脚本还会重算 `COMPOSE_PROFILES` 和 `SS_STORAGE_TYPE`。校验不会测试外部服务是否可达、凭据是否有效或桶是否已创建。`VECTOR_BUFFER_MAX_SIZE` 不得小于 `268435488` 字节（256 MiB + 32 字节，这是 Vector 0.61 的磁盘缓冲下限）。
- **缺少配置项时**：缺少的键会从 `.env.example` 补齐，命令行传入的 `-d` / `-p` 优先于 `.env`。本机密码留空时会自动生成；`DOCKER_SOCKET_PATH` 留空或路径无效时会自动探测。
- **无人值守安装**：`-s` 会跳过提问和已有配置的确认，直接按 `.env` 安装；没有 `.env` 时使用模板中的本机配置。使用前请确认命令、路径和配置。

---

## 3. 离线环境部署

1. **在联网环境下拉取并打包镜像**：

```bash
cd self-hosted/scripts
./pull-images.sh --v2 --save   # 生成 swanlab_images.tar
```

2. **传输到目标机器**：把 `self-hosted` 仓库和 `swanlab_images.tar` 上传到目标机器。
3. **加载镜像并安装**：确认目标机器已安装 Docker 和 Docker Compose ≥ v5.0。加载的镜像版本要与安装时使用的 `SWANLAB_VERSION` 一致，然后加上 `-o` 安装：

```bash
docker load -i swanlab_images.tar
cd self-hosted/docker-v2
./install.sh -o
```

如果要安装其他 `SWANLAB_VERSION`，请注意 `pull-images.sh --v2` 当前打包的是一组固定版本，其中可能没有目标版本镜像。请改用对应版本的镜像包。

---

## 4. 环境变量配置

### 4.1 常用环境变量

配置位于运行目录的 `.env` 中。修改端口、业务副本数等普通配置后，进入运行目录执行 `docker compose up -d` 即可生效。安装时如何选择这些值，见 [2.3 安装时选择参数与外接服务](#23-安装时选择参数与外接服务)。

切换数据源或调整 `VECTOR_REPLICAS` 时，只改 `.env` 不够。切换数据源还要更新 Compose profile 并清理旧容器，调整 Vector 实例数则需要重新渲染编排文件。这两类操作请分别使用 [4.2 的 `configure.sh`](#42-外接数据库服务postgresql--redis--clickhouse--s3) 和 [第 5 节的 Vector 扩缩容命令](#5-日常运维与扩缩容)。

| 变量名                   | 默认值        | 说明                                                                           |
| :----------------------- | :------------ | :----------------------------------------------------------------------------- |
| `SWANLAB_VERSION`        | `3.7.0`       | 业务镜像版本号（随每次发版同步）                                               |
| `EXPOSE_PORT`            | `8000`        | 网关暴露端口                                                                   |
| `DATA_PATH`              | `./data`      | 数据目录路径                                                                   |
| `PUBLIC_HOST`            | 空            | 对外访问地址，必须带 `http://` 或 `https://`（如 `https://swanlab.example.com`） |
| `SERVER_REPLICAS`、`AUTH_REPLICAS`、`HOUSE_REPLICAS`、`NEXT_REPLICAS`、`CLOUD_REPLICAS` | 各为 `1` | 五个业务服务各自的副本数                                                                     |
| `VECTOR_REPLICAS`        | `1`           | Vector 实例数（每个实例独占缓冲目录，改后需用 `configure.sh` 重新渲染）        |
| `VECTOR_BUFFER_MAX_SIZE` | `10737418240` | 单个 ClickHouse 写入目标（sink）的磁盘缓冲上限，单位为字节，最小 `268435488`，默认 10 GiB。每个实例有 4 个 sink，每个实例默认共预留约 40 GiB |
| `DOCKER_SOCKET_PATH`     | 自动探测      | Docker Socket 路径（自动适配标准 Docker / Rootless / OrbStack）                |

### 4.2 外接数据库服务（PostgreSQL / Redis / ClickHouse / S3）

SwanLab 依赖的 PostgreSQL、Redis、ClickHouse 和 S3 可以分别使用本机容器或外部实例，也可以混用。

**安装时配置：** 运行 `./install.sh`，在“是否需要外接”处回答 `y`。脚本会生成 `docker-v2/.env` 后退出。按 `.env` 中的注释填写要外接的服务，保存后重新运行 `./install.sh`。脚本会校验配置、列出参数供确认，并根据填写内容自动维护 `COMPOSE_PROFILES` 和 `SS_STORAGE_TYPE`。

部署前请确认容器能够访问这些地址、账号可登录；外部数据库的账号和权限应已准备好，公开桶（公共读）与私有桶需提前创建。配置校验只检查格式和必填关系，不会连接外部服务，也不检查凭据或桶是否存在；连接不可用通常会在启动阶段表现为健康检查失败。

**安装后切换：** 使用 `configure.sh` 查看或修改数据源。脚本会在变更前备份运行目录的 `.env`；选择立即生效后，还会重建受影响的服务，并在切往外接后删除不再使用的本机数据容器。

```bash
./configure.sh ./swanlab --status   # 查看当前部署形态
./configure.sh ./swanlab            # 交互式切换（自动备份 .env 并按需重建受影响容器）
./configure.sh ./swanlab --vector 2 # 只调整 Vector 实例数
```

**交互约定：**

- `configure.sh` 需要交互终端。不带 `--vector` 时，脚本先询问是否调整数据服务，再询问 Vector 实例数；实例数必须是大于等于 `1` 的整数。如果选择调整数据服务，脚本会逐项询问 PostgreSQL、Redis、ClickHouse 和 S3 要使用 `1=本机容器` 还是 `2=外部实例`。按回车保持当前形态。
- 如果提示中显示 `[]`，其中的值是当前值，按回车即可保留。切换连接时必须输入新的连接信息或密钥，脚本不会显示已有密钥供回车复用。
- 外接 S3 会依次询问公开桶 Endpoint、私有桶 Endpoint（按回车则与公开桶相同）、两个桶名、AccessKey、SecretKey、Region、公开桶访问域名、是否启用 SSL、端口和 path-style。MinIO 兼容存储通常需要启用 path-style。
- 确认立即生效后，脚本会运行 `docker compose up -d`，再停止并删除已切到外部的本机数据容器，宿主机数据目录会保留。选择稍后生效时，新配置和 `.env` 已经写入，但容器不会自动重建或清理。如果本次包含已经完成缓冲检查的 Vector 缩容，House 会保持暂停；需要按脚本提示到运行目录执行 `docker compose up -d`，新的实例数才会生效，House 也会恢复运行。
- **切换不会搬运数据。** 切到外部实例后，服务会读取外部数据源中的数据；原本机数据仍留在原目录，但不会自动导入。切回本机时，服务会重新使用保留下来的本机数据，而外部服务中新增的数据不会复制回来。切换前请先准备好外部数据库和 S3 桶。

> **注意**：`COMPOSE_PROFILES` 表示本机启用了哪些数据服务容器。`install.sh` 和 `configure.sh` 会根据配置自动维护它；不要把它当作连接开关，也不要手工修改。

---

## 5. 日常运维与扩缩容

- **状态巡检**：运行 `./check.sh ./swanlab`。退出码 `0` 表示没有 FAIL，但可能有 WARN；`1` 表示至少有一项 FAIL；`2` 表示运行目录不存在。
- **查看日志**：进入运行目录后运行 `docker compose logs -f <service>`，即 `cd ./swanlab && docker compose logs -f <service>`。
- **业务副本扩缩容**：修改 `.env` 中的 `SERVER_REPLICAS`、`AUTH_REPLICAS`、`HOUSE_REPLICAS`、`NEXT_REPLICAS` 和 `CLOUD_REPLICAS`，然后在该运行目录执行 `docker compose up -d`。
- **Vector 实例扩缩容**：每个实例独占一个缓冲目录，**禁止使用 `--scale`**。实例数由 `.env` 的 `VECTOR_REPLICAS` 决定，但容器定义需要先渲染到 `docker-compose.vector.yaml`，因此请通过 `configure.sh` 调整，不要只改 `.env`：

  ```bash
  ./configure.sh ./swanlab --vector 2   # 扩到 2 个实例
  ./configure.sh ./swanlab              # 交互式，可同时改数据层与实例数
  ./configure.sh ./swanlab --status     # 查看当前实例数
  ```

  **扩容**时，新实例会带着自己的缓冲目录启动，并由网关自动加入负载均衡。

  **缩容**时，脚本先暂停 House，再检查所有 Vector 实例的 4 个 ClickHouse 写入通道是否还有积压。只有确认全部发送完成，脚本才会重新渲染配置并删除多余实例。如果读不到指标、ClickHouse 不可达或等待超时，本次操作会中止，脚本会尝试恢复 House；如果恢复也失败，请按脚本提示到运行目录执行 `docker compose start swanlab-house`。此时新的 `VECTOR_REPLICAS` 已经写入 `.env`，但容器和 Vector 编排都没有改变。只恢复原状时，把 `.env` 改回原值即可；要重试缩容，请先改回原值，再运行 `configure.sh --vector <目标值>`，让脚本重新检测到数量变化。保留下来的 `data/vector-N` 目录不会自动删除。

  如果缓冲已经发送完，但你在最后询问是否立即生效时选择了 `n`，House 会保持暂停，新的实例数也还没有应用到容器。按脚本提示到运行目录执行 `docker compose up -d` 后，缩容才会完成，House 也会恢复运行。

  **磁盘空间**按“单 sink 上限 × 4”估算。默认上限为 10 GiB，所以每个实例约占 40 GiB；整个部署还要另外留出 10 GiB 运行余量。扩容前请用 `df -h` 确认数据分区余量。脚本会估算空间，但即使余量低于建议值，`configure.sh` 也不会阻止扩容。

---

## 6. 升级与回滚

升级期间服务会短暂中断。请在维护窗口执行，并提前通知正在使用的用户。

升级脚本和 Compose 模板取自当前的 `self-hosted` 工作副本。请先把仓库更新到目标版本，再运行脚本。`--version` 只指定目标镜像版本，模板和配置仍来自当前工作副本。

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

> 升级失败时不会自动回滚。如果失败发生在停止服务之后，部分服务可能仍处于停止状态。请根据脚本输出的提示检查日志，再决定修复后继续，还是回滚。
>
> **回滚不会恢复整个应用。** `pre-upgrade-*` 只备份 Compose 文件、Vector 编排、`.env`、`config/`，以及存在且按 `.yaml` 命名的 `docker-compose.override.yaml`。回滚命令会先确认 Vector 缓冲发送完成，再恢复这些文件和其中的镜像版本，**不会撤销数据库迁移或恢复数据库数据**。旧版本镜像是否兼容升级后的数据库结构，取决于对应版本。需要可靠回退时，请在升级前单独备份数据库，并将数据库恢复到升级前状态。

---

## 7. 迁移 3.7.0 之前部署的版本

本节说明如何把已有的 Docker 部署迁移到当前部署方式。迁移会停止现有服务并启动新服务，期间会中断访问；请在维护窗口执行，并提前通知正在使用的用户。

- **适用范围**：旧版容器必须运行正常。迁移仅支持从旧版全本机部署迁移到 docker-v2 全本机部署；如果旧版已经使用外接数据库或对象存储，则不支持自动迁移。如需外接，请先执行 `migrate.sh` 原地迁移，再用 `configure.sh` 切换外接配置。
- **参数**：运行目录可省略，脚本会在上文列出的仓库约定位置查找唯一旧版部署。多个匹配时必须显式传入旧版实例安装时生成的**运行目录**，其中包含 `.env`、`docker-compose.yaml` 和 `data/`。不要传入仓库中的 `docker/` 模板目录。
- **Redis 持久化转换**：脚本会在旧实例在线时执行 `CONFIG GET appendonly`。对于只使用 RDB 的实例，脚本会在停机前在线启用 AOF，并等待初始 rewrite 完成。停止 House/server 后，脚本执行 `SAVE`；新栈启动后，脚本会检查 Redis DB0 的键数，避免以空库启动。初始 rewrite 可能增加磁盘 I/O 和内存占用，请在维护窗口执行并预留资源。
- **回滚边界**：迁移备份只包含配置文件，不包含 PostgreSQL、ClickHouse、MinIO 或 Redis 数据快照。新栈启动后可能执行数据库迁移，Redis 也可能启用 AOF。恢复旧 compose/.env 不会撤销这些变化，也不会还原数据库结构、数据或 Redis 持久化配置。需要回退时，请准备对应的数据备份，并确认旧版本可以使用这些数据。

```bash
./migrate.sh <path_to_swanlab>                            # 原地迁移（数据库相关文件原地保留）
./migrate.sh <path_to_swanlab>  --to <new_swanlab_path>   # 跨目录迁移（自动拷贝数据，旧目录保留）
```

迁移沿用现有运行目录的 `.env`、端口和数据目录。`install.sh` 会安全中止并提示 `migrate.sh`。`upgrade.sh` 检测到 3.7.0 之前部署的版本时会先执行迁移，再继续升级；交互式执行会询问是否继续，非交互式执行需添加 `--yes`，否则退出。加 `--check` 时只报告迁移提示，不执行迁移。迁移完成后，后续更新使用 `upgrade.sh`。

确认新部署稳定运行，并且不再需要旧版遗留数据卷中的数据后，可以执行以下命令删除它们：

```bash
docker volume rm swanlab-house fluent-bit
```
