# SwanLab Docker v2 Deployment

This guide covers installing, checking, configuring, and upgrading SwanLab on a Docker host. Run the commands below from `self-hosted/docker-v2`. The run directory stores the deployment files and defaults to `self-hosted/docker-v2/swanlab`.

## System requirements

| Resource | Requirement | Notes |
| --- | --- | --- |
| Docker Engine | 20.10 or later | Start Docker and run `docker info` to verify that it is running. |
| Docker Compose | 5.0 or later | Run `docker compose version` to check the installed version. |
| CPU and memory | At least 4 CPU cores and 8 GB of RAM | Allocate more resources for large experiments or high concurrency. |
| Free space on the disk containing the data directory | At least 60 GiB recommended with default settings | Vector can use up to 40 GiB for buffered metrics. Reserve another 10 GiB for normal operation. |
| Access port | `8000` by default | Make sure the port is available and reachable by clients. Use `-p` to choose another port. |

## Install for the first time

```bash
cd self-hosted/docker-v2
./install.sh

# Specify a run directory
./install.sh [RUN_DIRECTORY] [OPTIONS]
```

Follow the prompts to set the run directory, port, version, data directory, and Vector buffer size. All data services run on this host.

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

**Important files in the run directory**

- `.env`: active configuration
- `docker-compose.yaml`: service definitions
- `docker-compose.vector.yaml`: Vector instance definitions
- `config/`: service configuration
- `backups/`: configuration backups from upgrades and configuration changes

Running services use the files in the run directory. For routine changes, use `configure.sh` or run Docker Compose commands from the run directory.

## Check the deployment

```bash
./check.sh
```

Without a path, the script checks existing run directories in the standard locations `docker-v2/swanlab` and `docker/swanlab`. For a deployment elsewhere, pass its path:

```bash
./check.sh /path/to/swanlab
```

## Change the deployment configuration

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

Schedule a maintenance window. If an upgrade or rollback requires stopping services, the script asks for confirmation in the terminal. We recommend using SwanLab SDK 0.10.0 or later for training jobs.

Before asking for confirmation, the script validates the target configuration and prepares the images. In non-interactive environments, only `--check` is available. It skips image downloads.

If startup or health checks fail, the script makes one attempt to restore the previous services. Even if recovery succeeds, the command returns an error and any database changes remain in effect. If recovery fails, follow the terminal instructions to review the logs and start the services using the backup configuration.

### Upgrade and rollback script

```text
./upgrade.sh [RUN_DIRECTORY] [OPTIONS]
```

| Argument | Usage |
| --- | --- |
| `RUN_DIRECTORY` | Optional positional argument for the deployed run directory. If omitted, the script selects a deployment only when it finds a unique candidate. Specify a path if there are multiple candidates. |
| `--check` | Runs pre-upgrade checks only and does not change the deployment. This can be used in a non-interactive environment. |
| `--version X.Y.Z` | Selects the [target version](https://github.com/SwanHubX/self-hosted/releases), using three numeric components such as `3.7.0`. If omitted, the version in the current `.env.example` template is used. |
| `--offline`, `-o` | Upgrades offline by skipping image pulls and checking for the required images on the host. |
| `--rollback BACKUP_DIRECTORY` | For rollbacks to 3.7.0 or later, only the application version is read from the backup. Cannot be combined with `--version`. |

Common commands:

```bash
# Check before upgrading
./upgrade.sh ./swanlab --check

# Upgrade to the version specified by the current template
./upgrade.sh ./swanlab

# Upgrade to a specified version, or upgrade with images already loaded locally
./upgrade.sh ./swanlab --version 3.7.0
./upgrade.sh ./swanlab --offline

# Roll back the application version using the backup path printed by the upgrade
./upgrade.sh ./swanlab --rollback ./swanlab/backups/pre-upgrade-<timestamp>
```

The upgrade creates a configuration backup first. Put custom Compose settings, such as image overrides, in `docker-compose.override.yaml` in the run directory. Routine upgrades preserve this file.

If the current docker-v2 deployment uses external data services, upgrading or rolling back switches it to local services. The script keeps the external data intact and does not import it automatically. It saves the original connection settings in `backups/pre-upgrade-<timestamp>/.env` or `backups/pre-rollback-<timestamp>/.env`. Subsequent upgrades and rollbacks keep using local services, even when you select a backup from before the switch.
