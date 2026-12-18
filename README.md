# Dogflux: DOcker Gpu Flux runner

Run GPU jobs in a container with reduced security exposure.

When running an AI agent in a VM to limit its access to the host, the agent won't be able to run Cuda or ROCm on a GPU shared with the host.
Dogflux containerizes the GPU and offers access through the Flux batch scheduler.
This opens slightly more potential security risks than a pure VM but is the price to pay to run GPGPU workloads without exclusive access in the VM.

With dogflux, your agent builds code in the VM and submits jobs with Flux.
Each job runs in its own container on the host, with the GPU and a `/cluster` directory shared with the VM, but no network.
Because the VM builds code that must run in the container, they must share the same base system; for now, only Ubuntu 26.04.1 LTS is supported.

Find about more about dogflux in [the design document](design/gpu-container.md).

## Setup

To setup dogflux, follow these steps in order.
All scripts can be run multiple times safely.

1. **In the VM**, as your user. This builds Flux (a few minutes), then prints the options that tell the host about the VM: an SSH key, and your UID and GID, which own `/cluster`.

       vm/setup-vm.sh

2. **On the host, for an NVIDIA GPU only**, install NVIDIA's container toolkit.
   It isn't in Debian, so follow <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html>.
   Only the package is needed, not the runtime configuration steps.

3. **On the host**, as root, with the options printed at step 1:

       host/setup-host.sh --vg VOLUME_GROUP --vm-key 'ssh-ed25519 AAAA... dogflux@VM_HOSTNAME' --vm-user UID:GID
       host/configure-vm.sh VM_NAME

4. **Shut the VM down completely and start it again.** A reboot from inside isn't enough.

5. **In the VM**, check that it works:

       cd /cluster && flux run -g1 -t 1m gpurun ls -l /dev

The container can use `MEMORY` (16 GB by default) on top of the VM's own memory.
Both must fit in the host's RAM: on a host with less memory, lower one of them.

## Use

Everything a job needs must be in `/cluster`.

    flux run -g1 -t 10m gpurun ./app          # wait, with live output and the exit code
    flux submit -g1 -t 1h gpurun ./app        # queue and return
    flux batch job.sh                         # script with "#flux: -g1 -n1 -t 1h" lines
    flux jobs -a                              # list
    flux job attach ID                        # follow the output
    flux cancel ID
    flux run -g1 -o pty.interactive gpurun -t bash    # shell in a container

- **`-g1` is required.** This is what makes jobs run one at a time.
- **A batch script itself runs in the VM**. Only the commands started with `gpurun` run in a container, each in a new one.
- **Few variables reach the job**: see `gpurun`, and add some with `-e NAME` or `GPURUN_ENV`.
- **`gpurun` without Flux works too**, and waits for its turn without any order.

### Shipping the GPU libraries

Install CUDA or ROCm in the VM as usual, then copy what jobs need. For example:

    rsync -a /opt/rocm/ /cluster/rocm/
    export ROCM_PATH=/cluster/rocm LD_LIBRARY_PATH=/cluster/rocm/lib

    mkdir -p /cluster/cuda && rsync -a /usr/local/cuda/lib64/ /cluster/cuda/lib64/
    export LD_LIBRARY_PATH=/cluster/cuda/lib64

NVIDIA's driver libraries (`libcuda` and others) come from the host, so don't copy those.

If a job lacks a system library, add its Ubuntu package to `EXTRA_PACKAGES` in `/etc/dogflux/dogflux.conf` on the host, then run `host/setup-host.sh --image-only`.

## Maintenance, on the host

**Install kernel and GPU driver updates as soon as they come, then reboot.**
Jobs call both directly, so a flaw in either can let a job take over the host, whatever the container's limits.
On AMD, the driver is part of the kernel; on NVIDIA, it is a separate package.

From the reviewed checkout, as root:

- **Monthly, or after an OpenSSH security update:** `host/setup-host.sh --image-only`.
- **After an NVIDIA driver update:** reboot, then run `host/setup-host.sh --cdi-only`.
  Jobs refuse to start until then.
- **Settings:** `/etc/dogflux/dogflux.conf`, read again for each job.
- **Logs:** `journalctl _SYSTEMD_USER_UNIT=dogflux.socket + SYSLOG_IDENTIFIER=dogflux-run`, and `journalctl -u dogflux-virtiofsd`.

If the VM's Ubuntu release changes, change `BASE` in `host/image/Containerfile` too.

## When something fails

| Symptom | Likely cause |
|---|---|
| `gpurun`: exit code 255 | no connection, the job used up its memory, `/tmp` included, and took sshd with it, or it ran longer than `TIMEOUT` |
| `gpurun`: exit code 128+N, such as 139 | the job was killed by signal N (11 is a segmentation fault, 9 often the memory limit) |
| `requested ngpus (0) is under policy limit of 1` | `-g1` is missing |
| `fork: Interrupted system call` or thread creation fails | `PIDS_LIMIT` reached; threads count |
| the VM doesn't start, `cluster.sock: Permission denied` | the AppArmor rule added by `setup-host.sh` is missing |
| a job waits although Flux shows nothing running | a `gpurun` started outside Flux holds the lock |

## Limitations

- **One GPU per host.**
  Jobs use the single GPU chosen at setup, one job at a time, even when the host has several.
- **One VM per host.**
  The account, the shared volume, the SSH key and the vsock port all serve a single VM: setting up a second one would replace the first one's key and share its `/cluster`.
- **Fixed distributions.**
  The host must run Debian.
  The VM and the job image run Ubuntu 26.04, and the image's release must be changed by hand, through `BASE` in `host/image/Containerfile`, when the VM's changes.
- **LVM is required.**
  `/cluster` lives on a dedicated logical volume, which `setup-host.sh` creates in the volume group given with `--vg`.
- **Some values are fixed.**
  Only those in `/etc/dogflux/dogflux.conf` can be changed.
  The others are written in the scripts: the CPU weight of 20 for jobs, the 16 connections that can wait for the GPU, and Flux's 1 hour default job duration and 30 days of job history.
