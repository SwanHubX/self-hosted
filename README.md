<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="readme_files/swanlab-logo-single-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="readme_files/swanlab-logo-single.svg">
  <img alt="SwanLab" src="readme_files/swanlab-logo-single.svg" width="70" height="70">
</picture>

<h1>SwanLab Self-Hosted</h1>

SwanLab 私有化部署方案，支持 Docker Compose、Kubernetes 及纯离线环境部署

<a href="https://swanlab.cn">🔥 SwanLab Online</a> · <a href="https://docs.swanlab.cn/self_host/kubernetes/deploy.html">📃 部署文档</a> · <a href="https://github.com/SwanHubX/self-hosted/issues">反馈问题</a> · <a href="https://hub.docker.com/search?q=swanlab">Docker Hub</a>

中文 / [English](./README_EN.md)

</div>

## 📖 目录

- [🚄 快速部署](#-快速部署)
- [🖼️ 镜像拉取](#-镜像拉取)
- [🚀 版本升级](#-版本升级)
- [🌟 版本更新日志](#-版本更新日志)
- [🔌 SDK 版本兼容性](#-sdk-版本兼容性)
- [📚 更多资源](#-更多资源)

<br>

## 🚄 快速部署

### Docker-v2 部署（推荐）

推荐使用 `docker-v2`：支持业务服务多副本、Vector 指标管道，数据层可按需外接。

```bash
git clone https://github.com/swanhubx/self-hosted.git
cd self-hosted/docker-v2
./install.sh
```

安装完成后访问 `http://<服务器 IP>:8000`。扩缩容、外接数据库、离线部署等操作详见 [docker-v2/README.md](./docker-v2/README.md)；存量服务迁移见 [迁移说明](./docker-v2/README.md#7-旧版-docker-部署实例迁移)。

### Docker Compose 单实例部署（旧版）

适用于单机中小规模团队快速部署。详细配置说明请参考 [docker/README.md](./docker/README.md) 或 [Docker 部署文档](https://docs.swanlab.cn/self_host/docker/deploy.html)。

```bash
git clone https://github.com/swanhubx/self-hosted.git
cd self-hosted/docker
```

- **中国大陆镜像源（默认）：**
  ```bash
  ./install.sh
  ```
- **Docker Hub 镜像源（海外）：**
  ```bash
  ./install-dockerhub.sh
  ```

### Kubernetes 部署

适用于生产级高可用集群部署，请参考 [Kubernetes 部署文档](https://docs.swanlab.cn/self_host/kubernetes/deploy.html)。

<br>

## 🖼️ 镜像拉取

部署或升级前可先拉取镜像，减少升级停机时间；离线环境可打包后拷贝到目标机器。

```bash
cd self-hosted/scripts

./pull-images.sh --v2         # 拉取 docker-v2 全部镜像
./pull-images.sh --v2 --list  # 只查看镜像清单，不执行拉取
./pull-images.sh --v2 --save  # 拉取并打包为 swanlab_images.tar（离线部署）

./pull-images.sh              # 旧版 docker（fluent-bit 架构）镜像
```

- 镜像 tag 与 `docker-v2/.env.example` 的 `SWANLAB_VERSION` 对应；升级前先 `git pull` 更新脚本中的镜像清单
- `docker-v2/upgrade.sh` 与旧版 `docker/upgrade.sh` 会在重启前先拉取镜像；拉取失败时，docker-v2 回退校验本地镜像，齐全才继续，旧版直接中止。两种情况下现有服务都保持运行
- 离线机器加载：`docker load -i swanlab_images.tar`

<br>

## 🚀 版本升级

### Docker-v2 部署升级

拉取最新仓库代码后，进入 `docker-v2` 目录执行升级脚本：

```bash
git pull
cd docker-v2
./upgrade.sh ./swanlab
```

`./swanlab` 为默认运行目录，安装时自定义请替换。升级会短暂中断服务，支持 `--check` 预检与 `--rollback` 回滚，详见 [docker-v2/README.md](./docker-v2/README.md#6-升级与回滚)。

### 旧版单实例部署升级

拉取最新仓库代码后，进入 `docker` 目录执行升级脚本即可无缝更新并重启服务：

```bash
git pull
cd docker
./upgrade.sh
```

> 💡 **镜像源迁移提示（`< v3.3.0` 升级必读）**：自 `v3.3.0` 起，基础设施与应用镜像统一托管至 `repo.swanlab.cn`。首次从旧版本升级时，脚本会自动改写 `docker-compose.yaml` 中的镜像地址并重新拉取镜像；升级完成后可执行 `docker image prune` 清理旧镜像。

<br>

## 🌟 版本更新日志

> 🤔**如何从旧版本升级**：同步项目仓库后，执行 `cd docker && ./upgrade.sh` 可升级至 `v3.7.0` 版本

**v3.7.0 (2026.12.02)**

- 🖥️ 训练页面布局更新，调整为 「表格」、「图表」、「详情」三个标签页，支持按需切换
- 🗂️ 支持从「浏览指标」入口目录添加图表至仪表盘
- 📊 修复了一些图表缩放同步问题

**v3.6.4 (2026.11.18)**

- 🎬 `swanlab.Video` 图表支持 `mp4` 格式文件，参考 [swanlab.Video-API文档](https://docs.swanlab.cn/api/py-video.html)
- 🐞 修复了新版多视图看板分组交互的一些问题

**v3.6.0 (2026.11.11)**

- 📊 新增 `swanlab.Histogram` 参数分布图，支持传入模型梯度等参数统计数值分布
- ⚙️ 新增分区设置与图表排序
- 🗂️ 新增指标目录，支持以树状目录逐层浏览指标，让指标层级更清晰
- 🐞 使用 WASM 修复了一些图表交互性能问题

**v3.5.0 (2026.10.13)**

- 📊 新增实验聚焦功能，悬停对应图例或实验可以自动高亮
- 🦜 优化侧边栏实验置顶功能，支持更灵活的实验筛选方式
- 📉 新增实验分组聚合设置
- 🐞 修复折线图遇到 ±1e308 极端数值时的渲染异常

**v3.4.0 (2026.09.17)**

- 📊 新增 「快速创建图表」功能，可以在视图中提高图表配置效率
- 📊 每个视图现支持生成独立 URL，方便分享
- 👥 「添加对比实验」现支持选择协作者项目中的实验

**v3.3.0 (2026.09.01)**

> ⚠️ **注意**: 本次升级统一使用 repo.swanlab.cn 管理基础设施和应用镜像，首次升级会自动改写 `docker-compose.yaml` 中的镜像引用并重新拉取全部镜像，旧镜像可通过 `docker image prune` 清理

- 📊 新增「指标表达式」功能，支持对多个指标进行计算与组合，并将计算结果进行可视化
- ⚙️ 新增 [swanlab.define_metric()](https://docs.swanlab.cn/api/py-define_metric.html) API，支持在记录指标前定义图表行为，包括自定义 X 轴、图表分组等。
- 🐞 修复仅有项目写入权限的用户，在项目已存在时初始化报错 403 的问题，现在会先查询项目，仅在项目不存在时创建项目

<details><summary>完整更新日志</summary>

**v3.2.0 (2026.08.24)**

- 🗑 新增「回收站」功能，被删除的项目和实验将进入回收站，支持恢复或彻底清理
- 🔬 新增跨项目对比实验，支持添加其他项目中的实验作为对比实验
- 🐞 修复系统图表无法隐藏空图表的问题
- 🐞 修复在对比视图中修改实验颜色后，单实验视图颜色未同步更新的问题

**v3.1.1 (2026.08.04)**

- 📉 新增跨项目对比实验
- 📈 置顶实验数量上限提升至 20 ，折线图最多可显示的实验或分组数量提升至 25

**v3.1.0 (2026.07.29)**

- 📊：支持 NaN 数据点显示，新增分组聚合上限提示
- 🐞：修复了多视图版本空图表无法隐藏的问题

**v3.0.0 (2026.07.21)**

- 📊 全新多视图交互看板上线，需要搭配 SwanLab ≥ 0.9.0+ SDK 使用

**v2.8.1 (2026.06.15)**

- 新特性：支持 HTML 图表
- 优化：当搜索实验时，图表对比视图同时变化
- 优化：提高了对 v0.8.0 SDK的适配性
- 部署：支持 [Promethus监控方案](https://docs.swanlab.cn/self_host/kubernetes/monitor-logging.html)

**v2.8.0 (2026.05.29)**

- 修复了部分已知问题。

**v2.7.4 (2026.04.27)**

- 发布项目收藏，修复了部分已知问题

**v2.7.3 (2026.04.08)**

- 支持实验收藏、基线实验、保存文件等新功能

**v2.7.1 (2026.03.06)**

- 修复部分已知问题

**v2.7.0 (2026.01.29)**

- 优化大规模实验以及大批量指标场景下的渲染性能

**v2.6.3 (2026.01.19)**

- 添加心跳探测，优化图表的渲染性能

**v2.6.2 (2025.12.19)**

- 修复部分已知问题，同步云服务更新，支持 swanlab sdk v0.7.4

**v2.5.1 (2025.12.10)**

- 允许将 minio 替换为其他兼容 S3 协议的对象存储服务

**v2.5.0 (2025.12.5)**

- 为商业版开发了更全面的管理看板

**v2.4 (2025.11.24)**

- 不再需要开放 minio 的 9000 端口
- 折线图的数据点携带时间戳信息

**v2.3 (2025.11.17)**

- 支持实验分组

**v2.2 (2025.11.6)**

- 支持折线图 x 轴自定义

**v2.1 (2025.9.30)**

- 上线图表视图全新UI
- 同步到最新的公有云版功能

**v2.0 (2025.9.1)**

- 更新权限系统

**v1.3 (2025.7.8)**

- 同步到最新的公有云版功能

**v1.2 (2025.5.30)**

- Feature: 上线折线图创建和编辑功能，配置图表功能增加数据源选择功能，支持单张图表显示不同的指标
- Feature: 支持在实验添加Tag标签
- Feature: 支持折线图Log Scale；支持分组拖拽；增加swanlab.OpenApi开放接口
- Feature: 新增「默认空间」和「默认可见性」配置，用于指定项目默认创建在对应的组织下
- Optimize: 优化大量指标上传导致部分数据丢失的问题
- Optimize: 大幅优化指标上传的性能问题
- BugFix: 修复实验无法自动关闭的问题

**v1.1 (2025.4.27)**
swanlab相关镜像已更新至v1.1版本，初次使用的用户直接运行`install.sh` 即可享用v1.1版本，原v1版本用户可直接运行`docker/upgrade.sh`对`docker-compose.yaml`进行升级重启。
</details>

<br>

## 🔌 SDK 版本兼容性

私有化部署服务端版本与 Python SDK（[`swanlab`](https://github.com/SwanHubX/SwanLab)）的兼容矩阵如下：

| 私有化版本 | 支持的 SDK 版本              |
| ---------- | ---------------------------- |
| v3.7.0     | v0.7.6 ~ v0.10.6             |
| v3.6.4     | v0.7.6 ~ v0.10.6             |
| v3.6.0     | v0.7.6 ~ v0.10.5             |
| v3.5.0     | v0.7.6 ~ v0.10.4             |
| v3.4.0     | v0.7.6 ~ v0.10.4             |
| v3.3.0     | v0.7.6 ~ v0.10.4             |
| v3.2.0     | v0.7.6 ~ v0.9.x              |
| v3.1.1     | v0.7.6 ~ v0.9.x              |
| v3.1.0     | v0.7.4 ~ v0.9.x              |
| v3.0.0     | v0.7.6 ~ v0.9.x              |
| v2.8.1     | v0.7.6 ~ v0.8.4              |
| v2.8.0     | v0.7.6 ~ v0.8.4              |
| v2.7.4     | v0.7.4 ~ v0.7.20             |
| v2.7.3     | v0.7.4 ~ v0.7.20             |
| v2.7.1     | v0.7.4 ~ v0.7.20             |
| v2.7.0     | v0.7.4 ~ v0.7.20             |
| v2.6.3     | v0.7.4 ~ v0.7.20             |
| v2.6.2     | v0.7.4 ~ v0.7.20             |
| v2.5.0     | v0.6.0 ~ v0.7.3              |
| v2.4       | v0.6.0 ~ v0.7.3              |
| v2.3       | v0.6.0 ~ v0.7.3              |
| v2.2       | v0.6.0 ~ v0.7.3 (除分组功能) |
| v2.1       | v0.6.0 ~ v0.7.3 (除分组功能) |
| v2.0       | v0.6.0 ~ v0.7.3 (除分组功能) |
| v1.3       | v0.6.0 ~ v0.7.3 (除分组功能) |
| v1.2       | v0.6.0 ~ v0.6.4              |
| v1.1       | v0.6.0 ~ v0.6.4              |

<br>

## 📚 更多资源

- [纯离线环境部署指南](https://docs.swanlab.cn/self_host/docker/offline-deployment.html)
- [阿里云计算巢部署](https://docs.swanlab.cn/self_host/alibabacloud-computenest.html)
- [腾讯云云应用部署](https://docs.swanlab.cn/self_host/tencentcloud-app.html)
- [常见问题 (FAQ)](https://docs.swanlab.cn/self_host/kubernetes/faq.html)
