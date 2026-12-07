<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="readme_files/swanlab-logo-single-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="readme_files/swanlab-logo-single.svg">
  <img alt="SwanLab" src="readme_files/swanlab-logo-single.svg" width="70" height="70">
</picture>

<h1>SwanLab Self-Hosted</h1>

Deploy SwanLab on your own infrastructure with Docker Compose, Kubernetes, or in environments without internet access

<a href="https://swanlab.cn">🔥 SwanLab Online</a> · <a href="https://docs.swanlab.cn/en/self_host/kubernetes/deploy.html">📃 Documentation</a> · <a href="https://github.com/SwanHubX/self-hosted/issues">Report an Issue</a> · <a href="https://hub.docker.com/search?q=swanlab">Docker Hub</a>

[中文](./README.md) / English

</div>

## 📖 Table of Contents

- [🚄 Quick Start](#-quick-start)
- [🖼️ Pulling Images](#-pulling-images)
- [🚀 Upgrading](#-upgrading)
- [🌟 Release Notes](#-release-notes)
- [🔌 SDK Compatibility](#-sdk-compatibility)
- [📚 Resources](#-resources)

<br>

## 🚄 Quick Start

### Docker-v2 Deployment (Recommended)

We recommend `docker-v2` for multi-replica services with a Vector metrics pipeline and optional external data services.

```bash
git clone https://github.com/swanhubx/self-hosted.git
cd self-hosted/docker-v2
./install.sh
```

Once installed, open `http://<server-ip>:8000`. See [docker-v2/README_EN.md](./docker-v2/README_EN.md) for scaling, external databases, intranet deployment, and [migration of existing deployments](./docker-v2/README_EN.md#7-migrating-a-legacy-docker-deployment).

### Docker Compose Single-Instance Deployment (Legacy)

Recommended for single-node deployments and small-to-medium teams. See [docker/README_EN.md](./docker/README_EN.md) and the [Docker Deployment Guide](https://docs.swanlab.cn/en/self_host/docker/deploy.html) for configuration details.

```bash
git clone https://github.com/swanhubx/self-hosted.git
cd self-hosted/docker
```

- **Global (Docker Hub):**
  ```bash
  ./install-dockerhub.sh
  ```
- **China mainland (mirror registry):**
  ```bash
  ./install.sh
  ```

### Kubernetes

For production-grade, high-availability cluster deployments, refer to the [Kubernetes Deployment Guide](https://docs.swanlab.cn/en/self_host/kubernetes/deploy.html).

<br>

## 🖼️ Pulling Images

Pull images ahead of deployment or upgrade to reduce downtime. For intranet environments or hosts without internet access, bundle the images and copy the archive to the target host.

```bash
cd self-hosted/scripts

./pull-images.sh --v2         # pull all docker-v2 images
./pull-images.sh --v2 --list  # print the image list only
./pull-images.sh --v2 --save  # pull and save to swanlab_images.tar (for intranet deployment)

./pull-images.sh              # legacy docker (fluent-bit) images
```

- Image tags match `SWANLAB_VERSION` in `docker-v2/.env.example`; run `git pull` first so the script's image list matches the target release
- Both `docker-v2/upgrade.sh` and the legacy `docker/upgrade.sh` pull images before restarting. If a pull fails, docker-v2 falls back to locally available images and proceeds only when all required images are present; the legacy script aborts. In both cases, running services are left untouched.
- Load the bundle on the target host: `docker load -i swanlab_images.tar`

<br>

## 🚀 Upgrading

### Docker-v2 Deployment Upgrade

Pull the latest changes and run the upgrade script from the `docker-v2` directory:

```bash
git pull
cd docker-v2
./upgrade.sh ./swanlab
```

`./swanlab` is the default run directory — replace it if you installed elsewhere. The upgrade briefly interrupts service; use `--check` for a dry run and `--rollback` to revert (see [docker-v2/README_EN.md](./docker-v2/README_EN.md)).

### Legacy Single-Instance Deployment Upgrade

Pull the latest changes and run the upgrade script in the `docker` directory to perform an in-place upgrade:

```bash
git pull
cd docker
./upgrade.sh
```

> 💡 **Registry migration note (when upgrading from `< v3.3.0`):** Starting with `v3.3.0`, all infrastructure and application images are hosted under `repo.swanlab.cn`. During your first upgrade from an earlier release, `upgrade.sh` will automatically update the image references in `docker-compose.yaml` and pull the new images. You can clean up legacy images afterward with `docker image prune`.

<br>

## 🌟 Release Notes

> 🤔 **How to upgrade from an old version**:After syncing the project repository, run `cd docker && ./upgrade.sh` to upgrade to version `v3.7.0`

**v3.7.0 (2026.12.02)**

- 🖥️ The training page now has three tabs — Table, Chart, and Details — so you can switch between them as needed
- 🗂️ You can now add charts to the dashboard from the Browse Metrics directory
- 📊 Fixed several chart zoom sync issues

**v3.6.4 (2026.11.18)**

- 🎬 `swanlab.Video` chart now supports mp4 format files. See [swanlab.Video-API-Docs](https://docs.swanlab.cn/en/api/py-video.html)
- 🐞 Fixed several issues with the grouping interaction in the new multi-view dashboard

**v3.6.0 (2026.11.11)**

- 📊 Added swanlab.Histogram parameter distribution chart, supporting passing in statistical numerical distributions of parameters such as model gradients.
- ⚙️ Added partition settings and chart sorting.
- 🗂️ Added metric directory, supporting browsing metrics layer by layer in a tree-structured directory, making the metric hierarchy clearer.
- 🐞 Fixed some chart interaction performance issues using WASM.

**v3.5.0 (2026.10.13)**

- 📊 Added an experiment focus feature: hovering over a legend or experiment automatically highlights it.
- 🦜 Optimized the experiment pinning feature in the sidebar, supporting more flexible experiment filtering methods.
- 📉 Added experiment group aggregation settings.
- 🐞 Fixed rendering anomalies in line charts when encountering extreme values of ±1e308.

**v3.4.0 (2026.09.17)**

- 📊 Added "Quick Create Chart" feature to improve chart configuration efficiency within views.
- 📊 Added independent URLs for each view to facilitate sharing.
- 👥 "Add Comparison Experiment" now supports selecting experiments from collaborators' projects.

**v3.3.0 (2026.09.01)**

- 📊 Added the "Metric Expression" feature, which supports calculating and combining multiple metrics, and visualizing the calculation results.
- ⚙️ Added the [swanlab.define_metric()](https://docs.swanlab.cn/en/api/py-define_metric.html) API, which allows defining chart behaviors before logging metrics, including customizing the X-axis, chart grouping, etc.
- 🐞 Fixed an issue where users with project write-only permissions encountered a 403 error when initializing if the project already existed. Now the system will first query the project and only create it if it does not exist.

<details><summary>Full Changelog</summary>

**v3.2.0 (2026.08.24)**

- 🗑 Added Recycle Bin feature. Deleted projects and experiments will be moved to the Recycle Bin, supporting restoration or permanent deletion.
- 🔬 Added cross-project experiment comparison. Experiments from other projects can be added for comparison.
- 🐞 Fixed an issue where empty system charts could not be hidden.
- 🐞 Fixed an issue where the experiment color change in comparison view was not synced to the single experiment view.

**v3.1.1 (2026.08.04)**

- 📉 Support "Import Runs" for cross-project comparison experiments
- 📈 The maximum number of pinned experiments has been increased to 20; the maximum number of experiments/groups displayable in line charts has been increased to 25

**v3.1.0 (2026-07-29)**

- 📊: Added support for displaying NaN data points; added a prompt for the group aggregation limit
- 🐞: Fixed an issue where empty charts could not be hidden in multi-view mode

**v3.0.0 (2026.07.21)**

- 📊 New multi-view interactive dashboard online, requires SwanLab ≥ 0.9.0+ SDK

**v2.8.1 (2026.06.15)**

- Feature: Support HTML charts
- Optimize: When searching experiments, the chart comparison view updates at the same time
- Optimize: Improve compatibility with SDK v0.8.0
- Deployment: Support the [Prometheus monitoring solution](https://docs.swanlab.cn/en/self_host/kubernetes/monitor-logging.html)

**v2.8.0 (2026.05.29)**

- Fix some known issues.

**v2.7.4 (2026.04.27)**

- Release project favorites and fix some known issues

**v2.7.3 (2026.04.08)**

- Support experiment favorites, baseline experiments, and file saving features

**v2.7.1 (2026.03.06)**

- Fix some known issues

**v2.7.0 (2026.01.29)**

- Optimize rendering performance in scenarios with large-scale experiments and high-volume metrics

**v2.6.3 (2026.01.19)**

- Add heartbeat detection, optimize the rendering performance of charts

**v2.6.2 (2025.12.19)**

- Fix known issues, sync cloud service updates, support swanlab sdk v0.7.4

**v2.5.1 (2025.12.10)**

- Allow replacing minio with other S3 protocol compatible object storage services

**v2.5.0 (2025.12.5)**

- Developed a more comprehensive management dashboard for enterprise edition

**v2.4 (2025.11.24)**

- No longer need to open port 9000 for minio
- Data points in line charts carry timestamp information

**v2.3 (2025.11.17)**

- Support experiment grouping

**v2.2 (2025.11.6)**

- Support custom x-axis for line charts

**v2.1 (2025.9.30)**

- Launch new chart view UI
- Sync to the latest public cloud version

**v2.0 (2025.9.1)**

- Update permission system

**v1.3 (2025.7.8)**

- Feature: Sync to the latest public cloud version

**v1.2 (2025.5.30)**

- Feature: Line chart creation and editing features launched; configure charts with data source selection, supporting multiple metrics in the same chart
- Feature: Add Tag feature for experiments
- Feature: Support Log Scale for line graphs; support drag-and-drop grouping; add swanlab.OpenApi open interfaces
- Feature: Added "Default Space" and "Default Visibility" settings to choose the default organization for new projects.
- Optimize: Fix data loss when uploading large amounts of metrics
- Optimize: Greatly improve the performance when uploading metrics
- BugFix: Fix the issue where some experiments cannot be automatically closed

**v1.1 (2025.4.27)**
SwanLab images have been updated to v1.1. Users who are deploying for the first time can directly run `install.sh` to access v1.1, and users of the original v1 version can directly run `docker/upgrade.sh` to update and restart the `docker-compose.yaml`.
</details>

<br>

## 🔌 SDK Compatibility

The table below lists the compatible [`swanlab`](https://github.com/SwanHubX/SwanLab) Python SDK versions for each self-hosted release:

| Self-hosted Version | Supported SDK Versions                    |
| ------------------- | ----------------------------------------- |
| v3.7.0              | v0.7.6 ~ v0.10.6                          |
| v3.6.4              | v0.7.6 ~ v0.10.6                          |
| v3.6.0              | v0.7.6 ~ v0.10.5                          |
| v3.5.0              | v0.7.6 ~ v0.10.4                          |
| v3.4.0              | v0.7.6 ~ v0.10.4                          |
| v3.3.0              | v0.7.6 ~ v0.10.4                          |
| v3.2.0              | v0.7.6 ~ v0.9.x                           |
| v3.1.1              | v0.7.6 ~ v0.9.x                           |
| v3.1.0              | v0.7.4 ~ v0.9.x                           |
| v3.0.0              | v0.7.6 ~ v0.9.x                           |
| v2.8.1              | v0.7.6 ~ v0.8.4                           |
| v2.8.0              | v0.7.6 ~ v0.8.4                           |
| v2.7.4              | v0.7.4 ~ v0.7.20                          |
| v2.7.3              | v0.7.4 ~ v0.7.20                          |
| v2.7.1              | v0.7.4 ~ v0.7.20                          |
| v2.7.0              | v0.7.4 ~ v0.7.20                          |
| v2.6.3              | v0.7.4 ~ v0.7.20                          |
| v2.6.2              | v0.7.4 ~ v0.7.20                          |
| v2.5.0              | v0.6.0 ~ v0.7.3                           |
| v2.4                | v0.6.0 ~ v0.7.3                           |
| v2.3                | v0.6.0 ~ v0.7.3                           |
| v2.2                | v0.6.0 ~ v0.7.3 (except grouping feature) |
| v2.1                | v0.6.0 ~ v0.7.3 (except grouping feature) |
| v2.0                | v0.6.0 ~ v0.7.3 (except grouping feature) |
| v1.3                | v0.6.0 ~ v0.7.3 (except grouping feature) |
| v1.2                | v0.6.0 ~ v0.6.4                           |
| v1.1                | v0.6.0 ~ v0.6.4                           |

<br>

## 📚 Resources

- [Deployment Without Internet Access](https://docs.swanlab.cn/en/self_host/docker/offline-deployment.html)
- [Alibaba Cloud Compute Nest Deployment](https://docs.swanlab.cn/en/self_host/alibabacloud-computenest.html)
- [Tencent Cloud Marketplace Deployment](https://docs.swanlab.cn/en/self_host/tencentcloud-app.html)
- [Frequently Asked Questions (FAQ)](https://docs.swanlab.cn/en/self_host/kubernetes/faq.html)
