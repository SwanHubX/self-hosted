<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../readme_files/swanlab-logo-single-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="../readme_files/swanlab-logo-single.svg">
  <img alt="SwanLab" src="../readme_files/swanlab-logo-single.svg" width="70" height="70">
</picture>

<h1>SwanLab Self-Hosted</h1>

[简体中文](./README.md) / English

</div>

`docker-v2` is the new Docker Compose-based self-hosted deployment. Compared with the [legacy single-instance Docker setup](../docker/README_EN.md), it supports **multiple service replicas**, a **high-performance Vector metrics pipeline**, and **optional external database and object storage configuration**.

## Table of Contents

- [1. Requirements](#1-requirements)
- [2. Quick Deployment](#2-quick-deployment)
- [3. Intranet Deployment](#3-intranet-deployment)
- [4. Environment Variables](#4-environment-variables)
- [5. Daily Operations and Scaling](#5-daily-operations-and-scaling)
- [6. Upgrade and Rollback](#6-upgrade-and-rollback)
- [7. Migrating a Legacy Docker Deployment](#7-migrating-a-legacy-docker-deployment)

---

## 1. Requirements

| Item                | Requirement            | Notes                                                                                                                                                             |
| ------------------- | ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Docker Engine**   | `>= 20.10`             | Install with [`../scripts/install-docker.sh`](../scripts/install-docker.sh)                                                                                       |
| **Docker Compose**  | **`>= v5.0`**          | Requires Compose 5.0+ to merge same-name services via `include`; older versions fail with `conflicts with imported resource`. Upgrade with your package manager or [`../scripts/install-docker-compose.sh`](../scripts/install-docker-compose.sh) |
| **Resources**       | **`>= 4 vCPU / 8 GB`** | Minimum; increase CPU and memory for high load or many concurrent experiments                                                                                     |
| **Free disk space** | **`>= 50 GiB`**        | Data partition; by default each Vector instance needs 40 GiB for its buffer (4 × 10 GiB), plus 40 GiB per additional instance; tune with `VECTOR_BUFFER_MAX_SIZE` |
| **Network port**    | `8000` by default      | Web entry point; customize with `-p`                                                                                                                              |

---

## 2. Quick Deployment

> **⚠️ Note**: `docker-v2/` is a template directory. Do not run `docker compose up -d` here. Use `install.sh` to generate a run directory (default `./swanlab`).

### 2.1 Install

```bash
git clone https://github.com/SwanHubX/self-hosted.git

cd self-hosted/docker-v2

# Interactive installation (recommended); the script prompts for the run directory, port, and external services
./install.sh
```

**Parameters:**

| Parameter               | Default     | Description                                                                                                    |
| ----------------------- | ----------- | -------------------------------------------------------------------------------------------------------------- |
| `[run directory]`       | `./swanlab` | First positional argument; stores the generated `.env`, `docker-compose.yaml` and `docker-compose.vector.yaml` |
| `-d <path>`             | `./data`    | Data directory (relative to the run directory, or absolute)                                                    |
| `-p <port>`             | `8000`      | Gateway port                                                                                                   |
| `-s`                    | off         | Skip prompts and deploy all data services locally                                                              |
| `-e, --env-file <file>` | auto        | Use a custom `.env` file; defaults to `docker-v2/.env` if present, otherwise `.env.example`                    |
| `-o, --offline`         | off         | Intranet mode: skip `pull` and verify that all required images are available locally                           |

### 2.2 Verify and Access

- **Browser**: `http://<server-ip>:<port>` (default `http://localhost:8000`)
- **Health check**:
  ```bash
  ./check.sh ./swanlab
  ```

**Run directory layout (`swanlab/`):**

```text
swanlab/
├── .env                          # Environment configuration and secrets (mode 600)
├── docker-compose.yaml           # Main compose file (overwritten on upgrade; do not edit)
├── docker-compose.vector.yaml    # Vector instances (rendered from VECTOR_REPLICAS; do not edit)
├── docker-compose.override.yaml  # [Optional] Custom overrides (preserved across upgrades and rollbacks)
├── config/                       # Traefik and Vector configuration
├── backups/                      # Backups for upgrades, migrations and configuration changes
└── data/                         # postgres / redis / clickhouse / minio / vector-1..vector-N
```

### 2.3 Customize Config Before Installing

To change defaults (port, data path, replica counts, Vector buffer size, external databases, etc.) before installing, copy `.env.example` to `.env`, edit it, and run `install.sh`:

```bash
cp .env.example .env      # next to install.sh
vi .env                   # e.g. lower Vector buffer: VECTOR_BUFFER_MAX_SIZE=2147483648
./install.sh              # reads .env automatically (non-interactive) and moves it into the run directory
```

- Without `.env`, `install.sh` uses defaults from `.env.example` and runs interactively. With `docker-v2/.env` (or `-e <file>`), it installs directly using that file.
- Once installed, `docker-v2/.env` is moved into the run directory (default `./swanlab/.env`) so only one `.env` remains. Edit that file for any later changes (external files passed via `-e` are not deleted).
- You only need to change the values you care about — missing keys are filled from `.env.example`, and `-d` / `-p` flags take precedence over `.env`.
- Empty local passwords are generated automatically, `DOCKER_SOCKET_PATH` is auto-detected when empty, and local data containers are disabled automatically when external connection settings are provided.

---

## 3. Intranet Deployment

1. **Pull and bundle the images on a host with internet access**:

```bash
cd self-hosted/scripts
./pull-images.sh --v2 --save   # produces swanlab_images.tar
```

2. **Transfer the bundle to the intranet host**: copy the `self-hosted` repository and `swanlab_images.tar` there.
3. **Load the images and install**: ensure Docker is installed on the target host, then run:

```bash
docker load -i swanlab_images.tar
cd self-hosted/docker-v2
./install.sh
```

---

## 4. Environment Variables

### 4.1 Common Environment Variables

These variables live in `.env` inside the run directory and take effect after `docker compose up -d`. They can also be set before installing (see [2.3 Customize Config Before Installing](#23-customize-config-before-installing)).
Exception: `VECTOR_REPLICAS` requires re-rendering the Vector service file; see [5. Daily Operations and Scaling](#5-daily-operations-and-scaling).

| Variable                 | Default       | Description                                                                                             |
| ------------------------ | ------------- | ------------------------------------------------------------------------------------------------------- |
| `SWANLAB_VERSION`        | `3.7.0`       | Application image version (updated with every release)                                                  |
| `EXPOSE_PORT`            | `8000`        | Gateway port                                                                                            |
| `DATA_PATH`              | `./data`      | Data directory                                                                                          |
| `PUBLIC_HOST`            | empty         | Public hostname (e.g. `https://swanlab.example.com`)                                                    |
| `SERVER_REPLICAS` etc.   | `<number>`    | Replica count for each SwanLab service                                                                  |
| `VECTOR_REPLICAS`        | `1`           | Vector instance count (each has its own buffer directory; re-render with `configure.sh` after changing) |
| `VECTOR_BUFFER_MAX_SIZE` | `10737418240` | Disk buffer limit per ClickHouse sink in bytes (10 GiB by default; each instance has 4 sinks)           |
| `DOCKER_SOCKET_PATH`     | auto-detected | Docker socket path (standard Docker / Rootless / OrbStack)                                              |

### 4.2 External Database Services (PostgreSQL / Redis / ClickHouse / S3)

SwanLab's infrastructure services can run as local containers, external instances, or a mix of both:

- **Configure during installation**: run `./install.sh` and follow the prompts.
- **Change after installation**: use `./configure.sh <run-directory>` (`--status` shows the current setup without changing it).

```bash
./configure.sh ./swanlab --status   # show the current setup
./configure.sh ./swanlab            # interactive change (backs up .env and recreates the affected containers)
./configure.sh ./swanlab --vector 2 # change only the Vector instance count
```

**Prompt behavior:**

- For each service, choose `1` for a local container or `2` for an external instance. Press Enter to keep the current setting; only the services you change are switched.
- Values in `[brackets]` are the current `.env` values; press Enter to keep them. For the Vector instance count, enter a number (1 or greater).
- For external S3, the script prompts for the endpoint, public and private bucket names, access key and secret key, region, public hostname, SSL, port, and path-style addressing (choose `y` for MinIO-compatible storage).
- Switching only rewrites `.env` and recreates the affected containers. Local data containers replaced by external services are stopped and removed; their data directories are preserved so you can switch back.
- The script manages `COMPOSE_PROFILES`; do not edit it manually.

**Variables for external services:**

| Service    | Variables                                                                                                                                      |
| ---------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| PostgreSQL | `DATABASE_URL`; `DATABASE_URL_REPLICA` (read replica, optional)                                                                                |
| Redis      | `REDIS_URL`                                                                                                                                    |
| ClickHouse | `CLICKHOUSE_HOST`, `CLICKHOUSE_HTTP_PORT`, `CLICKHOUSE_TCP_PORT`, `CLICKHOUSE_DATABASE`, `CLICKHOUSE_USER`, `CLICKHOUSE_PASSWORD`              |
| S3         | `SS_STORAGE_TYPE=remote`; `S3_PUBLIC_*` / `S3_PRIVATE_*` (ENDPOINT, REGION, BUCKET, DOMAIN, ACCESS_KEY, SECRET_KEY, PORT, USE_SSL, PATH_STYLE) |

> 📌 **Note**: `configure.sh` only changes connection settings and the Vector instance count; it **does not migrate data**. Create the external databases and S3 buckets (bucket names are customizable) before switching.

---

## 5. Daily Operations and Scaling

- **Health check**: `./check.sh ./swanlab` (exit code `0` = healthy, `1` = failure, `2` = directory missing)
- **Logs**: `cd ./swanlab && docker compose logs -f <service>`
- **Service replicas**: edit `SERVER_REPLICAS` / `AUTH_REPLICAS` / `HOUSE_REPLICAS` / `NEXT_REPLICAS` in `.env`, then run `docker compose up -d`
- **Vector instances**: each instance has its own buffer directory; **do not use `--scale`**. The instance count is set by `VECTOR_REPLICAS` in `.env`,
  but the container definitions must first be rendered into `docker-compose.vector.yaml`; use `configure.sh` instead of editing `.env` alone:

  ```bash
  ./configure.sh ./swanlab --vector 2   # scale out to 2 instances
  ./configure.sh ./swanlab              # interactive: change external services and instance count together
  ./configure.sh ./swanlab --status     # show the current instance count
  ```

  - Adding instances: new instances start with their own buffer directory and are added to the gateway load balancer automatically
  - Removing instances: the script pauses House, waits for Vector to finish sending buffered metrics, then removes the extra containers; `data/vector-N` directories are kept and no metrics are lost
  - Each instance uses about 40 GiB for buffering by default (4 × 10 GiB), adjustable via `VECTOR_BUFFER_MAX_SIZE`; make sure there is enough free disk space before scaling up (`install.sh`, `check.sh`, and `upgrade.sh` check against the configured size)

---

## 6. Upgrade and Rollback

An upgrade causes a brief service interruption. Run it in a maintenance window and notify users in advance.

```bash
# 1. Pre-flight check (read-only)
./upgrade.sh ./swanlab --check

# 2. Run the upgrade (backs up the configuration, waits for Vector to finish sending buffered metrics, and runs database migrations; VECTOR_REPLICAS is unchanged)
./upgrade.sh ./swanlab
./upgrade.sh ./swanlab -o              # intranet mode (skip pulls)
./upgrade.sh ./swanlab --version 3.7.0 # target version

# 3. Roll back manually if needed (restores configuration and image versions, leaves the database untouched)
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<timestamp>/
```

> The upgrade does not roll back automatically. If a step fails, it keeps the configuration backup and exits; whether to roll back is up to you.
>
> Rollback only restores configuration and image versions; it does not touch the database. The schema stays forward-compatible, so the previous version keeps working after a rollback.

---

## 7. Migrating a Legacy Docker Deployment

Migrate a legacy `docker/` (fluent-bit) deployment to `docker-v2` with minimal downtime.

- **Prerequisites**: the legacy containers must be running and healthy. If you need external services, run `migrate.sh` first, then use `configure.sh` to switch to them.
- **Argument**: pass the **run directory** created by the legacy installer (usually `swanlab`, containing `.env`, `docker-compose.yaml` and `data/`), not the `docker/` template directory in the repository.
- **Scope**: only migrations from an all-local legacy deployment to an all-local docker-v2 deployment are supported. If the legacy deployment already uses external services, automatic migration is not supported. Migrate first, then switch to the external services with `configure.sh`.
- **Redis persistence conversion**: the script runs `CONFIG GET appendonly` while the legacy instance is online. For an RDB-only instance, it enables AOF online and waits for the initial rewrite before downtime. After stopping House/server it runs `SAVE`, then checks the Redis DB0 key count after starting the new stack to prevent an empty-database startup. The initial rewrite can increase disk I/O and memory usage; use a maintenance window and reserve sufficient resources.
- **Rollback boundary**: migration snapshots contain configuration files only, not PostgreSQL, ClickHouse, MinIO, or Redis data snapshots. Restoring the legacy compose/.env files does not roll back database schemas or data.

```bash
./migrate.sh <path_to_swanlab>                            # in-place migration (database files stay in place)
./migrate.sh <path_to_swanlab>  --to <new_swanlab_path>   # migrate to a new directory (copies data, keeps the old directory)
```

After confirming the new deployment is stable, remove the legacy data volumes:

```bash
docker volume rm swanlab-house fluent-bit
```
