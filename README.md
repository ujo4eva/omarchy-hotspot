# omarchy-hotspot

Wi-Fi hotspot hosting built right into Omarchy's network panel.

This plugin extends Omarchy's built-in `omarchy.network` bar widget (`clonedFrom: "omarchy.network"`), so `omarchy plugin add --enable` swaps it into the bar automatically (keeping `Super + Ctrl + N` working) and `omarchy plugin remove` restores the stock network widget cleanly. No `install.sh`, no manual `shell.json` edits.

## Features

- **In-panel hotspot controls:** Start, stop, edit SSID/password (with `/dev/urandom` password generator), and pick Wi-Fi band (2.4 / 5 / 6 GHz with safe phone-compatible channels).
- **Security modes:** Choose **WPA2**, **WPA2/WPA3** (default, with RSN/CCMP pinned), or **WPA3**.
- **QR code join:** Scan straight from the panel to connect phones.
- **Connected devices & aliases:** Lists connected clients with signal strength, automatic hostnames from the kernel neighbour table, and custom names you can save per device.
- **Participant limit:** Optionally cap the number of connected devices via a bounded DHCP range, with a capacity indicator when full.
- **Save-data advertisement:** Tell joining devices to treat the hotspot as metered (`Auto` when your upstream is metered, `Always`, or `Never`).
- **Automatic firewall, forwarding & VPN bypass:** On start, pins IPv6 disabled on the AP profile and configures ownership-tagged UFW rules (DHCP/DNS and upstream egress-scoped forwarding for the AP interface and subnet), IPv4 forwarding, and — when a full-tunnel VPN such as Cloudflare WARP, Tailscale exit node, or WireGuard is active and table `main` has a usable default route — an `iif <iface> lookup main priority 1` policy rule (tagged `proto 207`) so client traffic reaches the internet while the host stays on the VPN. Everything runs through a dedicated root-owned helper (`/usr/local/libexec/omarchy-hotspot-priv`) in one privilege prompt, and a NetworkManager dispatcher cleans up host state automatically if the AP goes down externally (`nmcli connection down`, radio off, or crash).
- **Translations:** Ships its own `i18n/` catalog via `Commons.Translations` while inheriting Omarchy's translations for the stock network panel.

## Requirements

- Omarchy with `omarchy-shell` and `omarchy plugin`
- NetworkManager (Omarchy default)
- `iw`, `dnsmasq`, `qrencode`, and `jq` (shipped in current Omarchy; if missing: `sudo pacman -S --needed iw dnsmasq qrencode jq`)
- A Wi-Fi adapter that supports AP mode (`iw phy | grep -A10 'Supported interface modes'` should list `* AP`)

## Install

```bash
omarchy plugin add https://github.com/ujo4eva/omarchy-hotspot.git --enable
sudo ~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh install-helper
```

Because the manifest sets `omarchy.clonedFrom: "omarchy.network"`, enabling it replaces the stock Network widget in place and keeps `Super + Ctrl + N` routed to it.

The one-time `install-helper` command installs the root-owned privileged helper (`/usr/local/libexec/omarchy-hotspot-priv`, `0755 root:root`), the NetworkManager cleanup dispatcher (`/etc/NetworkManager/dispatcher.d/90-omarchy-hotspot`), and polkit policy/rule files scoped strictly to that root-owned helper path.

## Update

```bash
omarchy plugin update ujo4eva.network
sudo ~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh install-helper
```

## Remove

Release any active hotspot host state (UFW rules, VPN bypass rule, IPv4 forwarding) and remove the installed root helper before removing the plugin:

```bash
~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh teardown
sudo ~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh uninstall-helper
omarchy plugin remove ujo4eva.network
```

Removing the plugin automatically restores Omarchy's built-in `omarchy.network` widget. If you also want to delete the saved hotspot credentials from NetworkManager:

```bash
nmcli connection delete omarchy-hotspot
```

## CLI & Diagnostics

The bundled helper script can also be driven directly from a terminal or custom keybinding:

```bash
~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh status
~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh toggle
~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh diagnose
~/.config/omarchy/plugins/ujo4eva.network/hotspot.sh teardown
```

> Most Wi-Fi cards can't host a hotspot while connected to another Wi-Fi network on a different channel. Share an Ethernet or USB-tethered connection for the most reliable setup.

## Tests

```bash
bash tests/plugin-test.sh
bash tests/hotspot-test.sh
bash tests/hotspot-firewall-test.sh
```

All tests stub `nmcli`, `iw`, `ip`, `ufw`, `sysctl`, and `sudo`/`pkexec`, so they never modify your host networking.
