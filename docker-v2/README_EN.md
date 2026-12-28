# SwanLab Docker v2 Deployment

This guide covers installing, checking, configuring, and upgrading SwanLab on a Docker host. Run the commands below from `self-hosted/docker-v2`. The run directory stores the deployment files and defaults to `./swanlab`.

## Before you start

- Docker is installed and running
- Docker Compose v5 or newer is available
- The server has enough disk space
- Connection details are ready for any external PostgreSQL, Redis, ClickHouse, or object storage service

## Install for the first time

### Interactive installation

```bash
cd self-hosted/docker-v2
./install.sh
```

The installer asks for settings such as the run directory, port, version, data directory, and external services. After installation, open the address configured during setup.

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
| `--status` | Shows the current local or external mode for data services and the number of Vector instances. Does not change the deployment. |
| `--vector N` | Sets the number of Vector instances to `N`, an integer. Do not use `docker compose --scale` for this. |

Run the script without an option to enter the interactive configuration flow. Follow the prompts to choose how PostgreSQL, Redis, ClickHouse, and object storage are provided.

```bash
# Show the current configuration
./configure.sh --status

# Set Vector to 2 instances in a specific run directory
./configure.sh ./swanlab --vector 2

# Open the interactive configuration flow
./configure.sh ./swanlab
```

Switching to external services updates connection settings only. It does not migrate existing data. The script backs up `.env` before changes and recreates affected services after confirmation.

## Upgrade and rollback

An upgrade may briefly interrupt service, so schedule a maintenance window. A regular upgrade must run in an interactive terminal and requires confirmation. In a non-interactive environment, only `--check` is available.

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
| `--rollback BACKUP_DIRECTORY` | Restores configuration and image versions from an upgrade backup. The directory is usually under `backups/pre-upgrade-<timestamp>/` in the run directory. This does not roll back databases or restore data snapshots. |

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

The upgrade creates a configuration backup first. Put custom Compose settings, such as image overrides, in `docker-compose.override.yaml` in the run directory. The upgrade preserves this file.

### Notes for deployments from before 3.7.0

The upgrade script detects legacy Docker deployments and migrates them to docker-v2 in the existing run directory. Migration stops the services, so schedule a maintenance window and confirm the operation manually. It does not move the run directory or copy the deployment to a new directory.

Migration and rollback handle configuration files only. They do not include PostgreSQL, ClickHouse, Redis, or object-storage snapshots. Rolling back configuration does not undo database migrations or restore data. Make separate data backups if you need a reliable recovery path.

## Important files in the run directory

- `.env`: active configuration
- `docker-compose.yaml`: service definitions
- `docker-compose.vector.yaml`: Vector instance definitions
- `config/`: service configuration
- `backups/`: configuration backups from upgrades and configuration changes

Running services use the files in the run directory. For routine changes, use `configure.sh` or run Docker Compose commands from the run directory.
