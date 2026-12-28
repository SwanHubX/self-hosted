# SwanLab Docker v2 Deployment

Use this guide to deploy and maintain SwanLab on a machine with Docker Compose installed. Run all commands from this directory.

## Before you start

- Docker is installed and running
- Docker Compose v5 or newer is available
- The server has enough disk space
- Connection details are ready for any external PostgreSQL, Redis, ClickHouse, or object storage service

## Install for the first time

### 1. Interactive installation

```bash
cd self-hosted/docker-v2
./install.sh
```

The script asks for the run directory, port, version, data directory, and external services. The default run directory is `./swanlab`.

After installation, open the address configured during installation or check the run directory for the active port.

### 2. Install with an existing configuration

```bash
./install.sh /opt/swanlab --env-file /opt/swanlab.env
```

You can also copy and edit the template first:

```bash
cp .env.example .env
# Edit .env
./install.sh /opt/swanlab -e .env
```

### 3. Offline installation

Prepare and load the target-version images on a machine with network access, then run:

```bash
./install.sh /opt/swanlab --offline
```

## Check the deployment

```bash
./check.sh /opt/swanlab
```

You can omit the path when there is exactly one deployment in the standard locations:

```bash
./check.sh
```

## Change the deployment configuration

### Show the current configuration

```bash
./configure.sh /opt/swanlab --status
```

### Change the number of Vector instances

```bash
./configure.sh /opt/swanlab --vector 2
```

### Switch to external services

```bash
./configure.sh /opt/swanlab
```

The script asks how PostgreSQL, Redis, ClickHouse, and object storage should be provided. It backs up `.env` before making changes and recreates affected services after confirmation.

The run directory can be omitted when a single deployment can be found:

```bash
./configure.sh --status
```

## Upgrade and rollback

Upgrades must run in an interactive terminal and require explicit human confirmation. A non-interactive environment cannot perform a regular upgrade.

```bash
# Check before upgrading. This does not change the deployment.
./upgrade.sh /opt/swanlab --check

# Upgrade to the version in the current templates.
./upgrade.sh /opt/swanlab

# Select a version or use already-loaded images.
./upgrade.sh /opt/swanlab --version 3.7.0
./upgrade.sh /opt/swanlab --offline
```

You can omit the run directory when there is exactly one docker-v2 deployment:

```bash
./upgrade.sh
```

The upgrade creates a configuration backup. To roll back, use the backup directory printed by the upgrade:

```bash
./upgrade.sh /opt/swanlab --rollback /opt/swanlab/backups/pre-upgrade-<timestamp>
```

> **Upgrading deployments from before 3.7.0**
>
> `upgrade.sh` detects legacy Docker deployments and migrates them to docker-v2 in the existing run directory. Migration stops the services, so schedule a maintenance window and confirm the operation manually. The run directory is kept in place. No migration to a new target directory is performed.
>
> Migration and rollback handle configuration files only. They do not include PostgreSQL, ClickHouse, Redis, or object-storage snapshots. Rolling back configuration does not undo database migrations or restore data. Make separate data backups if you need a reliable recovery path.

## Important files in the run directory

- `.env`: active configuration
- `docker-compose.yaml`: service definitions
- `docker-compose.vector.yaml`: Vector instance definitions
- `config/`: service configuration
- `backups/`: configuration backups from upgrades and configuration changes

Running services use the files in the run directory. After changing configuration, use `configure.sh` or run Docker Compose commands from the run directory.
