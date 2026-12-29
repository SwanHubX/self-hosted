# SwanLab Docker v2 Deployment

This guide covers installing, checking, configuring, and upgrading SwanLab on a Docker host. Run the commands below from `self-hosted/docker-v2`. The run directory stores the deployment files and defaults to `./swanlab`.

## Before you start

- Docker is installed and running
- Docker Compose v5 or newer is available
- The server has enough disk space

## Install for the first time

### Interactive installation

```bash
cd self-hosted/docker-v2
./install.sh
```

The installer asks for the run directory, port, version, data directory and Vector buffer size. PostgreSQL, Redis, ClickHouse and MinIO run on this host.

### Installer arguments

```text
./install.sh [RUN_DIRECTORY] [OPTIONS]
```

| Argument | Usage |
| --- | --- |
| `RUN_DIRECTORY` | Optional positional argument for the directory that stores deployment files. Defaults to `./swanlab`. Use a new run directory. |
| `-d DATA_PATH` | Sets the application data directory. Defaults to `./data`. Relative paths are resolved from the run directory. |
| `-p PORT` | Sets the public access port. Defaults to `8000`. |
| `-e FILE`, `--env-file FILE` | Reads initial settings from the specified `.env` file. The path is relative to the current working directory. |
| `-s` | Skips interactive prompts and installs with the available configuration and defaults. Useful for automation when the configuration is ready. |
| `-y`, `--yes` | Same as `-s`. Skips interactive prompts. |
| `-o`, `--offline` | Installs using images already available on the host and skips online pulls. Load the required images on the target host first. |

Examples:

```bash
# Set the run directory, data path, and port
./install.sh ./swanlab -d /data/swanlab -p 8000

# Install without prompts using an existing .env file
./install.sh --env-file ./prepared.env --yes

# Install offline with images already loaded on the host
./install.sh ./swanlab --offline
```

## Check the deployment

```bash
./check.sh
```

Without a path, the script checks existing run directories in the standard locations `docker-v2/swanlab` and `docker/swanlab`. For a deployment elsewhere, pass its path:

```bash
./check.sh /opt/swanlab
```

`check.sh` accepts one optional positional argument, the run directory. Pass the actual path if the deployment is outside the standard locations. A warning does not necessarily mean the check failed. Problems are reported as failures.

## Change the deployment configuration

### Configuration script arguments

```text
./configure.sh [RUN_DIRECTORY] [OPTIONS]
```

| Argument | Usage |
| --- | --- |
| `RUN_DIRECTORY` | Optional positional argument for the deployment to change. If omitted, the script tries to find it automatically. Specify a path when multiple deployments are found. |
| `--status` | Shows the Vector instance count without making changes. |
| `--vector N` | Sets the number of Vector instances to `N`, an integer. Do not use `docker compose --scale` for this. |

Run without options to adjust the Vector instance count interactively.

```bash
# Show the current configuration
./configure.sh --status

# Set Vector to 2 instances in a specific run directory
./configure.sh ./swanlab --vector 2

# Open the interactive configuration flow
./configure.sh ./swanlab
```

The script backs up `.env` before changing the instance count.

## Upgrade and rollback

An upgrade may briefly interrupt service, so schedule a maintenance window. Upgrades and rollbacks require confirmation in an interactive terminal. In a non-interactive environment, only `--check` is available.

### Upgrade script arguments

```text
./upgrade.sh [RUN_DIRECTORY] [OPTIONS]
```

| Argument | Usage |
| --- | --- |
| `RUN_DIRECTORY` | Optional positional argument for the deployed run directory. If omitted, the script selects a deployment only when it finds a unique candidate. Specify a path if there are multiple candidates. |
| `--check` | Runs pre-upgrade checks only and does not change the deployment. This can be used in a non-interactive environment. |
| `--version X.Y.Z` | Selects the target version, using three numeric components such as `3.7.0`. If omitted, the version in the current `.env.example` template is used. |
| `--offline`, `-o` | Upgrades offline by skipping image pulls and checking for the required images on the host. |
| `--snapshot` | During migration only, copy the local `data/` directory after stopping services. Required for automatic rollback to legacy Docker. |
| `--rollback BACKUP_DIRECTORY` | Restore configuration and image versions from a backup. Returning from docker-v2 to legacy Docker also restores the data snapshot. Cannot be combined with `--version`. |

Common commands:

```bash
# Check before upgrading
./upgrade.sh ./swanlab --check

# Upgrade to the version specified by the current template
./upgrade.sh ./swanlab

# Upgrade to a specified version, or upgrade with images already loaded locally
./upgrade.sh ./swanlab --version 3.7.0
./upgrade.sh ./swanlab --offline

# Roll back configuration using the backup path printed by the upgrade
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<timestamp>
```

The upgrade creates a configuration backup first. Put custom Compose settings, such as image overrides, in `docker-compose.override.yaml` in the run directory. Upgrades within the same architecture preserve this file.

### Legacy Docker upgrades and rollback

Before migrating or rolling back across architectures, back up any Compose override file, move it out of the run directory and verify the base configuration. Reapply customizations for the target architecture after the switch.

On a legacy deployment, targets below 3.7.0 keep Fluent Bit. Targets starting at 3.7.0 migrate the deployment to docker-v2 in place. A docker-v2 installation cannot run older images via `--version`.

```bash
./upgrade.sh ./swanlab --version 3.6.4
./upgrade.sh ./swanlab --version 3.7.0 --snapshot
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-migrate-<timestamp>
```

**Returning to legacy Docker restores PostgreSQL, ClickHouse, Redis and MinIO to the migration point.** Later writes are kept separately in `backups/pre-rollback-<timestamp>/data` and are no longer visible to the restored services. Use the original migration backup in the same run directory. Configuration-only backups cannot be used for this operation.

Rollback restores the original `.env` and `docker-compose.yaml`, removes `docker-compose.vector.yaml` and stops using the docker-v2 `config/` directory. It skips Vector draining. The pre-rollback backup retains the current configuration and on-disk buffers. Fluent Bit cannot replay those buffers automatically.

Snapshots require the default `./data` directory, no Compose override and permission to copy files with ownership intact. Allow downtime for the copy and space for one extra full copy at migration and another at rollback. Without `--snapshot`, migration backs up configuration only. Same-architecture rollback never reverses database migrations.

## Important files in the run directory

- `.env`: active configuration
- `docker-compose.yaml`: service definitions
- `docker-compose.vector.yaml`: Vector instance definitions
- `config/`: service configuration
- `backups/`: configuration backups from upgrades and configuration changes

Running services use the files in the run directory. For routine changes, use `configure.sh` or run Docker Compose commands from the run directory.
