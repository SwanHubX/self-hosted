# SwanLab Docker v2 部署

本文说明如何在一台 Docker 主机上安装、检查、调整和升级 SwanLab。以下命令均从 `self-hosted/docker-v2` 目录执行。运行目录用于保存部署配置，默认是 `./swanlab`。

## 使用前确认

- Docker 已安装并正在运行
- Docker Compose v5 或更高版本
- 服务器有足够的磁盘空间
- 使用外部 PostgreSQL、Redis、ClickHouse 或对象存储时，已准备好连接信息

## 首次部署

### 交互式安装

```bash
cd self-hosted/docker-v2
./install.sh
```

安装过程会询问运行目录、端口、版本、数据目录和外部服务等配置。完成后可通过安装时设置的地址访问 SwanLab。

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
| `--status` | 只显示当前数据服务的本机或外部模式，以及 Vector 实例数，不修改配置。 |
| `--vector N` | 将 Vector 实例数调整为 `N`，`N` 为整数。不要用 `docker compose --scale` 调整。 |

不带选项运行会进入交互配置，可按提示切换 PostgreSQL、Redis、ClickHouse 和对象存储的连接方式。例如：

```bash
# 查看当前配置
./configure.sh --status

# 指定运行目录并将 Vector 调整为 2 个实例
./configure.sh ./swanlab --vector 2

# 进入交互配置
./configure.sh ./swanlab
```

切换外部服务只会更新连接配置，不会迁移已有数据。配置变更前会备份 `.env`，并在确认后重建受影响的服务。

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
| `--rollback 备份目录` | 使用指定的升级备份恢复配置和镜像版本。目录通常位于运行目录的 `backups/pre-upgrade-<时间戳>/`。不会回退数据库或恢复数据快照。 |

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

升级开始前会备份配置。自定义 Compose 配置（例如镜像覆盖）应放在运行目录的 `docker-compose.override.yaml` 中，升级会保留该文件。

### 3.7.0 之前版本的迁移提示

升级脚本会识别旧版 Docker 部署，并在原运行目录中迁移到 docker-v2。迁移会停止服务，请安排维护窗口并人工确认。迁移不会移动运行目录，也不会把部署复制到新目录。

迁移和回滚处理的是配置文件，不包含 PostgreSQL、ClickHouse、Redis 或对象存储的数据快照。回滚配置不会撤销数据库迁移，也不会恢复数据。需要可靠回退时，请提前单独备份数据。

## 运行目录中的重要文件

- `.env`：当前生效的配置
- `docker-compose.yaml`：服务编排文件
- `docker-compose.vector.yaml`：Vector 实例编排文件
- `config/`：服务配置
- `backups/`：升级和配置变更产生的配置备份

运行中的服务使用运行目录中的文件。日常调整建议使用 `configure.sh`，或在运行目录中执行 Docker Compose 命令。
