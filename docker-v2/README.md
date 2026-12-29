# SwanLab Docker v2 部署

本文说明如何在一台 Docker 主机上安装、检查、调整和升级 SwanLab。以下命令均从 `self-hosted/docker-v2` 目录执行。运行目录用于保存部署配置，默认是 `./swanlab`。

## 使用前确认

- Docker 已安装并正在运行
- Docker Compose v5 或更高版本
- 服务器有足够的磁盘空间

## 首次部署

### 交互式安装

```bash
cd self-hosted/docker-v2
./install.sh
```

安装时按提示设置运行目录、端口、版本、数据目录和 Vector 缓冲大小。PostgreSQL、Redis、ClickHouse 和 MinIO 均在本机运行。

### 安装脚本参数

```text
./install.sh [运行目录] [选项]
```

| 参数 | 用法 |
| --- | --- |
| `运行目录` | 可选的位置参数，指定保存部署文件的目录，默认 `./swanlab`。目录应指向新的运行目录。 |
| `-d 数据路径` | 指定应用数据目录，默认 `./data`。相对路径按运行目录解释。 |
| `-p 端口` | 指定对外访问端口，默认 `8000`。 |
| `-e 文件`、`--env-file 文件` | 从指定 `.env` 文件读取初始配置。路径相对当前命令执行目录解释。 |
| `-s` | 跳过交互输入，使用已有配置和默认值完成安装。适合已准备好配置的自动化场景。 |
| `-y`、`--yes` | 与 `-s` 相同，跳过交互输入。 |
| `-o`、`--offline` | 离线安装，只检查并使用本机已有镜像，不在线拉取。请先在目标机器加载所需镜像。 |

示例：

```bash
# 安装到指定目录，并设置数据路径和端口
./install.sh ./swanlab -d /data/swanlab -p 8000

# 使用已有 .env 配置进行免交互安装
./install.sh --env-file ./prepared.env --yes

# 使用本机已加载的镜像离线安装
./install.sh ./swanlab --offline
```

## 查看部署状态

```bash
./check.sh
```

不传目录时，会检查约定位置 `docker-v2/swanlab` 和 `docker/swanlab` 中存在的运行目录。如果部署在其他位置，可明确指定：

```bash
./check.sh /path/to/swanlab
```

`check.sh` 只接受一个可选的位置参数，即运行目录。没有匹配到默认目录时应传入实际路径。检查结果中的警告不一定代表检查失败，异常项会显示为失败。

## 修改部署配置

### 配置脚本参数

```text
./configure.sh [运行目录] [选项]
```

| 参数 | 用法 |
| --- | --- |
| `运行目录` | 可选的位置参数，指定要操作的部署目录。省略时脚本尝试自动发现；存在多个候选时需明确指定。 |
| `--status` | 只显示 Vector 实例数，不修改配置。 |
| `--vector N` | 将 Vector 实例数调整为 `N`，`N` 为整数。不要用 `docker compose --scale` 调整。 |

不带选项运行时，按提示调整 Vector 实例数。

```bash
# 查看当前配置
./configure.sh --status

# 指定运行目录并将 Vector 调整为 2 个实例
./configure.sh ./swanlab --vector 2

# 进入交互配置
./configure.sh ./swanlab
```

调整实例数前，脚本会备份 `.env`。

## 升级与回滚

升级可能短暂中断服务，应安排维护窗口。正式升级和回滚均要求在交互终端中运行并人工确认。非交互环境仅可执行 `--check`。

脚本会在确认前校验目标配置并准备镜像。使用 `--check` 时不会拉取镜像。若启动或健康检查失败，脚本会尝试一次恢复原服务。即使恢复成功，本次操作仍返回失败，已执行的数据库变更不会撤销。若恢复失败，请按终端提示查看日志并使用备份配置启动服务。

### 升级脚本参数

```text
./upgrade.sh [运行目录] [选项]
```

| 参数 | 用法 |
| --- | --- |
| `运行目录` | 可选的位置参数，指定已部署的运行目录。省略时仅在能找到唯一候选部署时自动选择；多个候选时请明确传入路径。 |
| `--check` | 只执行升级前检查，不修改部署。可用于非交互环境。 |
| `--version X.Y.Z` | 指定目标版本，格式为三段数字，例如 `3.7.0`。省略时使用当前模板 `.env.example` 中的版本。 |
| `--offline`、`-o` | 离线升级，跳过镜像拉取并检查本机是否已有所需镜像。 |
| `--rollback 备份目录` | 按备份恢复配置和镜像版本。保留当前数据。不能与 `--version` 同用。 |

常见用法：

```bash
# 升级前检查
./upgrade.sh ./swanlab --check

# 升级到模板指定的版本
./upgrade.sh ./swanlab

# 指定版本升级，或使用本机镜像离线升级
./upgrade.sh ./swanlab --version 3.7.0
./upgrade.sh ./swanlab --offline

# 根据升级输出的备份目录回滚配置
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<时间戳>
```

升级开始前会备份配置。自定义 Compose 配置（例如镜像覆盖）应放在运行目录的 `docker-compose.override.yaml` 中，同架构升级会保留该文件。

### 已外接数据库或对象存储的 docker-v2 部署

首次升级或回滚时，脚本先把外接的 PostgreSQL、Redis、ClickHouse 和 S3 数据迁到本机，已在本机的服务沿用原数据。迁移复用现有数据库和 MinIO 客户端镜像，无需额外安装软件。请先备份并移出 Compose 覆盖文件，确认基础配置可用。执行 `./upgrade.sh ./swanlab --check` 检查目标目录、源端读取权限和空间。容量估算不含 Redis、无法读取的服务和导入临时空间。

操作前暂停上报，确保数据库和桶仅供该部署使用。Redis 只在确认所选逻辑库由该部署独占后复制。S3 两个桶的当前对象分别导入本机的 `swanlab-public` 和 `swanlab-private`，自定义域名的历史链接需另行核对。

**单项复制或校验失败时，该服务会使用空的本地实例，升级或回滚继续。** 外接源数据不会删除。请在恢复上报前查看终端提示和 `backups/pre-localize-<时间戳>/manual-migration.txt`，根据同目录的原始 `.env` 手动补迁失败项并核对实验、指标和文件。失败的临时副本不会启用，核对完成后可按清单中的路径清理。

脚本先验证原业务版本能使用本地数据，再备份本地配置并切换业务版本。随后回滚到旧的外接配置备份时，仍使用本地数据。目标目录已有冲突数据、无法确认 Vector 排空或本地服务无法启动时，操作会中止。

### 旧版 Docker 升级与回滚

跨架构迁移和回滚均不支持 Compose 覆盖文件。请先另行备份并移出运行目录，确认基础配置可用。切换完成后按目标架构重新配置。

旧版部署升级到 3.7.0 之前的版本时保留 Fluent Bit。目标为 3.7.0 或更高版本时，脚本会在原目录迁移到 docker-v2。已使用 docker-v2 的部署不能通过 `--version` 直接运行旧版镜像。

```bash
# 保留旧架构
./upgrade.sh ./swanlab --version 3.6.4

# 迁移到 docker-v2，自动备份旧版配置
./upgrade.sh ./swanlab --version 3.7.0

# 如需回到旧版，使用迁移时输出的备份目录
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-migrate-<时间戳>
```

**回滚保留当前实验、指标和文件，不会找回已删除的数据。** 请使用同一运行目录下的原始迁移备份。脚本恢复旧版业务和网关配置，PostgreSQL、Redis、ClickHouse 和 MinIO 继续使用当前版本和数据。备份只包含配置。

回滚前请暂停上报。脚本会等待缓存中的指标写入 ClickHouse，无法确认写入完成时会中止回滚。回滚后访问端口可能改变，旧版可能无法显示新版创建的部分图表和指标，相关分组也可能无法加载。

## 运行目录中的重要文件

- `.env`：当前生效的配置
- `docker-compose.yaml`：服务编排文件
- `docker-compose.vector.yaml`：Vector 实例编排文件
- `config/`：服务配置
- `backups/`：升级和配置变更产生的配置备份

运行中的服务使用运行目录中的文件。日常调整建议使用 `configure.sh`，或在运行目录中执行 Docker Compose 命令。
