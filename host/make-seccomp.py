#!/usr/bin/env python3
"""Derive the job container's system call filter from podman's default one.

Usage: make-seccomp.py INPUT OUTPUT

On top of podman's default filter, this blocks:
- 32-bit system calls. Their socketcall() passes its arguments in memory, out of a filter's reach, so
  it would let any socket through, whatever rules apply to socket();
- sockets other than unix and IP ones. vsock in particular isn't covered by --network=none, so a job
  could otherwise reach the host's vsock services;
- the creation of namespaces, and mounts. Many kernel exploits start from a user namespace.
"""

import json
import sys

ENOSYS = 38
EPERM = 1
ALLOWED_FAMILIES = (1, 2, 10)  # AF_UNIX, AF_INET, AF_INET6
# CLONE_NEW{NS,CGROUP,UTS,IPC,USER,PID,NET}
NAMESPACE_FLAGS = 0x7E020000
BLOCKED = {
    "fsconfig", "fsmount", "fsopen", "fspick", "mount", "mount_setattr", "move_mount", "open_tree",
    "pivot_root", "setns", "umount", "umount2", "unshare",
}
REPLACED = {"clone", "clone3", "socket"}


def rule(names, action, args=(), errno=None):
    result = {"names": names, "action": action, "args": list(args), "includes": {}, "excludes": {}}
    if errno is not None:
        result["errnoRet"] = errno
    return result


def main():
    source, destination = sys.argv[1:]
    with open(source, encoding="utf-8") as file:
        profile = json.load(file)

    syscalls = []
    for entry in profile["syscalls"]:
        entry["names"] = [n for n in entry["names"] if n not in BLOCKED | REPLACED]
        if entry["names"]:
            syscalls.append(entry)

    syscalls.append(rule(sorted(BLOCKED), "SCMP_ACT_ERRNO", errno=EPERM))
    # clone3 passes its flags in memory, which a filter can't read. ENOSYS makes glibc use clone.
    syscalls.append(rule(["clone3"], "SCMP_ACT_ERRNO", errno=ENOSYS))
    syscalls.append(rule(["clone"], "SCMP_ACT_ALLOW", [
        {"index": 0, "value": NAMESPACE_FLAGS, "valueTwo": 0, "op": "SCMP_CMP_MASKED_EQ"}]))
    for family in ALLOWED_FAMILIES:
        syscalls.append(rule(["socket"], "SCMP_ACT_ALLOW", [
            {"index": 0, "value": family, "valueTwo": 0, "op": "SCMP_CMP_EQ"}]))

    profile["syscalls"] = syscalls
    # Without its 32-bit subarchitectures, a native architecture kills any 32-bit system call.
    for architecture in profile["archMap"]:
        architecture["subArchitectures"] = []
    with open(destination, "w", encoding="utf-8") as file:
        json.dump(profile, file, indent=1)
        file.write("\n")


if __name__ == "__main__":
    main()
