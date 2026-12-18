#!/bin/bash
# Set up the VM side: Flux, gpurun, the SSH key and the /cluster mount.
# Run it as the user who will submit jobs. It calls sudo when needed, and can be run again safely.
set -euo pipefail

FLUX_VERSION=0.92.0
FLUX_SHA256=ddcd00e34772e4115cc7bb1878761a420edc91d918a93b4373e44c0b8aab8c41

here=$(dirname "$(realpath "$0")")
die() { echo "setup-vm: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

((EUID != 0)) || die "run it as your own user, not as root"
[[ -x /usr/lib/systemd/systemd-ssh-proxy ]] || die "systemd-ssh-proxy is missing"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

step "Flux $FLUX_VERSION"
installed=$(dpkg-query -W -f '${Version}' flux-core 2>/dev/null || true)
if [[ $installed == "$FLUX_VERSION"-* ]]; then
    echo "already installed"
else
    # A new VM may have no package lists yet.
    sudo apt-get update
    command -v podman >/dev/null || sudo apt-get install -y podman
    # shellcheck source=/dev/null
    . /etc/os-release
    podman build --tag localhost/dogflux-build --output "$work" \
        --build-arg BASE="docker.io/library/ubuntu:$VERSION_ID" \
        --build-arg FLUX_VERSION="$FLUX_VERSION" --build-arg FLUX_SHA256="$FLUX_SHA256" \
        "$here/flux-deb"
    podman rmi localhost/dogflux-build >/dev/null
    chmod 755 "$work"
    sudo apt-get install -y "$work"/flux-core_*.deb
fi

step "SSH key"
if [[ ! -e ~/.ssh/dogflux_ed25519 ]]; then
    install -d -m 700 ~/.ssh
    ssh-keygen -q -t ed25519 -N '' -C "dogflux@$(hostname)" -f ~/.ssh/dogflux_ed25519
fi

step "Configuration"
sed -e "s/@HOSTNAME@/$(hostname)/" -e "s/@LAST_CORE@/$(($(nproc) - 1))/" \
    "$here/flux.toml.in" >"$work/flux.toml"
sed -e "s/@USER@/$(id -un)/" "$here/dogflux.service.in" >"$work/dogflux.service"
sudo install -d /etc/dogflux /cluster
sudo install -m 644 "$work/flux.toml" "$here/ssh_config" /etc/dogflux/
sudo install -m 755 "$here/gpurun" /usr/local/bin/gpurun
sudo install -m 644 "$here/flux-shell.lua" /etc/flux/shell/lua.d/dogflux.lua
sudo install -m 644 "$work/dogflux.service" /etc/systemd/system/
# nofail: the VM must still boot when the host doesn't provide the share.
grep -q '^cluster[[:space:]]' /etc/fstab ||
    echo 'cluster /cluster virtiofs rw,nosuid,nodev,nofail 0 0' | sudo tee -a /etc/fstab >/dev/null

sudo systemctl daemon-reload
sudo systemctl enable dogflux.service
sudo systemctl restart dogflux.service

step "Done. On the host, pass these options to setup-host.sh:"
echo "--vm-key '$(<~/.ssh/dogflux_ed25519.pub)' --vm-user $(id -u):$(id -g)"
