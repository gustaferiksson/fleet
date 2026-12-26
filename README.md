# fleet

fleet keeps an eye on a handful of personal servers from an iPhone: what runs where, a push notification when a service fails, logs, and restarting services or rebooting hosts behind Face ID. One Go binary runs on every host as an agent, and one or two hosts also run the watcher that sends the pushes. It talks over a private overlay network (Tailscale, NetBird, ZeroTier) and never listens on the LAN.

Hosts can be Linux with systemd (amd64 or arm64, such as Fedora CoreOS, Debian or Raspberry Pi OS) or macOS on Apple silicon.

## Install

Download the binary for your platform from the latest release (`fleet-linux-amd64`, `fleet-linux-arm64` or `fleet-darwin-arm64`), make it executable and install it:

```sh
curl -fsSLo fleet https://github.com/gustaferiksson/fleet/releases/latest/download/fleet-linux-amd64
chmod +x fleet
sudo ./fleet install
```

This copies itself to `/usr/local/bin/fleet`, starts the agent on the host's overlay address (pass `--listen 100.x.y.z:7443` when it finds none or several), schedules a daily self-update and prints a QR code to scan with the app. On the host that should send push notifications, copy the APNs key to `/etc/fleet/apns.p8` (`/Library/Application Support/fleet/apns.p8` on macOS) and run `sudo fleet install --watch --apns-key-id <key id>`.

Releases are signed. `fleet update` installs a new one once it is a day old (two days on watcher hosts), checks that the agent comes back and rolls back if it does not. `sudo fleet uninstall` removes everything.

## App

The iOS app (which also runs on iPad and Apple silicon Macs) is in `app/` and is installed from Xcode. Releases also carry an Ad Hoc build for my own devices, which the app offers to install when it is newer. It enrolls a host by scanning the install QR code, keeps its keys in the Secure Enclave, and asks for Face ID before a restart or reboot.

How it all works is in [docs/DESIGN.md](docs/DESIGN.md).
