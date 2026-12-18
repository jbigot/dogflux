#!/bin/bash
# Set up the host side: the _dogflux account, the shared volume, the container image and the units.
# Run it as root. It can be run again safely: what already exists is kept, except for the image,
# which is rebuilt to pick up security updates.
#
# Usage: setup-host.sh --vg NAME --vm-key FILE|KEY [--vm-user UID:GID] [--size SIZE]
#                      [--gpu nvidia|amd|none] [--amd-pci ADDRESS] [--nvidia-gpu UUID]
#        setup-host.sh --image-only
#        setup-host.sh --cdi-only
#
#   --vg NAME          LVM volume group for the shared volume
#   --size SIZE        size of that volume when it is created (default: 80G)
#   --vm-key FILE|KEY  public SSH key printed by setup-vm.sh
#   --vm-user UID:GID  IDs of the VM's user, printed by setup-vm.sh (default: 1000:1000, or as
#                      already set)
#   --gpu TYPE         default: nvidia if its driver is loaded, otherwise amd if there is an AMD GPU
#   --amd-pci ADDRESS  for example 0000:03:00.0 (default: the AMD GPU, if there is exactly one)
#   --nvidia-gpu UUID  as "nvidia-smi -L" shows it (default: the NVIDIA GPU, if there is exactly
#                      one)
#   --image-only       only rebuild the image
#   --cdi-only         only describe NVIDIA's devices and libraries again, after a driver update
set -euo pipefail

ACCOUNT=_dogflux
VOLUME=dogflux
MOUNT=/srv/dogflux
HOME_DIR=/var/lib/dogflux
CONFIG_DIR=/etc/dogflux
LIBEXEC_DIR=/usr/local/libexec/dogflux

here=$(dirname "$(realpath "$0")")
die() { echo "setup-host: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
usage() { sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0" >&2; exit 2; }

vg='' size=80G vm_key='' vm_user='' gpu='' amd_pci='' nvidia_gpu='' image_only=false cdi_only=false
while (($#)); do
    case $1 in
    --image-only) image_only=true; shift; continue ;;
    --cdi-only) cdi_only=true; shift; continue ;;
    --vg | --size | --vm-key | --vm-user | --gpu | --amd-pci | --nvidia-gpu) (($# >= 2)) || usage ;;
    *) usage ;;
    esac
    case $1 in
    --vg) vg=$2 ;;
    --size) size=$2 ;;
    --vm-key) vm_key=$2 ;;
    --vm-user) vm_user=$2 ;;
    --gpu) gpu=$2 ;;
    --amd-pci) amd_pci=$2 ;;
    --nvidia-gpu) nvidia_gpu=$2 ;;
    esac
    shift 2
done
((EUID == 0)) || die "run it as root"

# Runs a command in the account's own systemd session, which rootless podman needs. In a terminal
# of its own, so that the account can't type commands into root's (TIOCSTI) if it was taken over.
as_account() {
    local uid
    uid=$(id -u "$ACCOUNT")
    (cd "$HOME_DIR" && runuser --pty -u "$ACCOUNT" -- \
        env HOME="$HOME_DIR" XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@")
}

# Sets a variable in dogflux.conf, adding it if the file predates it.
set_conf() {
    if grep -q "^$1=" "$CONFIG_DIR/dogflux.conf"; then
        sed -i "s|^$1=.*|$1=$2|" "$CONFIG_DIR/dogflux.conf"
    else
        echo "$1=$2" >>"$CONFIG_DIR/dogflux.conf"
    fi
}

build_image() {
    step "Container image"
    # Copied first, because the account can't read the directory of these scripts.
    install -d "$CONFIG_DIR/image"
    install -m 644 "$here"/image/* "$CONFIG_DIR/image/"
    local EXTRA_PACKAGES
    # shellcheck source=/dev/null
    . "$CONFIG_DIR/dogflux.conf"
    as_account podman build --pull=newer --no-cache --tag "$IMAGE" \
        --build-arg EXTRA_PACKAGES="$EXTRA_PACKAGES" \
        --build-arg JOB_UID="${VM_UID:-1000}" --build-arg JOB_GID="${VM_GID:-1000}" \
        "$CONFIG_DIR/image"
    as_account podman image prune --force
}

# Prints the PCI address of each AMD GPU that has a render node, the device file that jobs use.
amd_gpus() {
    local node address
    for node in /dev/dri/by-path/pci-*-render; do
        [[ -e $node ]] || continue
        address=${node#/dev/dri/by-path/pci-}
        address=${address%-render}
        if [[ $(<"/sys/bus/pci/devices/$address/vendor") == 0x1002 ]]; then
            echo "$address"
        fi
    done
}

# Writes NVIDIA's description of its devices and driver libraries for podman (CDI) to a file, each
# GPU named by its UUID.
generate_cdi() {
    # The driver creates nvidia-uvm on first use, and only existing devices are described.
    [[ -e /dev/nvidia-uvm ]] || nvidia-modprobe -c 0 -u
    nvidia-ctk cdi generate --format=json --vendor=dogflux.local --class=gpu \
        --device-name-strategy=uuid --output="$1"
}

# Prints the UUID of each NVIDIA GPU.
nvidia_gpus() {
    local generated
    generated=$(mktemp)
    generate_cdi "$generated"
    python3 -c 'import json, sys
for device in json.load(open(sys.argv[1]))["devices"]:
    if device["name"] != "all":
        print(device["name"])' "$generated"
    rm "$generated"
}

# Describes the NVIDIA GPU whose UUID is given for podman, keeping only what CUDA needs. The
# description names the driver's files, so dogflux-run refuses to start a job after an update.
make_cdi() {
    step "NVIDIA devices and libraries"
    local generated
    generated=$(mktemp)
    generate_cdi "$generated"
    install -d /etc/cdi
    python3 "$here/make-cdi.py" "$generated" /etc/cdi/dogflux.json "$1"
    rm "$generated"
    cp /proc/driver/nvidia/version "$CONFIG_DIR/nvidia-version"
}

if $image_only; then
    build_image
    exit
fi
if $cdi_only; then
    # shellcheck source=/dev/null
    . "$CONFIG_DIR/dogflux.conf"
    [[ $GPU == nvidia ]] || die "--cdi-only is for NVIDIA GPUs only"
    make_cdi "$NVIDIA_GPU"
    exit
fi

[[ -n $vg && -n $vm_key ]] || usage
vgs "$vg" >/dev/null || die "no volume group named $vg"
[[ -f $vm_key ]] && vm_key=$(<"$vm_key")
# The key comes from the VM, so make sure it is one plain key, without options or extra lines.
[[ $vm_key =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] ||
    die "--vm-key must be a single ssh-ed25519 public key"
# From 1000, to stay clear of the image's system accounts, and within rootless podman's namespace.
if [[ -n $vm_user ]]; then
    [[ $vm_user =~ ^([1-9][0-9]{3,4}):([1-9][0-9]{3,4})$ ]] &&
        ((10#${BASH_REMATCH[1]} <= 65533 && 10#${BASH_REMATCH[2]} <= 65533)) ||
        die "--vm-user must be UID:GID, each from 1000 to 65533"
fi

if [[ -z $gpu ]]; then
    if [[ -e /proc/driver/nvidia/version ]]; then
        gpu=nvidia
    elif [[ -n $(amd_gpus) ]]; then
        gpu=amd
    else
        die "found neither an NVIDIA nor an AMD GPU: choose one with --gpu, or use --gpu none"
    fi
fi
case $gpu in
nvidia)
    command -v nvidia-ctk >/dev/null ||
        die "nvidia-ctk is missing: install NVIDIA's nvidia-container-toolkit first (see README.md)"
    # NVIDIA jobs run with runc, which doesn't keep the account's groups.
    [[ $(stat -L -c %a /dev/nvidiactl) == *6 ]] ||
        die "/dev/nvidiactl must be readable and writable by all, as the driver makes it by default"
    mapfile -t found < <(nvidia_gpus)
    if [[ -z $nvidia_gpu ]]; then
        ((${#found[@]} == 1)) ||
            die "found ${#found[@]} NVIDIA GPUs, choose one with --nvidia-gpu: ${found[*]}"
        nvidia_gpu=${found[0]}
    fi
    [[ " ${found[*]} " == *" $nvidia_gpu "* ]] ||
        die "no NVIDIA GPU with the UUID $nvidia_gpu; found: ${found[*]}"
    ;;
amd)
    mapfile -t found < <(amd_gpus)
    if [[ -z $amd_pci ]]; then
        ((${#found[@]} == 1)) ||
            die "found ${#found[@]} AMD GPUs, choose one with --amd-pci: ${found[*]}"
        amd_pci=${found[0]}
    fi
    [[ " ${found[*]} " == *" $amd_pci "* ]] ||
        die "no AMD GPU with a render node at $amd_pci; found: ${found[*]}"
    [[ -e /dev/kfd ]] || die "/dev/kfd is missing: the kernel has no ROCm support for this GPU"
    ;;
none) ;;
*) usage ;;
esac

step "Packages"
apt-get update
apt-get install -y --no-install-recommends \
    catatonit crun dbus-user-session netavark openssh-client passt podman runc uidmap virtinst virtiofsd

step "Account"
if ! getent passwd "$ACCOUNT" >/dev/null; then
    useradd --system --user-group --add-subids-for-system \
        --create-home --home-dir "$HOME_DIR" --shell /usr/sbin/nologin "$ACCOUNT"
fi
chmod 700 "$HOME_DIR"
grep -q "^$ACCOUNT:" /etc/subuid || die "$ACCOUNT has no subordinate UIDs in /etc/subuid"
# Only the groups that own the GPU's device files.
case $gpu in
amd) devices=(/dev/kfd "/dev/dri/by-path/pci-$amd_pci-render") ;;
*) devices=() ;;
esac
groups_changed=false
for device in "${devices[@]}"; do
    group=$(stat -L -c %G "$device")
    if [[ $group != root && " $(id -nG "$ACCOUNT") " != *" $group "* ]]; then
        usermod --append --groups "$group" "$ACCOUNT"
        groups_changed=true
    fi
done

step "Shared volume"
lvs "$vg/$VOLUME" >/dev/null 2>&1 || lvcreate --yes --name "$VOLUME" --size "$size" "$vg"
# Checked separately, in case a previous run stopped before formatting. Other content is kept.
fstype=$(blkid -p -o value -s TYPE "/dev/$vg/$VOLUME" || true)
case $fstype in
'') mkfs.ext4 -q -L dogflux "/dev/$vg/$VOLUME" ;;
ext4) ;;
*) die "/dev/$vg/$VOLUME already holds $fstype, not ext4" ;;
esac
install -d "$MOUNT"
grep -q "[[:space:]]${MOUNT}[[:space:]]" /etc/fstab ||
    echo "/dev/$vg/$VOLUME $MOUNT ext4 nosuid,nodev,nofail 0 2" >>/etc/fstab
systemctl daemon-reload
mountpoint -q "$MOUNT" || mount "$MOUNT"
# Nothing on the host but the account may look at the agent's files.
chown "root:$ACCOUNT" "$MOUNT"
chmod 750 "$MOUNT"
install -d -o "$ACCOUNT" -g "$ACCOUNT" -m 700 "$MOUNT/cluster"

step "Configuration and keys"
install -d "$CONFIG_DIR" "$LIBEXEC_DIR"
install -d -g "$ACCOUNT" -m 750 "$CONFIG_DIR/keys"
if [[ ! -e $CONFIG_DIR/dogflux.conf ]]; then
    cat >"$CONFIG_DIR/dogflux.conf" <<CONF
# Settings of the GPU job containers, read by dogflux-run for each job.

# nvidia, amd or none
GPU=$gpu
# PCI address of the GPU, for amd only
AMD_PCI_ADDRESS=$amd_pci
# UUID of the GPU, for nvidia only
NVIDIA_GPU=$nvidia_gpu

# IDs of the VM's user, who owns /cluster. Run setup-host.sh with --vm-user to change them.
VM_UID=1000
VM_GID=1000

IMAGE=localhost/dogflux
CLUSTER_DIR=$MOUNT/cluster

# /tmp and /dev/shm included, and no swap
MEMORY=16g
# Threads count too
PIDS_LIMIT=128
# Longest run of a job in seconds, whatever Flux allows. Waiting for the GPU doesn't count.
TIMEOUT=86400

# Ubuntu packages to add to the image. Run "setup-host.sh --image-only" after changing it.
EXTRA_PACKAGES=""
CONF
else
    # The GPU may have changed since the file was written.
    set_conf GPU "$gpu"
    set_conf AMD_PCI_ADDRESS "$amd_pci"
    set_conf NVIDIA_GPU "$nvidia_gpu"
    echo "keeping the other settings of the existing $CONFIG_DIR/dogflux.conf"
fi
# From --vm-user, or as already set, or 1000 for a file that predates these settings.
[[ -n $vm_user ]] ||
    vm_user=$(. "$CONFIG_DIR/dogflux.conf" && echo "${VM_UID:-1000}:${VM_GID:-1000}")
vm_uid=${vm_user%:*} vm_gid=${vm_user#*:}
set_conf VM_UID "$vm_uid"
set_conf VM_GID "$vm_gid"
if [[ ! -e $CONFIG_DIR/keys/ssh_host_ed25519_key ]]; then
    ssh-keygen -q -t ed25519 -N '' -C gpubox -f "$CONFIG_DIR/keys/ssh_host_ed25519_key"
fi
echo "restrict,pty $vm_key" >"$CONFIG_DIR/keys/authorized_keys"
chown "root:$ACCOUNT" "$CONFIG_DIR"/keys/*
chmod 640 "$CONFIG_DIR"/keys/*
python3 "$here/make-seccomp.py" /usr/share/containers/seccomp.json "$CONFIG_DIR/seccomp.json"
install -m 755 "$here/dogflux-run" "$LIBEXEC_DIR/dogflux-run"

[[ $gpu != nvidia ]] || make_cdi "$nvidia_gpu"

step "Access to the socket for QEMU"
# AppArmor confines QEMU to the files that libvirt knows about.
if [[ -d /etc/apparmor.d/abstractions ]]; then
    override=/etc/apparmor.d/local/abstractions/libvirt-qemu
    rule='/run/dogflux/cluster.sock rw,'
    install -d "$(dirname "$override")"
    grep -qsxF "$rule" "$override" || echo "$rule" >>"$override"
fi

step "Services"
echo vhost_vsock >/etc/modules-load.d/dogflux.conf
modprobe vhost_vsock
install -m 644 "$here/units/dogflux.socket" "$here/units/dogflux@.service" /etc/systemd/user/
install -m 644 "$here/units/dogflux-virtiofsd.socket" /etc/systemd/system/
sed -e "s#@MOUNT@#$MOUNT#" -e "s/@UID@/$(id -u "$ACCOUNT")/" -e "s/@GID@/$(id -g "$ACCOUNT")/" \
    -e "s/@VM_UID@/$vm_uid/" -e "s/@VM_GID@/$vm_gid/" \
    "$here/units/dogflux-virtiofsd.service.in" >/etc/systemd/system/dogflux-virtiofsd.service
# Jobs get a fifth of the CPU that the desktop gets when both want more than there is. Set on the
# slice of all the account's processes, since a container's weight only counts among those.
slice=/etc/systemd/system/user-$(id -u "$ACCOUNT").slice.d
install -d "$slice"
printf '[Slice]\nCPUWeight=20\n' >"$slice/50-dogflux.conf"
systemctl daemon-reload
systemctl enable --now dogflux-virtiofsd.socket

loginctl enable-linger "$ACCOUNT"
# The account's systemd instance gets its groups when it starts, and passes them on to the jobs. A
# restart stops a running job.
if $groups_changed; then
    systemctl restart "user@$(id -u "$ACCOUNT").service"
else
    systemctl start "user@$(id -u "$ACCOUNT").service"
fi
build_image
as_account systemctl --user daemon-reload
as_account systemctl --user enable --now dogflux.socket

step "Done. Next, run configure-vm.sh with the VM's name."
