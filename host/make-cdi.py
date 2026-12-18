#!/usr/bin/env python3
"""Trim the CDI specification that nvidia-ctk generates down to what CUDA jobs need.

Usage: make-cdi.py INPUT OUTPUT GPU

INPUT is the JSON output of "nvidia-ctk cdi generate". This keeps:
- only the device named GPU, which jobs use; the others, and "all", are removed;
- only the device files that CUDA uses: the GPUs, nvidiactl, nvidia-uvm and nvidia-uvm-tools, which
  profilers need. The display devices (/dev/dri, /dev/nvidia-modeset) and any device a later driver
  adds are removed, with the hook arguments that create links to them in the container;
- no mount under /run, /var/run or /tmp. These hold the sockets of host daemons, such as
  nvidia-persistenced, nvidia-fabricmanager and MPS, which would give jobs a channel to processes
  running outside the container. The libraries and configuration files are elsewhere.
"""

import json
import re
import sys

KEPT_DEVICES = re.compile(r"/dev/nvidia([0-9]+|ctl|-uvm|-uvm-tools)")
RUNTIME_DIRECTORIES = ("/run/", "/var/run/", "/tmp/")


def is_removed_device(path):
    """Whether a path is under /dev, but isn't a device that jobs keep."""
    return path.startswith("/dev/") and not KEPT_DEVICES.fullmatch(path)


def is_runtime_mount(mount):
    """Whether a mount comes from, or goes to, a directory where daemons keep their sockets."""
    paths = (mount["hostPath"], mount["containerPath"])
    return any(path.startswith(RUNTIME_DIRECTORIES) for path in paths)


def trim_hook(hook):
    """Return the hook without its arguments about removed devices, or None if nothing is left."""
    args = hook["args"]
    kept = []
    removed = False
    i = 0
    while i < len(args):
        # Options that name a path come as "--link TARGET::LINK" or "--path PATH".
        if args[i] in ("--link", "--path") and i + 1 < len(args):
            value = args[i + 1]
            if any(is_removed_device(part) for part in value.split("::")):
                removed = True
            else:
                kept += args[i:i + 2]
            i += 2
        else:
            kept.append(args[i])
            i += 1
    if not removed:
        return hook
    if "--link" not in kept and "--path" not in kept:
        return None
    return {**hook, "args": kept}


def trim_edits(edits):
    if "deviceNodes" in edits:
        edits["deviceNodes"] = [d for d in edits["deviceNodes"] if not is_removed_device(d["path"])]
    if "mounts" in edits:
        edits["mounts"] = [m for m in edits["mounts"] if not is_runtime_mount(m)]
    if "hooks" in edits:
        edits["hooks"] = [h for h in map(trim_hook, edits["hooks"]) if h is not None]


def main():
    source, destination, gpu = sys.argv[1:]
    with open(source, encoding="utf-8") as file:
        spec = json.load(file)

    kept = [device for device in spec["devices"] if device["name"] == gpu]
    if not kept:
        names = [device["name"] for device in spec["devices"]]
        sys.exit(f"make-cdi: no device named {gpu} in {names}")
    spec["devices"] = kept

    trim_edits(spec.get("containerEdits", {}))
    for device in spec["devices"]:
        trim_edits(device["containerEdits"])

    # Better to fail here than in every job, if a driver names its devices differently.
    nodes = {node["path"] for edits in [spec.get("containerEdits", {})]
             + [device["containerEdits"] for device in spec["devices"]]
             for node in edits.get("deviceNodes", [])}
    if not {"/dev/nvidiactl", "/dev/nvidia-uvm"} <= nodes or not any(
            re.fullmatch(r"/dev/nvidia[0-9]+", node) for node in nodes):
        sys.exit(f"make-cdi: CUDA's devices are missing from what is left: {sorted(nodes)}")

    with open(destination, "w", encoding="utf-8") as file:
        json.dump(spec, file, indent=1)
        file.write("\n")


if __name__ == "__main__":
    main()
