# GPU jobs from a VM, run in per-job containers on the host

How the scripts in this repository run GPU jobs from a VM, and why.
[Tests](#tests) lists what has been checked and what hasn't.

## Goal

A VM runs an AI agent, which is the threat to contain.
The GPU also drives the host's display, so it can't be passed through to the VM.
The VM must still be able to run jobs on it, CUDA jobs on an NVIDIA GPU or HIP jobs on an AMD one, one at a time, without any network path to the host.

## Overview

    VM (Ubuntu 26.04)                         Host (Debian)
    -----------------                         -------------
    build in /cluster  <---- virtiofs ------> LVM volume, through virtiofsd (as _dogflux)
    flux run -g1 -t 1h gpurun ./app                         |
      └─ ssh ---------------- vsock:2222 ---> systemd socket (user units of _dogflux)
                                                └─ podman run --rm -i ... sshd -i
                                                     └─ the job: GPU + /cluster, no network

- **Flux, in the VM,** queues the jobs.
- **Each SSH connection gets its own container,** which is removed when the connection closes.
  sshd runs in the container.
  The host only accepts the connection and relays bytes.
- **`/cluster` has the same path** in the VM and in the container.
  Nothing is copied for each job.

## Decisions

| Subject | Decision | Main reason |
| --- | --- | --- |
| Distro | Ubuntu 26.04 in the VM and in the image | jobs are built in the VM itself, so the image must match it; CUDA and ROCm both support it |
| Image | minimal, the same for NVIDIA and AMD: OS, sshd, a few system libraries | the host isn't touched when CUDA or ROCm is upgraded |
| GPU libraries | shipped by the VM in `/cluster`; NVIDIA driver libraries injected by CDI | the VM is the only source of truth for versions |
| Scheduler | flux-core 0.92.0, without Fluxion, running under the VM account | its scheduler handles GPUs; multi-user mode would need munge and a setuid helper |
| Flux package | built from the pinned, checksummed tarball in an `ubuntu:26.04` container in the VM, with our own packaging files | no official packages; the tarball lacks upstream's, which also require `flux-security` |
| Serialization | one GPU declared, and every job must request it | Flux runs jobs in parallel by default |
| Default job duration | 1 hour, changed with `-t` | a hung job doesn't block the queue forever |
| Container lifetime | one per connection | clean `/tmp`, no leftover processes, no extra privilege |
| Shared directory | virtiofs on a dedicated LVM volume, 80 GB by default, `nosuid,nodev` | near-native speed, and the agent can't fill the host's disk |
| virtiofsd | one, run as `_dogflux` through a socket unit, without network, `_dogflux`'s home, `/run/user` or the SSH keys | an escape lands neither in a root process nor in what `_dogflux` uses to run jobs |
| VM | `qemu:///system`, changed with `virt-xml` | QEMU runs as a separate, confined account |
| Access control | SSH key only, no filter on the VM's vsock ID | enough, since sshd is inside the container |

## Host requirements

Debian, with libvirt running the VM under `qemu:///system`, a free LVM volume group and, for an NVIDIA GPU, NVIDIA's container toolkit.
The VM's memory and the container's `MEMORY` must fit in the host's RAM together: on a host with less memory, lower one of them; on one with more, `MEMORY` can grow for larger jobs.

## Host

**Account:** `_dogflux`, without password or sudo, with subordinate UIDs and lingering.
Its name starts with an underscore, as Debian Policy asks of new system accounts, so it can't collide with one that an administrator creates.
On AMD it is added to the groups that own the GPU's device files (`render`), and to no others.
NVIDIA's device files must be open to all, as the driver makes them by default.

**Units of `_dogflux`:**

- a socket on `vsock::2222`, with `Accept=yes` and a connection limit;
- a service started for each connection, which takes a lock (`flock`) and then runs the container.
  The lock guarantees a single container at a time, even if something bypasses Flux.

**Container:**

| Setting | Value |
| --- | --- |
| Privileges | rootless, `--cap-drop=all`, `no-new-privileges`, read-only root filesystem |
| Runtime | runc for NVIDIA, whose CDI hooks write to the root before runc makes it read-only (crun does it before them); crun for AMD, which alone can keep `_dogflux`'s groups for the device files |
| Network | `--network=none` |
| System calls | podman's default filter, minus 32-bit calls, vsock and other special sockets, namespaces and mounts |
| User | the VM user's UID and GID inside (`VM_UID` and `VM_GID`, from 1000 to 65533), mapped to `_dogflux` |
| Memory | `MEMORY`, 16 GB by default, no swap, `/tmp` and `/dev/shm` included |
| Processes and threads | 128 |
| Duration | 24 hours at most, whatever Flux allows, counted once the job has the GPU |
| CPU | weight 20 for all of `_dogflux`'s processes, against 100 for each other user, so the host's own desktop session stays responsive |
| OOM score | 1000, so that it goes first when the host runs out of memory |
| Mounts | `/cluster` read-write; SSH keys read-only, owned by the host's root |
| GPU, NVIDIA | the chosen GPU, named by its UUID, through CDI, from NVIDIA's generated description, keeping only that GPU, `nvidiactl`, `nvidia-uvm` and `nvidia-uvm-tools`, and no mount from `/run` or `/tmp`, where the host daemons' sockets are (`nvidia-persistenced` and others) |
| GPU, AMD | `/dev/kfd` and the chosen GPU's render node only, found by PCI address among the AMD GPUs (vendor `0x1002`) |

**Shared directory:** only root and `_dogflux` can enter it, so the host's other users and their desktop tools never read the agent's files.
virtiofsd's socket is a system unit that only `libvirt-qemu` can open.
It starts virtiofsd when the VM connects.
virtiofsd's unit is sandboxed by systemd as well: it can't create setuid or setgid files, so a `chmod u+s` or `g+s` in `/cluster` fails.
It can't hide parts of `/proc`, since virtiofsd then couldn't mount its own in its sandbox.

**Never:** load an image built in the VM, or give the VM or a container access to the podman socket.

## VM

- **XML changes:** a vsock device, the `/cluster` filesystem, and shared memory if it is missing.
  They apply after a full shutdown and start.
- **A clean VM:** `/cluster` must be its only writable share of the host's files, and it must have no host or USB device passed through, nor memory shared with the host.
  `configure-vm.sh` lists any it finds and asks before going on.
- **Ownership:** everything in `/cluster` belongs to the VM user, whose UID and GID `setup-vm.sh` prints for `setup-host.sh`.
  `chown` to another user fails.
- **Flux configuration:** one GPU, `policy.limits.job-size.min.ngpus = 1`, and a default duration of 1 hour.
  Flux is a system unit that runs as the VM user, so its commands find it without `FLUX_URI`.
- **`gpurun`:** runs a command in the container over SSH.
  It forwards the current directory and a short list of variables (such as `LD_LIBRARY_PATH` and `ROCM_PATH`), and returns the exit code.
  The rest of the VM's environment isn't passed on.
- **Caches:** CUDA's JIT cache goes in `/cluster/.cache/cuda`, and `XDG_CACHE_HOME` (ROCm's comgr cache among others) in `/cluster/.cache`, otherwise each job would start cold.

## Accepted limits

- **The main risk remains the host's kernel and GPU driver,** which jobs call directly.
- **The GPU is shared with the host's display.**
  A job can fill its memory, or hang it and take the host's desktop session down.
- **A job ends if its SSH connection or the VM stops.**
- **A job sees the files as they are when it runs,** not as they were when it was submitted.
- **The agent can tamper with Flux,** which runs under the same account.
  The host still enforces the lock and the container limits.
- **An escape from a job container lands in `_dogflux`,** with its network access, podman and systemd instance.
  Only virtiofsd's unit is kept away from them.

## Tests

Two setups were used, neither with a GPU, so **nothing that needs a real GPU has been tested: CUDA, ROCm, and CDI with an actual device.**

- **Host:** a disposable Debian sid host with libvirt, AppArmor and LVM, running an Ubuntu 26.04 VM.
- **VM only:** an Ubuntu 26.04 VM, without root, with podman 5.7 and runc.
  virtiofsd ran there as a user service, with a QEMU guest as its client.

| Subject | Behavior | Setup |
| --- | --- | --- |
| virtiofsd as `_dogflux` | files belong to the VM user in the VM and the container, and to `_dogflux` on the host; root's files in the VM too | host, with UID 1000 |
| The VM user's IDs | the image's `job` user gets them, taking over from Ubuntu's own user for UID 1000 or reusing an existing group; a job's files belong to `_dogflux` on the host | VM only, with 1000:1000, 1001:1000 and 2001:2002 |
| virtiofsd's sandboxed unit | the share works, with the same ownership; `chmod u+s` and `g+s` fail; the process reaches no network, home, `/run/user` or capability. With `ProtectKernelTunables` added, it can't mount `/proc` and doesn't start | VM only |
| AppArmor | blocks QEMU's access to virtiofsd's socket, except with the rule that `setup-host.sh` adds | host |
| sshd as an unprivileged user, over the accepted connection | works, with separate stderr and exit codes | host |
| Cancelled job, Flux duration reached, killed client | container removed at once | host |
| VM killed during a job | container removed within 1 s, thanks to the relay in `dogflux-run`; without it, the job would keep running | host |
| Client that doesn't log in | holds the lock for 20 s at most | host |
| System call filter | without it, a job could reach vsock despite `--network=none`. With it, sockets other than unix and IP are refused; any 32-bit or x32 call kills the process, since the 32-bit `socketcall` would let any socket through; namespaces, `clone3` and `io_uring` are refused | host, VM only |
| Memory limit | a job over the limit is killed; filling `/tmp` also kills sshd, so `gpurun` returns 255; the next job starts clean | host |
| `TIMEOUT` | a job within it keeps its exit code; one beyond it is stopped with its children, podman returns 255, and nothing is left | VM only |
| `runuser --pty` | the command gets a terminal of its own instead of root's, and keeps its exit code; its stderr joins its stdout | VM only, in a user namespace |
| Flux | refuses jobs without `-g1`, runs the others one at a time, applies the 1 hour default | host |
| Host reboot | mount, sockets, VM and jobs all come back | host |
| Start-up cost | about 1.3 s per job | host |
| NVIDIA's CDI hooks (toolkit 1.20.3) | with crun, a read-only root makes `update-ldcache` and `create-symlinks` fail and the container doesn't start; with runc they work | host |
| `make-cdi.py`, on a specification shaped like `nvidia-ctk`'s | display devices, unknown devices and daemon sockets removed, libraries kept; stops if a device CUDA needs is missing | VM only |
| `configure-vm.sh`'s check, with libvirt's commands stubbed | lists another writable share or a host device and asks; goes on for a clean VM; stops on XML it can't read | VM only |

Not tested yet:

- GPU access through CDI and through `/dev/kfd`;
- whether ROCm lists only the chosen GPU on a host with several, and CUDA on a host with several NVIDIA GPUs;
- virtiofsd's sandboxed unit as a system service run as `_dogflux`, and its mapping for a VM user other than 1000;
- whether 128 threads are enough, and which system libraries the image lacks;
- whether the memory limit also covers host memory that the GPU driver allocates for a job (a large `hipHostMalloc` or `cudaMallocHost`).

## Files

`host/` and `vm/` hold what runs on each side. [README.md](../README.md) explains setup, use and maintenance.
