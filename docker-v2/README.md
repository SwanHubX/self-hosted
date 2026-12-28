# SwanLab Docker v2 部署

这份文档用于在一台已安装 Docker Compose 的机器上部署和维护 SwanLab。所有命令都在本目录执行。

## 使用前确认

- Docker 已安装并可以运行
- Docker Compose v5 或更高版本
- 服务器有足够的磁盘空间
- 如果使用外部 PostgreSQL、Redis、ClickHouse 或对象存储，提前准备好连接信息

## 首次部署

### 1. 交互式安装

```bash
cd self-hosted/docker-v2
./install.sh
```

脚本会询问运行目录、端口、版本、数据目录和外部服务。默认运行目录是 `./swanlab`。

安装完成后，访问安装时设置的地址，或查看运行目录中的配置确认端口。

### 2. 离线安装

先在有网络的机器准备并加载目标版本镜像，再执行：

```bash
./install.sh --offline
```

## 查看状态

不传运行目录时，脚本会依次检查默认位置 `docker-v2/swanlab` 和 `docker/swanlab`。两个目录都存在时会全部检查：

```bash
./check.sh
```

也可以只检查指定目录：

```bash
./check.sh /path/to/swanlab
```

## 修改部署配置

### 查看当前配置

```bash
./configure.sh --status
```

### 调整 Vector 实例数

```bash
./configure.sh --vector 2
```

### 切换外部服务

```bash
./configure.sh
```

脚本会逐项询问 PostgreSQL、Redis、ClickHouse 和对象存储的使用方式。变更前会备份 `.env`，确认后才会重建受影响的服务。

## 升级与回滚

升级必须在交互终端中执行，并人工确认。非交互环境不能执行正式升级。

```bash
# 升级前检查，不修改部署
./upgrade.sh --check

# 升级到当前模板中的版本
./upgrade.sh

# 指定版本或使用离线镜像
./upgrade.sh --version 3.7.0
./upgrade.sh --offline
```

升级前会备份配置。需要回滚时，使用升级输出的备份目录：

```bash
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<时间戳>
```

> **3.7.0 之前版本升级注意事项**
>
> `upgrade.sh` 会识别旧版 Docker 部署（使用 docker/install.sh 部署），并在原运行目录中迁移到 docker-v2。迁移会停止服务，请安排维护窗口并人工确认。迁移不移动运行目录，也不复制到新的目标目录。
>
> 迁移和回滚只处理配置文件，不包含 PostgreSQL、ClickHouse、Redis 或对象存储的数据快照。回滚配置不会撤销数据库迁移，也不会恢复数据。需要可靠回退时，请提前单独备份数据。

## 运行目录中的重要文件

- `.env`：当前生效的配置
- `docker-compose.yaml`：服务编排文件
- `docker-compose.vector.yaml`：Vector 实例编排文件
- `config/`：服务配置
- `backups/`：升级和配置变更产生的配置备份

运行中的服务使用运行目录中的文件。修改配置后，请使用 `configure.sh` 或在运行目录执行 Docker Compose 命令。
