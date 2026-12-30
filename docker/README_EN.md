# Legacy Docker single-instance deployment (new installations discontinued)

[中文](./README.md)

The legacy deployment under `docker/` is no longer maintained. This directory no longer provides an installer or a default deployment entry point. Avoid using older tutorials for new installations.

For a new deployment, start with [`docker-v2/install.sh`](../docker-v2/install.sh) and follow the [docker-v2 deployment guide](../docker-v2/README_EN.md).

The remaining files support detection, migration, and compatibility with existing installations.

## Upgrade from a version earlier than 3.7.0

Upgrading to 3.7.0 or later temporarily stops the existing services. Schedule a maintenance window before you begin.

If you use a Compose override file, back it up, move it out of the run directory, and verify that the base configuration works before upgrading or rolling back. Reapply your custom settings afterward as needed.

Run all commands below from the repository's `docker-v2` directory. Replace `/path/to/old-swanlab` with the existing run directory containing `.env`, `docker-compose.yaml`, and `data/`.

```bash
./upgrade.sh /path/to/old-swanlab
```

The script upgrades the deployment in place to the version specified in your checkout. You must confirm the upgrade in an interactive terminal. Save the backup path printed by the script in case you need to roll back.

## Roll back to a legacy version

Pause experiment uploads before rolling back. Use the backup created in the same run directory when you first upgraded to 3.7.0 or later. You cannot downgrade directly with `--version`.

```bash
# Replace TIMESTAMP with the timestamp from the backup directory name
./upgrade.sh /path/to/old-swanlab --rollback /path/to/old-swanlab/backups/pre-migrate-TIMESTAMP
```

**The backup contains only configuration files. A rollback preserves current experiments, metrics, and files but cannot recover deleted data.** The script stops the rollback if it cannot confirm that all buffered metrics have been written.

Check the access port after rolling back. The older version may fail to display some charts and metrics created in the newer version. The corresponding groups may also fail to load.
