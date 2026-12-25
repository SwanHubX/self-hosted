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

For a first deployment, start with Section 2. Sections 5, 6, and 7 cover day-to-day changes, upgrades, and migration from the legacy deployment.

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
| **Free disk space** | **`>= 50 GiB` recommended** | On the partition containing `DATA_PATH`. By default, allow 40 GiB for one Vector instance's buffer (4 × 10 GiB) plus 10 GiB for runtime headroom; recalculate when replica count or `VECTOR_BUFFER_MAX_SIZE` changes |
| **Network port**    | `8000` by default      | Web entry point; customize with `-p`                                                                                                                              |

When free space is below the recommendation, the first interactive installation asks whether to continue and `-s` warns and continues. `check.sh` reports the shortage, while `upgrade.sh` only warns. The scripts do not always block installation or scaling when space is below the recommendation, so check the target partition before proceeding.

---

## 2. Quick Deployment

> **⚠️ Note**: `docker-v2/` is a template directory. Do not run `docker compose up -d` here. Use `install.sh` to generate a run directory (default `./swanlab`).

### 2.1 Install

```bash
git clone https://github.com/SwanHubX/self-hosted.git

cd self-hosted/docker-v2

# Interactive installation (recommended); the script prompts for the version, port, data path, public host, and Vector buffer
./install.sh
```

**Parameters:**

| Parameter               | Default     | Description                                                                                                    |
| ----------------------- | ----------- | -------------------------------------------------------------------------------------------------------------- |
| `[run directory]`       | `./swanlab` | First positional argument; stores the generated `.env`, `docker-compose.yaml` and `docker-compose.vector.yaml` |
| `-d <path>`             | `./data`    | Data directory (relative to the run directory, or absolute)                                                    |
| `-p <port>`             | `8000`      | Gateway port                                                                                                   |
| `-s`                    | off         | Skip prompts and confirmation of an existing configuration. Data services follow the connection variables in `.env`; with no `.env`, all services run locally |
| `-e, --env-file <file>` | auto        | Read the specified `.env` for this installation and keep the original file; the final configuration is written to the run directory. Without this option, the script looks for `docker-v2/.env`, an existing `.env` in the run directory, then `.env.example` |
| `-o, --offline`         | off         | Intranet mode: skip `pull` and verify that all required images are available locally                           |

In a non-interactive terminal (CI or a pipe, for example), the script automatically skips questions and confirmation. Use `-e` when you need to identify the configuration explicitly, or `-s` when you want to skip prompts and trust the current `.env`.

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
├── backups/                      # Configuration backups for upgrades, migrations and changes (no database or object-storage snapshots)
└── data/                         # postgres / redis / clickhouse / minio / vector-1..vector-N
```

### 2.3 Choose Installation Settings and External Services

When no `.env` exists, `install.sh` asks for `SWANLAB_VERSION`, `EXPOSE_PORT`, `DATA_PATH`, `PUBLIC_HOST`, and `VECTOR_BUFFER_MAX_SIZE`. Press Enter to keep each current value. It then asks whether you need external databases or object storage:

```bash
./install.sh
```

- **Choose no**: the script continues with validation, disk checks, image pulls, and startup. It does not ask for a final confirmation.
- **Choose yes**: the script writes the five base settings to `docker-v2/.env` and exits without pulling images or starting services. Fill in the connection variables as described in [4.2 External Database Services](#42-external-database-services-postgresql--redis--clickhouse--s3), then run `./install.sh` again.
- **Rerun with an `.env` present**: interactive installation validates the configuration first. When validation passes, it displays the five base settings and external configuration and asks for confirmation; connection-string credentials and standalone secrets are hidden. Validation errors are listed before any image pull. Entering `n` at confirmation also stops the run, so you can edit `.env` and rerun.
- **Which configuration remains**: only after installation succeeds and all services become ready does the script delete an automatically detected `docker-v2/.env`, leaving the run directory's `.env` (default `./swanlab/.env`) as the active copy. A file named with `-e` is always kept; the active configuration is the copy written to the run directory.
- **What validation covers**: required values, ports, database connection strings, access URLs, S3 bucket names, and boolean values are checked, and `COMPOSE_PROFILES` and `SS_STORAGE_TYPE` are recalculated. Validation does not test whether external services are reachable, credentials work, or buckets exist. `VECTOR_BUFFER_MAX_SIZE` must be at least `268435488` bytes (256 MiB + 32 bytes), the disk buffer minimum in Vector 0.61.
- **Omitted values**: missing keys are filled from `.env.example`, and `-d` / `-p` take precedence over `.env`. Empty local passwords are generated automatically; an empty or unusable `DOCKER_SOCKET_PATH` is detected automatically.
- **Unattended installation**: `-s` skips prompts and confirmation of an existing configuration and installs from `.env`; without `.env`, it uses the template's local configuration. Check the command, paths, and configuration before using it.

---

## 3. Intranet Deployment

1. **Pull and bundle the images on a host with internet access**:

```bash
cd self-hosted/scripts
./pull-images.sh --v2 --save   # produces swanlab_images.tar
```

2. **Transfer the bundle to the intranet host**: copy the `self-hosted` repository and `swanlab_images.tar` there.
3. **Load the images and install**: install Docker and Docker Compose ≥ v5.0 on the target host. The image version must match the `SWANLAB_VERSION` used for installation. Load the images and add `-o`:

```bash
docker load -i swanlab_images.tar
cd self-hosted/docker-v2
./install.sh -o
```

If you install a different `SWANLAB_VERSION`, the images bundled by `pull-images.sh --v2` may not include that version because its list is fixed. Use an image bundle for the version you intend to install.

---

## 4. Environment Variables

### 4.1 Common Environment Variables

These variables live in `.env` in the run directory. After changing ordinary settings such as the port or business service replica counts, enter the run directory and run `docker compose up -d`. See [2.3 Choose Installation Settings and External Services](#23-choose-installation-settings-and-external-services) for setting them during installation.

Changing data sources or `VECTOR_REPLICAS` requires more than an `.env` edit: data-source changes also maintain Compose profiles and clean up old services, while Vector changes must re-render its Compose file. Use [`configure.sh` in 4.2](#42-external-database-services-postgresql--redis--clickhouse--s3) and the [Vector scaling commands in 5](#5-daily-operations-and-scaling).

| Variable                 | Default       | Description                                                                                             |
| ------------------------ | ------------- | ------------------------------------------------------------------------------------------------------- |
| `SWANLAB_VERSION`        | `3.7.0`       | Application image version (updated with every release)                                                  |
| `EXPOSE_PORT`            | `8000`        | Gateway port                                                                                            |
| `DATA_PATH`              | `./data`      | Data directory                                                                                          |
| `PUBLIC_HOST`            | empty         | Public access URL with an `http://` or `https://` scheme (e.g. `https://swanlab.example.com`)          |
| `SERVER_REPLICAS` etc.   | `1`           | Replica count for each SwanLab service; set `SERVER_REPLICAS`, `AUTH_REPLICAS`, `HOUSE_REPLICAS`, `NEXT_REPLICAS`, and `CLOUD_REPLICAS` separately |
| `VECTOR_REPLICAS`        | `1`           | Vector instance count (each has its own buffer directory; re-render with `configure.sh` after changing) |
| `VECTOR_BUFFER_MAX_SIZE` | `10737418240` | Disk buffer limit per ClickHouse sink in bytes (at least `268435488`; 10 GiB by default). Each instance has 4 sinks, so the default buffers reserve about 40 GiB |
| `DOCKER_SOCKET_PATH`     | auto-detected | Docker socket path (standard Docker / Rootless / OrbStack)                                              |

### 4.2 External Database Services (PostgreSQL / Redis / ClickHouse / S3)

SwanLab's PostgreSQL, Redis, ClickHouse, and S3 dependencies can each run in a local container or on an external instance, in any combination.

**Configure during installation:** run `./install.sh` and answer `y` when asked whether you need external services. The script creates `docker-v2/.env` and exits. Fill in only the connection variables in the table below. The installer recognizes local versus external services from those connections and recalculates `COMPOSE_PROFILES` and `SS_STORAGE_TYPE`; there is no need to edit either manually. Save the file and run `./install.sh` again. It validates the configuration, displays it for confirmation, and then continues.

| Service    | What to fill in                                                                                                                                                                                                 |
| ---------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| PostgreSQL | `DATABASE_URL`; `DATABASE_URL_REPLICA` is optional, but if present it must be a valid read-replica connection string                                                                                              |
| Redis      | `REDIS_URL`                                                                                                                                                                                                      |
| ClickHouse | `CLICKHOUSE_HOST` (hostname or IP only, without a scheme, port, or path), `CLICKHOUSE_USER`, and `CLICKHOUSE_PASSWORD`; adjust `CLICKHOUSE_HTTP_PORT`, `CLICKHOUSE_TCP_PORT`, and `CLICKHOUSE_DATABASE` to match the service (template defaults: `8123`, `9000`, `app`) |
| S3         | `S3_PUBLIC_ENDPOINT`, `S3_PRIVATE_ENDPOINT` (hostname or IP only, without a scheme, port, or path), `S3_PUBLIC_REGION`, `S3_PRIVATE_REGION`, `S3_PUBLIC_DOMAIN` (an access URL with `http://` or `https://`), `S3_ACCESS_KEY`, and `S3_SECRET_KEY`; set `S3_PUBLIC_PORT` / `S3_PRIVATE_PORT`, `S3_PUBLIC_USE_SSL` / `S3_PRIVATE_USE_SSL`, `S3_PUBLIC_PATH_STYLE` / `S3_PRIVATE_PATH_STYLE`, and both bucket names to match the service. The template defaults to port `9000`, SSL disabled, path-style enabled, and buckets `swanlab-public` / `swanlab-private` |

Before deployment, verify that containers can reach these addresses and the accounts can sign in. Prepare the external database accounts and permissions, and create the public (public-read) and private buckets in advance. Validation checks formats and required relationships only; it does not connect to external services or verify credentials and bucket existence. An unreachable service will normally appear as a failed health check during startup.

**Change after installation:** use `configure.sh` to inspect or change data sources. Before changing anything it backs up the run directory's `.env`. If you choose to apply immediately, it recreates affected services and removes local data containers that are no longer used after switching to an external service.

```bash
./configure.sh ./swanlab --status   # show the current setup
./configure.sh ./swanlab            # interactive change (backs up .env and recreates the affected containers)
./configure.sh ./swanlab --vector 2 # change only the Vector instance count
```

**Prompt behavior:**

- `configure.sh` asks in turn whether PostgreSQL, Redis, ClickHouse, and S3 should switch to `1` for a local container or `2` for an external instance. Press Enter to keep the current mode. It asks for the Vector instance count separately; enter an integer of at least `1`.
- Where a prompt shows a current value in `[]`, pressing Enter keeps it. Changing a connection still requires entering the new connection details or secret; the script does not display existing secrets for reuse.
- For external S3, the prompts ask for the public endpoint, private endpoint (press Enter to reuse the public one), both bucket names, AccessKey, SecretKey, Region, public bucket access domain, whether to enable SSL, port, and path-style addressing. MinIO-compatible storage usually needs path-style enabled.
- When you choose to apply immediately, the script runs `docker compose up -d`, then stops and removes local data containers that were replaced by external services. Host data directories are kept. If you decline immediate application, the new configuration and `.env` have already been written, but containers are neither recreated nor cleaned up.
- **Switching does not move data.** After switching to an external service, the application reads data from that external source; existing local data remains in its directory and is not imported. Switching back to local reuses the retained local data. Data written to the external service is not copied back when the connection changes. Prepare external databases and S3 buckets before switching.

> 📌 **Note**: `COMPOSE_PROFILES` lists the enabled local data services. `install.sh` maintains it during initial installation and `configure.sh` maintains it for later changes. Do not treat it as a connection switch or edit it manually.

---

## 5. Daily Operations and Scaling

- **Health check**: `./check.sh ./swanlab` (exit code `0` = no FAIL, though WARN checks may exist; `1` = at least one FAIL; `2` = run directory missing)
- **Logs**: `cd ./swanlab && docker compose logs -f <service>`
- **Service replicas**: edit `SERVER_REPLICAS` / `AUTH_REPLICAS` / `HOUSE_REPLICAS` / `NEXT_REPLICAS` / `CLOUD_REPLICAS` in `.env`, then run `docker compose up -d` from that run directory
- **Vector instances**: each instance has its own buffer directory; **do not use `--scale`**. The instance count is set by `VECTOR_REPLICAS` in `.env`,
  but the container definitions must first be rendered into `docker-compose.vector.yaml`; use `configure.sh` instead of editing `.env` alone:

  ```bash
  ./configure.sh ./swanlab --vector 2   # scale out to 2 instances
  ./configure.sh ./swanlab              # interactive: change external services and instance count together
  ./configure.sh ./swanlab --status     # show the current instance count
  ```

  - Adding instances: new instances start with their own buffer directory and are added to the gateway load balancer automatically
  - Removing instances: the script first pauses House and checks all four ClickHouse output channels on every Vector instance for backlog. It re-renders the configuration and removes extra containers only after confirming that the buffers are drained. If metrics cannot be read or ClickHouse is unreachable, that application attempt stops and the script tries to resume House. By this point the script has already written the new `VECTOR_REPLICAS` to `.env`, but the containers and Vector Compose file are unchanged. To return to the original setup, change `.env` back to the previous value. To retry the scale-down, first restore the old value and then run `configure.sh --vector <target>` so the script detects the count change again. Retained `data/vector-N` directories are not deleted automatically
  - Estimate buffer space as single-sink limit × 4. With the default 10 GiB limit, each instance needs about 40 GiB, plus a recommended 10 GiB runtime headroom. Use `df -h` to check the data partition before scaling up. The scripts estimate usage, but `configure.sh` does not block scaling when free space is below the recommendation

---

## 6. Upgrade and Rollback

An upgrade causes a brief service interruption. Run it in a maintenance window and notify users in advance.

The upgrade script and Compose templates come from the current `self-hosted` working copy. Update the repository to the target release first. `--version` selects the target image version only; templates and configuration still come from the current working copy.

```bash
# 1. Pre-flight check (read-only)
./upgrade.sh ./swanlab --check

# 2. Run the upgrade (backs up the configuration, waits for Vector to finish sending buffered metrics, and runs database migrations; VECTOR_REPLICAS is unchanged)
./upgrade.sh ./swanlab
./upgrade.sh ./swanlab -o              # intranet mode: load matching target images first
./upgrade.sh ./swanlab --version 3.7.0 # target image version (templates still come from this checkout)

# 3. Roll back manually if needed (restores configuration and image versions; does not restore the database)
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<timestamp>/
```

> The upgrade does not roll back automatically. If a failure occurs after services have been stopped, some services may remain stopped. Use the script's log and rollback guidance to decide whether to repair the deployment or roll back.
>
> **Rollback does not restore the whole application.** A `pre-upgrade-*` backup contains only Compose files, the Vector Compose file, `.env`, `config/`, and a `docker-compose.override.yaml` when that file exists with the `.yaml` suffix. The rollback command first waits for Vector buffers to drain, then restores those files and the image version recorded in `.env`. It **does not reverse database migrations or restore database data**. Compatibility of the previous image with the migrated schema depends on that release. If you need a reliable rollback, back up the databases separately before upgrading and restore them together with the previous configuration.

---

## 7. Migrating a Legacy Docker Deployment

Migrate a legacy `docker/` (fluent-bit) deployment to `docker-v2` with minimal downtime.

- **Prerequisites**: the legacy containers must be running and healthy. If you need external services, run `migrate.sh` first, then use `configure.sh` to switch to them.
- **Argument**: pass the **run directory** created by the legacy installer (usually `swanlab`, containing `.env`, `docker-compose.yaml` and `data/`), not the `docker/` template directory in the repository.
- **Scope**: only migrations from an all-local legacy deployment to an all-local docker-v2 deployment are supported. If the legacy deployment already uses external services, automatic migration is not supported. Migrate first, then switch to the external services with `configure.sh`.
- **Redis persistence conversion**: the script runs `CONFIG GET appendonly` while the legacy instance is online. For an RDB-only instance, it enables AOF online and waits for the initial rewrite before downtime. After stopping House/server it runs `SAVE`, then checks the Redis DB0 key count after starting the new stack to prevent an empty-database startup. The initial rewrite can increase disk I/O and memory usage; use a maintenance window and reserve sufficient resources.
- **Rollback boundary**: migration backups contain configuration files only, with no PostgreSQL, ClickHouse, MinIO, or Redis data snapshots. Starting the new stack may run database migrations, and AOF may be enabled on Redis. Restoring the legacy compose/.env files does not undo those changes or restore database schemas, data, or Redis persistence settings. Prepare the relevant data backups and verify compatibility with the legacy version before relying on a rollback.

```bash
./migrate.sh <path_to_swanlab>                            # in-place migration (database files stay in place)
./migrate.sh <path_to_swanlab>  --to <new_swanlab_path>   # migrate to a new directory (copies data, keeps the old directory)
```

After confirming the new deployment is stable, remove the legacy data volumes:

```bash
docker volume rm swanlab-house fluent-bit
```
