# Security

This page covers the privilege model, a read-only root filesystem, the patches in the keepalived binary, image signatures and what the image contains. It is for operators who harden or audit a deployment.

## Privilege model

The container runs as root by design. keepalived needs `NET_ADMIN` to add and remove the virtual IP on a host interface and `NET_RAW` to build raw VRRP packets. Grant those two capabilities with `cap_add` rather than `privileged`, and mount `/etc/keepalived` read-only. That mount is the only bind mount the image needs.

Add `SYS_NICE` only when your `keepalived.conf` asks for realtime scheduling or a negative `vrrp_priority` or `checker_priority`, as [Configuration](configuration.md#realtime-scheduling) describes. It lets processes in the container raise their own scheduling priority. A realtime process can hold a CPU core ahead of other work on the host. keepalived limits how long it may use the CPU without waiting, to 10 milliseconds by default. `vrrp_rlimit_rttime` and `checker_rlimit_rttime` change that limit.

One scan finding is accepted, the "image user should not be root" check (AVD-DS-0002), because a non-root user cannot manage the virtual IP. Current scan results are in the repository's Security tab.

## Read-only root filesystem

The container root filesystem is writable by default, and `read_only: true` needs one addition. At startup keepalived creates its own pidfile and its VRRP child's pidfile under `/run`. When it cannot create a pidfile, it treats that as proof that a second instance runs. On a read-only root it logs `daemon is already running` and exits, and that message names the wrong cause. A tmpfs at `/run` is all a read-only profile needs:

```yaml
    read_only: true
    tmpfs:
      - /run:size=1m
```

`/tmp` is a separate question. The three state dumps write there, as [Monitoring and alerts](monitoring.md#reading-the-current-state) describes. On a read-only root a dump logs that it cannot open its file, such as `Can't open /tmp/keepalived.stats`, and keepalived continues. Add a second tmpfs at `/tmp` only if you use the dumps. A metrics exporter in another container reads the dumps too, so it needs `/tmp` as a volume both containers mount, not a private tmpfs.

## The keepalived patches

keepalived is built from a pinned official source release with two [checked-in patches](../patches/). The build applies them with `patch -p1 --fuzz=0`, so source drift on a version bump fails the build instead of shipping an unpatched binary.

The first patch reports a track or notify script that could not be executed. keepalived redirects the script's stderr to `/dev/null` before `execve`. It then reports an exec failure through stderr and syslog, and a container has neither. Without the patch, a script whose interpreter the image lacks, or one on a `noexec` mount, fails with no symptom at all. A track script is the worse case. Its child exits 0 after the failed `execve`, keepalived reads that as the script succeeding, and the host holds the virtual IP through an outage of the service the script watches.

`KeepalivedScriptExecFailed` matches the line the patch makes visible, and the build-time test checks its three log strings against the shipped binary. The patch is dropped once a pinned keepalived release reports the failure itself.

The second patch makes realtime scheduling work and keeps it, and stops a signal that kills a script from reaching keepalived's own processes. It fixes three faults in keepalived:

- Alpine's C library, musl, always refuses the call keepalived uses to switch to realtime. The patch asks the kernel directly, as glibc does.
- After a failed switch under `max_auto_priority`, keepalived logged `Set realtime priority` anyway and went on treating the process as realtime. On musl every script it ran after that then logged `child process: cannot reset realtime scheduling`. The patch records and logs the switch only when it succeeds. Upstream merged this fix and the musl one in [pull request #2736](https://github.com/acassen/keepalived/pull/2736) after 2.4.3.
- A script's process kept the pid of the keepalived process that started it. So on any C library, a realtime process went back to normal scheduling at its first script, with no log line. When a signal killed a script run through a shell, such as a `</path` file test, the signal went to the VRRP or checker process. `SIGTERM` stopped that process until keepalived restarted it, and `SIGHUP` made it reload over and over. The patch gives the script's process its own pid, the same change as upstream [pull request #2733](https://github.com/acassen/keepalived/pull/2733).

The build-time test stops keepalived's VRRP process for three seconds to provoke a failed switch. It requires exactly one `cannot raise priority` line and none of the others. It also runs a track script whose shell `SIGTERM` kills, and requires one VRRP process throughout and the script logged as failed by the signal. The image test runs a container with `SYS_NICE` and requires its VRRP process to stay realtime across ten script runs. The patch is dropped once a pinned keepalived release carries all three fixes.

## Verifying the image

GitHub keeps a signed proof of where the image was built, and the image carries a software bill of materials, a list of every package in it. [Apps that have moved](https://github.com/cplieger/docs/blob/main/docs/images.md#apps-that-have-moved) has the commands that check the one and print the other. For an image from `ghcr.io/cplieger`, follow [Checking a signature](https://github.com/cplieger/docs/blob/main/docs/images.md#checking-a-signature).

## What the image contains

- Alpine Linux as the base image ([Docker Hub](https://hub.docker.com/_/alpine)), pinned by SHA digest.
- keepalived, built from the pinned [official](https://www.keepalived.org/) source tarball, whose SHA256 is checked at build time, so a mismatch fails the build. The build has the same features as Alpine's own package, which are nftables, libnl3, OpenSSL and JSON, with no SNMP and no systemd. The patches in [`patches/`](../patches/) are applied to that source first, so the shipped binary is not stock. Each patch header says what it changes and when it can be dropped.
- The Alpine runtime libraries keepalived links against, which are libnl3, libnftnl, libmnl and OpenSSL.
- `nft` from Alpine's package `nftables`, for [scripts that look after a firewall table](configuration.md#looking-after-a-firewall-table). keepalived itself only asks for its version, when `keepalived.conf` sets `nftables`.

[Renovate](https://github.com/renovatebot/renovate) updates the dependencies. A new keepalived release triggers a version bump, a rebuild and a new image. The runtime libraries move forward at image build time. The image `dev` is built again when that closes a serious hole, and once a week when one of its packages has changed. For a faster patch response, rebuild or pull on your own schedule, or run a [trivy](https://trivy.dev/) scan of the `latest` image.
