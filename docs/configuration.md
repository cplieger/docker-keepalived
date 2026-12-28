# Configuration

This page covers script permissions, config file checks, scripts that load a firewall table, locked memory, realtime scheduling, reloads, multicast and IPv6 router advertisements. It is for readers who have the quick start running and write their own `keepalived.conf` for this image.

## Where settings live

Every setting lives in `keepalived.conf`, in the folder you mount read-only at `/etc/keepalived`. The image reads no environment variables, generates no config and ships no scripts. Put your check and notify scripts in a `scripts` folder beside `keepalived.conf` and name them by their path inside the container, such as `/etc/keepalived/scripts/check_app.sh`. The [keepalived documentation](https://www.keepalived.org/) is the reference for every keyword.

## Script permissions under enable_script_security

Set `enable_script_security` in `global_defs`. keepalived then refuses to run a script when any part of its path inside the container is writable by a user other than root. It disables the track script and names it in the log:

```text
Unsafe permissions found for script '/etc/keepalived/scripts/check_app.sh' - disabling.
Disabling track script chk_app due to insecure
```

Inside the container, `/etc/keepalived` has the ownership and mode of the host folder you mount. So these must hold on the host:

- The folder you mount at `/etc/keepalived`, and its `scripts` folder, belong to `root:root` and are not group- or world-writable. Mode 755 is fine. Mode 770 is not, because a group-writable folder counts as writable by non-root.
- Each track and notify script file also belongs to root and is not group- or world-writable. keepalived checks the file itself as well as the folders above it.

A host folder can inherit non-root ownership from the folder above it. Fix it on each host with:

```bash
chown -R root:root /path/to/keepalived
chmod 755 /path/to/keepalived /path/to/keepalived/scripts
# script files must also be non-group/world-writable (keepalived checks the file too)
chmod 644 /path/to/keepalived/keepalived.conf
find /path/to/keepalived/scripts -type f -exec chmod 755 {} +
```

Without `enable_script_security` these script rules do not apply, but you should set it.

## Config file checks

One check applies whether or not `enable_script_security` is set. keepalived does not use a config file that is not a regular file or that has an execute bit set, and logs `Configuration file '...' is not a regular non-executable file - skipping`. For your mounted `keepalived.conf` that is fatal at startup. keepalived exits before it starts VRRP, and the restart policy restarts the container in a loop. `KeepalivedPermanentError` stays silent, because no child process died. Keep `keepalived.conf` at mode 644, whatever else you set.

The same line for a file pulled in with `include` means keepalived skipped that file and carried on with the rest of the config.

## Scripts that never run

A script that passes every check above can still never run, in two ways:

- Its first line names an interpreter the image does not have. The base is Alpine, so `#!/bin/bash` is one of them. Use `#!/bin/sh`.
- It sits on a filesystem mounted `noexec`.

Both fail when keepalived starts the script, not when it reads the config, so the permission warnings never appear. The image reports both as `Error exec-ing command '/etc/keepalived/scripts/check_app.sh', error <n>: <reason>` in `docker logs`, and `KeepalivedScriptExecFailed` in [`alerts/logql.yaml`](../alerts/logql.yaml) is the rule for it. Watch for it on a track script in particular. keepalived reports the failed start as the check having succeeded, so the host keeps the virtual IP through an outage of whatever that script was watching.

## Looking after a firewall table

The image has `nft`, so a script can make sure that a firewall table is there before this host takes the virtual address. The container uses the host's network, so `nft` reads and changes the host's own firewall. This script loads the table `inet edge` when it is missing, and fails when the table is not there afterwards:

```sh
#!/bin/sh
nft list table inet edge >/dev/null 2>&1 && exit 0
nft -f /etc/keepalived/edge.nft && nft list table inet edge >/dev/null
```

The first two lines of `edge.nft` let you load it again at any time. Without them `nft` adds your rules to the ones that are there, and a rule you took out stays active:

```text
add table inet edge
delete table inet edge
table inet edge {
    chain forward {
        type filter hook forward priority filter; policy accept;
        # your rules
    }
}
```

Leave `flush ruleset` out of it, which many example files begin with. It removes every table of the host, those of Docker included.

`nft` needs root, so the script runs as root:

```text
global_defs {
    enable_script_security
    script_user root
}

vrrp_script chk_firewall {
    script "/etc/keepalived/scripts/firewall.sh"
    interval 10
    fall 1
}
```

Add `chk_firewall` to the instance's `track_script`, and the instance gives up its address while the script fails.

- Look once at `docker logs keepalived` after the start. It has to show `VRRP_Script(chk_firewall) succeeded`, and no `Error exec-ing command`, because keepalived counts [a script it cannot start](#scripts-that-never-run) as passed. A script whose permissions it refuses is left out with a line that ends in `disabling`, and the address then comes without the check.
- The script asks only whether the table is there, not what is in it. After you change `edge.nft`, load it with `docker exec keepalived nft -f /etc/keepalived/edge.nft`. With `-c` in front of `-f` the command only says what is wrong with the file, which the script itself cannot tell you.
- Do not remove the table to try the script on a host that is in use. Its firewall is open until the script has loaded the table again.

## Locked memory for vrrp_no_swap

The image needs no resource limits to run, with one exception. If your `keepalived.conf` sets `vrrp_no_swap` or `checker_no_swap`, raise the container's locked-memory limit too, or the option does not do what it says.

Those options make the child process call `mlockall()`, and `RLIMIT_MEMLOCK` counts locked address space, not resident memory.

A container that sets no `ulimits:` inherits the Docker daemon's own limit, which is 8 MiB on a systemd host unless the daemon's unit says otherwise. This image's VRRP child maps about 7.4 MiB of program text and shared libraries before its first allocation, 4.8 MiB of it OpenSSL's libcrypto on amd64. So 8 MiB leaves it almost no room, and 64 KiB, the kernel default on hosts with no systemd raise, leaves it none at all. Add this to the service in `compose.yaml`:

```yaml
    ulimits:
      memlock:
        soft: 67108864  # 64 MiB, ~8x the child's mapped size
        hard: 67108864
```

`docker logs` tells the two failure modes apart:

- The limit is below the child's mapped size. `mlockall` fails at startup, keepalived logs `Unable to lock process in memory - Cannot allocate memory` once, and carries on with `vrrp_no_swap` inert from then on. The `KeepalivedMemlockFailed` rule catches it.
- The limit is just above it. The lock succeeds and a later allocation is refused instead. keepalived prints `Keepalived: Resource temporarily unavailable` with no timestamp, because it comes from `perror` rather than the log. The VRRP child exits with status 204 and the parent respawns it, which moves the virtual IP away and back. The `KeepalivedChildRespawned` rule catches it.

In the second case, the healthcheck stays green when the child had run for at least a minute. The parent then respawns it at once, and the probe never sees the gap. A child that keeps dying within its first minute is respawned with a growing delay of up to 60 seconds and can turn the healthcheck unhealthy. For any child death, keepalived prints `Please log an issue at ...`, so that line is not evidence of a keepalived bug.

Check what your host granted:

```bash
docker exec keepalived grep 'Max locked memory' /proc/1/limits
```

Size the limit with one more fact in mind. keepalived's interface table gains an entry for every interface the host has ever had and does not release it, as [keepalived issue #2709](https://github.com/acassen/keepalived/issues/2709) describes. Every container start on the host creates a veth interface. On a busy host a finite limit sets how long the child lives rather than preventing the exit. Headroom buys time and is not a cure.

## Realtime scheduling

keepalived can run its VRRP and checker processes under realtime scheduling, so other work on a busy host cannot delay their adverts and checks. Three `global_defs` keywords ask for it. `vrrp_rt_priority` and `checker_rt_priority` switch a process to realtime at startup. `max_auto_priority` switches it the first time one of its timers fires late, which happens under heavy load. `vrrp_rlimit_rttime` and `checker_rlimit_rttime` limit how long a realtime process may use the CPU without waiting, and apply only once it runs realtime.

Realtime scheduling needs the `SYS_NICE` capability. Add it to the service in `compose.yaml`:

```yaml
    cap_add:
      - NET_ADMIN
      - NET_RAW
      - SYS_NICE
```

Without `SYS_NICE`, each switch keepalived tries fails with one `child process: cannot raise priority` line, and the process runs at normal priority. VRRP and the checks keep working. If you do not need realtime scheduling, remove `vrrp_rt_priority`, `checker_rt_priority` and `max_auto_priority` from `global_defs` instead. `vrrp_rt_priority` and `checker_rt_priority` try the switch at startup and on each reload. `max_auto_priority` tries it at the first late timer after a start or a reload.

`vrrp_priority` and `checker_priority` set a nice value instead, which is the ordinary priority the scheduler weighs. A positive value lowers the priority and needs no capability. A negative value raises it and needs `SYS_NICE`. Without it keepalived logs `Unable to set process priority to -10 - Permission denied`, with your value in place of -10, and keeps the default.

The image patches keepalived so realtime scheduling works. Unpatched keepalived cannot switch to realtime on Alpine's C library. On any C library, its first track, notify or `MISC_CHECK` script run would also move the process back to normal scheduling. [Security](hardening.md#the-keepalived-patches) describes both patches.

## Reloading without a restart

To apply a config change without restarting the container, which would move the virtual IP:

```bash
docker kill -s HUP keepalived
```

keepalived rereads `keepalived.conf` and applies the changes. Unchanged instances keep their VRRP state, and only changed instances renegotiate briefly.

Seven settings cannot change this way. They are the top-level `net_namespace`, `net_namespace_ipvs` and `instance`, and the `global_defs` entries `nftables`, `nftables_ipvs`, `tmp_config_directory` and `disable_local_igmp`. For a change to one of them, keepalived logs `Cannot change ... at a reload - please restart keepalived`. The line names keepalived's internal field rather than the directive, so its text and the keyword you wrote differ. It keeps the old configuration and never signals its VRRP child, so every other edit in the file is discarded too. Run `docker restart keepalived` instead. The `KeepalivedConfigError` rule catches a refused reload.

## Multicast and unicast

VRRP adverts go to the multicast addresses `224.0.0.18` for IPv4 and `ff02::12` for IPv6 (RFC 5798). That is why the container uses host networking. `NET_BROADCAST` is not required.

If multicast does not pass between your hosts, list the other hosts with `unicast_peer` in each `vrrp_instance`, and keepalived sends its adverts to them directly.

## IPv6 router advertisements with radvd

If you advertise IPv6 prefixes on your LAN with radvd on more than one host, keepalived can hold a floating link-local address and radvd can send its router advertisements from it with `AdvRASrcAddress`. Only the host holding that address then advertises. It has to be a link-local address, because hosts discard a router advertisement sent from a global one. [docker-radvd](https://github.com/cplieger/docker-radvd) is an image by the same author whose README shows the radvd side of this pairing.
