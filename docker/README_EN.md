# Legacy Docker Single-Instance Deployment (Installation Closed)

[中文](./README.md)

The legacy single-instance deployment under `docker/` is no longer maintained. It no longer provides install scripts or a default deployment entrypoint. Do not use older tutorials to install new instances.

- **Fresh deployment**: start with [`docker-v2/install.sh`](../docker-v2/install.sh). See the [docker-v2 deployment guide](../docker-v2/README_EN.md).
- **Existing run directory from a version before 3.7.0** (containing `.env`, `docker-compose.yaml`, and `data/`): migration stops the old services, so schedule a maintenance window first, then run this from the repository's `docker-v2` directory:

  ```bash
  ./upgrade.sh /path/to/old-swanlab
  ```

  When `upgrade.sh` detects a legacy deployment, it asks for manual confirmation and migrates it in place to the docker-v2 version in this checkout. A production upgrade must run in an interactive terminal, and confirmation cannot be bypassed in a non-interactive run. Before upgrading, review the legacy-version notes in [Upgrade and rollback](../docker-v2/README_EN.md#upgrade-and-rollback).

The legacy files retained here exist only for detection, migration, and compatibility with existing installations. They are not a deployment entrypoint.
