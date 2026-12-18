#!/bin/bash
# Add what GPU jobs need to a VM: shared memory, a vsock device and the /cluster share.
# Shows each change and asks before applying it. What is already there is skipped.
#
# Usage: configure-vm.sh VM
set -euo pipefail

SOCKET=/run/dogflux/cluster.sock
export LIBVIRT_DEFAULT_URI=qemu:///system

(($# == 1)) || { sed -n '2,5s/^# \{0,1\}//p' "$0" >&2; exit 2; }
vm=$1

# Whether the VM's persistent configuration contains an element (an ElementTree path).
has() {
    virsh dumpxml --inactive "$vm" |
        python3 -c 'import sys, xml.etree.ElementTree as e; sys.exit(e.parse(sys.stdin).find(sys.argv[1]) is None)' "$1"
}
change() { virt-xml "$vm" --confirm --define "$@"; }

virsh dominfo "$vm" >/dev/null

# The design assumes that /cluster is the only way from the VM to the host's files and devices.
exposed=$(virsh dumpxml --inactive "$vm" | python3 -c '
import sys, xml.etree.ElementTree as e
devices = e.parse(sys.stdin).find("./devices")
for fs in devices.findall("filesystem"):
    source = fs.find("source")
    source = {} if source is None else source.attrib
    if source.get("socket") != sys.argv[1] and fs.find("readonly") is None:
        print("writable share of", source.get("dir") or source.get("socket") or source.get("name"),
              "as", fs.find("target").get("dir"))
for tag, what in (("hostdev", "host device"), ("redirdev", "redirected USB device"),
                  ("shmem", "memory shared with the host")):
    for device in devices.findall(tag):
        print(what + ":", e.tostring(device, encoding="unicode").split("\n")[0].strip())
' "$SOCKET")
if [[ -n $exposed ]]; then
    echo "This VM reaches more of the host than /cluster:"
    sed 's/^/  /' <<<"$exposed"
    read -rp "A rogue agent could use them to reach the host. Continue anyway? [y/N] " answer
    [[ $answer == [yY] ]] || exit 1
fi

has "./memoryBacking/access[@mode='shared']" ||
    change --edit --memorybacking source.type=memfd,access.mode=shared
has ./devices/vsock ||
    change --add-device --vsock cid.auto=yes
has "./devices/filesystem/source[@socket='$SOCKET']" ||
    change --add-device --filesystem "type=mount,driver.type=virtiofs,source.socket=$SOCKET,target.dir=cluster"

echo
echo "Changes apply once the VM has been shut down and started again."
echo "A reboot from inside the VM isn't enough."
