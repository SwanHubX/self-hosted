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
| `--snapshot` | 仅用于迁移。停服后复制本机 `data/`，以便日后自动回滚到旧版 Docker。 |
| `--rollback 备份目录` | 按备份恢复配置和镜像版本。从 docker-v2 回到旧版 Docker 时还会恢复数据快照。不能与 `--version` 同用。 |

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

### 旧版 Docker 升级与回滚

跨架构迁移和回滚均不支持 Compose 覆盖文件。请先另行备份并移出运行目录，确认基础配置可用。切换完成后按目标架构重新配置。

旧版部署升级到 3.7.0 之前的版本时保留 Fluent Bit。目标为 3.7.0 或更高版本时，脚本会在原目录迁移到 docker-v2。已使用 docker-v2 的部署不能通过 `--version` 直接运行旧版镜像。

```bash
# 保留旧架构
./upgrade.sh ./swanlab --version 3.6.4

# 迁移到 docker-v2，并保留回到旧版所需的数据快照
./upgrade.sh ./swanlab --version 3.7.0 --snapshot

# 如需回到旧版，使用迁移时输出的备份目录
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-migrate-<时间戳>
```

**跨架构回滚会将 PostgreSQL、ClickHouse、Redis 和 MinIO 恢复到迁移时的状态。** 迁移后的写入会保留在 `backups/pre-rollback-<时间戳>/data` 中，恢复后的服务看不到这些写入。只能使用同一运行目录下的原始迁移快照。

回滚会恢复迁移前的 `.env` 和 `docker-compose.yaml`，移除 `docker-compose.vector.yaml`，旧版不再加载新版 `config/`。回滚不等待 Vector 排空。当前配置和未发送的磁盘缓冲保存在回滚前备份中，Fluent Bit 不会自动补发。

快照要求使用默认 `./data` 目录、没有 Compose 覆盖文件，且执行用户有权限复制文件并保留属主。请为停服复制安排维护窗口，迁移和回滚时各需额外预留一份完整数据的空间。未加 `--snapshot` 时只备份配置，无法自动跨架构回滚。同架构回滚只恢复配置和镜像版本，不撤销数据库迁移。

## 运行目录中的重要文件

- `.env`：当前生效的配置
- `docker-compose.yaml`：服务编排文件
- `docker-compose.vector.yaml`：Vector 实例编排文件
- `config/`：服务配置
- `backups/`：升级和配置变更产生的配置备份

运行中的服务使用运行目录中的文件。日常调整建议使用 `configure.sh`，或在运行目录中执行 Docker Compose 命令。
