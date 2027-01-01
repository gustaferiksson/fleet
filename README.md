<div align="center">

<img src="docs/images/icon.png" width="128" height="128" alt="Fleet app icon">

# Fleet

**Monitor and control your servers from your iPhone, iPad or Mac.**

Services, logs, CPU, memory and disk for Linux servers and Macs. Restart and reboot with Face ID, directly over your VPN.

[Website](https://fleet.gustaf.dev) · [Latest release](https://github.com/gustaferiksson/fleet/releases/latest) · [Install](#install) · [How it works](docs/DESIGN.md) · Runs on Linux with systemd and macOS on Apple silicon

</div>

<p align="center">
  <img src="docs/images/hosts.webp" width="300" alt="Fleet's Hosts screen: servers as glass cards with CPU and memory graphs, in the groups Home, Off-site and Office">
  &nbsp;&nbsp;
  <img src="docs/images/host.webp" width="300" alt="A host in Fleet with CPU, memory and disk graphs and its failing service on top">
</p>

## What it does

Fleet keeps an eye on a handful of personal servers. One small Go binary runs on every host as an agent, and any of them can also run the watcher, which checks the others around the clock and keeps the history. The app for iPhone, iPad and Mac talks to them directly over your private network (Tailscale, NetBird or ZeroTier). Fleet never listens on the LAN, and there is no account.

| | |
|---|---|
| **Hosts** | A card with a picture of each machine, its state, and CPU and memory over the last day, sorted into groups. |
| **Graphs** | CPU, temperature, memory, disk and network over the last hour, day or week. Each host records its own. |
| **Services** | Podman quadlets, systemd units and launchd daemons with their state, image and restarts. Failing ones come first. |
| **Watcher** | Notices when a service fails or crash loops, a host is unreachable or has rebooted, a disk is 90% full or an update was rolled back, and when it recovers. |
| **Laptops** | Turn off Always On and the host shows as asleep when it goes away. |
| **Logs** | The last lines of any service, or follow them live. They stay in memory. |
| **Restart and reboot** | Behind Face ID or Touch ID. SSH, the VPN and Fleet itself are protected and can't be restarted from the app. |
| **Unlock after a restart** | Unlock a Mac with FileVault and log in from your iPhone after a restart or a power cut, behind Face ID. Off until you turn it on. |
| **Mac dialogs** | Answer a Mac's permission and password prompts and its apps' alerts from your iPhone, behind Face ID. Off until you turn it on. |
| **Remote access** | A host's terminal over SSH and a Mac's screen, inside the iPhone and iPad app. The terminal keeps running when you leave it, copy and paste work in both, and the screen's size can be changed to fit the device. On a Mac they open in Terminal and Screen Sharing. |
| **History** | Alerts, approvals, reboots, restarts and updates, newest first. Tap one for the details. |
| **Widgets** | The state of every host on the Home Screen and Lock Screen. |
| **Devices** | Add an iPad or a Mac by scanning a code. Every device has its own keys, and you can revoke one in Settings. |
| **Updates** | Hosts check for a new signed release every day, install it once it is at least a day old and roll back if the agent doesn't come back. |

## Install

Run this on every host:

```sh
curl -fsSL https://fleet.gustaf.dev/install.sh | sh
```

It downloads the build for that machine, starts the agent on the host's overlay address, schedules the daily update and prints a QR code to scan with the app. If it finds no overlay address, or several, add the one to use: `| sh -s -- --listen 100.x.y.z:7443`.

`sudo fleet uninstall` removes everything.

### Watcher

Pick a host that is always on and turn on the watcher there. It keeps the history and shares the host list between your devices:

```sh
sudo fleet install --watch
```

Pushes only reach an app signed by the owner of the push key, so they don't work with the App Store version. If you [build the app yourself](#building-from-source), copy your APNs key to `/etc/fleet/apns.p8` on the watcher (`/Library/Application Support/fleet/apns.p8` on macOS) and add `--apns-key-id <key id>`.

### A Mac's dialogs

To answer the permission and password dialogs of a Mac nobody sits at, run this on it and turn on `fleet` under System & App Protection Override (Accessibility before macOS 27) when the Mac asks:

```sh
sudo fleet install --approvals
```

The Mac has to run in English and stay logged in and unlocked. Its password stays on your iPhone behind Face ID and is only sent when you approve.

### The app

Fleet for iPhone and iPad is on its way to the App Store. Until then, build it from `app/` with Xcode. For the Mac:

```sh
brew install --cask gustaferiksson/tap/fleet
```

No server yet? Try the Demo is on the first screen.

<details>
<summary><b>Security</b></summary>

<br>

A device's keys live in its Secure Enclave and sign every request, and the app pins each host's TLS key when you scan its code. Being on the VPN is not enough: someone who gets into it, or into the watcher, still can't restart, reboot or read logs.

Releases are signed with a key that is never on GitHub, and hosts check that signature before they update. The threat model is in [docs/DESIGN.md](docs/DESIGN.md).

</details>

<details>
<summary><b>Building from source</b></summary>

<br>

You need Go, Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
go build ./cmd/fleet    # the agent and watcher
go test ./...
app/build.sh test       # the app for iPhone and Mac, with its tests
```

The signing team and bundle id are mine. Set your own in `app/project.yml` and `internal/watch/watch.go`, or pushes won't reach your build.

</details>

[MIT licence](LICENSE) · [Privacy policy](PRIVACY.md) · Golden Gate backgrounds by [Pawel Czerwinski](https://unsplash.com/@pawel_czerwinski) on Unsplash