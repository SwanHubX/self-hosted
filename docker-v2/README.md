# SwanLab Docker v2 部署

本文说明如何在一台 Docker 主机上安装、检查、调整和升级 SwanLab。以下命令均从 `self-hosted/docker-v2` 目录执行。运行目录用于保存部署配置，默认是 `self-hosted/docker-v2/swanlab`。

## 环境要求

| 项目 | 要求 | 说明 |
| --- | --- | --- |
| Docker Engine | 20.10 或更高版本 | 启动 Docker 后，运行 `docker info` 确认可用。 |
| Docker Compose | 5.0 或更高版本 | 运行 `docker compose version` 查看版本。 |
| CPU / 内存 | ≥ 4 CPU & 8 GB | 高并发或大规模实验时建议增加配置。 |
| 数据目录所在磁盘的可用空间 | 默认建议至少 60 GiB | 默认配置下，Vector 指标缓冲最多占用 40 GiB，另预留 10 GiB 运行空间。 |
| 访问端口 | 默认 `8000` | 确保端口空闲且客户端可访问，可用 `-p` 指定其他端口。 |

## 首次部署

```bash
cd self-hosted/docker-v2
./install.sh

# 指定运行目录
./install.sh [运行目录] [选项]
```

安装时按提示设置运行目录、端口、版本、数据目录和 Vector 缓冲大小。数据服务均在本机运行。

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
运行目录中的重要文件：

- `.env`：当前生效的配置
- `docker-compose.yaml`：服务编排文件
- `docker-compose.vector.yaml`：Vector 实例编排文件
- `config/`：服务配置
- `backups/`：升级和配置变更产生的配置备份

运行中的服务使用运行目录中的文件。日常调整建议使用 `configure.sh`，或在运行目录中执行 Docker Compose 命令。

## 查看部署状态

```bash
./check.sh
```

不传目录时，会检查约定位置 `docker-v2/swanlab` 和 `docker/swanlab` 中存在的运行目录。如果部署在其他位置，需要明确指定：

```bash
./check.sh /path/to/swanlab
```

## 修改部署配置

```text
./configure.sh [运行目录] [选项]
```

| 参数 | 用法 |
| --- | --- |
| `运行目录` | 可选的位置参数，指定要操作的运行目录。省略时脚本尝试自动发现；存在多个候选时需明确指定。 |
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

若升级或回滚需要停止服务，脚本会在终端向您确认，请您安排维护窗口，建议训练任务使用的 SwanLab SDK 版本 >= 0.10.0。

脚本会在确认前校验目标配置并准备镜像。使用 `--check` 时不会拉取镜像。非交互环境仅可执行 `--check`。

若启动或健康检查失败，脚本会尝试一次恢复原服务。即使恢复成功，本次操作仍返回失败，已执行的数据库变更不会撤销。若恢复失败，请按终端提示查看日志并使用备份配置启动服务。

### 升级与回滚脚本

```text
./upgrade.sh [运行目录] [选项]
```

| 参数 | 用法 |
| --- | --- |
| `运行目录` | 可选的位置参数，指定已部署的运行目录。省略时仅在能找到唯一候选部署时自动选择；多个候选时请明确传入路径。 |
| `--check` | 只执行升级前检查，不修改部署。可用于非交互环境。 |
| `--version X.Y.Z` | 指定[目标版本](https://github.com/SwanHubX/self-hosted/releases)，格式为三段数字，例如 `3.7.0`。省略时使用当前模板 `.env.example` 中的版本。 |
| `--offline`、`-o` | 离线升级，跳过镜像拉取并检查本机是否已有所需镜像。 |
| `--rollback 备份目录` | 回滚到 3.7.0 或更高版本时，仅从备份读取业务版本。不能与 `--version` 同用。 |

常见用法：

```bash
# 升级前检查
./upgrade.sh ./swanlab --check

# 升级到模板指定的版本
./upgrade.sh ./swanlab

# 指定版本升级，或使用本机镜像离线升级
./upgrade.sh ./swanlab --version 3.7.0
./upgrade.sh ./swanlab --offline

# 根据升级输出的备份目录回滚业务版本
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<时间戳>
```

升级开始前会备份配置。自定义 Compose 配置（例如镜像覆盖）应放在运行目录的 `docker-compose.override.yaml` 中，常规升级会保留该文件。

如果当前 docker-v2 部署使用外接数据服务，升级或回滚都会切换到本地数据服务。外接数据不会被删除，也不会自动导入。此后升级和回滚继续使用本地数据服务，即使选用切换前的备份也不会重新连接外接服务。原连接配置保存在运行目录的 `backups/pre-upgrade-<时间戳>/.env` 或 `backups/pre-rollback-<时间戳>/.env` 中。
