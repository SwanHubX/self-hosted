#!/usr/bin/env bash
# Install missing or outdated Docker Engine and Compose on Ubuntu or CentOS.
set -eo pipefail

engine_ok() {
  local version
  version=$(docker version --format '{{.Server.Version}}' 2>/dev/null || dockerd --version 2>/dev/null) || return 1
  [[ $version =~ ([0-9]+)\.([0-9]+) ]] || return 1
  (( BASH_REMATCH[1] > 20 || (BASH_REMATCH[1] == 20 && BASH_REMATCH[2] >= 10) ))
}

compose_ok() {
  local version
  version=$(docker compose version --short 2>/dev/null) || return 1
  [[ $version =~ ^v?([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 5 ))
}

new_install=0
if ! command -v dockerd >/dev/null && ! command -v docker >/dev/null; then
  new_install=1
fi
packages=()
if ! engine_ok; then
  packages+=(docker-ce docker-ce-cli containerd.io)
fi
if ! compose_ok; then
  packages+=(docker-compose-plugin)
fi
if (( ${#packages[@]} == 0 )); then
  echo "Docker Engine and Compose already meet the requirements."
  exit 0
fi

if [[ ! -r /etc/os-release ]]; then
  echo "Automatic installation requires Ubuntu or CentOS. On macOS or Windows, use Docker Desktop." >&2
  exit 1
fi
# shellcheck source=/dev/null
source /etc/os-release
case "$ID" in
  ubuntu)
    sudo apt-get update
    sudo apt-get install -y ca-certificates curl gnupg
    sudo mkdir -p /etc/apt/keyrings
    curl -fsSL https://mirrors.aliyun.com/docker-ce/linux/ubuntu/gpg |
      sudo gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
    sudo chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://mirrors.aliyun.com/docker-ce/linux/ubuntu $VERSION_CODENAME stable" |
      sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
    sudo apt-get update
    sudo apt-get install -y "${packages[@]}"
    ;;
  centos)
    sudo yum install -y yum-utils
    sudo yum-config-manager --add-repo https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo
    sudo yum makecache fast
    sudo yum install -y "${packages[@]}"
    sudo systemctl enable --now docker
    ;;
  *)
    echo "Automatic installation requires Ubuntu or CentOS." >&2
    exit 1
    ;;
esac

if ! engine_ok || ! compose_ok; then
  echo "Verify Docker Engine >= 20.10 and Docker Compose >= 5.0." >&2
  exit 1
fi
if (( new_install )); then
  sudo usermod -aG docker "${SUDO_USER:-$(id -un)}"
  echo "Sign in again to activate Docker group membership."
fi
