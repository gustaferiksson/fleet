# fleet design

Native monitoring and control for a handful of personal servers, iPhone first: see what runs where and how, get a push when something breaks, read logs, restart services and reboot hosts.

## Hosts

Linux with systemd (amd64 or arm64), with its containers as rootful podman quadlets in `/etc/containers/systemd`, or macOS on Apple silicon with launchd daemons. Every host is on an overlay network (Tailscale, NetBird or ZeroTier), and so are the clients: iPhone (main), iPad and Mac.

## Goals and non-goals

Goals: one view of hosts and services, push alerts on failure, logs, restart and reboot from the phone, strong security, small footprint, runs natively (never in a container), independent of the VPN.

Non-goals: metrics beyond a week of CPU, memory and disk per host, deploying or editing services (quadlets stay edited in place on each host), more than one human user, Docker/Podman containers not run by systemd (later layer if a host ever needs it).

## Threat model

The overlay only provides a private network. Anyone on the overlay, a compromised VPN account or coordination server, or a compromised watcher host must not be able to restart, reboot or read logs. Only the user's enrolled devices can, and restart/reboot additionally need biometrics. Root on a host is trusted: it is the recovery path.

Watchers are not trusted with anything they pass on. The host list, the watcher list and the key set are each signed by an action key, so a watcher can hand them to other watchers and to devices, but the receiver checks the signature itself and refuses a list that is older than its own, signed by a revoked key or signed for a watcher it does not know. Someone who takes over a watcher can read what it reads (every host's status, both lists and the key set, which holds public keys only), use its push key and keep its history, tell the watchers after it in the list that it is sending when it is not, so that they stay silent, and report wrong states. They cannot add, swap or remove a host, a watcher or a key, or bring back an older list. To shut such a watcher out, remove it in the app.

Unlocking a Mac sends its password through a watcher, inside an SSH connection that ends on the Mac (see Unlock). The app sends it only when the Mac shows an SSH host key from its last `/status`, so someone who takes over a watcher cannot read it or pose as the Mac. They can report a Mac as locked when it is not, drop the connection, and see the Mac's address and when it is unlocked. `POST /ssh` needs an action key and leads only to port 22 of an address in the signed host list. Someone who takes over an agent on a Mac can read the password the app sends to `/login`, as with approvals. No host stores or logs it, so a stolen Mac stays locked.

fleet does not depend on Tailnet Lock or similar protections.

## Components

One Go binary, `fleet`, built for linux/amd64, linux/arm64 and darwin/arm64 (static on Linux, `CGO_ENABLED=0`; signed with the Developer ID on macOS). Its version is set at build time with `-ldflags`.

| Command | Runs as | What |
|---|---|---|
| `fleet agent` | service, every host | reports on the host, performs actions |
| `fleet watch` | service, watcher hosts | follows agents' event streams, sends pushes, holds the host list and key set |
| `fleet shell [n \| --list \| --close n]` | the logged-in user, over SSH | attaches to the user's shell session with that number (1 without one), or starts it; lists the numbers of the running ones; ends one (see Shell session) |
| `fleet copy` | the logged-in user, in a terminal | puts its input on the clipboard of the device that shows the terminal, with an `OSC 52` sequence |
| `fleet update [--now] [--check]` | root, daily timer | self-update with rollback (see Self-update) |
| `fleet install [--listen <addr:port>] [--watch [--apns-key-id <id>]] [--approvals]` | root, once | installs everything below; idempotent (see Install) |
| `fleet enroll [--watch]` | root | reopens the agent's enrollment window (and the watcher's, when it runs on this host) and prints one QR code; `--watch` opens only the watcher's |
| `fleet reset-keys` | root | clears the key set of the agent, and of the watcher when it runs on this host, and reopens enrollment like `fleet enroll` (lost devices) |
| `fleet uninstall` | root | stops and removes the services and the update timer, the polkit rule, the config (APNs key included), state, both binaries and the users |

One SwiftUI app target for iPhone, iPad and Mac (a native macOS 26 destination with the same views, not Catalyst). On the Mac the window hides its title bar so it looks like the iPhone app, and enrollment scans with the Mac's camera or takes a pasted link.

## Files

| | Linux | macOS |
|---|---|---|
| binary | `/usr/local/bin/fleet` (root-owned; on CoreOS this is `/var/usrlocal`, kept across updates) | `/Library/Application Support/fleet/bin/fleet` (root-owned; `/usr/local/bin/fleet` is a symlink to it for the shell) |
| previous binary | `fleet.prev` next to the binary | same |
| config | `/etc/fleet/config.json` | `/Library/Application Support/fleet/config.json` |
| agent state | `/var/lib/fleet/` (0700, owned by `fleet`) | `/Library/Application Support/fleet/` |
| watcher state | `/var/lib/fleet-watch/` (0700, owned by `fleet-watch`) | same as the agent's |
| services | `/etc/systemd/system/fleet-{agent,watch}.service` | `/Library/LaunchDaemons/dev.gustaf.fleet.{agent,watch}.plist` |
| update timer | `/etc/systemd/system/fleet-update.{service,timer}` | `/Library/LaunchDaemons/dev.gustaf.fleet.update.plist` |
| update state | `/var/lib/fleet-update/update.json` (directory 0755 and file 0644, both root's; the agent only reads it) | `/Library/Application Support/fleet/update.json` |
| service logs | the journal | `/Library/Logs/fleet/` |
| control sockets | `/run/fleet/agent.sock`, `/run/fleet-watch/watch.sock` | `/var/run/fleet/agent.sock`, `/var/run/fleet/watch.sock` |
| shell session | `~/.local/state/fleet/` (0700, the user's own; `$XDG_STATE_HOME/fleet/` when that is set) with `shell.sock` for session 1, `shell-<n>.sock` for the others (0600) and `shell.lock` | same |
| APNs key | `/etc/fleet/apns.p8`, root 0600 (`install` sets it), passed with `LoadCredential=` | `/Library/Application Support/fleet/apns.p8`, root 0600 (`install` sets it) |

`config.json`:

```json
{"name": "mac-mini", "listen": "100.x.y.z:7443", "include": [], "exclude": [],
 "watch": {"listen": "100.x.y.z:7444", "apnsKeyId": "ABC123DEFG",
           "primary": {"name": "server", "addr": "100.x.y.z:7444", "spki": "…"}}}
```

`name` defaults to the hostname. `include`/`exclude` are unit names or launchd labels. `approvals` is on only where the Mac's dialogs are answered from the app (see Approvals), `watch` exists only on watcher hosts and `watch.primary` only on a secondary watcher set up before watchers had a list; it counts until a list with that watcher in it arrives (see Watcher).

The control sockets (mode 0600, owned by the service's user, so root and that service only) speak plain HTTP. The agent's carries `enroll` (`POST /enroll` answers `{url}`), `reset-keys` and `GET /health` (`{version}`, the updater's health check); the watcher's carries `POST /enroll`, `reset-keys` and the same `GET /health`. Nothing on them is reachable over the network. They answer before the network listener is up, so an update on a host whose overlay is down still passes its health check.

## Agent

Linux: systemd unit `fleet-agent.service`, `User=fleet`, `Restart=always`, `RestartSec=5`, `After=network-online.target` and after the VPN daemons (`tailscaled`, `zerotier-one`, `netbird`, so at shutdown the agent stops while the overlay is still up), hardened with `UMask=0077`, `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `PrivateDevices`, `ProtectProc=default` (so that it can list the processes of other users), the `ProtectKernel*`, `ProtectControlGroups`, `ProtectClock` and `ProtectHostname` switches, `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`, `RestrictNamespaces`, `RestrictRealtime`, `RestrictSUIDSGID`, `LockPersonality`, `MemoryDenyWriteExecute`, `SystemCallFilter=@system-service` (blocked calls fail with `EPERM`) and `CAP_KILL` as its only capability, ambient and in the `CapabilityBoundingSet`, to quit the processes of other users (restart and reboot go through D-Bus and polkit, not capabilities); `StateDirectory=fleet` (0700), `RuntimeDirectory=fleet`. macOS: LaunchDaemon `dev.gustaf.fleet.agent`, `KeepAlive=true`, runs as root (restarting system daemons needs it).

Listening: on the configured overlay address only, never the LAN or a wildcard. At boot the overlay address may not exist yet: on Linux the listener sets `IP_FREEBIND`; on macOS the agent retries the bind every 5 s. This keeps it VPN-agnostic. `fleet install` picks the one address in 100.64.0.0/10 (Tailscale, NetBird, Headscale) or requires `--listen` (ZeroTier, or more than one candidate).

TLS: self-generated ECDSA P-256 key (`state/tls-key.pem`) and a self-signed certificate (10-year validity, SAN = name) issued from it in memory at every start. Clients pin the SPKI id (as for device keys, below), so the certificate can be reissued without re-enrolling.

### API

All requests are signed (see Security). Roles: `read`, `action` (device keys) and `status` (watcher keys).

| Endpoint | Role | |
|---|---|---|
| `GET /status` | read, status | host and services, plus key set version and boot id |
| `GET /events` | read, status | NDJSON stream of status changes (see Events); one per key: a new stream from the same key ends the older one |
| `GET /metrics?range=day\|week` | read | bare array, oldest first, of `{time, cpu, temperature, memory, disk, traffic}`, `temperature` in °C and absent without a sensor, `traffic` as in `/status`, the rest in percent: one sample a minute for the last 24 h, or 5-minute averages for the last 7 days. Sample: `protocol/fixtures/metrics.json` |
| `GET /history` | read | bare array, in the order it was recorded, of the last 300 things that happened on the host: `{time, kind, service, message, by, dialog, answer, ended}` (see History). Sample: `protocol/fixtures/host-history.json` |
| `GET /logs?service=&lines=&follow=true` | read | NDJSON `{time, priority, message}`; `lines` default 200, capped at 2000; follow streams the same lines, ends after 10 min; at most 4 follows at once (429) |

Accepting a key set (`PUT /keyset`, enrollment or `reset-keys`) immediately ends every open `/events` stream, log follow and `/clipboard` stream whose key is no longer in the set with the same role.
| `POST /restart` `{service}` | action | waits for the job: 204 when it ends `done`, else 500 with the job result (`failed`, `timeout`, …); 404 for an undiscovered id, 403 for a protected one |
| `GET /approvals` | read | `{trusted, locked, dialogs, notifyAfter}` (see Approvals); 404 when approvals are off |
| `PUT /approvals` `{notifyAfter}` | action | seconds a dialog waits before `needsApproval` turns true, 0 to 3600; kept in `state/approvals.json` |
| `GET /display` | read | `{size, virtual, sizes}` of a Mac's main display (see Screen size); 404 on Linux and while nobody is logged in |
| `PUT /display` `{width, height, retina}` | action | changes it and answers like `GET /display` once the display has the size, within 30 s; 409 when the Mac did not take it |
| `GET /processes` | read | `{processes, apps}`: the 30 that use the most CPU plus the 30 that use the most memory, and a Mac's open apps (see Processes and apps); takes a second or two; 409 on a Linux host that has to run `fleet install` again first. Sample: `protocol/fixtures/processes.json` |
| `POST /quit` `{pid, start, force}` | action | quits a process or app (see Processes and apps): 204 when it is gone, 202 when it still runs after 5 s, 403 when it is protected, 404 when it has already ended, 409 when the pid now belongs to another process or a Linux host has to run `fleet install` again first |
| `GET /amped` | read | `{keepAwake, lidClosed}`, the two settings of Amped (see Amped); 404 on Linux, without Amped 0.4.3 or newer and while nobody is logged in |
| `PUT /amped` `{keepAwake}` or `{lidClosed}` | action | changes one of them and answers like `GET /amped`, within 45 s; 409 with Amped's own message when it did not work |
| `GET /clipboard` | action | NDJSON `{text}`: an empty one at once, then each text that is copied on a Mac (see Clipboard); ends after 10 min and counts as a follow of `/logs`; 404 on Linux, 500 while nobody is logged in |
| `PUT /clipboard` `{text}` | action | puts the text on the Mac's clipboard: 204; 404 on Linux, 500 while nobody is logged in |
| `POST /wake` `{mac, address}` | action | wakes a sleeping computer on the host's own network (see Wake): 204 when sending has started, 409 when the host is not on that network, 400 for a malformed MAC address or an address that is not a private IPv4 one with its prefix length |
| `POST /awake` `{seconds}` | action | keeps a Mac awake for 1 to 3600 s (see Wake): 204; 404 on Linux |
| `POST /login` `{username, password}` | action | logs the account in at a Mac's login window (see Unlock), within about a minute: 204 when it is at the desktop, 409 with the reason when that is not possible, 422 when the Mac did not take the password; 404 on Linux |
| `POST /approvals` `{id, button, password}` | action | presses one button of one dialog: 204 when it closed, 409 when it is no longer open, 422 when the Mac did not take the password |
| `POST /reboot` | action | answers 202 and flushes it, sends `shutdown` on every open event stream, then asks the host to reboot |
| `PUT /keyset` | any enrolled key | installs a newer signed key set (see Keys) |
| `POST /enroll` `{token, keyset}` | one-time token | key set, only while the window is open; answers `{name}` |

Failures: 401 for a bad or unknown signature, 403 for the wrong role, a closed enrollment window or a protected service, 409 for a rejected key set, a dialog that has closed, a login that is not possible or a network the host is not on, 422 for a password the Mac did not accept.

Protected services are checked by the agent, so every adapter gets the same rule, and on Linux again by the polkit rule (rendered from the same lists in `internal/agent/actions.go`). Case-insensitive, `.service` suffix ignored: `sshd`, `ssh`, `com.openssh.sshd`, `dbus`, `dbus-broker`, `polkit`, `NetworkManager`, `debug-shell`, `rescue`, `emergency`, anything containing `tailscale`, `zerotier` or `netbird`, and anything starting with `fleet-`, `dev.gustaf.fleet.` or `systemd-`. So is every `.service` unit with an `@`: a template runs with whatever follows the `@`, and Podman's `podman-kube@` takes the path of a file to run as root.

`/status` shape:

```json
{
  "name": "server", "os": "Ubuntu 26.04 LTS", "model": "NUC11PAHi5", "tags": ["tag:home"], "version": "0.1.0",
  "bootId": "…", "bootTime": "2026-12-20T03:12:00Z", "load1": 0.4,
  "sshHostKeys": ["ssh-ed25519 AAAA…"],
  "networks": [{"mac": "02:00:5e:10:20:30", "address": "192.168.1.20/24", "wakes": true}],
  "cpu": {"percent": 12.5, "cores": 4, "temperature": 48.5},
  "memory": {"usedBytes": 0, "totalBytes": 0},
  "disk": {"path": "/var", "usedBytes": 0, "totalBytes": 0},
  "traffic": {"down": 1250000, "up": 48000},
  "battery": {"percent": 82, "state": "charging"},
  "keysetVersion": 3,
  "services": [
    {"id": "caddy.service", "kind": "quadlet", "group": "containers", "pod": "media", "state": "running",
     "since": "2026-12-20T03:13:00Z", "restarts": 0, "image": "docker.io/library/caddy:latest"}
  ]
}
```

`kind`: `quadlet`, `systemd` or `launchd`. `group`: `containers` (quadlets), `services` (the admin's own units or daemons) or `system` (everything the OS ships); `pod` is set only for quadlets in a pod. Full sample: `protocol/fixtures/status.json`. `state`: `running`, `starting`, `stopping`, `stopped` or `failed`. Disk is the filesystem of `/var` on Linux (on CoreOS `/` is read-only) and `/System/Volumes/Data` on macOS. `model` is the hardware: `/proc/device-tree/model` on a Raspberry Pi, the DMI `product_name` on a PC (`product_version` on a Lenovo, which keeps the model name there), `hw.model` on macOS (`Mac15,6`); absent when the host reports none. `sshHostKeys` are the public keys in `/etc/ssh/ssh_host_*_key.pub`, empty when the host has none. `networks` has one entry per physical Ethernet or Wi-Fi interface with an IPv4 address, and is absent without any (see Wake). `battery` is absent without one, and its `state` is `charging`, `discharging`, `full` or `idle` (plugged in but not charging): on macOS from the InternalBattery line of `pmset -g batt`, on Linux from the first battery in `/sys/class/power_supply` that does not belong to a mouse or another device (`scope` is `Device`). `tags` are the host's Tailscale tags from tailscaled's local API (absent without any, and with Tailscale's Mac app, which has no socket). `cpu.percent` is the busy share across all cores (0 to 100) and `cores` the logical core count: on Linux the change in `/proc/stat`'s aggregate line since the previous sample (the agent keeps the last one; the first call samples twice, 200 ms apart), on macOS `100 - idle` from the second line of `iostat -n 0 -c 2 -w 1` (a 1 s sample, whole percents). `cpu.temperature` is the hottest processor sensor in °C, absent without one, as in most virtual machines: on Linux from the `coretemp`, `k10temp` or `cpu…` chips in `/sys/class/hwmon`, on macOS from the `tdie` sensors, which only answer to a private IOKit call. `traffic` is what the physical network cards receive (`down`) and send (`up`) in bytes a second, absent without a card: the change since the previous call, or over 200 ms when that was more than 2 min ago. The counts come from `/sys/class/net/*/statistics` on Linux and from the `en` interfaces in `netstat -ibn` on macOS.

The agent samples CPU, temperature, memory, disk and network itself every minute, with its own baselines for CPU and network so a `/status` call does not shorten the period it averages. It writes them to `state/metrics.json` every 10 min and when it stops, so a crash or power cut loses at most 10 min. A file it cannot read is logged and replaced, never a reason not to start.

The agent also remembers the last 300 things that happened on the host in `state/history.json` (0600): restarts, reboots, quit processes, logins and Amped changes that a device asked for, with the label of its key as `by`, its own updates, and dialogs that Fleet answered or that stayed open as long as `notifyAfter`. A dialog that someone closed on the Mac before that is not kept, nor one that was still open when the screen was locked, and a password never is. What a dialog said goes only to devices, never to a watcher.

### Events

`GET /events` is signed once, when it opens (same nonce and skew rules), and answers a long-lived NDJSON response (HTTP/2 when the client offers it) of `{event, time, …}` lines:

- `{"event": "snapshot", "status": {…}}`: the full `/status` body. First line of every stream, again every 10 min (host fields such as disk, load, memory, CPU, boot id and `keysetVersion` only travel here), and whenever a service appears or disappears.
- `{"event": "service", "service": {…}}`: one service whose fields changed (state, restarts, since, …), in the `/status` service shape.
- `{"event": "shutdown"}`: the host is going down for a planned reboot or power-off; last line of the stream. Sent on `POST /reboot`, and when the agent gets SIGTERM while the system is shutting down (on Linux systemd's `SystemState` reads `stopping`, as `systemctl is-system-running` shows; macOS has no such check, so there only `POST /reboot` sends it). On SIGTERM the agent waits up to 2 s for the streams to write it before closing.
- `{"event": "heartbeat"}`: every 30 s. A stream whose key leaves the key set ends as soon as the agent accepts that set.

Change detection runs per stream: on Linux the agent subscribes to systemd's D-Bus signals (`Subscribe` plus `PropertiesChanged` on `org.freedesktop.systemd1.Unit`) and rediscovers the services at most every 500 ms after a `.service` unit changes, so a failure reaches the watcher within about a second; it checks the bus connection every 30 s and ends the stream if it is gone. On macOS it rediscovers the launchd services every 30 s. Either way the agent diffs the new list against the last one it sent.

### systemd

Talks to systemd over D-Bus with the pure-Go `github.com/coreos/go-systemd/v22/dbus`. Logs come from `journalctl -o json -u <unit>` executed with an argument list, never a shell.

- Discovery: every loaded `.service` unit that is not inactive (active, activating, failed, …) or whose unit file is `enabled`, `enabled-runtime` or `generated` (stopped quadlets), plus `include`, minus `exclude`. Units in the `not-found` load state are skipped; inactive static and transient one-shots and uninstantiated templates never qualify. One `ListUnitsByPatterns` and one `ListUnitFilesByPatterns` call, then two property reads per listed unit (`GetAll` on the unit, `NRestarts` on the service); a host with ~200 loaded units lists ~50 of them, so about 100 calls.
- Group: `containers` when `SourcePath` is under `/etc/containers/systemd` (kind `quadlet`; `pod` from the `Pod=` line of the `.container` file, or the `.pod` file's own name, without `.pod`), `services` when `FragmentPath` is a real file (not a symlink) under `/etc/systemd/system`, else `system`.
- State: `ActiveState` active, reloading, refreshing→running, activating→starting, deactivating→stopping, failed→failed, anything else→stopped. `since` from `StateChangeTimestamp`, `restarts` from `NRestarts`.
- Quadlet image: the `Image=` line of the `.container` file at `SourcePath`. No Podman socket.
- Restart: `RestartUnit(id, "replace")`, for any listed, unprotected id; waits for the job result.
- Changes: one subscribed D-Bus connection per event stream (see Events).
- Reboot: logind `Reboot(false)` (non-interactive).

Permissions (written by `install`):

- user `fleet` (the agent), system account, member of `systemd-journal`. On CoreOS that group lives in `/usr/lib/group`, so `install` first copies its line into `/etc/group`.
- user `fleet-watch` (the watcher, with `--watch`), system account in no extra group and not in the polkit rule. It cannot read the agent's state or reach its socket, and the agent cannot read the watcher's, so code execution in one does not hand over the other.
- polkit rule `/etc/polkit-1/rules.d/50-fleet.rules`: for subject user `fleet` only, allow `org.freedesktop.systemd1.manage-units` only when `action.lookup("verb") == "restart"` and `action.lookup("unit")` is a `.service` unit without an `@` and outside the protected list (any other `manage-units` request is denied), and allow `org.freedesktop.login1.reboot`, `reboot-multiple-sessions` and `reboot-ignore-inhibit`. polkit counts as present when `/usr/lib/polkit-1/polkitd` exists (CoreOS ships it). Otherwise `install` runs `apt-get install -y polkitd` (Debian, Raspberry Pi OS), or fails when there is no `apt-get`.

### Install (Linux)

`install.sh` downloads the latest build for the machine and runs `fleet install` with the arguments it was given.

`fleet install`, as root, in order:

1. Checks polkit (above) and copies `/usr/lib/group`'s `systemd-journal` line into `/etc/group` if needed.
2. Writes `config.json` only when it is missing: `name` is the hostname, `listen` is `--listen` or the one detected overlay address on port 7443. An existing config is kept as is; `--listen` replaces only its `listen`, and `--watch` adds `watch.listen` (the agent's address, port 7444) when missing and sets `watch.apnsKeyId` when `--apns-key-id` is given. `--listen` must be `addr:port` with a specific address; wildcards are refused. Without a `watch.apnsKeyId` the watcher runs but sends no pushes; to add one later, run `fleet install --watch --apns-key-id <id>`.
3. Writes the units (agent, watcher with `--watch`, `fleet-update.service` and `fleet-update.timer`) and the polkit rule, creates or updates user `fleet` (and `fleet-watch` with `--watch`), and copies its own executable to `/usr/local/bin/fleet` (write then rename; skipped when it already is that file).
   With `--watch` it stops the watcher and moves `watch.json`, `watch-key.pem` and `watch-tls-key.pem` from `/var/lib/fleet` (where watchers installed before `fleet-watch` kept them) to `/var/lib/fleet-watch` (0700, owned by `fleet-watch`); it refuses a file that is a symlink or has other hard links, and never replaces one that is already there. Until `fleet install --watch` runs again, a self-updated watcher keeps the old unit and `/var/lib/fleet` (it takes its state directory from systemd's `$STATE_DIRECTORY`).
4. `daemon-reload`, enables and restarts `fleet-agent.service`, enables and starts `fleet-update.timer` (and `fleet-watch.service` with `--watch`), then prints one enrollment QR (agent and, with `--watch`, watcher; see Enrolling a host), retrying for 15 s while they start.

With a `watch.apnsKeyId` but no `/etc/fleet/apns.p8`, `--watch` still renders and enables `fleet-watch.service`, then stops with an error saying where to copy the key; rerun after copying it. When the key is there, `install` makes it root:root 0600. The unit then also has `AssertPathExists=/etc/fleet/apns.p8`, so a missing key fails it once and clearly instead of restart-looping.

`fleet uninstall` disables and stops both units and the update timer, then removes them, `fleet-update.service`, the polkit rule, `/etc/fleet`, `/var/lib/fleet`, `/var/lib/fleet-watch`, `/var/lib/fleet-update`, `/usr/local/bin/fleet` and `fleet.prev`, and deletes users `fleet` and `fleet-watch`.

### Install (macOS)

`fleet install`, as root: writes `config.json` with the same rules as Linux (`name` is the hostname without `.local`; the detected address is the one in 100.64.0.0/10 on a `utun` interface), then the LaunchDaemons `dev.gustaf.fleet.agent` (and `dev.gustaf.fleet.watch` with `--watch`), both `RunAtLoad`, `KeepAlive`, root, stderr to `/Library/Logs/fleet/`, and `dev.gustaf.fleet.update` (`StartCalendarInterval` daily, hour 0 to 5 and minute derived from the hostname). It copies its binary to `/Library/Application Support/fleet/bin/fleet` (root-owned, unlike `/usr/local/bin`, which Homebrew and other installers often hand to the admin user; the daemons run as root, so they must not run a file a user can replace), replaces `/usr/local/bin/fleet` with a symlink to it, runs `launchctl bootout` then `bootstrap` for each daemon and prints the enrollment QR. With a `watch.apnsKeyId` but no `/Library/Application Support/fleet/apns.p8`, `--watch` writes the watcher's plist but does not load it, and stops with an error saying where to copy the key; with it, `install` makes it root:wheel 0600. `fleet update` on a Mac installed before the move keeps updating `/usr/local/bin/fleet` until `fleet install` runs again.

Agent and watcher both run as root on macOS. The agent needs root to kickstart system daemons and read their logs, and macOS has no polkit-style grant that would let a service user do only that; a separate watcher user would protect nothing from a root agent on the same Mac. The watcher's network-facing code therefore runs as root there, which is acceptable only because a Mac watcher is optional: prefer Linux hosts for watchers, where they run as `fleet-watch`.

`fleet uninstall` boots out the three daemons and removes their plists, `/Library/Application Support/fleet`, `/Library/Logs/fleet`, the `/usr/local/bin/fleet` symlink and a leftover `fleet.prev` there.

### launchd

Only system-domain daemons (`/Library/LaunchDaemons`), excluding `dev.gustaf.fleet.*`. LaunchAgents are out of scope: they run per user, and a server Mac is usually headless.

- Discovery, group `services`: the `Label` of every plist in `/Library/LaunchDaemons` (read with `plutil`), plus `include`, minus `exclude`. A label launchd has not loaded shows as stopped.
- Discovery, group `system`: every loaded `com.apple.*` job in the `services` block of one `launchctl print system` (about 440 on macOS 27, ~130 ms), minus `exclude`. That block has only the pid and last exit status (negative for a signal), so state follows the rules below and `restarts` is always 0. One `ps -o pid=,lstart= -p …` call gives `since` for every running job of both groups.
- From `launchctl print system/<label>`: pid present→running; otherwise a last exit by SIGTERM or SIGKILL→stopped (someone stopped it), a non-zero exit code or any other signal→failed, else stopped. `restarts` is `runs` - 1, since `runs` counts the first launch. `since` is the running pid's start from `ps -o lstart=`; absent when not running.
- Logs: the job's `StandardOutPath` (priority 6) and `StandardErrorPath` (priority 3), merged; without them the unified log with `--style ndjson`, `log show --last 1h --predicate 'process == "<program basename>"'`, and `log stream` with the same predicate for follow. Unified log types map to priorities: Fault 2, Error 3, Default 5, Info 6, Debug 7.
- Restart: `launchctl kickstart -k system/<label>`; SIP refuses it for most `com.apple.*` jobs, which answers 500. Reboot: `shutdown -r now`.
- Changes: rediscovery every 30 s per event stream (see Events).

### Approvals

Off by default. `fleet install --approvals` sets `approvals` in `config.json`, and the agent then relays the Mac's own dialogs to the app, so an unattended Mac needs no screen sharing for them:

- Every window of the processes macOS shows its own dialogs with: permissions, the ones that lead to System Settings, download warnings, and password, keychain and Touch ID prompts. They are recognised by their full path.
- Alerts and sheets of any other app, shown with the app's name, when they hold nothing but text, checkboxes (shown with their state) and buttons. A window with other controls, such as a file picker, is left out, and so is one with parts drawn by another process, because an app can embed a real macOS dialog's buttons under its own words.
- 1Password's CLI prompt, by its Cancel and Authorize buttons.
- For a permission that is a switch in System Settings, the button reads Allow in System Settings. The helper quits System Settings, presses it and turns on the one switch with the asking app's name on the page the question is about; two with the same name fail. System Settings then asks for the password in a dialog of its own.
- The agent starts `fleet approvals-helper <uid>` in the logged-in user's session with `launchctl asuser` and talks to it over its stdin and stdout. The helper refuses to start for anyone but root, so no other program can use its Accessibility grant, then drops to that user and reads and presses the dialogs. No socket or LaunchAgent is involved, so another program cannot pose as the helper and ask for a password. It stops when another user takes over the screen, and the agent starts a new one for them.
- The Mac asks once for System & App Protection Override (Accessibility before macOS 27) for `fleet`. The grant follows the binary's Developer ID signature, so it survives updates.
- Nothing is approved automatically. Every answer is a request signed by an action key (Face ID) and names the random id a dialog gets when the helper first sees it; a dialog whose words or buttons change gets a new id, and only its window keeps the same one. Its words and buttons come in the order they have on the Mac's screen. The agent passes on until when an answer is valid, and the helper refuses it after that. The app ignores taps for 0.7 s after the dialogs change, so a new one cannot slip under a finger.
- The Mac's password is kept in the device's keychain behind Face ID, sent inside the signed request over the pinned connection, and never stored or logged on the Mac. The helper fills it only into `SecurityAgent`, `coreautha` and the Modify Settings sheet of System Settings, whose field must belong to one of macOS's own extensions; another app's password dialog is never offered, because any app can draw one. The device forgets the password when the Mac turns it down.
- `/status` carries only `needsApproval`, so watchers and pushes never learn what is being asked. It turns true once a dialog has been open, and the Mac unused, for `notifyAfter` seconds (20 unless changed in the app's host settings) and stays true until the dialog closes. With 0 it turns true at once, also on a Mac in use. A crash report (a macOS dialog with Ignore and Report…) or a dialog with a single button, which leaves nothing to decide, is marked `isReport` and never makes it true, because it asks for nothing.
- The app on a Mac finds its own host by comparing addresses and leaves that Mac's dialogs out: they are already on its screen. The watchers send it no `needs-approval` about itself either (see `POST /devices`).
- Any program can show a text of its choice through macOS's notification dialog, which then appears without an app name. Answering one only tells that program which button was pressed.
- Buttons that decline, crash reports, the System Settings switches and 1Password's prompt are recognised by their English text, so the Mac has to run in English.
- macOS hides dialogs from every program while the screen is locked, so an unattended Mac has to stay logged in and unlocked.

### Screen size

A Mac's agent can change the size of its main display, for the app's screen view. It needs no setup and no permission, because every program of the logged-in user may do the same. The agent starts `fleet display-helper <uid> [real|virtual <size>]` in that user's session, like the approvals helper, once per question: a process without a run loop never hears that the displays have changed.

- A real display offers the modes it has in its current shape, from 600 points in height, and its choice lasts until the user logs out.
- The virtual display of [MiniDisplay](https://github.com/gustaferiksson/minidisplay), known by its vendor `0x4D44`, takes any size. The helper saves it in MiniDisplay's own setting (`defaults write minidisplay resolution 1920x1080@2x`) and restarts its Homebrew service, so the size also survives a restart of the Mac. MiniDisplay is optional.

The agent then waits until the display reports the new size. If it does not within 20 s, for example because the Mac's chip cannot drive it, the agent puts the old size back, so a Mac without a monitor is not left without a screen.

### Clipboard

A Mac's agent shares the logged-in user's clipboard with the app while its screen or terminal is open there. Screen Sharing could carry it too, but only as Mac Roman towards the Mac, and RoyalVNCKit does not know the message that brings it back. Reading takes the action key, because a clipboard can hold a password.

The agent starts `fleet clipboard-helper <uid> [set]` in that user's session, like the approvals helper. It watches the clipboard's change count, which any program may read, and reads the text with `/usr/bin/pbpaste`, because macOS can ask the user before another program does. A text over 1 MB is left out. What was on the clipboard before the app connected is never sent.

### Processes and apps

`cpu` is the current share of all cores (0 to 100), as in `/status`, measured over one second. The agent never sends a command line, because its arguments can hold secrets.

- macOS: CPU and memory from the second sample of `top -l 2 -s 1`, because `ps` reports too little memory and an average since the start. Start time, user and path come from the kernel (`sysctl` and `proc_pidpath`): `ps` shows whatever a program has written over its own name, which can include arguments.
- Linux: `/proc/<pid>/stat` twice, a second apart, and the service from `/proc/<pid>/cgroup`. The kernel cuts a name after 15 characters. A unit from before this has `ProtectProc=invisible`, which hides the processes of other users, and no `CAP_KILL`. An update does not rewrite units, so `/processes` and `/quit` answer 409 until `fleet install` has run on that host again.
- Apps: the agent starts `fleet apps-helper <uid>` in the logged-in user's session, like the approvals helper. It lists the apps in the Dock and the menu bar apps outside `/System` and `/Library` that are not part of another app. The CPU and memory of an app include the processes that run from inside its bundle. `apps` is absent on Linux and while nobody is logged in.
- `protected` marks what the agent never quits. It goes by the program's real path where that is known, which on Linux it is not: the kernel, pid 1, Fleet's own processes with its helpers and shell sessions, processes with the name of a protected service or, on Linux, inside one, `WindowServer`, `loginwindow`, `launchd`, `systemd`, `polkitd`, `dbus-daemon` and `dbus-broker-launch`. A program of the user's own that only has such a name is not protected on a Mac, except for the service names. Only the agent checks this: with `CAP_KILL` the kernel lets it end any process, so someone who takes over the agent on a Linux host could too.
- Quitting: the agent looks up the process by its pid, refuses it when its start time is not the one the app saw, and reads the start time once more right before the signal. On Linux it holds on to the process with a pidfd meanwhile. An app that is in the list gets `NSRunningApplication.terminate()` through the helper, so it can ask to save; everything else gets `SIGTERM`, and `force` sends `SIGKILL`. The agent then waits up to 5 s for it to end.

### Amped

[Amped](https://github.com/gustaferiksson/amped) keeps a Mac awake, also with the lid closed. It is optional, and nothing changes on a Mac without it. The agent runs its command line tool, `/Applications/Amped.app/Contents/Helpers/amped`, through `fleet amped-helper <uid> <command>` in the logged-in user's session and as that user, because the tool talks to that user's Amped and an admin can replace it. For the same reason the tool is started so that macOS does not count it as part of Fleet (see Shell session). `status` never starts Amped; `awake on|off` and `lid on|off` do.

### Wake

A phone away from home cannot reach the local network of a sleeping computer, so an awake host on the same network wakes it. The app takes `mac` and `address` from the `networks` of the sleeping host's last `/status` and sends them to the other host.

- `networks`: bridges, VPNs and other virtual interfaces are left out, and so is a card whose address sits on a bridge. `wakes` is `womp` from `pmset -g` on a Mac, and `/sys/class/net/<interface>/device/power/wakeup` on Linux. There the interfaces come from `/sys/class/net` and their addresses from the `SIOCGIFADDR` and `SIOCGIFNETMASK` calls, because the unit blocks the netlink socket that Go's `net.Interfaces` needs.
- Whether the host is on the network is known without sending anything: it opens a UDP socket towards the network's broadcast address and checks that the socket's own address is in that network. A host at another place with the same address range cannot tell the difference and sends for nothing.
- `POST /wake` sends a magic packet to the broadcast address on UDP port 9 and opens a TCP connection to port 22 of the address, every 2 s for 60 s or until the address accepts or refuses the connection. The connection is what wakes a Mac mini with Apple silicon, after 4 to 8 s. A second call for the same address while one runs starts nothing new.
- A Mac woken this way sleeps again after about 45 s. `POST /awake` runs `caffeinate -u -t 1`, which turns the network wake into a full one, and then `caffeinate -i -s -t <seconds>`. A new call replaces the earlier one, and `-w` ends it with the agent.
- A watcher can read `networks` with the rest of `/status`, but it decodes only the fields its alerts need, so it neither stores nor passes on these addresses. Nothing logs them. The one address a watcher does keep is `unlock` in the host list, which the app puts there.

### Unlock

A Mac with FileVault that restarted, for example after a power cut, waits at a locked disk. Only macOS's own SSH server runs there, no agent and no VPN. From macOS 26 on, SSH with an account's password unlocks the disk, and the agent can then log that account in at the login window. The app does both with one Face ID and a password that only the device keeps, so it never has to be typed through Screen Sharing.

1. The app turns this on for a Mac by adding `"unlock": {"address": "192.168.1.20/24"}` to it in the host list, with the address from its `networks`.
2. A watcher on the same network finds the Mac locked and sends `needs-unlock`.
3. The app opens an SSH connection through that watcher with `POST /ssh`, compares the host key with the `sshHostKeys` of the Mac's last `/status` and sends the password with the `password` method. A wrong one gets the usual refusal. After the right one the Mac closes the connection without another word.
4. The app waits for the agent and sends `POST /login`.

Measured in a virtual Mac with macOS 27.3.1, from the right password on: all ports close after 1 s, 22 and 5900 are open again after 3 to 8 s, the agent answers after 7 to 12 s, and the account is at the desktop after 18 s. The SSH host key is the same before and after the unlock. macOS keeps the copy it uses before the unlock encrypted on the Preboot volume.

- Noticing: when the agent of such a host has failed 3 times or was silent for 90 s, the watcher tries port 22 of the address for 15 s. When that is open and 5900 is refused, the Mac is waiting to be unlocked. When nothing answers, it tries again every 10 min for as long as the agent is away. `unreachable` is not sent for a Mac found locked at the first try. The 10 min that `unreachable` is held after a `shutdown` do not apply, because a restart from the app ends at the locked disk too.
- Sleep: a power cut and a Mac falling asleep look the same to a watcher, and trying the port wakes a sleeping Mac. So one that turns out to have been asleep, because 5900 is open or its agent comes back with the same boot id, is left alone for an hour, or for a day when it is `quiet`. A new boot id ends that pause. A Mac that restarts during the pause is found locked when it is over.
- Several watchers: each says in `needsUnlock` of its `/health` which hosts it found locked, so one of them looking is enough. A sending watcher on another network holds back `unreachable` for up to 200 s to hear it from the others.
- `POST /ssh` answers `101 Switching Protocols` and copies bytes both ways until one side closes, for at most 2 min and for one connection per Mac at a time. It needs HTTP/1.1, because HTTP/2 has no upgrade. A Mac mini with Apple silicon falls asleep while locked and wakes 4 to 8 s after the first connection attempt, so the watcher tries for 20 s. It then stays awake for about 45 s.
- `POST /login` starts `fleet login-helper` as a job of the login window, with `launchctl bootstrap loginwindow` and a temporary plist, because nothing outside that session can reach the window. No installed file is involved. The helper gets the password over a socket in a directory only root can open, and refuses to start for anyone but root. It finds `SecurityAgent` by its full path, checks that the window shows the account's full name, fills the password field and confirms. The field is disabled while macOS checks the password; when it is enabled again the password was wrong. There is one attempt per request, and the agent waits up to 30 s for the window. It works while the display sleeps, and goes by roles and names instead of English text.
- The Mac needs Remote Login and Screen Sharing turned on, an address that stays the same and a watcher on its network. Without Screen Sharing a Mac woken by the watcher looks locked until its agent answers. Logging in uses the same System & App Protection Override (Accessibility before macOS 27) as approvals, which `fleet install --approvals` makes the Mac ask for.
- With several accounts the login window shows the one used last. Another one is refused with 409.

## Security

### Device keys

Each client device creates two Secure Enclave P-256 keys:

- read key: `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, no prompt; signs `/status`, `/logs` and watcher reads.
- action key: same, plus `.biometryAny`; signs restart, reboot, waking, quitting a process, dialog answers, the screen size, Amped's settings, the host list and key set changes. `.biometryAny` survives adding a fingerprint. On the Mac it is `.userPresence` instead, which also takes the login password, because a closed lid or a Mac without Touch ID has no fingerprint reader.

A key's id is the base64url (unpadded) SHA-256 of its DER SubjectPublicKeyInfo; in a key set, `spki` is that DER in standard base64.

### Request signing

Headers: `Fleet-Key` (key id), `Fleet-Time` (Unix seconds), `Fleet-Nonce` (16 random bytes, base64url), `Fleet-Signature` (ECDSA P-256 over SHA-256, ASN.1 DER, base64).

Signed string, newline-joined:

```
fleet-v1
<target SPKI id>
<METHOD>
<path with raw query>
<Fleet-Time>
<Fleet-Nonce>
<hex SHA-256 of the body, empty body included>
```

The path is the request target exactly as sent (percent-encoding and query untouched). The target SPKI id binds a request to one host, so a signed reboot cannot be replayed to another. The body has to arrive within 10 s, and the key and time are checked after it has, so a slow request does not outlive a revoked key. Servers reject unknown keys, the wrong role, more than 60 s clock skew, a timestamp older than the server's own start time (so a restart does not reopen the replay window), and nonces seen in the last 120 s (in memory). Hosts without a real-time clock (a Raspberry Pi) reject requests until NTP syncs; that shows as about a minute of "unreachable" after boot.

### Keys

One versioned key set is the only list of who may do what:

```json
{"version": 3, "keys": [{"id": "…", "spki": "…", "role": "read|action|status", "label": "iPhone"}],
 "signedBy": "<action key id>", "signature": "…"}
```

`signature` is ECDSA P-256 over SHA-256 (DER, base64) of these lines joined by newlines, with the four key lines repeated per key in array order; labels may not contain control characters:

```
fleet-keyset-v1
<version>
<id>
<spki>
<role>
<label>
```

A server accepts a new key set only if `version` is higher than its current one, every key's id matches its P-256 `spki`, roles are known, ids are unique, and it is signed by an action key in its current set. Agents store it in `state/keyset.json`, and start without keys when that file cannot be read, so `fleet enroll` still works. Watchers store the latest and push it to any agent whose snapshot or `/status` reports an older version, so hosts that were offline during a change converge when they return. The app sends its own to any watcher whose `/health` reports an older version. Revoking a lost device is publishing a version without it.

### Enrolling a host

1. `fleet install` (or `fleet enroll`) opens a 10-minute window and prints a terminal QR code plus a text fallback: `fleet://enroll?addr=…&spki=…&token=…` with a 128-bit one-time token. On a host that also runs the watcher (`fleet install --watch`, or `fleet enroll` while the watcher's control socket exists) both windows open and the one URL carries both: `fleet://enroll?addr=…&spki=…&token=…&waddr=…&wspki=…&wtoken=…`, the `w` keys being the watcher's address, SPKI id and token. Values are query-encoded (`addr=100.64.0.1%3A7443`). `fleet` takes only the address, SPKI id and token from what each service answers, so an agent that was taken over cannot add a watcher of its own. The app enrolls the agent, then the watcher (see Watcher API), with the same key set.
2. The app scans it, connects to `addr`, checks the SPKI, and calls `POST /enroll` with the token and the current key set (for the very first host, the app creates version 1 with its own keys, signed by its action key).
3. The window closes after one success. Wrong tokens do not close it, or anyone on the overlay could; 128 bits cannot be guessed in 10 minutes. With the right token the agent accepts any well-formed key set signed by an action key in that same set, and it replaces the current one (root opened the window).4. The app adds the host (name, address, SPKI) to the host list and a new watcher to the end of the watcher list, and sends both to every watcher. Running `fleet install --watch` on one more host and scanning its code is all it takes to add a watcher.

The watcher is never in the trust path for a host's identity: devices take hosts from each other only out of a list signed by an action key (see `GET /hosts/signed`). A host that comes back under a known name with another key is refused until the old one is removed.

### Enrolling a device

1. On an enrolled device: Add device shows `fleet://join?signer=…&addr=…&spki=…&name=…&host=…&haddr=…&hspki=…&wtime=…&htime=…`: the action key ids that may sign the next key set, every watcher's address, SPKI and name, every host's name, address and SPKI, and when the watcher list and the host list were signed, so that the new device refuses older ones too. `htime` is 2 min earlier, because the clocks of two devices can differ.
2. The new device scans it, creates its keys and shows `fleet://device?name=…&read=…&action=…` with both public keys (SPKI, base64) and its name.
3. The enrolled device scans that and, after Face ID, publishes key set version n+1 with exactly those keys. Watchers distribute it to agents. The new device polls the watchers' `/keyset` with its read key until it appears, signed by one of the listed signers, and takes its host list from the join code. A device that already has hosts asks before replacing them and needs Face ID.

No key or host identity passes through a watcher unauthenticated: the two QR codes carry them.

### Recovery

Losing every enrolled device, or a corrupt key set: `fleet reset-keys` as root on each host, then enroll as new. Root on the host is the recovery root.

### Self-update

Run by `fleet update` as root, never by the network-facing agent: on Linux `fleet-update.timer` (`OnCalendar=daily`, `RandomizedDelaySec=6h`, `Persistent=true`) starts the oneshot `fleet-update.service`; on macOS the LaunchDaemon `dev.gustaf.fleet.update` runs it daily at a time derived from the hostname. `--check` only reports; `--now` skips the age gate and retries a rolled-back version.

1. Fetch `manifest.json` and `manifest.sig` from `https://github.com/gustaferiksson/fleet/releases/latest/download/`. The manifest is `{version, published, binaries: [{os, arch, sha256, url}]}` with https URLs only; `manifest.sig` is the raw 64-byte ed25519 signature of the manifest's exact bytes, checked against the public key compiled into `fleet`.
2. Skip unless the manifest version (major.minor.patch) is higher than the running one, the release has a binary for this OS and arch, it is not the version that last rolled back, and `published` is at least 24 h ago (48 h on hosts with the watcher installed, so one bad release cannot take out both the agents and their alerts at once). A `dev` build never updates.
3. Download, verify the SHA-256, write `fleet.new` next to the binary, hard-link the current binary to `fleet.prev`, rename `fleet.new` over it (so the path always holds a complete binary), and restart the agent (and watcher) with `systemctl restart` or `launchctl kickstart -k`.
4. Health check: within 30 s, `GET /health` on each restarted service's control socket must answer the new version. When it does not, or the restart fails, rename `fleet.prev` back, record `{"failedUpdate": "<version>"}` in `update.json` in the update state directory (see Files) and restart again. That directory belongs to root, never to the service users, and the file is written by opening a fresh temp name with `O_EXCL` inside it (after removing any old one) and renaming it into place, so root never follows a link the agent could plant. The agent reports it as `failedUpdate` in `/status` (absent otherwise), so the watcher alerts; the next successful update removes the file.

The ed25519 private key lives in 1Password and is used only by `scripts/release.sh <version>` on the Mac. It builds the three binaries (version in `-ldflags`; cgo only on macOS, for Accessibility), builds the Mac app with `app/build.sh mac-release` (profile `Fleet Developer ID`) and the IPA with `app/build.sh ipa` (profiles `Fleet Release Ad Hoc` and `Fleet Widgets Release Ad Hoc`), signs the macOS binary with the Developer ID (hardened runtime, timestamp), notarizes both when notarytool credentials are set, writes the manifest, signs it with `openssl pkeyutl -sign -rawin` using the key from `op read` in a temp file removed on exit, checks it with the hidden `fleet verify-manifest <manifest> <sig>`, and prints the `gh release create` command that publishes it all. Publishing starts `.github/workflows/cask.yml`, which updates the cask in `gustaferiksson/homebrew-tap`. CI never holds the key.

## Watcher

Runs as a second service: on Linux `fleet-watch.service` (user `fleet-watch`, the agent's hardening, plus `LoadCredential=apns.p8:/etc/fleet/apns.p8` and `AssertPathExists=` on it when `watch.apnsKeyId` is set; `StateDirectory=fleet-watch` (0700) and `RuntimeDirectory=fleet-watch`, so stopping one unit does not remove the other's socket), on macOS the LaunchDaemon `dev.gustaf.fleet.watch` (root, like the agent, sharing its state directory). With a `watch.apnsKeyId` it refuses to start when the APNs key file is missing or readable by group or others; without one it sends no pushes but keeps the same history and host states. Its state:

| File | |
|---|---|
| `watch-tls-key.pem` | its TLS key (pinned like an agent's) |
| `watch-key.pem` | its P-256 software key, in the key set with role `status`: it can read `/status` and `/events` on agents, and `/health`, `/hosts/signed`, `/watchers/signed` and `/keyset` on other watchers, and it can hand an agent a newer key set |
| `watch.json` | hosts and watchers as they were signed, key set, device tokens, open alerts, held events, last boot id, last `shutdown` time and restart samples per host, so a restart does not re-alert |
| `watch-history.json` | the last 500 events it pushed |

`fleet watch` takes its settings from `config.json`: `name`, `watch.listen` and `watch.apnsKeyId`. The APNs key is read from `$CREDENTIALS_DIRECTORY/apns.p8` under systemd, else from the APNs key path in Files.

There can be any number of watchers and none of them is special. They learn about each other from the watcher list, which the app writes to all of them; nothing is configured on the hosts. Every watcher follows all agents and polls the `/health` of every other watcher every 60 s. A watcher that is not in its list, or has none yet, acts as if it were alone, unless its config still names a primary.

#### Who sends

The order of sending is the order of the list, except that watchers that cannot send come last: those without an APNs key, and those whose own key is not in the key set, because agents refuse them. A watcher that has not answered yet counts as one that can. "Ahead" below means ahead in this order.

- A watcher sends when nobody ahead of it has answered for 3 min. So with all of them up exactly one sends.
- Until then it holds its events. Each `/health` says when that watcher last knew of one that was sending (`senderSeen`), and a held event is dropped once it is older than that. So an event is not lost when the first watcher goes away and the second does too before its own 3 min are over: the third still has it. Held events are kept in `watch.json`, so a restart does not lose them either.
- A watcher also sends when it has not known of a sending watcher for 5 min per watcher ahead of it, even when those answer. This is for watchers that wait for each other, for example while they have different lists or one of them runs an older version.
- When two watchers cannot reach each other but both reach the internet, both send. A duplicate is better than a missed alert, and the collapse id is the same.
- `watcher-unreachable` and its recovery are sent at once, without the 3 min, by the first watcher that is up. The others drop theirs when one ahead of them answers.
- A watcher whose pushes Apple turns down still counts as sending. The failure is in its log.

Only a watcher that sends keeps the event in its history. Without an APNs key that is all sending means.

#### Passing lists on

A change reaches every watcher that is up. For the others, `/health` carries the key set version and the signing times of both lists. A watcher that sees something newer on another one fetches the signed document from it, first the key set, then the watcher list, then the host list, and takes it over when all of this holds:

- a key set: the same rules as for `PUT /keyset`.
- a list: an action key in its own key set signed it, for the target the document names; it is newer than its own, and not signed more than 60 s ahead of its clock; it passes the same validation as a `PUT`; and the target is itself or a watcher in its list. A watcher list may also be signed for a watcher that it adds, as long as the list has the reading watcher in it.

A watcher that missed two key set changes, of which the second was signed by a device added in the first, cannot check the newest one. Run `fleet enroll` on it, as for an agent.

#### Removing a watcher

The app publishes a key set without the watcher's status key, so agents and other watchers refuse it, and a watcher list without it. A watcher that sees its own key leave the key set drops all device tokens, so it sends nothing more, and the others stop waiting for it at once. One that was off at that moment never hears of it, because the others refuse it from then on: when it starts again it reports every host as unreachable. The app names every host the new key set did not reach. The service itself keeps running until it is stopped on that host, on Linux with `systemctl disable --now fleet-watch`.

#### From primary and secondary

Before the watcher list there was one primary, and a secondary with `watch.primary` in its `config.json`. That setting still works until a watcher list with that secondary in it arrives and is ignored after that. The app sends the list with its next change. When the watchers can take one but have none, Hosts offers Send Host List. A watcher that does not know `/watchers` yet answers 404, which the app ignores. `primary` in `/health` is for older apps and watchers and is true for the first in the list. An older primary counts as always sending.

### Watcher API

Same TLS pinning and request signing. Enrolled with the agent's QR flow: `fleet install --watch` and `fleet enroll` print the combined URL above; `fleet enroll --watch` prints the watcher alone as `fleet://enroll?addr=…&spki=…&token=…&kind=watcher`.

| Endpoint | Role | |
|---|---|---|
| `POST /enroll` `{token, keyset}` | one-time token | same rules as an agent; answers `{name, key}`, `key` being the watcher's status key, which the app then adds to the key set |
| `GET /health` | status, read | `{name, primary, lastPoll, push, senderSeen, keysetVersion, watchersTime, hostsTime, needsUnlock}`; `lastPoll` is when it last heard from any agent, `push` whether it can send (it has an APNs key, and its own key is in the key set), `senderSeen` how many seconds ago it last knew of a sending watcher (0 when it sends itself), `watchersTime` and `hostsTime` when its lists were signed (0 without one), `needsUnlock` the SPKI ids of the hosts it found locked (absent without any) |
| `GET /hosts` | read | bare array: `{name, addr, spki, group, device, quiet, label, unlock, state, lastSeen, alerts}` per host |
| `GET /hosts/signed`, `GET /watchers/signed` | read, status | the newest list as it was signed, `{target, key, time, nonce, signature, body}`, or `null` before the first one. `target` is the SPKI id of the watcher the `PUT` was signed for, which is another one when the list was passed on. Devices and watchers check it themselves |
| `GET /history` | read | bare array, oldest first, of the last 500 events this watcher pushed: `{time, host, kind, service, message, resolved, since}`; `message` is the push body and `since` when the alert fired. Sample: `protocol/fixtures/history.json` |
| `PUT /hosts` | action | bare array of `{name, addr, spki, group, device, quiet, label, unlock}`, the full list (the app writes it to every watcher); names unique, no `/` or control characters. 409 when it is older than the one the watcher has. `group` and `device` (the picture the user chose) are optional and only shown by the app; `quiet` hosts are expected to go away (a laptop); `label` is the display name, used as the push title, while links, history and collapse ids keep `name`; `unlock` is optional and holds the `address` of a Mac to unlock, a private IPv4 one with its prefix length |
| `PUT /watchers` | action | bare array of `{name, addr, spki}`, the full list in order of sending, with the same rules as `PUT /hosts` |
| `POST /ssh` `{spki}` | action | connects to port 22 of that host's `unlock` address and answers 101 with `Upgrade: ssh` (see Unlock): 404 when the host has no such address, 409 when the watcher is not on that network, 429 while another connection to that Mac is open, 504 when the Mac did not answer, 505 over HTTP/2 |
| `GET /keyset`, `PUT /keyset` | read, status / read, action | latest key set |
| `POST /devices` | read | register an APNs token: `{token, environment: "sandbox"|"production", host}`; `host` is the name of the host that the app runs on, which then gets no `needs-approval` pushes about itself; stored with the id of the key that signed the request. Accepting a key set drops every token whose key id is not in it (and tokens stored without one), and all of them when the watcher's own key left the set; the app re-registers on every launch |

Host `state`: `ok`, `degraded` (any open alert), `unreachable`, `rebooting` (sent `shutdown` less than 10 min ago and has not come back with a new boot id; takes precedence over `degraded`), `asleep` (a `quiet` host that is unreachable and not waiting to be unlocked) or `unknown` (never heard from). `alerts` are `{kind, service, detail, since}`. Sample: `protocol/fixtures/hosts.json`.

### Alerts

The watcher keeps one `GET /events` stream open per agent, signed with its status key (the watcher still connects to agents, never the reverse), and feeds every snapshot and service change into the alert state machine. A dropped stream is reopened after 5 s, then 25 s, then every 60 s. As a safety net it also fetches every agent's `/status` every 10 min and pushes a newer key set to any agent whose snapshot or `/status` reports an older `keysetVersion`. A host that was broken into must not fill the watcher's disk, so at most 60 of its events of each kind in 10 min are sent and kept, no more than four restart counts of a service are kept, and a status with more than 1000 services or an id over 256 characters counts as no answer. Alerts fire on transitions and again on recovery:

| Alert (`kind`) | Fires | Clears | Interruption level |
|---|---|---|---|
| `service-failed` | state becomes `failed`, except launchd services in group `system` (Apple daemons exit with errors routinely) | state leaves `failed` | time-sensitive |
| `crash-loop` | `restarts` rises by 3 or more within 10 min (same boot id) | no rise for 10 min, noticed at the next snapshot | time-sensitive |
| `unreachable` | 3 failed connection attempts in a row (after a drop: at 5, 30 and 90 s), or no line, heartbeat included, for 90 s; held for 10 min after a `shutdown` event | next line on a stream | time-sensitive |
| `watcher-unreachable` | a watcher fails 3 polls of its `/health` (see Who sends) | next successful one | time-sensitive |
| `needs-approval` | `needsApproval` in a snapshot (see Approvals) | it is false again | time-sensitive |
| `needs-unlock` | the agent is away, and on the Mac's `unlock` address port 22 is open and 5900 refused (see Unlock) | next line on a stream | time-sensitive |
| `rebooted` | boot id changed | none | passive |
| `disk` | 90% used | below 85% | active |
| `update-failed` | `/status` reports a rolled-back version | next successful update | active |

A `quiet` host never sends `unreachable` or its recovery, and neither reaches the history; its other alerts are sent as usual.

Recoveries are always passive. The end of `needs-approval` and of `needs-unlock` also sets `content-available`, which wakes the app to remove those notifications of that host; when iOS does not wake it, they read "No longer waiting for approval" and "Unlocked". A planned reboot (Zincati, `systemctl reboot`, or the app) sends `shutdown` first, so the host shows `rebooting` and only the passive "rebooted" arrives when it returns with a new boot id within 10 min; past that, the next failed attempt (within 60 s) gives "unreachable", and the return "reachable again" plus "rebooted". A reboot without `shutdown` (power cut, crash, a Mac rebooted outside the app) that brings the agent back within about 90 s only gives "rebooted"; a slower one also gives "unreachable" and "reachable again".

Crash-loop caveat: systemd's `NRestarts` counts only automatic restarts, so restarts from the app never count there. launchd's `runs` counts every launch, `kickstart` included, so on macOS three app restarts of one daemon within 10 min fire a crash-loop alert. The watcher cannot tell them apart (the app talks to the agent directly) and does not try.

### Push

APNs with token auth (team 82K3YC8HVF, key from the credential) over HTTP/2, to `api.sandbox.push.apple.com` or `api.push.apple.com` by the token's registered environment. Tokens answered with 410 or `BadDeviceToken` are dropped. Payload: `aps` with title (the host's label, else its name) and body, plus `{host, service, alert, state, link}`: `alert` is the kind, `state` is `firing` or `resolved`, `link` is `fleet://host/<name>` or `fleet://host/<name>/service/<id>`; never logs. `apns-collapse-id` is `<host>/<service>/<alert>`, or the base64url SHA-256 of it when longer than APNs' 64 bytes. The app needs the push and time-sensitive notification entitlements.

The `.p8` key is team-wide (it can push to every app on the team); it stays on watcher hosts only.

## Shell session

`fleet shell` gives a user one shell that outlives the SSH connection, without tmux or anything else to install. The first one starts a holder process outside the SSH session. The holder owns a pty with the user's login shell and listens on `shell.sock`. Every later `fleet shell` attaches to it, puts its own terminal in raw mode, sends input and size changes to the holder and prints the output. When the shell exits, the holder removes the socket and ends, and every attached `fleet shell` exits 0. It exits with an error, and prints nothing on stdout, only when it could not attach or start.

A user can have up to 99 of them. `fleet shell <n>` is the session with that number, each with its own holder and socket, and `fleet shell` alone is number 1. `fleet shell --list` prints the numbers of the running ones, one per line in ascending order, and leaves out a socket nobody listens on. `fleet shell --close <n>` ends a session the way closing a terminal window does, and succeeds when there is none. A Fleet from before the numbers refuses every argument with exit code 1 and nothing on stdout, and starts nothing, so `--list` also tells whether a host has them.

- Safety: the socket sits in a directory of the user's own, which `fleet shell` refuses when someone else owns it or can write to it. Only that user and root can connect, and both can already run anything as that user. This is the trust tmux has. Nothing listens on the network, and the output is only kept in memory.
- Start: a lock on `shell.lock` covers looking for the socket and starting the holder, so two devices that attach at once get the same session. A socket nobody listens on, left by a crash or a reboot, is replaced.
- Protocol: `fleet shell` sends a version byte and its terminal size, then frames of a type byte, a 16-bit length and the input or new size. The holder answers with its version byte and the length of the replay, then sends plain output. The holder keeps running its old binary after an update, so this must stay compatible, and it skips frame types it does not know.
- Close: `fleet shell --close` sends one byte, `c`, instead of the version byte and size. The holder removes its socket and ends, which closes the terminal, so the kernel sends SIGHUP to the shell. A program that ignores SIGHUP keeps running, as after closing a window. A holder from before the numbers waits for the rest of the size, so its session is left as it was and `--close` fails after 10 s; `exit` still ends it.
- Replay: the holder keeps the last 256 KB of output and sends it to a new client first. When the start was cut off, the replay begins after a line end, or at an escape sequence when there is no line end, and is preceded by the private modes (second screen, cursor, mouse, bracketed paste) that were set in the part that is gone. Then the terminal gets one row less for 250 ms, which makes a full-screen program draw itself again.
- Several clients: all of them see the output, and the newest size wins. When one leaves, the terminal goes back to the size that was set last among the others. A program that asks the terminal something gets an answer from every attached client. Each one reads from the kept output at its own pace, so one that is slow or dead never holds up the shell or the others. A client that has fallen more than the kept output behind skips to a replay.
- Input: it waits in the holder until the program in front reads it, so a program that never reads holds up no client. Ctrl-C drops the unread input before it, as in any terminal, and so gets through.
- Marks: `fleet shell` clears the terminal before the replay and puts the replay between two `OSC 35338` sequences with the same random text. In between, the app sends none of the terminal's answers to questions in the old output, because they would be typed into the shell. Only the first pair on a connection counts, the output cannot know the random text, and typing always goes through.
- macOS: the shell is started so that macOS does not count it as part of Fleet (`responsibility_spawnattrs_setdisclaim`). Otherwise any program could start a session to use the Accessibility access of the approvals helper. For the same reason the holder and the shell are started from the installed binary, which only root can replace, and not from the path `fleet shell` was started with, which can be a symlink that has changed since. The session also does not have the full disk access that Remote Login can give to an SSH connection.
- Limits: the session ends with the host. It also ends with the connection where logind has `KillUserProcesses=yes`, as tmux does. `fleet uninstall` leaves a running session and its directory alone.

## App

- Hosts: the device's own list (from enrollment or the join code), with state and alerts from `/hosts` of the first watcher in the list that answers, matched by SPKI id. The app asks every watcher that answers for `/hosts/signed` and `/watchers/signed` and uses the newest list of each kind that an action key in this device's key set signed for a watcher it knows. Hosts and watchers are added and removed only from those. A list older than the last one used or sent is refused, with one exception: a host list on the watcher that had the last one may be up to 2 min older, because device clocks differ. One signed more than 2 min ahead of the device's clock is refused too. An empty list changes nothing. When the first watcher list a device sees lacks a watcher the device knows, and that watcher's key is still in the key set, the device keeps it and offers Send Host List. For a host already in the list, its address and SPKI id are never used, and a new host with a name already taken is ignored. A watcher that lies can so report a wrong state, but not add, swap or remove a host. A change is written to every watcher and is saved when at least one took it; the others get it from that one. Hosts offers Send Host List when no watcher took the last change, when no watcher has a list this device can use (none was sent yet, or the device that signed it was revoked), or when a watcher still has an older one after 5 min. Sending replaces both lists, so it keeps the hosts and watchers other devices added, and it stops and names the hosts when the watchers have some that this device cannot verify. Display name, group, device picture and `quiet` are edited per host and kept on the watchers, so every device shows the same; a device with an unsent host list keeps its own until it is sent.
- Pictures: chosen from `model`, or by hand. The device pictures are rendered by `app/icon/render-devices.swift`, and other models show a server symbol.
- Host cards: the processor's temperature beside cores and memory size, and CPU and memory now, with the last day from `/metrics?range=day` as a small graph, fetched again every 5 min while the host answers. A graph is scaled around its current value, so its end stays level with the number beside it. The title only says when nothing answers or the last check is more than 2 min old; a host's problem is on its card. Hosts without a group come first, then groups with a problem, and the order only changes when the app is opened and on pull to refresh. A card can be dragged to another place among the cards of its size in its group, and a group by its heading. Both orders stay on the device, and once groups have been dragged, one with a problem no longer moves up. The app checks its hosts when it is opened and then every 30 s, or every 5 s while nothing answers, and never in the background. A card is updated as soon as its host answers, and a host that has not answered within 9 s counts as unreachable once the whole check is over. A warning replaces the line with cores and memory, and a host that does not answer leaves the place of its graphs empty, so a card keeps its size. Rebooting, waking and unlocking show only as the state under the host's name, with a moving icon, and the Wake or Unlock button is gone meanwhile. Grey placeholders of the same size stand in for numbers and graphs that have not arrived yet. When nothing answers, cards show when each host was last seen instead of calling it unreachable.
- Glass: cards are clear glass over the background picture, with frosted glass for a Mac's open dialog, and solid on a plain background when the picture is turned off, or with Reduce Transparency or Increase Contrast.
- Host: its services (fetched from the agent directly), reboot (Face ID plus confirmation). A laptop's battery is drawn beside its name, here and in the list, like the one in the Mac's menu bar: black for what is left, red from 20 percent down, with a bolt while it is plugged in. The temperature and the network's speed have slim cards below CPU, memory and disk, and the page reads all of them again every 5 s while it is open. Tapping one of them shows the last hour, day or week as a graph, averaged over 1, 5 or 30 min per point, with a break where the host recorded nothing.
- Dialogs: a Mac's open dialog comes up as a sheet with its text and buttons. Its card in the list and on the host's page opens the sheet again after it was closed. A crash report or a message with only OK gets no more than a quiet card on the host's page, which opens the same sheet.
- Processes: a host's page opens a list of what runs on it, for a Mac split into apps and processes, sorted by CPU or memory and read again every 5 s, but not while it scrolls or a process is open. A tap shows one process with a button that quits it (Face ID). When it is still running after that, the button becomes Force Quit, which asks first. A process of a systemd service gets Restart instead, and a protected one no button.
- Amped: a Mac with Amped 0.4.3 or newer has a card with its two settings (Face ID).
- Wake: a host that is asleep or unreachable has a Wake button (Face ID) on its page and in its menu in the list, when its last `/status` had a network that wakes it and another host answers. The app sends `/wake` to every host that answers, because it cannot know which one is on that network, then asks the sleeping host for `/status` for 60 s and keeps a Mac awake for 10 min with `/awake`.
- Unlock: Edit has a switch for each Mac, off until it is turned on, with a choice of address when the Mac has several. A Mac that waits at its locked disk has an Unlock button on its page in the iPhone and iPad app (Face ID); the Mac app only shows that it is locked, because it has no SSH of its own. The app asks each watcher that answers for `POST /ssh`, and goes on to the next one only while no connection to the Mac was opened. It offers the password once: macOS closes the connection when it is right and asks again when it is wrong, and then the app asks for another one instead of trying again. After that it asks the Mac for `/status` for up to 3 min and sends `/login` with the same password. It is the one kept for Remote sign-in.
- Remote access: a host's page has a row for SSH, and one for Screen Sharing when the host is a Mac. Both connect straight to the host over the VPN, on ports 22 and 5900. The Mac app opens them in Terminal and Screen Sharing. The iPhone and iPad app has its own: the terminal is swift-nio-ssh and SwiftTerm, the screen is RoyalVNCKit, and none of them is linked into the Mac app.
- Remote sign-in: the username is kept in the app's settings and the password in the keychain behind Face ID. Until one is typed here, the one kept for the Mac's dialogs is used. SSH offers a key of its own from the Secure Enclave first (`.biometryAny`, never the action key), then the password. The app accepts only the SSH host keys the agent reports over its pinned connection and offers nothing to any other server, so it never asks whether to trust one. Screen Sharing has no such keys: the app uses only Apple's own login, which encrypts the password, and the VPN is what proves the host and encrypts the picture.
- Screen: a tap clicks where the finger is. The Trackpad button turns the whole picture into a trackpad instead: one finger moves the cursor, slowly for small targets and across the screen in one swipe, a tap clicks where the cursor is, and a zoomed picture follows it. In both, two fingers tap for the secondary click and drag to scroll, and holding first drags. The choice is remembered. The Mac sends its cursor's shape and the app draws it, never smaller than 20 points, or an arrow when the Mac hides it. With a mouse or trackpad on an iPad the Mac's cursor replaces the iPad's.
- Screen size: a button with the sizes the Mac offers, and "Fit This iPhone" (or iPad) on a virtual display, which takes the shape of the free part of the screen, at least 800 points in both directions, in Retina. It is signed with the Face ID that opened the screen, so it does not ask again. The Mac can drop the connection when its display changes; the app then connects again by itself for 20 s. The button is missing when the host's agent is older.
- Clipboard: while a Mac's screen or terminal is open, a text copied on the Mac is also copied on the device, so `pbcopy` works over SSH. On every host, `fleet copy` and programs that send `OSC 52` reach the device too. The other way is Apple's Paste button in the row above the keyboard: it sets the Mac's clipboard and presses ⌘V, or types the text into the terminal. It is not in the toolbar, because iOS asks before each paste from a button on glass. Everything is signed with the Face ID that opened the page. A text from the Mac stays on the device, because Universal Clipboard would offer it back to the Mac.
- Switching apps: the screen and the clipboard stay connected for 20 s in the background, and after that connect again when the app comes back.
- Terminal: runs `fleet shell` (see Shell session), so leaving the page, locking the phone or losing the connection keeps the shell and its text, for this device and the others. `exit` ends it and goes back to the host's page. A connection that drops is opened again, but not when it lasted less than 3 s, and coming back from the background opens a new one at once. A host whose `/usr/local/bin/fleet` is missing or too old gives a plain shell: it ends with its connection, a new one starts under the old text, and coming back from the background leaves it alone.
- Several terminals: a menu in the terminal lists the shells that run on the host, opens a new one and closes the shown one, which asks first. Only the shown one is attached. When it ends, the terminal shows another that still runs, and goes back to the host's page after the last. The menu is missing when the host's Fleet has no `--list`.
- Reading and copying in the terminal: a swipe scrolls the kept output, new output leaves the place alone, and typing goes back to the end. In a full-screen program the swipe turns the mouse wheel, or presses the up and down arrows when the program does not ask for the mouse. Holding on text selects the word, and holding on empty space only offers Paste and Select All. A copied line that the terminal wrapped is one line again, without the spaces that filled the row. A line that a program broke itself, as codex does, stays broken, because the terminal cannot tell. Pasted lines end with a return, as if typed.
- Keys: a button hides the keyboard of the terminal, and a tap in the terminal shows it again. The row above the keyboard, in the terminal and on a Mac's screen, has one key for the four arrows. Dragging from it in a direction presses that arrow, holding repeats it, faster further out. VoiceOver has the four arrows as actions of the key.
- Service: state, restart count, image, logs (tail and follow), restart (Face ID).
- A notification tap opens that service's logs. While the iPhone or iPad app is open it shows none.
- History: what the watchers pushed and what the hosts remember, newest first, with one row for an event from its start to its end. It merges `/history` from all watchers and shows an event that two of them sent once: same host, kind, service and direction, with `since` less than 2 min apart (11 min for `disk` and `update-failed`, which agents report only every 10 min). A watcher's `needs-approval` gives way to the dialogs the host remembers from that time, and its `rebooted` takes over who asked for the reboot. Tapping a row shows the whole dialog, the answer and the device it came from, or the times and, for a failed service, its log from just before.
- Settings: devices (add, revoke), watchers with their last-seen time (remove), enroll host (QR scanner).
- Talks to agents and watchers directly over the overlay; pushes arrive without it.
- Logs stay in memory, never in on-disk caches.
- Bundle id `dev.gustaf.fleet`, team 82K3YC8HVF. Debug builds from Xcode register sandbox tokens, the App Store build and the release's IPA production ones.
- iOS update: when the app becomes active it looks for a newer version, and Hosts shows a row that installs it. The App Store build asks Apple's lookup service and opens the App Store page. Each release also carries `Fleet.ipa`, an Ad Hoc build that only my own registered devices can install, and its install manifest `Fleet.plist`. That build is compiled with `AD_HOC`, reads `releases/latest/download/Fleet.plist` and opens the `itms-services` install. Its profile ends with the distribution certificate, and the app does not open after that date. Debug builds never check. The Mac app does not update itself, Homebrew does.
- Push needs the APNs key of the team that signed the app, so nobody else's watcher can push to the App Store build. The app asks for notification permission and mentions notifications only when a watcher's `/health` says it can push, or does not say (watchers from before the field all have a key).
- iPad and iPhone Duo open: a split view with the hosts on the left and the selected host on the right. iPhone and Duo closed show one column. The Mac keeps a single stack.
- Widgets (iOS): `FleetWidgets` compiles the app's store, network and key code and refreshes on its own about every 20 min with the shared read key. The app hands it the hosts, watchers and last readings through the app group `group.dev.gustaf.fleet`; it never writes back. When nothing answers (VPN off, device locked) it keeps the last result with its time.
- App Transport Security allows local addresses and 100.64.0.0/10, because agents use pinned self-signed certificates.
- Demo: "Try the Demo" on the empty first screen switches to a store of its own with made-up hosts. Their addresses end in `.example`, which is reserved, and `DemoServer`, a `URLProtocol`, answers for them inside the app.

## Repo

Public GitHub repo (so `fleet update` and downloads need no token), monorepo, since agent and app share the wire protocol:

```
cmd/fleet/          entry point and subcommands
internal/           agent, watch, shell, update, install, systemd, launchd, keys, sign, apns
protocol/fixtures/  golden JSON both ways: Go writes status/hosts, Swift decodes;
                    Swift writes swift-keyset.json and swift-signed-request.json
                    (with signedString), Go verifies every *-keyset.json and
                    *-signed-request.json; go-* are Go's own samples
app/                Xcode project
install.sh          download the latest build and run fleet install
app/build.sh        build, test and upload the app to App Store Connect
scripts/release.sh  cross-compile, build the apps, sign and notarize, write
                    and sign manifest, print the commands that publish them
docs/DESIGN.md
```

Tests sit where modules meet: agent and watcher HTTP handlers against fixture hosts, the shared protocol fixtures (Swift signs with a CryptoKit `P256.Signing` key, which has the same format as the Secure Enclave), and unit tests from intended behaviour for signing, key set acceptance and enrollment (access control).

## Build order

1. Agent with `/status` and `/logs` on the first host, plus the app reading it, with signing and QR enrollment from the start (they are the auth for reads too).
2. Restart and reboot, key set and device enrollment.
3. Watcher, alerts and APNs.
4. `fleet update` and the macOS installer; roll out to the remaining hosts.

## Open questions

- Raspberry Pi: needs the 64-bit OS (`uname -m` says `aarch64`).
- Mac hosts need the open-source `tailscaled` as a system daemon (the App Store and Standalone apps don't run before login). With FileVault on they stay offline after a power cut until someone unlocks the disk, in the app (see Unlock) or at the Mac.
- Watcher placement: watchers that share power and internet go silent together, so at least one off-site is better when that matters.
