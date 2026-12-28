<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../readme_files/swanlab-logo-single-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="../readme_files/swanlab-logo-single.svg">
  <img alt="SwanLab" src="../readme_files/swanlab-logo-single.svg" width="70" height="70">
</picture>

<h1>SwanLab Self-Hosted</h1>

[简体中文](./README.md) / English

</div>

`docker-v2` deploys SwanLab's self-hosted services with Docker Compose. Compared with the [legacy single-instance Docker setup](../docker/README_EN.md), it supports multiple replicas of each service, buffers metrics in Vector before writing them to ClickHouse, and can use external databases and object storage where needed.

Choose a command by the task: run `install.sh` for a fresh deployment, `migrate.sh` to move an existing Docker deployment, and `upgrade.sh` to update a deployed service. Migration stops the existing services and must be explicitly scheduled and started by an operator. Start a first deployment with Section 2. Sections 5, 6, and 7 cover day-to-day changes, upgrades, and migration.

## Table of Contents

- [1. Requirements](#1-requirements)
- [2. Quick Deployment](#2-quick-deployment)
- [3. Offline Deployment](#3-offline-deployment)
- [4. Environment Variables](#4-environment-variables)
- [5. Daily Operations and Scaling](#5-daily-operations-and-scaling)
- [6. Upgrade and Rollback](#6-upgrade-and-rollback)
- [7. Migrating Deployments from Before 3.7.0](#7-migrating-deployments-from-before-370)

---

## 1. Requirements

| Item                | Requirement            | Notes                                                                                                                                                             |
| ------------------- | ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Docker Engine**   | `>= 20.10`             | Install with [`../scripts/install-docker.sh`](../scripts/install-docker.sh)                                                                                       |
| **Docker Compose**  | **`>= v5.0`**          | Requires Compose 5.0+ to merge same-name services via `include`; older versions fail with `conflicts with imported resource`. Upgrade with your package manager or [`../scripts/install-docker-compose.sh`](../scripts/install-docker-compose.sh) |
| **Resources**       | **`>= 4 vCPU / 8 GB`** | Recommended minimum; add CPU and memory for high load or many concurrent experiments                                                                                     |
| **Free disk space** | **`>= 50 GiB` recommended** | On the partition containing `DATA_PATH`. By default, allow 40 GiB for one Vector instance's buffer (4 × 10 GiB) plus 10 GiB for runtime headroom; recalculate when replica count or `VECTOR_BUFFER_MAX_SIZE` changes |
| **Network port**    | `8000` by default      | Web entry point; customize with `-p`                                                                                                                              |

If free space is below the recommendation, the first interactive installation asks whether to continue, while `-s` warns and continues. `check.sh` reports the shortage, and `upgrade.sh` only warns. The scripts do not always block installation or scaling when space is short, so check the target partition before proceeding.

---

## 2. Quick Deployment

> **Note**: `docker-v2/` is a template directory. Do not run `docker compose up -d` here. Use `install.sh` to generate a run directory (default `./swanlab`).

The commands `install.sh`, `configure.sh`, `check.sh`, and `upgrade.sh` run from the repository's `docker-v2/` directory. Run `docker compose` commands from the run directory (default `./swanlab`). If the path is omitted from `migrate.sh` or `upgrade.sh`, discovery checks only `docker-v2/swanlab`, the repository-root `swanlab`, and the legacy default `docker/swanlab`. It proceeds only for one matching deployment, reports all matches when ambiguous, and does not depend on the current working directory.

### 2.1 Install

```bash
git clone https://github.com/SwanHubX/self-hosted.git

cd self-hosted/docker-v2

# Interactive installation (recommended); the script prompts for the version, port, data path, public host, and Vector buffer
./install.sh
```

Before installing, `install.sh` checks the target directory. An empty directory, or one containing only empty data directories, goes through a fresh installation. If a deployment already exists, installation stops and points to the next command; the installer will not stop existing services. Persistent database files without recognizable deployment files, or an unrecognized Compose file, also cause installation to stop so new credentials cannot overwrite or fail to open existing data.

**Parameters:**

| Parameter               | Default     | Description                                                                                                    |
| ----------------------- | ----------- | -------------------------------------------------------------------------------------------------------------- |
| `[run directory]`       | `./swanlab` | First positional argument; stores the generated `.env`, `docker-compose.yaml` and `docker-compose.vector.yaml` |
| `-d <path>`             | `./data`    | Data directory (relative to the run directory, or absolute)                                                    |
| `-p <port>`             | `8000`      | Gateway port                                                                                                   |
| `-s`                    | off         | Skip prompts and confirmation of an existing configuration. Data services follow the connection variables in `.env`; with no `.env`, all services run locally |
| `-y, --yes`             | off         | Skip interactive confirmation for a fresh deployment, like `-s`                                               |
| `-e, --env-file <file>` | auto        | Read the specified `.env` for this installation and keep the original file; the final configuration is written to the run directory. Without this option, the script looks for `docker-v2/.env`, an existing `.env` in the run directory, then `.env.example` |
| `-o, --offline`         | off         | Intranet mode: skip `pull` and verify that all required images are available locally                           |

In a non-interactive terminal (CI or a pipe, for example), the script automatically skips questions and confirmation. Use `-e` when you need to identify the configuration explicitly, or `-s` when you want to skip prompts and trust the current `.env`.

### 2.2 Verify and Access

- **Browser**: open `http://<server-ip>:<port>` (default `http://localhost:8000`).
- **Health check**: run the command below; Section 5 explains the exit codes.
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

When no `.env` exists, `install.sh` asks for `SWANLAB_VERSION`, `EXPOSE_PORT`, `DATA_PATH`, `PUBLIC_HOST`, and `VECTOR_BUFFER_MAX_SIZE`, in that order. Press Enter at any prompt to keep the current value. It then asks whether you need external databases or object storage:

```bash
./install.sh
```

- **Choose no**: the script continues with validation, disk checks, image pulls, and startup. It does not ask for a final confirmation.
- **Choose yes**: the script writes the five base settings to `docker-v2/.env` and exits without pulling images or starting services. Fill in the connection variables as described in [4.2 External Database Services](#42-external-database-services-postgresql--redis--clickhouse--s3), then run `./install.sh` again.
- **Rerun with an `.env` present**: interactive installation validates the configuration first. When validation passes, it displays the five base settings and external configuration for confirmation; connection-string credentials and standalone secrets are hidden. If validation fails, the script lists the errors and exits before pulling any images. Entering `n` at confirmation also stops the run, so you can edit `.env` and rerun.
- **Which `.env` remains**: only after installation succeeds and all services become ready does the script delete an automatically detected `docker-v2/.env`. The `.env` in the run directory (default `./swanlab/.env`) is then the only copy. A file specified with `-e` is always kept; the active configuration is the copy written to the run directory.
- **What validation checks**: required values, ports, database connection strings, access URLs, S3 bucket names, and boolean values are checked, and `COMPOSE_PROFILES` and `SS_STORAGE_TYPE` are recalculated. Validation does not test whether external services are reachable, whether credentials work, or whether buckets exist. `VECTOR_BUFFER_MAX_SIZE` must be at least `268435488` bytes (256 MiB + 32 bytes), the disk buffer minimum in Vector 0.61.
- **Missing values**: missing keys are filled from `.env.example`, and `-d` / `-p` take precedence over `.env`. Empty local passwords are generated automatically; an empty or unusable `DOCKER_SOCKET_PATH` is detected automatically.
- **Unattended installation**: `-s` skips prompts and confirmation of an existing configuration and installs from `.env`; without `.env`, it uses the template's local configuration. Check the command, paths, and configuration before using it.

---

## 3. Offline Deployment

1. **Pull and bundle the images on a host with internet access**:

```bash
cd self-hosted/scripts
./pull-images.sh --v2 --save   # produces swanlab_images.tar
```

2. **Transfer to the target host**: copy the `self-hosted` repository and `swanlab_images.tar` to the host.
3. **Load the images and install**: make sure Docker and Docker Compose ≥ v5.0 are installed on the target host. The image version must match the `SWANLAB_VERSION` used for installation. Load the images, then install with `-o`:

```bash
docker load -i swanlab_images.tar
cd self-hosted/docker-v2
./install.sh -o
```

If you plan to install a different `SWANLAB_VERSION`, note that `pull-images.sh --v2` currently bundles a fixed set of versions that may not include it. Use an image bundle for the version you intend to install.

---

## 4. Environment Variables

### 4.1 Common Environment Variables

These variables live in `.env` in the run directory. After changing ordinary settings such as the port or a service's replica count, enter the run directory and run `docker compose up -d` to apply them. To set them during installation, see [2.3 Choose Installation Settings and External Services](#23-choose-installation-settings-and-external-services).

Changing data sources or `VECTOR_REPLICAS` requires more than an `.env` edit. A data-source change also updates Compose profiles and removes old containers, while a Vector change requires re-rendering its Compose file. Use [`configure.sh` in 4.2](#42-external-database-services-postgresql--redis--clickhouse--s3) for data sources and the [Vector scaling commands in Section 5](#5-daily-operations-and-scaling) for Vector.

| Variable                 | Default       | Description                                                                                             |
| ------------------------ | ------------- | ------------------------------------------------------------------------------------------------------- |
| `SWANLAB_VERSION`        | `3.7.0`       | Application image version (updated with every release)                                                  |
| `EXPOSE_PORT`            | `8000`        | Gateway port                                                                                            |
| `DATA_PATH`              | `./data`      | Data directory                                                                                          |
| `PUBLIC_HOST`            | empty         | Public access URL with an `http://` or `https://` scheme (e.g. `https://swanlab.example.com`)          |
| `SERVER_REPLICAS`, `AUTH_REPLICAS`, `HOUSE_REPLICAS`, `NEXT_REPLICAS`, `CLOUD_REPLICAS` | `1` each | Replica count for each of the five SwanLab services |
| `VECTOR_REPLICAS`        | `1`           | Vector instance count (each has its own buffer directory; re-render with `configure.sh` after changing) |
| `VECTOR_BUFFER_MAX_SIZE` | `10737418240` | Disk buffer limit for each ClickHouse sink, in bytes (at least `268435488`; 10 GiB by default). Each instance has 4 sinks, so the defaults reserve about 40 GiB per instance |
| `DOCKER_SOCKET_PATH`     | auto-detected | Docker socket path (standard Docker / Rootless / OrbStack)                                              |

### 4.2 External Database Services (PostgreSQL / Redis / ClickHouse / S3)

SwanLab's PostgreSQL, Redis, ClickHouse, and S3 dependencies can each run in a local container or on an external instance, in any combination.

**Configure during installation:** run `./install.sh` and answer `y` when asked whether you need external services. The script creates `docker-v2/.env` and exits. Follow the comments in `.env` to fill in the services you want to host externally, then save the file and run `./install.sh` again. The script validates the configuration, displays the settings for confirmation, and maintains `COMPOSE_PROFILES` and `SS_STORAGE_TYPE` automatically based on what you entered.

Before deployment, verify that containers can reach these addresses and the accounts can sign in. Prepare the external database accounts and permissions, and create the public (public-read) and private buckets in advance. Validation checks formats and required relationships only; it does not connect to external services or verify credentials and bucket existence. An unreachable service will normally appear as a failed health check during startup.

**Change after installation:** use `configure.sh` to inspect or change data sources. It backs up the run directory's `.env` before making changes. If you choose to apply immediately, it also recreates affected services and removes local data containers that are no longer used after switching to an external service.

```bash
./configure.sh ./swanlab --status   # show the current setup
./configure.sh ./swanlab            # interactive change (backs up .env and recreates the affected containers)
./configure.sh ./swanlab --vector 2 # change only the Vector instance count
```

**Prompt behavior:**

- `configure.sh` requires an interactive terminal. Without `--vector`, it first asks whether to change data services, then asks for the Vector instance count. The count must be an integer of at least `1`. If you choose to change data services, it asks in turn whether PostgreSQL, Redis, ClickHouse, and S3 should use `1` for a local container or `2` for an external instance. Press Enter to keep the current mode.
- Where a prompt shows the current value in `[]`, pressing Enter keeps it. Changing a connection still requires entering the new connection details or secret; the script does not display existing secrets for reuse.
- For external S3, the prompts ask for the public endpoint, private endpoint (press Enter to reuse the public one), both bucket names, AccessKey, SecretKey, Region, public bucket access domain, whether to enable SSL, port, and path-style addressing. MinIO-compatible storage usually needs path-style enabled.
- When you choose to apply immediately, the script runs `docker compose up -d`, then stops and removes local data containers that were replaced by external services. Host data directories are kept. If you choose not to apply immediately, the new configuration and `.env` have already been written, but containers are neither recreated nor cleaned up. If this change includes a Vector scale-down whose buffer check has already passed, House stays paused. Run `docker compose up -d` from the run directory as the script instructs to apply the new instance count and resume House.
- **Switching does not move data.** After switching to an external service, the application reads data from that external source; existing local data remains in its directory and is not imported. Switching back to local reuses the retained local data. Data written to the external service is not copied back when the connection changes. Prepare external databases and S3 buckets before switching.

> **Note**: `COMPOSE_PROFILES` lists which local data service containers are enabled. `install.sh` and `configure.sh` maintain it from your configuration. It is not a connection switch; do not edit it manually.

---

## 5. Daily Operations and Scaling

- **Health check**: run `./check.sh ./swanlab`. Exit code `0` means there are no FAIL results, though there may be WARN results; `1` means at least one FAIL; `2` means the run directory does not exist.
- **Logs**: enter the run directory and run `docker compose logs -f <service>`, or run `cd ./swanlab && docker compose logs -f <service>`.
- **Service replicas**: edit `SERVER_REPLICAS`, `AUTH_REPLICAS`, `HOUSE_REPLICAS`, `NEXT_REPLICAS`, and `CLOUD_REPLICAS` in `.env`, then run `docker compose up -d` from that run directory.
- **Vector instances**: each instance has its own buffer directory; **do not use `--scale`**. The instance count is set by `VECTOR_REPLICAS` in `.env`, but the container definitions must first be rendered into `docker-compose.vector.yaml`. Use `configure.sh` instead of editing `.env` alone:

  ```bash
  ./configure.sh ./swanlab --vector 2   # scale out to 2 instances
  ./configure.sh ./swanlab              # interactive: change external services and instance count together
  ./configure.sh ./swanlab --status     # show the current instance count
  ```

  When **adding instances**, each new instance starts with its own buffer directory and is added to the gateway load balancer automatically.

  When **removing instances**, the script first pauses House, then checks all four ClickHouse output channels on every Vector instance for backlog. It re-renders the configuration and removes extra containers only after confirming that all buffers are drained. If metrics cannot be read, ClickHouse is unreachable, or the wait times out, the operation stops and the script tries to resume House. If that also fails, follow the script's instructions and run `docker compose start swanlab-house` from the run directory. At that point the new `VECTOR_REPLICAS` value has already been written to `.env`, but the containers and Vector Compose file are unchanged. To return to the original setup, change `.env` back to the previous value. To retry the scale-down, first restore the old value, then run `configure.sh --vector <target>` so the script detects the count change again. Retained `data/vector-N` directories are not deleted automatically.

  If the buffers have drained but you answer `n` when asked whether to apply immediately, House stays paused and the new instance count has not been applied to the containers. Run `docker compose up -d` from the run directory as the script instructs. The scale-down then completes and House resumes.

  To estimate **disk space**, multiply the single-sink limit by 4. With the default 10 GiB limit, each instance needs about 40 GiB; allow another 10 GiB of runtime headroom for the deployment as a whole. Use `df -h` to check the data partition before scaling up. The scripts estimate usage, but `configure.sh` does not block scaling when free space is below the recommendation.

---

## 6. Upgrade and Rollback

An upgrade briefly interrupts service. Run it in a maintenance window and notify anyone using the deployment in advance.

The upgrade script and Compose templates come from the current `self-hosted` working copy. Update the repository to the target release before running the script. `--version` selects only the target image version; templates and configuration still come from the current working copy.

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

> The upgrade does not roll back automatically. If a failure occurs after services have been stopped, some may remain stopped. Check the logs and follow the script's guidance to decide whether to repair the deployment or roll back.
>
> **Rollback does not restore the whole application.** A `pre-upgrade-*` backup contains only Compose files, the Vector Compose file, `.env`, `config/`, and a `docker-compose.override.yaml` when that file exists with the `.yaml` suffix. The rollback command first waits for Vector buffers to drain, then restores those files and the image version recorded in `.env`. It **does not reverse database migrations or restore database data**. Whether the previous image is compatible with the migrated schema depends on that release. If you need a reliable rollback, back up the databases separately before upgrading and restore them to their pre-upgrade state as well.

---

## 7. Migrating Deployments from Before 3.7.0

This section explains migration as part of upgrading deployments from before 3.7.0 to the current docker-v2 setup. Migration stops the existing services and starts the new stack, so access is interrupted. Run it in a maintenance window and notify anyone using the deployment in advance.

- **Scope**: the legacy containers must be running and healthy. Migration only supports moving from an all-local legacy deployment to an all-local docker-v2 deployment; if the legacy deployment already uses external databases or object storage, automatic migration is not supported. If you need external services, first run `migrate.sh` to migrate in place, then use `configure.sh` to switch to it.
- **Argument**: the run directory is optional when one legacy deployment exists in the documented repository locations. If there are multiple matches, pass the **run directory** created by the legacy installer, containing `.env`, `docker-compose.yaml`, and `data/`. Do not pass the `docker/` template directory in the repository.
- **Redis persistence conversion**: the script runs `CONFIG GET appendonly` while the legacy instance is online. For an RDB-only instance, it enables AOF online and waits for the initial rewrite before downtime. After stopping House/server, it runs `SAVE`. Once the new stack starts, it checks the Redis DB0 key count to prevent an empty-database startup. The initial rewrite can increase disk I/O and memory usage; use a maintenance window and reserve sufficient resources.
- **Rollback boundary**: migration backups contain configuration files only, with no PostgreSQL, ClickHouse, MinIO, or Redis data snapshots. Starting the new stack may run database migrations, and AOF may be enabled on Redis. Restoring the legacy compose/.env files does not undo those changes or restore database schemas, data, or Redis persistence settings. If you may need to roll back, prepare the relevant data backups and verify that the legacy version can use them.

```bash
./migrate.sh <path_to_swanlab>                            # in-place migration (database files stay in place)
./migrate.sh <path_to_swanlab>  --to <new_swanlab_path>   # migrate to a new directory (copies data, keeps the old directory)
```

Migration keeps the existing run directory's `.env`, port, and data path. `install.sh` aborts safely and points to `migrate.sh`. If `upgrade.sh` detects that migration is needed, it also aborts and points to the migration command; with `--check`, it only reports the next operation. Use `upgrade.sh` to update the service after migration completes.

After confirming that the new deployment is stable and that you no longer need the data in the legacy volumes, delete them:

```bash
docker volume rm swanlab-house fluent-bit
```
