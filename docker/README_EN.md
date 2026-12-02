## Deployment via Docker

[中文](./README.md)

> Make sure [Docker](https://docs.docker.com/engine/install/) is installed on your server. If not, see the [Docker installation guide](https://docs.docker.com/engine/install/) or use [`scripts/install-docker.sh`](../scripts/install-docker.sh).
> If the Docker Compose plugin is missing, see the [Docker Compose documentation](https://github.com/docker/compose/) or use [`scripts/install-docker-compose.sh`](../scripts/install-docker-compose.sh).

### Online Deployment

If the server has internet access, run `./install-dockerhub.sh` to deploy. When installation finishes, you will see the **SwanLab** banner below.

```bash
$ ./install-dockerhub.sh

...
   _____                    _           _
  / ____|                  | |         | |
 | (_____      ____ _ _ __ | |     __ _| |__
  \___ \ \ /\ / / _` | '_ \| |    / _` | '_ \
  ____) \ V  V / (_| | | | | |___| (_| | |_) |
 |_____/ \_/\_/ \__,_|_| |_|______\__,_|_.__/

 Self-Hosted Docker v2.4 - @SwanLab

🎉 Wow, the installation is complete. Everything is perfect.
🥰 Congratulations, self-hosted SwanLab can be accessed using {IP}:8000
```

> On Windows, run `install-nowsl.sh` after installing Docker Desktop.

### Intranet Deployment

1. **Pull the images on a host with internet access:** Run `scripts/pull-images.sh --save`. The script creates `swanlab_images.tar` in the working directory, containing all required images. Make sure Docker is installed and running on that host.
2. **Copy the archive to the target host:** Upload `swanlab_images.tar` to the target host, for example with `scp` or `sftp`.
3. **Load the images on the target host:** Run `docker load -i swanlab_images.tar`, then `docker images` to verify that all images from the archive are present.
4. **Install SwanLab:** Run `./install.sh` and follow the same steps as an online installation.

#### Private Registry (Optional)

If your intranet uses a private Harbor registry instead of `docker load`:

1. On a host with internet access, pull every image listed in [scripts/pull-images.sh](../scripts/pull-images.sh) and push it to your internal Harbor. Keep the `self-hosted/...` repository suffix unchanged, including the two-level paths `minio/minio` and `minio/mc`:

   ```bash
   HARBOR="harbor.example.com/swanlab"   # replace with your registry
   docker login "${HARBOR%%/*}"          # login first if the registry is private
   for image in $(grep -oE '"repo\.swanlab\.cn/[^"]+"' scripts/pull-images.sh | tr -d '"'); do
     target="${HARBOR}/${image#*/}"      # repo.swanlab.cn/self-hosted/xxx -> ${HARBOR}/self-hosted/xxx
     docker pull "$image" && docker tag "$image" "$target" && docker push "$target"
   done
   ```

2. On the target host, replace the image prefix `repo.swanlab.cn` in `swanlab/docker-compose.yaml` with `harbor.example.com/swanlab`.
3. **Upgrade order:** After each release, push the new images to your registry using the steps above before running `./upgrade.sh`. `upgrade.sh` never rewrites custom Harbor domains, so keep the compose image prefix consistent with your Harbor path.

### Port Configuration

To access experiments remotely, open the following port:

| Port | Configurable | Description                                                                                           |
| ---- | ------------ | ----------------------------------------------------------------------------------------------------- |
| 8000 | Yes          | Gateway port for external requests. For public deployments, consider using `80`.                      |

### Configuration Options

The installer prompts for two settings:

1. Data directory (default: `./data`). Use a fixed path for long-term storage, such as `/data`.
2. Service port (default: `8000`). On a public server, you can use `80`.

For non-interactive installs, the script accepts three options:

- `-d`: Data directory
- `-p`: Service port
- `-s`: Skip prompts. Required for non-interactive installs.

For example, to specify the storage path as `/data` and expose port `80`:

```bash
$ ./install.sh -d /data -p 80 -s
```

### What the Installer Creates

The installer creates a `swanlab/` directory containing:

- `docker-compose.yaml`: Docker Compose configuration
- `.env`: environment file with the initial database password

Run `docker compose ps -a` in that directory to check container status:

```bash
$ docker compose ps -a                                                                                                                                                                (base)
NAME                 IMAGE                                                                   COMMAND                  SERVICE          CREATED          STATUS                    PORTS
swanlab-clickhouse   repo.swanlab.cn/self-hosted/clickhouse-server:24.3                      "/entrypoint.sh"         clickhouse       22 minutes ago   Up 22 minutes (healthy)   8123/tcp, 9000/tcp, 9009/tcp
swanlab-cloud        repo.swanlab.cn/self-hosted/swanlab-cloud:v1                     "/docker-entrypoint.…"   swanlab-cloud    22 minutes ago   Up 21 minutes             80/tcp
swanlab-fluentbit    repo.swanlab.cn/self-hosted/fluent-bit:3.1                       "/fluent-bit/bin/flu…"   fluent-bit       22 minutes ago   Up 22 minutes             2020/tcp
swanlab-house        repo.swanlab.cn/self-hosted/swanlab-house:v1                     "./app"                  swanlab-house    22 minutes ago   Up 21 minutes (healthy)   3000/tcp
swanlab-logrotate    repo.swanlab.cn/self-hosted/logrotate:1.0                         "/sbin/tini -- /usr/…"   logrotate        22 minutes ago   Up 22 minutes
swanlab-minio        repo.swanlab.cn/self-hosted/minio/minio:RELEASE.2025-02-28T09-55-16Z   "/usr/bin/docker-ent…"   minio            22 minutes ago   Up 22 minutes (healthy)   9000/tcp
swanlab-next         repo.swanlab.cn/self-hosted/swanlab-next:v1                      "docker-entrypoint.s…"   swanlab-next     22 minutes ago   Up 21 minutes             3000/tcp
swanlab-postgres     repo.swanlab.cn/self-hosted/postgres:16.1                        "docker-entrypoint.s…"   postgres         22 minutes ago   Up 22 minutes (healthy)   5432/tcp
swanlab-redis        repo.swanlab.cn/self-hosted/redis-stack:7.2.0-v15         "/entrypoint.sh"         redis            22 minutes ago   Up 22 minutes (healthy)   6379/tcp
swanlab-server       repo.swanlab.cn/self-hosted/swanlab-server:v1                    "docker-entrypoint.s…"   swanlab-server   22 minutes ago   Up 21 minutes (healthy)   3000/tcp
swanlab-traefik      repo.swanlab.cn/self-hosted/traefik:v3.1                         "/entrypoint.sh trae…"   traefik          22 minutes ago   Up 22 minutes (healthy)   0.0.0.0:8000->80/tcp, [::]:8000->80/tcp
```

View container logs with `docker compose logs <container_name>`.

### Upgrade

Run `./upgrade.sh` to upgrade.

> The upgrade automatically migrates legacy registry layouts (Tencent CCR / early ACR naming) to `repo.swanlab.cn`. The first upgrade after migration re-pulls all images; old ones can be cleaned up with `docker image prune`. For intranet deployments or private Harbor registries, push the images first (see [Intranet Deployment](#intranet-deployment)). Compose files that reference a custom Harbor domain are never rewritten automatically.
