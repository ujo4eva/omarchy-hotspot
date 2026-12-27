#!/bin/bash

# omarchy:summary=Share this machine's internet as a Wi-Fi access point (hotspot)
# omarchy:group=network
# omarchy:args=<status|secret|start|stop|toggle|qr|apply|setup|teardown|install-helper|uninstall-helper|alias-set|alias-remove|diagnose|generate-password> [ssid] [band] [--save-data=auto|always|never] [--security=wpa2|mixed|wpa3]
# omarchy:examples=omarchy hotspot status | omarchy hotspot toggle | omarchy hotspot apply MyWifi 2.4 | omarchy hotspot apply MyWifi 2.4 --save-data=always | omarchy hotspot apply MyWifi 2.4 --security=wpa3 | omarchy hotspot diagnose

# Drives NetworkManager's shared-mode AP profile so other devices can join
# this machine and route through its upstream connection. The NM profile is
# the single source of truth for the credentials (SSID, band, passphrase);
# nothing is stored in a sidecar config file, so there is no plaintext secret
# outside the root-owned profile. `apply` writes the profile, and restarts the
# AP only if it is already up; `start` writes it and brings the AP up. `setup`
# installs the firewall rules a shared connection needs and runs lazily on
# first start through the root-owned privileged helper installed via
# `install-helper`; `teardown` reverses it.

set -euo pipefail

PROFILE="omarchy-hotspot"
DEFAULT_SHARED_ADDRESS="10.42.0.1/24"
UFW_OWNER="omarchy-hotspot"
PRIV_HELPER_DEFAULT="/usr/local/libexec/omarchy-hotspot-priv"
NM_DISPATCHER_DEFAULT="/etc/NetworkManager/dispatcher.d/90-omarchy-hotspot"
POLKIT_POLICY_DEFAULT="/usr/share/polkit-1/actions/io.omarchy.hotspot.policy"
POLKIT_RULE_DEFAULT="/etc/polkit-1/rules.d/90-omarchy-hotspot.rules"
SCRIPT_PATH=$(readlink -f "${BASH_SOURCE[0]}")
if (( EUID == 0 )) || [[ $SCRIPT_PATH == /usr/share/omarchy/bin/* || $SCRIPT_PATH == "$PRIV_HELPER_DEFAULT" ]]; then
  UFW_RULES_FILE="/etc/ufw/user.rules"
  HOTSPOT_STATE_DIR="/var/lib/omarchy/hotspot"
  HOTSPOT_LOCK_FILE=""
  HOTSPOT_LOCK_WAIT=30
  PRIV_HELPER_PATH="$PRIV_HELPER_DEFAULT"
  NM_DISPATCHER_PATH="$NM_DISPATCHER_DEFAULT"
  POLKIT_POLICY_PATH="$POLKIT_POLICY_DEFAULT"
  POLKIT_RULE_PATH="$POLKIT_RULE_DEFAULT"
  ALLOW_USER_HELPER=0
else
  UFW_RULES_FILE="${OMARCHY_HOTSPOT_UFW_RULES:-/etc/ufw/user.rules}"
  HOTSPOT_STATE_DIR="${OMARCHY_HOTSPOT_STATE_DIR:-/var/lib/omarchy/hotspot}"
  HOTSPOT_LOCK_FILE="${OMARCHY_HOTSPOT_LOCK_FILE:-}"
  HOTSPOT_LOCK_WAIT="${OMARCHY_HOTSPOT_LOCK_WAIT:-30}"
  PRIV_HELPER_PATH="${OMARCHY_HOTSPOT_PRIV_HELPER:-$PRIV_HELPER_DEFAULT}"
  NM_DISPATCHER_PATH="${OMARCHY_HOTSPOT_NM_DISPATCHER:-$NM_DISPATCHER_DEFAULT}"
  POLKIT_POLICY_PATH="${OMARCHY_HOTSPOT_POLKIT_POLICY:-$POLKIT_POLICY_DEFAULT}"
  POLKIT_RULE_PATH="${OMARCHY_HOTSPOT_POLKIT_RULE:-$POLKIT_RULE_DEFAULT}"
  ALLOW_USER_HELPER="${OMARCHY_HOTSPOT_ALLOW_USER_HELPER:-0}"
fi
# Marks a save the running AP has not picked up yet (see apply).
if (( EUID == 0 )); then
  HOTSPOT_PENDING_FILE=""
else
  HOTSPOT_PENDING_FILE="${OMARCHY_HOTSPOT_PENDING_FILE:-${XDG_RUNTIME_DIR:-/run/user/$EUID}/omarchy-hotspot.pending}"
fi
HOTSPOT_LOCK_HELD=0
HOTSPOT_SHARED_LOCK_HELD=0
FIREWALL_STATE_FILE="$HOTSPOT_STATE_DIR/firewall.state"
FORWARDING_STATE_FILE="$HOTSPOT_STATE_DIR/forwarding.state"
ROUTING_STATE_FILE="$HOTSPOT_STATE_DIR/routing.state"
ROUTING_PRIORITY="1"
# Unassigned rt_protos tag marking VPN bypass rules owned by omarchy-hotspot so
# lost state files can still be recovered without touching user-authored rules.
ROUTING_PROTO="207"
FIREWALL_TAGS=(dhcp dns-udp dns-tcp forward)
HOTSPOT_SHARED_LOCK_NAME="lock"
HOTSPOT_ROUTING_ADDED_IFACE=""

fail() {
  echo "hotspot: $*" >&2
  exit 1
}

self_path() {
  printf '%s\n' "$SCRIPT_PATH"
}

# Verify a file is a regular non-symlink owned by root and not writable by
# group or others.
path_root_owned_safe() {
  local target=$1 mode
  [[ -f $target && ! -L $target ]] || return 1
  [[ $(stat -c %u -- "$target") == "0" ]] || return 1
  mode=$(stat -c %a -- "$target")
  (( (8#$mode & 022) == 0 )) || return 1
}

priv_helper_trusted() {
  local target=$1
  [[ -x $target ]] || return 1
  path_root_owned_safe "$target"
}

# Resolve which executable to escalate to: prefer the root-owned helper when
# installed (failing closed if that path was tampered with), fall back to a
# root-owned self_path (e.g. /usr/share/omarchy/bin), and refuse user-writable
# plugin scripts unless the non-root test override is enabled.
resolve_priv_helper() {
  if [[ -e $PRIV_HELPER_PATH || -L $PRIV_HELPER_PATH ]]; then
    priv_helper_trusted "$PRIV_HELPER_PATH" ||
      fail "refusing to run untrusted privileged helper: $PRIV_HELPER_PATH"
    printf '%s\n' "$PRIV_HELPER_PATH"
    return 0
  fi
  if priv_helper_trusted "$SCRIPT_PATH"; then
    printf '%s\n' "$SCRIPT_PATH"
    return 0
  fi
  if (( EUID != 0 && ALLOW_USER_HELPER == 1 )); then
    printf '%s\n' "$SCRIPT_PATH"
    return 0
  fi
  fail "privileged helper not installed; run once: sudo $(self_path) install-helper"
}

# A terminal to type a password in: stdin may carry the hotspot password from
# a pipe while the user still sits at a terminal, and sudo prompts on the
# terminal itself, so either end being one counts.
has_terminal() {
  [[ -t 0 || -t 2 ]]
}

require_root() {
  (( EUID == 0 )) && return
  local helper
  helper=$(resolve_priv_helper)
  if has_terminal; then
    exec sudo "$helper" "$@"
  else
    exec pkexec "$helper" "$@"
  fi
}

require_root_bootstrap() {
  (( EUID == 0 )) && return
  if has_terminal; then
    exec sudo "$(self_path)" "$@"
  else
    exec pkexec "$(self_path)" "$@"
  fi
}

require_privileged() {
  (( EUID == 0 )) || fail "firewall rules need root"
  path_root_owned_safe "$SCRIPT_PATH" ||
    fail "refusing to run privileged operation from untrusted script: $SCRIPT_PATH"
}

nm_get() {
  LC_ALL=C nmcli -e no -g "$@" 2>/dev/null || true
}

nm_band_for() {
  case "$1" in
    2.4) echo "bg" ;;
    5) echo "a" ;;
    6) echo "6GHz" ;;
    *) return 1 ;;
  esac
}

band_from_nm() {
  case "$1" in
    bg) echo "2.4" ;;
    a) echo "5" ;;
    6GHz) echo "6" ;;
    *) echo "2.4" ;;
  esac
}

# NetworkManager auto-picks the AP channel and tends to land on 12/13 for
# 2.4 GHz, which many phones refuse to join - they only support channels
# 1-11. Pin a safe low channel per band.
nm_channel_for() {
  case "$1" in
    2.4) echo "6" ;;
    5) echo "36" ;;
    6) echo "" ;;
  esac
}

# AP capability for the selected interface's PHY.
phy_for_iface() {
  local iface=$1
  iw dev "$iface" info 2>/dev/null | awk '$1 == "wiphy" { print "phy" $2; exit }'
}

require_phy_iface() {
  local iface=$1 phy
  command -v iw >/dev/null 2>&1 || fail "iw is missing (install with: sudo pacman -S iw)"
  phy=$(phy_for_iface "$iface") || fail "could not determine Wi-Fi PHY for $iface"
  [[ -n $phy ]] || fail "could not determine Wi-Fi PHY for $iface"
}

ap_capable() {
  local phy
  phy=$(phy_for_iface "$1") || return 1
  [[ -n $phy ]] || return 1
  iw phy "$phy" info 2>/dev/null | awk -v phy="$phy" '
    $1 == "Wiphy" { selected = ($2 == phy) }
    selected && /^[[:space:]]*\*[[:space:]]*AP[[:space:]]*$/ { capable = 1 }
    END { exit capable ? 0 : 1 }
  '
}

# Bands the selected interface's PHY reports, comma-separated ("2.4,5").
# `iw phy <phy> info` only exposes band presence, not per-band AP support, so this
# over-approximates; an AP that fails on a reported band surfaces the real
# NetworkManager reason instead of a silent fallback.
# nl80211_band numbering: Band 1 = 2.4 GHz, Band 2 = 5 GHz, Band 3 = 60 GHz
# (WiGig), Band 4 = 6 GHz. Also inspect non-disabled frequency lines as a
# fallback in case a driver numbers bands differently.
ap_bands() {
  local phy
  phy=$(phy_for_iface "$1") || return 0
  [[ -n $phy ]] || return 0
  iw phy "$phy" info 2>/dev/null | awk -v phy="$phy" '
    $1 == "Wiphy" { selected = ($2 == phy) }
    selected && /^[[:space:]]*Band 1:[[:space:]]*$/ { out = emit(out, "2.4") }
    selected && /^[[:space:]]*Band 2:[[:space:]]*$/ { out = emit(out, "5") }
    selected && /^[[:space:]]*Band 4:[[:space:]]*$/ { out = emit(out, "6") }
    selected && /^[[:space:]]*\*[[:space:]]*[0-9]+(\.[0-9]+)?[[:space:]]*MHz([[:space:]]|$)/ && !/\(disabled\)/ {
      freq = $2 + 0
      if (freq >= 2400 && freq < 2500) out = emit(out, "2.4")
      else if (freq >= 4900 && freq < 5925) out = emit(out, "5")
      else if (freq >= 5925 && freq < 7125) out = emit(out, "6")
    }
    function emit(acc, band) {
      if (seen[band]) return acc
      seen[band] = 1
      return acc == "" ? band : acc "," band
    }
    END { print out }
  '
}

# Active AP channel frequency in MHz. On AP-mode interfaces `iw dev <iface> link`
# reports "Not connected.", whereas `iw dev <iface> info` reports `channel N (XXXX MHz)`.
ap_freq() {
  local iface=$1 freq
  freq=$(iw dev "$iface" info 2>/dev/null |
    awk '/^[[:space:]]*channel[[:space:]]+[0-9]+[[:space:]]+\([0-9]+(\.[0-9]+)?[[:space:]]*MHz\)/ {
      gsub(/[^0-9.]/, "", $3)
      print $3
      exit
    }' || true)
  if [[ -z $freq ]]; then
    freq=$(iw dev "$iface" link 2>/dev/null | awk '/freq:/ { print $2; exit }' || true)
  fi
  printf '%s\n' "$freq"
}

band_supported() {
  local iface=$1 requested=$2 supported
  supported=$(ap_bands "$iface")
  [[ -n $supported ]] || return 1
  case ",$supported," in
    *",$requested,"*) return 0 ;;
    *) return 1 ;;
  esac
}

wifi_devices() {
  LC_ALL=C nmcli -t -f DEVICE,TYPE device status 2>/dev/null |
    awk -F: '$2 == "wifi" && $1 !~ /^p2p-dev-/ && $1 != "" { print $1 }'
}

wifi_device_present() {
  local wanted=$1 device
  [[ -n $wanted ]] || return 1
  while IFS= read -r device; do
    [[ $device == "$wanted" ]] && return 0
  done < <(wifi_devices)
  return 1
}

first_wifi_device() {
  wifi_devices | awk 'NR == 1 { print; exit }'
}

profile_configured() {
  nm_get NAME connection show 2>/dev/null | grep -Fxq -- "$PROFILE"
}

profile_active() {
  LC_ALL=C nmcli -t -f NAME connection show --active 2>/dev/null | grep -Fxq -- "$PROFILE"
}

recorded_iface() {
  local dev
  dev=$(nm_get GENERAL.DEVICE connection show "$PROFILE" 2>/dev/null | head -n 1) || true
  if [[ $dev != "--" && -n $dev ]]; then
    printf '%s\n' "$dev"
    return 0
  fi
  dev=$(nm_get connection.interface-name connection show "$PROFILE" 2>/dev/null | head -n 1) || true
  if [[ $dev != "--" && -n $dev ]]; then
    printf '%s\n' "$dev"
  fi
  return 0
}

ap_iface() {
  local dev
  dev=$(nm_get GENERAL.DEVICE connection show "$PROFILE" 2>/dev/null | head -n 1) || true
  if [[ $dev != "--" ]] && wifi_device_present "$dev" && { profile_active || ap_capable "$dev"; }; then
    printf '%s\n' "$dev"
    return
  fi
  dev=$(nm_get connection.interface-name connection show "$PROFILE" 2>/dev/null | head -n 1) || true
  if [[ $dev != "--" ]] && wifi_device_present "$dev" && ap_capable "$dev"; then
    printf '%s\n' "$dev"
    return
  fi
  while IFS= read -r dev; do
    if ap_capable "$dev"; then
      printf '%s\n' "$dev"
      return
    fi
  done < <(wifi_devices)
  first_wifi_device
}

profile_ssid() {
  nm_get 802-11-wireless.ssid connection show "$PROFILE"
}

profile_band() {
  band_from_nm "$(nm_get 802-11-wireless.band connection show "$PROFILE")"
}

# Whether joining devices are told to save data. NetworkManager's shared mode
# sends DHCP option 43 ANDROID_METERED from the profile's own
# connection.metered: yes always, no never, and unknown only while this
# machine's default route is metered when the hotspot starts. Android phones
# and NetworkManager clients then treat the hotspot as metered. dnsmasq reads
# it at start, so a change takes effect the next time the hotspot comes up.
save_data_for() {
  case $1 in
    auto) echo "unknown" ;;
    always) echo "yes" ;;
    never) echo "no" ;;
    *) return 1 ;;
  esac
}

# The settings the running hotspot actually started with, as NetworkManager
# applied them: the saved profile can change while it runs, and the change
# waits for the next start. Unprivileged, read over D-Bus; printed only when
# the device is running this hotspot's profile, empty otherwise.
applied_hotspot_connection() {
  local iface=$1 path applied
  [[ -n $iface ]] || return 0
  path=$(nm_get GENERAL.DBUS-PATH device show "$iface" | head -n 1)
  [[ $path == /org/freedesktop/NetworkManager/Devices/* ]] || return 0
  applied=$(busctl --system --json=short call org.freedesktop.NetworkManager "$path" \
    org.freedesktop.NetworkManager.Device GetAppliedConnection u 0 2>/dev/null) || return 0
  jq -ce --arg profile "$PROFILE" '.data[0] | select(.connection.id.data == $profile)' <<<"$applied" 2>/dev/null || true
}

# The save-data choice in an applied connection (NM_METERED: 1 yes, 2 no).
applied_save_data() {
  case $(jq -r '.connection.metered.data // 0' <<<"$1" 2>/dev/null) in
    1) echo "always" ;;
    2) echo "never" ;;
    *) echo "auto" ;;
  esac
}

# The security mode in an applied connection, mapped as profile_security
# maps the saved one (NM PMF: 1 disable).
applied_security() {
  local key_mgmt pmf
  key_mgmt=$(jq -r '."802-11-wireless-security"."key-mgmt".data // ""' <<<"$1" 2>/dev/null)
  pmf=$(jq -r '."802-11-wireless-security".pmf.data // 0' <<<"$1" 2>/dev/null)
  case $key_mgmt in
    sae) echo "wpa3" ;;
    wpa-psk) if [[ $pmf == "1" ]]; then echo "wpa2"; else echo "mixed"; fi ;;
    *) echo "" ;;
  esac
}

profile_save_data() {
  case $(nm_get connection.metered connection show "$PROFILE") in
    yes) echo "always" ;;
    no) echo "never" ;;
    *) echo "auto" ;;
  esac
}

# How joining devices authenticate. "mixed" is a wpa-psk profile with optional
# PMF, which NetworkManager turns into WPA2/WPA3 transition mode (it adds SAE)
# when the card supports it: WPA3 clients use SAE, older ones fall back to PSK.
# "wpa2" pins PSK by disabling PMF, which SAE cannot run without; "wpa3" is SAE
# only. Every mode pins RSN with CCMP. Left unpinned, wpa_supplicant's AP mode
# also offers TKIP and then uses TKIP as the group cipher, which the WPA3
# profile Android builds when it upgrades a saved network rejects, so those
# devices never even try to associate. An SAE-only AP does not start at all
# without the pin ("Could not generate WPA IE").
security_args_for() {
  local -a ciphers=(wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp)
  case $1 in
    wpa2) printf '%s\n' wifi-sec.key-mgmt wpa-psk wifi-sec.pmf disable "${ciphers[@]}" ;;
    mixed) printf '%s\n' wifi-sec.key-mgmt wpa-psk wifi-sec.pmf optional "${ciphers[@]}" ;;
    wpa3) printf '%s\n' wifi-sec.key-mgmt sae wifi-sec.pmf required "${ciphers[@]}" ;;
    *) return 1 ;;
  esac
}

# A missing profile reads as mixed, the default for a new hotspot.
profile_security() {
  case $(nm_get 802-11-wireless-security.key-mgmt connection show "$PROFILE") in
    sae) echo "wpa3" ;;
    wpa-psk)
      case $(nm_get 802-11-wireless-security.pmf connection show "$PROFILE") in
        1 | disable) echo "wpa2" ;;
        *) echo "mixed" ;;
      esac
      ;;
    *) echo "mixed" ;;
  esac
}

profile_secret() {
  nmcli --show-secrets --escape no --get-values 802-11-wireless-security.psk \
    connection show "$PROFILE" 2>/dev/null | head -n 1 || true
}

# Dedicated secret retrieval so periodic status polling never carries the PSK.
secret() {
  profile_configured || return 0
  profile_secret
}

# Strip ASCII control characters (including LF, CR, TAB) so an externally
# modified NM field can never forge extra key\tvalue lines in `status`.
sanitize_status_value() {
  printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177'
}

# 802.11 SSIDs are 1..32 UTF-8 octets with no ASCII control characters.
valid_hotspot_ssid() {
  local ssid=$1
  local LC_ALL=C
  (( ${#ssid} >= 1 && ${#ssid} <= 32 )) || return 1
  [[ $ssid != *[[:cntrl:]]* ]] || return 1
}

# WPA2/WPA3 ASCII passphrases are 8..63 printable ASCII octets (0x20..0x7E).
valid_hotspot_password() {
  local password=$1
  local LC_ALL=C
  (( ${#password} >= 8 && ${#password} <= 63 )) || return 1
  [[ $password =~ ^[[:print:]]+$ ]] || return 1
  [[ $password != *[[:cntrl:]]* ]] || return 1
}

# Quote a value for `nmcli connection edit` (`nmc_string_to_arg_array`), where
# double quotes group whitespace and `\` escapes `\` and `"`.
nmcli_editor_quote() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

write_profile_psk() {
  local password=$1 quoted
  quoted=$(nmcli_editor_quote "$password")
  printf 'set wifi-sec.psk %s\nsave\nquit\n' "$quoted" |
    nmcli connection edit "$PROFILE" >/dev/null 2>&1
}

# Upstream egress interface from routing table `main`'s default route (excluding
# the AP interface itself). Ignores blackhole/unreachable/prohibit defaults.
upstream_egress_iface() {
  local ap_dev=${1:-} dev
  dev=$(ip -4 route show table main default 2>/dev/null | awk '
    $1 == "default" {
      for (i = 2; i <= NF; i++) {
        if ($i == "dev" && i + 1 <= NF) {
          print $(i + 1)
          exit
        }
      }
    }
  ') || true
  [[ -n $dev && $dev != "$ap_dev" ]] || return 0
  firewall_iface_valid "$dev" || return 0
  printf '%s\n' "$dev"
}

main_has_default_route() {
  local ap_dev=${1:-}
  [[ -n $(upstream_egress_iface "$ap_dev") ]]
}

upstream_type() {
  local dev
  dev=$(ip route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }') || true
  [[ -n $dev ]] || { echo "none"; return; }
  if [[ -d /sys/class/net/$dev/wireless ]]; then echo "wifi"
  elif [[ -d /sys/class/net/$dev/bridge ]]; then echo "bridge"
  else echo "ethernet"; fi
}

# The IPv4 the kernel currently has for a station, from the neighbour table
# rather than dnsmasq's root-only lease file, so an unprivileged status poll can
# still name the client.
station_address() {
  local iface=$1 mac=$2 want=${2,,} entry
  [[ -n $mac ]] || return 0
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    if [[ ${entry,,} == *" $want" ]]; then
      printf '%s\n' "${entry%% *}"
      return 0
    fi
  done < <(ip -j neigh show dev "$iface" 2>/dev/null |
    jq -r '.[]? | select((.dst | type) == "string" and (.lladdr | type) == "string")
      | select(.dst | test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$")) | "\(.dst) \(.lladdr | ascii_downcase)"' 2>/dev/null)
}

# A name for that address from the system resolver, which covers plain DNS and
# mDNS when nss-mdns is installed. `getent hosts` prints the address first and
# the name second. Only a bare label is reported: whatever the network hands
# back is untrusted text that ends up on screen.
# The resolver can hang when DNS is slow or the hotspot has no upstream, so
# each lookup gets half a second, and a status run stops asking after two
# seconds in all (see station_list): a client without a name keeps its address.
HOTSPOT_NAME_LOOKUP_TIMEOUT=0.5
HOTSPOT_NAME_LOOKUP_BUDGET_MS=2000

station_hostname() {
  local address=$1 name
  [[ -n $address ]] || return 0
  name=$(timeout "$HOTSPOT_NAME_LOOKUP_TIMEOUT" getent hosts "$address" 2>/dev/null | awk 'NR == 1 { print $2 }') || return 0
  name=${name%%.*}
  [[ $name =~ ^[A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$ ]] || return 0
  printf '%s\n' "$name"
}

# A user-chosen name for a client. The alias is free text, so it never rides
# argv (which is world-readable in /proc): it arrives on stdin and only the MAC
# identifies the record.
alias_file() {
  printf '%s/omarchy/hotspot-aliases.tsv' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

normalize_client_mac() {
  local mac=${1,,}
  [[ $mac =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || return 1
  printf '%s' "$mac"
}

# A tab separates the fields and a newline ends the record, so neither may
# appear in an alias. Everything else printable is allowed: the point is a name
# the user can type.
valid_client_alias() {
  local alias=$1
  [[ -n $alias ]] && (( ${#alias} <= 64 )) || return 1
  [[ $alias != *[[:cntrl:]]* ]]
}

trim_client_alias() {
  local alias=$1
  alias=${alias#"${alias%%[![:space:]]*}"}
  alias=${alias%"${alias##*[![:space:]]}"}
  printf '%s' "$alias"
}

# Rewrite the store without $1, then append it when $2 is set. Records that do
# not validate are dropped instead of carried forward, so a hand-edited or
# truncated file cannot inject a field or a bogus MAC into the status output.
alias_store_rewrite() {
  local skip=${1:-} alias=${2:-} directory temporary existing_mac existing_alias
  directory=$(dirname "$(alias_file)")
  mkdir -p "$directory" || return 1
  temporary=$(umask 077; mktemp "$(alias_file).XXXXXX") || return 1
  if ! chmod 0600 "$temporary"; then
    rm -f "$temporary"
    return 1
  fi
  if [[ -e $(alias_file) ]]; then
    # A store that cannot be read is left as it is: rewriting it from nothing
    # would drop every other name and still report success.
    if [[ ! -f $(alias_file) || ! -r $(alias_file) ]]; then
      rm -f "$temporary"
      return 1
    fi
    while IFS=$'\t' read -r existing_mac existing_alias || [[ -n ${existing_mac:-} ]]; do
      existing_mac=${existing_mac,,}
      valid_client_alias "${existing_alias:-}" || continue
      normalize_client_mac "$existing_mac" >/dev/null || continue
      [[ -n $skip && $existing_mac == "$skip" ]] && continue
      printf '%s\t%s\n' "$existing_mac" "$existing_alias" >>"$temporary" || {
        rm -f "$temporary"
        return 1
      }
    done <"$(alias_file)" || {
      rm -f "$temporary"
      return 1
    }
  fi
  if [[ -n $alias ]]; then
    printf '%s\t%s\n' "$skip" "$alias" >>"$temporary" || {
      rm -f "$temporary"
      return 1
    }
  fi
  if ! mv -f "$temporary" "$(alias_file)"; then
    rm -f "$temporary"
    return 1
  fi
}

# The store is rewritten whole, so two writers (two panels, a panel and a
# terminal) take turns: each reads the file the last one left.
alias_store_lock() {
  local directory fd
  directory=$(dirname "$(alias_file)")
  mkdir -p "$directory" || fail "could not create the hotspot alias directory"
  exec {fd}>>"$(alias_file).lock" || fail "could not open the hotspot alias lock"
  flock -w 10 "$fd" || fail "another hotspot alias change is still running"
}

set_client_alias() {
  local mac alias
  mac=$(normalize_client_mac "${1:-}") || fail "invalid hotspot client MAC"
  IFS= read -r alias || true
  alias=$(trim_client_alias "$alias")
  valid_client_alias "$alias" || fail "hotspot alias must be 1-64 characters without control characters"
  alias_store_lock
  alias_store_rewrite "$mac" "$alias" || fail "could not save the hotspot alias"
}

remove_client_alias() {
  local mac
  mac=$(normalize_client_mac "${1:-}") || fail "invalid hotspot client MAC"
  [[ -e $(alias_file) ]] || return 0
  alias_store_lock
  alias_store_rewrite "$mac" "" || fail "could not remove the hotspot alias"
}

# The store as a JSON object keyed by lowercase MAC. A file that cannot be read
# or parsed yields no aliases rather than failing the whole status poll. The
# names reach jq on stdin, never as arguments: argv is readable by every user
# through /proc, while the store itself is mode 0600.
client_alias_records() {
  local mac alias records
  [[ -f $(alias_file) && -r $(alias_file) ]] || { printf '{}'; return 0; }
  records=$(
    while IFS=$'\t' read -r mac alias || [[ -n ${mac:-} ]]; do
      mac=${mac,,}
      valid_client_alias "${alias:-}" || continue
      normalize_client_mac "$mac" >/dev/null || continue
      printf '%s\t%s\n' "$mac" "$alias"
    done <"$(alias_file)" |
      jq -Rn 'reduce (inputs | split("\t")) as $f ({}; . + {($f[0]): ($f[1:] | join("\t"))})' 2>/dev/null
  ) || records="{}"
  printf '%s' "${records:-"{}"}"
}

station_list() {
  local iface=$1 mac signal address hostname lookup_deadline
  local dump block
  dump=$(iw dev "$iface" station dump 2>/dev/null) || return 0
  [[ -n $dump ]] || return 0
  block=$(printf '%s\n' "$dump" | awk '/^Station / { if (seen) print ""; seen=1 } { printf "%s ", $0 }')
  [[ -n $block ]] || return 0
  local line first=1
  lookup_deadline=$(( ${EPOCHREALTIME//[!0-9]/} / 1000 + HOTSPOT_NAME_LOOKUP_BUDGET_MS ))
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    mac=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "Station") { print $(i + 1); break } }' <<<"$line")
    signal=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "signal:") { gsub(/[^0-9-]/, "", $(i + 1)); print $(i + 1); break } }' <<<"$line")
    [[ -n $mac ]] || continue
    address=$(station_address "$iface" "$mac")
    hostname=""
    if (( ${EPOCHREALTIME//[!0-9]/} / 1000 < lookup_deadline )); then
      hostname=$(station_hostname "$address")
    fi
    [[ $first == "1" ]] || printf '\n'
    first=0
    printf '%s\t%s\t%s\t%s' "$mac" "${signal:-0}" "$address" "$hostname"
  done <<<"$block"
}

status() {
  local capable=0 active=0 configured=0 iface ssid band freq ip clients upstream
  local client_list client_count bands save_data="auto" security="mixed" aliases max_clients applied save_data_on_air="" security_on_air=""

  # Without NetworkManager there is no AP to offer, but the panel still
  # needs the status lines to say so.
  iface=$(ap_iface) || iface=""
  if [[ -n $iface ]] && ap_capable "$iface"; then capable=1; fi
  if profile_active; then active=1; fi
  if profile_configured; then configured=1; fi

  ssid=""
  band=""
  freq=""
  ip=""
  clients="[]"
  client_count=0
  upstream="none"
  bands=""
  aliases="{}"
  max_clients=""

  if ((capable)); then
    upstream=$(upstream_type)
    bands=$(ap_bands "$iface")
    # The profile is the single source of truth; non-secret fields ride along so
    # the panel can repopulate its editable fields after a restart. The PSK is
    # intentionally omitted here and fetched on demand via `secret`.
    ssid=$(profile_ssid)
    band=$(profile_band)
    if ((configured)); then
      save_data=$(profile_save_data)
      security=$(profile_security)
    fi
    if ((active)); then
      applied=$(applied_hotspot_connection "$iface")
      if [[ -n $applied ]]; then
        save_data_on_air=$(applied_save_data "$applied")
        security_on_air=$(applied_security "$applied")
      fi
    fi
    max_clients=$(profile_max_clients)

    if ((active)); then
      freq=$(ap_freq "$iface")
      ip=$(ip -j addr show dev "$iface" 2>/dev/null |
        jq -r '.[0].addr_info[]? | select(.family == "inet") | .local' 2>/dev/null | head -n 1 || true)
      client_list=$(station_list "$iface")
      if [[ -n $client_list ]]; then
        client_count=$(printf '%s\n' "$client_list" | grep -c . || true)
        aliases=$(client_alias_records)
        clients=$(printf '%s\n' "$client_list" |
          jq -R --slurpfile aliases <(printf '%s' "$aliases") '$aliases[0] as $aliases | split("\t") as $f | {
            mac: $f[0],
            signal: ($f[1] | tonumber? // 0),
            address: (($f[2] // "") | select(test("^[0-9.]+$")) // ""),
            hostname: (($f[3] // "") | select(test("^[A-Za-z0-9._-]+$")) // ""),
            alias: ($aliases[($f[0] | ascii_downcase)] // "")
          }' 2>/dev/null |
          jq -sc . 2>/dev/null || echo "[]")
      fi
    fi
  fi

  printf 'ap_capable\t%d\n' "$capable"
  printf 'ap_bands\t%s\n' "$(sanitize_status_value "$bands")"
  printf 'active\t%d\n' "$active"
  printf 'configured\t%d\n' "$configured"
  printf 'iface\t%s\n' "$(sanitize_status_value "$iface")"
  printf 'ssid\t%s\n' "$(sanitize_status_value "$ssid")"
  printf 'band\t%s\n' "$(sanitize_status_value "$band")"
  printf 'freq\t%s\n' "$(sanitize_status_value "$freq")"
  printf 'ip\t%s\n' "$(sanitize_status_value "$ip")"
  printf 'client_count\t%d\n' "$client_count"
  printf 'clients\t%s\n' "$(sanitize_status_value "$clients")"
  printf 'max_clients\t%s\n' "$(sanitize_status_value "$max_clients")"
  # A save the running AP has not picked up: the saved name and password
  # here are not what is on air until a retried save restarts it.
  if ((active)) && hotspot_pending; then
    printf 'pending\t1\n'
  else
    printf 'pending\t0\n'
  fi
  printf 'upstream\t%s\n' "$(sanitize_status_value "$upstream")"
  printf 'save_data\t%s\n' "$(sanitize_status_value "$save_data")"
  printf 'security\t%s\n' "$(sanitize_status_value "$security")"
  printf 'save_data_on_air\t%s\n' "$(sanitize_status_value "$save_data_on_air")"
  printf 'security_on_air\t%s\n' "$(sanitize_status_value "$security_on_air")"
}

nft_firewall_active() {
  LC_ALL=C nft list ruleset 2>/dev/null | LC_ALL=C awk '
    function firewall_family(f) { return f == "ip" || f == "ip6" || f == "inet" }
    $1 == "table" { family = $2; in_chain = 0; next }
    $1 == "chain" && firewall_family(family) {
      in_chain = 1
      for (i = 1; i < NF; i++) {
        if ($i == "type" && $(i + 1) == "filter" && $(i + 2) == "hook") active = 1
      }
      next
    }
    in_chain && $1 == "}" { in_chain = 0; next }
    in_chain && $1 == "type" && $2 == "filter" && $3 == "hook" { active = 1 }
    END { exit active ? 0 : 1 }
  '
}

firewall_backend() {
  if systemctl is-active ufw >/dev/null 2>&1; then
    echo ufw
  elif omarchy-cmd-present firewalld && systemctl is-active firewalld >/dev/null 2>&1; then
    echo firewalld
  elif omarchy-cmd-present nft &&
    { systemctl is-active nftables >/dev/null 2>&1 || nft_firewall_active; }; then
    echo nftables
  else
    echo none
  fi
}

profile_shared_address() {
  local address
  address=$(nm_get ipv4.addresses connection show "$PROFILE")
  [[ $address != "--" ]] || address=""
  printf '%s' "$address"
}

shared_subnet() {
  local address prefix network mask i octet
  local -a octets
  address=$(profile_shared_address)
  [[ -n $address ]] || address=$DEFAULT_SHARED_ADDRESS
  address=${address%%,*}
  address=${address%% *}
  [[ $address =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] ||
    fail "invalid shared IPv4 address '$address' in hotspot profile"
  prefix=${address##*/}
  address=${address%/*}
  IFS=. read -r -a octets <<<"$address"
  (( ${#octets[@]} == 4 )) || fail "invalid shared IPv4 address '$address' in hotspot profile"
  for i in "${!octets[@]}"; do
    octet=${octets[$i]}
    [[ -n $octet && $octet != *[!0-9]* ]] || fail "invalid shared IPv4 address '$address' in hotspot profile"
    (( 10#$octet <= 255 )) || fail "invalid shared IPv4 address '$address' in hotspot profile"
    octets[$i]=$((10#$octet))
  done
  network=$(((octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]))
  if (( prefix == 0 )); then
    mask=0
  else
    mask=$((0xffffffff << (32 - prefix)))
  fi
  network=$((network & mask))
  printf '%d.%d.%d.%d/%d\n' \
    $(((network >> 24) & 255)) $(((network >> 16) & 255)) \
    $(((network >> 8) & 255)) $((network & 255)) "$prefix"
}

# First three octets of the shared subnet, which every bounded DHCP range is
# built from. Only a /24 can hold a hand-written range, so anything else is
# refused rather than silently reinterpreting the user's subnet.
shared_base() {
  local address prefix base
  address=$(profile_shared_address)
  [[ -n $address ]] || address=$DEFAULT_SHARED_ADDRESS
  address=${address%%,*}
  address=${address%% *}
  prefix=${address##*/}
  address=${address%/*}
  [[ $prefix == "24" ]] || fail "hotspot subnet '$address/$prefix' is not a /24"
  [[ $address =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail "invalid hotspot address '$address'"
  base=${address%.*}
  [[ $base != "$address" && $base =~ ^([0-9]{1,3}\.){2}[0-9]{1,3}$ ]] ||
    fail "cannot derive a DHCP range from hotspot address '$address'"
  printf '%s' "$base"
}

# How many clients the profile currently admits, read back from the shared DHCP
# range: "10.42.0.2,10.42.0.6" hands out five leases. Empty when unlimited.
profile_max_clients() {
  local range start end start_host end_host
  range=$(nm_get ipv4.shared-dhcp-range connection show "$PROFILE")
  [[ $range == *,* ]] || return 0
  start=${range%,*}
  end=${range#*,}
  [[ ${start%.*} == "${end%.*}" ]] || return 0
  start_host=${start##*.}
  end_host=${end##*.}
  [[ $start_host =~ ^[0-9]{1,3}$ && $end_host =~ ^[0-9]{1,3}$ ]] || return 0
  (( 10#$end_host >= 10#$start_host )) || return 0
  printf '%d\n' $((10#$end_host - 10#$start_host + 1))
}

# The hotspot's own host number on the shared /24 (1 for 10.42.0.1/24).
shared_gateway_host() {
  local address
  address=$(profile_shared_address)
  [[ -n $address ]] || address=$DEFAULT_SHARED_ADDRESS
  address=${address%%,*}
  address=${address%% *}
  address=${address%/*}
  address=${address##*.}
  [[ $address =~ ^[0-9]{1,3}$ ]] && (( 10#$address <= 255 )) ||
    fail "invalid hotspot address in the profile"
  printf '%d\n' $((10#$address))
}

# A range handing out exactly N leases, none of them the hotspot's own
# address: they follow the gateway (.2 to .(N+1) for the usual .1), or sit
# below it when a kept address leaves no room above. A device past the Nth
# associates but never gets an address.
dhcp_range_for() {
  local clients=$1 base gateway first last
  [[ $clients =~ ^[0-9]{1,3}$ ]] || fail "participant limit must be a number"
  (( 10#$clients >= 1 && 10#$clients <= 253 )) || fail "participant limit must be 1-253"
  clients=$((10#$clients))
  base=$(shared_base) || return 1
  gateway=$(shared_gateway_host) || return 1
  if (( gateway + clients <= 254 )); then
    first=$((gateway + 1)) last=$((gateway + clients))
  elif (( gateway - clients >= 1 )); then
    first=$((gateway - clients)) last=$((gateway - 1))
  else
    fail "a $clients-device limit does not fit beside the hotspot address $base.$gateway"
  fi
  printf '%s.%d,%s.%d\n' "$base" "$first" "$base" "$last"
}

firewall_iface_valid() {
  local iface=$1
  [[ $iface =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$ ]]
}

firewall_scope_valid() {
  local iface=$1 subnet=$2 network prefix octet
  local -a octets
  firewall_iface_valid "$iface" || return 1
  [[ $subnet =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  network=${subnet%%/*}
  prefix=${subnet##*/}
  # Reject catch-all or host-only CIDRs such as 0.0.0.0/0 or /32.
  (( 10#$prefix >= 8 && 10#$prefix <= 30 )) || return 1
  IFS=. read -r -a octets <<<"$network"
  (( ${#octets[@]} == 4 )) || return 1
  for octet in "${octets[@]}"; do
    [[ -n $octet && $octet != *[!0-9]* ]] || return 1
    (( 10#$octet <= 255 )) || return 1
  done
  [[ $network != "0.0.0.0" ]] || return 1
}

# Authoritative hotspot scope resolved directly from NetworkManager so
# privileged verbs never trust caller-supplied interface names or CIDRs.
# Sets HOTSPOT_RESOLVED_IFACE and HOTSPOT_RESOLVED_SUBNET.
resolve_hotspot_profile_scope() {
  local mode method iface subnet
  HOTSPOT_RESOLVED_IFACE=""
  HOTSPOT_RESOLVED_SUBNET=""
  profile_configured || fail "hotspot profile '$PROFILE' is not configured"
  mode=$(nm_get 802-11-wireless.mode connection show "$PROFILE" | head -n 1)
  [[ $mode == "ap" ]] || fail "hotspot profile '$PROFILE' is not in AP mode (got '${mode:-none}')"
  method=$(nm_get ipv4.method connection show "$PROFILE" | head -n 1)
  [[ $method == "shared" ]] || fail "hotspot profile '$PROFILE' is not using shared IPv4 mode (got '${method:-none}')"
  iface=$(recorded_iface)
  if [[ -z $iface ]]; then
    iface=$(ap_iface)
  fi
  [[ -n $iface ]] || fail "no Wi-Fi interface configured for hotspot profile '$PROFILE'"
  firewall_iface_valid "$iface" || fail "invalid hotspot interface '$iface'"
  wifi_device_present "$iface" || fail "hotspot interface '$iface' is not a present Wi-Fi device"
  subnet=$(shared_subnet) || fail "invalid hotspot shared subnet"
  firewall_scope_valid "$iface" "$subnet" || fail "invalid hotspot firewall scope ($iface $subnet)"
  HOTSPOT_RESOLVED_IFACE=$iface
  HOTSPOT_RESOLVED_SUBNET=$subnet
}

firewall_tag_valid() {
  case "$1" in
    dhcp | dns-udp | dns-tcp | forward) return 0 ;;
    *) return 1 ;;
  esac
}

hotspot_state_dir_usable() {
  local message=$1 mode
  [[ -d $HOTSPOT_STATE_DIR && ! -L $HOTSPOT_STATE_DIR ]] || fail "$message"
  if (( EUID == 0 )); then
    [[ $(stat -c %u -- "$HOTSPOT_STATE_DIR") == "0" ]] || fail "$message"
    mode=$(stat -c %a -- "$HOTSPOT_STATE_DIR")
    (( (8#$mode & 022) == 0 )) || fail "$message"
  fi
}

hotspot_state_prepare() {
  local -a owner=()
  # A fresh system has no state directory yet; only an existing one (or a
  # symlink in its place) has to prove it is trustworthy before it is used.
  if [[ -e $HOTSPOT_STATE_DIR || -L $HOTSPOT_STATE_DIR ]]; then
    hotspot_state_dir_usable "invalid hotspot state directory"
  fi
  (( EUID == 0 )) && owner=(-o 0 -g 0)
  install -d "${owner[@]}" -m 0755 "$HOTSPOT_STATE_DIR" || fail "could not create hotspot state directory"
  chmod 0755 "$HOTSPOT_STATE_DIR" || fail "could not secure hotspot state directory"
  hotspot_state_dir_usable "invalid hotspot state directory"
  # Every root step leaves the machine-wide lock behind, so from the first
  # privileged start on, every user's actions serialize on it.
  if (( EUID == 0 )); then
    local lock="$HOTSPOT_STATE_DIR/$HOTSPOT_SHARED_LOCK_NAME"
    [[ -e $lock || -L $lock ]] || (set -C; umask 022; : >"$lock") 2>/dev/null || true
  fi
}

hotspot_state_file_usable() {
  local file=$1 message=$2 mode
  [[ -e $file || -L $file ]] || return 0
  [[ -f $file && ! -L $file && -r $file ]] || fail "$message"
  if (( EUID == 0 )); then
    [[ $(stat -c %u -- "$file") == "0" ]] || fail "$message"
  fi
  mode=$(stat -c %a -- "$file")
  (( (8#$mode & 022) == 0 )) || fail "$message"
}

firewall_state_records() {
  local iface="" subnet="" tag="" egress="" extra="" key
  local -A seen=()
  [[ -e $FIREWALL_STATE_FILE || -L $FIREWALL_STATE_FILE ]] || return 0
  hotspot_state_file_usable "$FIREWALL_STATE_FILE" "invalid hotspot firewall state file"
  while IFS=$'\t' read -r iface subnet tag egress extra || [[ -n ${iface}${subnet}${tag}${egress}${extra} ]]; do
    [[ -z $extra && -n $tag ]] || fail "invalid hotspot firewall state record"
    firewall_scope_valid "$iface" "$subnet" && firewall_tag_valid "$tag" ||
      fail "invalid hotspot firewall state record"
    if [[ -n $egress ]]; then
      [[ $tag == "forward" ]] && firewall_iface_valid "$egress" ||
        fail "invalid hotspot firewall state record"
    fi
    key="$iface"$'\t'"$subnet"$'\t'"$tag"$'\t'"$egress"
    [[ -z ${seen["$key"]:-} ]] || fail "invalid hotspot firewall state record"
    seen["$key"]=1
    if [[ -n $egress ]]; then
      printf '%s\t%s\t%s\t%s\n' "$iface" "$subnet" "$tag" "$egress"
    else
      printf '%s\t%s\t%s\n' "$iface" "$subnet" "$tag"
    fi
  done <"$FIREWALL_STATE_FILE"
}

firewall_state_text_has() {
  local state=$1 wanted_iface=$2 wanted_subnet=$3 wanted_tag=$4 wanted_egress=${5:-} iface subnet tag egress
  while IFS=$'\t' read -r iface subnet tag egress; do
    if [[ $iface == "$wanted_iface" && $subnet == "$wanted_subnet" && $tag == "$wanted_tag" && ${egress:-} == "$wanted_egress" ]]; then
      return 0
    fi
  done <<<"$state"
  return 1
}

firewall_state_rewrite() {
  local action=$1 iface=$2 subnet=$3 egress=$4
  shift 4
  local current tmp tag tag_egress next current_iface current_subnet current_tag current_egress line
  firewall_scope_valid "$iface" "$subnet" || return 1
  [[ -z $egress ]] || firewall_iface_valid "$egress" || return 1
  hotspot_state_prepare
  current=$(firewall_state_records) || return 1
  tmp=$(mktemp "$HOTSPOT_STATE_DIR/.firewall.state.XXXXXX") || return 1
  if [[ -n $current ]]; then
    printf '%s\n' "$current" >"$tmp" || { rm -f "$tmp"; return 1; }
  fi
  for tag in "$@"; do
    firewall_tag_valid "$tag" || { rm -f "$tmp"; return 1; }
    tag_egress=""
    [[ $tag == "forward" ]] && tag_egress=$egress
    if [[ -n $tag_egress ]]; then
      line="$iface"$'\t'"$subnet"$'\t'"$tag"$'\t'"$tag_egress"
    else
      line="$iface"$'\t'"$subnet"$'\t'"$tag"
    fi
    if [[ $action == "add" ]]; then
      if ! firewall_state_text_has "$current" "$iface" "$subnet" "$tag" "$tag_egress"; then
        printf '%s\n' "$line" >>"$tmp" || { rm -f "$tmp"; return 1; }
        if [[ -z $current ]]; then
          current="$line"
        else
          current+=$'\n'"$line"
        fi
      fi
    elif firewall_state_text_has "$current" "$iface" "$subnet" "$tag" "$tag_egress"; then
      next=""
      while IFS=$'\t' read -r current_iface current_subnet current_tag current_egress; do
        if [[ $current_iface != "$iface" || $current_subnet != "$subnet" || $current_tag != "$tag" || ${current_egress:-} != "$tag_egress" ]]; then
          if [[ -n ${current_egress:-} ]]; then
            next+="${current_iface}"$'\t'"${current_subnet}"$'\t'"${current_tag}"$'\t'"${current_egress}"$'\n'
          else
            next+="${current_iface}"$'\t'"${current_subnet}"$'\t'"${current_tag}"$'\n'
          fi
        fi
      done <<<"$current"
      : >"$tmp" || { rm -f "$tmp"; return 1; }
      [[ -z $next ]] || printf '%s' "$next" >"$tmp" || { rm -f "$tmp"; return 1; }
      current=${next%$'\n'}
    fi
  done
  if ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$FIREWALL_STATE_FILE"; then
    rm -f "$tmp"
    return 1
  fi
}

firewall_state_add_tags() {
  local iface=$1 subnet=$2 egress=""
  shift 2
  if [[ ${1:-} == --egress=* ]]; then
    egress=${1#--egress=}
    shift
  fi
  firewall_state_rewrite add "$iface" "$subnet" "$egress" "$@"
}

firewall_state_remove_tags() {
  local iface=$1 subnet=$2 egress=""
  shift 2
  if [[ ${1:-} == --egress=* ]]; then
    egress=${1#--egress=}
    shift
  fi
  firewall_state_rewrite remove "$iface" "$subnet" "$egress" "$@"
}

firewall_tag_comment() {
  case "$1" in
    dhcp | forward) printf '%s:%s\n' "$UFW_OWNER" "$1" ;;
    dns-udp | dns-tcp) printf '%s:dns\n' "$UFW_OWNER" ;;
    *) return 1 ;;
  esac
}

firewall_expected_rule() {
  local iface=$1 subnet=$2 tag=$3 egress=${4:-} comment
  comment=$(firewall_tag_comment "$tag") || return 1
  case "$tag" in
    dhcp) printf "ufw allow in on %s to any port 67 proto udp comment '%s'\n" "$iface" "$comment" ;;
    dns-udp) printf "ufw allow in on %s from %s to any port 53 proto udp comment '%s'\n" "$iface" "$subnet" "$comment" ;;
    dns-tcp) printf "ufw allow in on %s from %s to any port 53 proto tcp comment '%s'\n" "$iface" "$subnet" "$comment" ;;
    forward)
      if [[ -n $egress ]]; then
        printf "ufw route allow in on %s out on %s from %s comment '%s'\n" "$iface" "$egress" "$subnet" "$comment"
      else
        printf "ufw route allow in on %s from %s comment '%s'\n" "$iface" "$subnet" "$comment"
      fi
      ;;
  esac
}

firewall_rule_present() {
  local rules=$1 expected=$2 line
  while IFS= read -r line; do
    [[ $line != "$expected" ]] || return 0
  done <<<"$rules"
  return 1
}

firewall_tag_present() {
  local rules=$1 iface=$2 subnet=$3 tag=$4 egress=${5:-} expected
  expected=$(firewall_expected_rule "$iface" "$subnet" "$tag" "$egress") || return 1
  firewall_rule_present "$rules" "$expected"
}

# The same rule under any comment, or none. UFW treats a rule that differs
# only by comment as the same rule: adding ours would relabel the user's rule
# and a later delete would remove it.
firewall_tag_equivalent_present() {
  local rules=$1 iface=$2 subnet=$3 tag=$4 egress=${5:-} expected line
  expected=$(firewall_expected_rule "$iface" "$subnet" "$tag" "$egress") || return 1
  expected=${expected% comment *}
  while IFS= read -r line; do
    [[ ${line% comment *} != "$expected" ]] || return 0
  done <<<"$rules"
  return 1
}

firewall_rules_file() {
  [[ -f $UFW_RULES_FILE && ! -L $UFW_RULES_FILE && -r $UFW_RULES_FILE ]] || return 1
  cat -- "$UFW_RULES_FILE"
}

firewall_rules_file_tag_present() {
  # Only a rule under this hotspot's own owner comment counts: ownership of
  # a rule under any other comment would belong to its author.
  firewall_rules_file_match "$1" "$2" "$3" "$4" 1 "${5:-}"
}

# The same effect under any comment, or none: the user may have added an
# equivalent rule before the hotspot ever ran.
firewall_rules_file_tag_equivalent() {
  firewall_rules_file_match "$1" "$2" "$3" "$4" 0 "${5:-}"
}

hex_encode_ascii() {
  local s=$1 i hex=""
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    printf -v hex '%s%02x' "$hex" "'${s:i:1}"
  done
  printf '%s\n' "$hex"
}

firewall_rules_file_match() {
  local rules_text=$1 iface=$2 subnet=$3 tag=$4 owner_only=$5 egress=${6:-}
  local comment comment_hex="" protocol="" port="" chain="ufw-user-input" need_source=0
  comment=$(firewall_tag_comment "$tag") || return 1
  if (( owner_only == 1 )); then
    comment_hex=$(hex_encode_ascii "$comment")
  fi
  case "$tag" in
    dhcp) protocol=udp port=67 ;;
    dns-udp) protocol=udp port=53 need_source=1 ;;
    dns-tcp) protocol=tcp port=53 need_source=1 ;;
    forward) chain="ufw-user-forward" need_source=1 ;;
  esac
  # A rule only stands in for ours when it accepts everything ours would: the
  # same interface, source, optional egress (for forward), protocol and port,
  # an ACCEPT target, and no other match. A narrower rule (one port, a
  # mismatched output interface, one destination) or a non-ACCEPT target leaves
  # hotspot traffic unhandled. When egress is "*", any optional -o interface is
  # accepted (used for lost-state owner detection).
  # UFW writes user comments as hex-encoded `comment=<hex>` on the preceding
  # `### tuple ###` line (not as `-m comment --comment` on `-A`), so owner_only
  # matches either that tuple header or an inline `-m comment --comment`.
  LC_ALL=C awk -v iface="$iface" -v subnet="$subnet" -v comment="$comment" -v comment_hex="$comment_hex" -v owner_only="$owner_only" -v protocol="$protocol" -v port="$port" -v chain="$chain" -v need_source="$need_source" -v egress="$egress" '
    /^### tuple ### / {
      tuple_owner = (comment_hex != "" && tolower($0) ~ (" comment=" comment_hex "([[:space:]]|$)"))
      next
    }
    /^[[:space:]]*$/ || /^### / {
      tuple_owner = 0
      next
    }
    $1 == "-A" && $2 == chain {
      inline_owner = (index($0, comment) > 0)
      if (owner_only == 1 && !inline_owner && !tuple_owner) next
      line = $0
      gsub(/ -m comment --comment ('\''[^'\'']*'\''|"[^"]*"|[^ ]+)/, "", line)
      n = split(line, field, " ")
      scoped = 0
      matched_source = (need_source == 0)
      matched_protocol = (protocol == "")
      matched_port = (port == "")
      matched_egress = (egress == "" || egress == "*")
      accepted = 0
      extra = 0
      for (i = 3; i <= n; i += 2) {
        if (i == n) extra = 1
        else if (field[i] == "-i" && field[i + 1] == iface) scoped = 1
        else if (field[i] == "-o" && chain == "ufw-user-forward" && egress == "*") matched_egress = 1
        else if (field[i] == "-o" && chain == "ufw-user-forward" && egress != "" && field[i + 1] == egress) matched_egress = 1
        else if (field[i] == "-s" && need_source == 1 && field[i + 1] == subnet) matched_source = 1
        else if (field[i] == "-p" && protocol != "" && field[i + 1] == protocol) matched_protocol = 1
        else if (field[i] == "--dport" && port != "" && field[i + 1] == port) matched_port = 1
        else if (field[i] == "-j" && field[i + 1] == "ACCEPT") accepted = 1
        else extra = 1
      }
      if (scoped && matched_source && matched_protocol && matched_port && matched_egress && accepted && !extra) found = 1
    }
    END { exit found ? 0 : 1 }
  ' <<<"$rules_text"
}

firewall_rules_present() {
  local iface=$1 subnet=$2 egress=${3:-} rules tag tag_egress
  firewall_scope_valid "$iface" "$subnet" || return 1
  # Presence is read from the firewall's own rules, independently of
  # ownership: rules with an equivalent effect the user added (never
  # claimed by us) already make the configuration complete, so a start
  # without our ownership records must not keep asking for authorization.
  # A lost state file leaves nothing to reclaim here; firewall_remove
  # recovers rules by their owner comment when it runs.
  rules=$(firewall_rules_file) || return 1
  for tag in "${FIREWALL_TAGS[@]}"; do
    tag_egress=""
    [[ $tag == "forward" ]] && tag_egress=$egress
    firewall_rules_file_tag_equivalent "$rules" "$iface" "$subnet" "$tag" "$tag_egress" || return 1
  done
}

firewall_add_tag() {
  local iface=$1 subnet=$2 tag=$3 egress=${4:-}
  case "$tag" in
    dhcp)
      ufw allow in on "$iface" proto udp to any port 67 comment "$UFW_OWNER:dhcp" >/dev/null
      ;;
    dns-udp)
      ufw allow in on "$iface" from "$subnet" proto udp to any port 53 comment "$UFW_OWNER:dns" >/dev/null
      ;;
    dns-tcp)
      ufw allow in on "$iface" from "$subnet" proto tcp to any port 53 comment "$UFW_OWNER:dns" >/dev/null
      ;;
    forward)
      if [[ -n $egress ]]; then
        ufw route allow in on "$iface" out on "$egress" from "$subnet" comment "$UFW_OWNER:forward" >/dev/null
      else
        ufw route allow in on "$iface" from "$subnet" comment "$UFW_OWNER:forward" >/dev/null
      fi
      ;;
    *) return 1 ;;
  esac
}

firewall_delete_tag() {
  local iface=$1 subnet=$2 tag=$3 egress=${4:-}
  case "$tag" in
    dhcp)
      ufw delete allow in on "$iface" proto udp to any port 67 comment "$UFW_OWNER:dhcp" >/dev/null
      ;;
    dns-udp)
      ufw delete allow in on "$iface" from "$subnet" proto udp to any port 53 comment "$UFW_OWNER:dns" >/dev/null
      ;;
    dns-tcp)
      ufw delete allow in on "$iface" from "$subnet" proto tcp to any port 53 comment "$UFW_OWNER:dns" >/dev/null
      ;;
    forward)
      if [[ -n $egress ]]; then
        ufw route delete allow in on "$iface" out on "$egress" from "$subnet" comment "$UFW_OWNER:forward" >/dev/null
      else
        ufw route delete allow in on "$iface" from "$subnet" comment "$UFW_OWNER:forward" >/dev/null
      fi
      ;;
    *) return 1 ;;
  esac
}

firewall_remove_installed_tags() {
  local iface=$1 subnet=$2 egress=""
  shift 2
  if [[ ${1:-} == --egress=* ]]; then
    egress=${1#--egress=}
    shift
  fi
  local rules tag tag_egress failed=0
  require_privileged
  firewall_scope_valid "$iface" "$subnet" || return 1
  [[ -z $egress ]] || firewall_iface_valid "$egress" || return 1
  for tag in "$@"; do
    firewall_tag_valid "$tag" || return 1
  done
  rules=$(ufw show added 2>/dev/null) || return 1
  # Keep going past a failed rule so one bad delete doesn't strand the rest.
  for tag in "$@"; do
    tag_egress=""
    [[ $tag == "forward" ]] && tag_egress=$egress
    firewall_remove_record "$rules" "$iface" "$subnet" "$tag" "$tag_egress" || failed=1
  done
  (( failed == 0 ))
}

# shellcheck disable=SC2120
firewall_apply() {
  local iface subnet egress rules state tag tag_egress
  local -a installed=() owned=()
  require_privileged
  (($# == 0)) || fail "invalid internal firewall-apply arguments"
  resolve_hotspot_profile_scope
  iface=$HOTSPOT_RESOLVED_IFACE
  subnet=$HOTSPOT_RESOLVED_SUBNET
  egress=$(upstream_egress_iface "$iface")
  rules=$(ufw show added 2>/dev/null) || fail "could not read active UFW rules"
  state=$(firewall_state_records) || fail "could not read hotspot firewall state"

  for tag in "${FIREWALL_TAGS[@]}"; do
    tag_egress=""
    [[ $tag == "forward" ]] && tag_egress=$egress
    if firewall_tag_present "$rules" "$iface" "$subnet" "$tag" "$tag_egress"; then
      # Only a rule this hotspot recorded installing is its to remove later;
      # a matching rule that was already there stays the user's. A lost
      # ownership file is recovered by firewall_remove's owner-comment
      # fallback instead of retroactively claiming existing rules.
      ! firewall_state_text_has "$state" "$iface" "$subnet" "$tag" "$tag_egress" || owned+=("$tag")
      continue
    fi
    if firewall_tag_equivalent_present "$rules" "$iface" "$subnet" "$tag" "$tag_egress"; then
      continue
    fi
    if ! firewall_add_tag "$iface" "$subnet" "$tag" "$tag_egress"; then
      if ((${#installed[@]} > 0)) && ! firewall_remove_installed_tags "$iface" "$subnet" "--egress=$egress" "${installed[@]}"; then
        fail "could not install hotspot firewall rule $tag and rollback failed"
      fi
      fail "could not install hotspot firewall rule $tag"
    fi
    installed+=("$tag")
    owned+=("$tag")
  done

  if ! firewall_state_add_tags "$iface" "$subnet" "--egress=$egress" "${owned[@]}"; then
    if ((${#installed[@]} > 0)) && ! firewall_remove_installed_tags "$iface" "$subnet" "--egress=$egress" "${installed[@]}"; then
      fail "could not record hotspot firewall ownership and rollback failed"
    fi
    fail "could not record hotspot firewall ownership"
  fi

  ((${#installed[@]} == 0)) || printf '%s\n' "${installed[@]}"
}

firewall_rollback() {
  local iface subnet rules state tag failed=0 rec_iface rec_subnet rec_tag rec_egress matched
  require_privileged
  (($# > 0 && $# <= ${#FIREWALL_TAGS[@]})) || fail "invalid firewall rollback rules"
  for tag in "$@"; do
    firewall_tag_valid "$tag" || fail "invalid firewall rollback rule"
  done
  resolve_hotspot_profile_scope
  iface=$HOTSPOT_RESOLVED_IFACE
  subnet=$HOTSPOT_RESOLVED_SUBNET
  rules=$(ufw show added 2>/dev/null) || fail "could not read active UFW rules"
  state=$(firewall_state_records) || fail "could not read hotspot firewall state"
  for tag in "$@"; do
    matched=0
    if [[ -n $state ]]; then
      while IFS=$'\t' read -r rec_iface rec_subnet rec_tag rec_egress; do
        if [[ $rec_iface == "$iface" && $rec_subnet == "$subnet" && $rec_tag == "$tag" ]]; then
          matched=1
          firewall_remove_record "$rules" "$iface" "$subnet" "$tag" "${rec_egress:-}" || failed=1
        fi
      done <<<"$state"
    fi
    if (( matched == 0 )); then
      firewall_remove_record "$rules" "$iface" "$subnet" "$tag" "" || failed=1
    fi
  done
  (( failed == 0 )) || fail "could not roll back hotspot firewall rules"
}

firewall_remove_record() {
  local rules=$1 iface=$2 subnet=$3 tag=$4 egress=${5:-}
  if firewall_tag_present "$rules" "$iface" "$subnet" "$tag" "$egress"; then
    firewall_delete_tag "$iface" "$subnet" "$tag" "$egress" || return 1
  fi
  firewall_state_remove_tags "$iface" "$subnet" "--egress=$egress" "$tag"
}

# Removes only the rules recorded as installed by this hotspot; with no
# records, recovers rules carrying this hotspot's owner comment scoped to the
# NetworkManager profile's interface and subnet (including egress-scoped
# forward rules).
firewall_remove() {
  local rules="" state="" iface subnet tag egress="" record line found_egress
  local -a records=() failed=()
  require_privileged
  state=$(firewall_state_records) || fail "could not read hotspot firewall state"
  if [[ -z $state ]]; then
    # The ownership records did not survive, but the owner comment still
    # marks what the hotspot installed. Scope the cleanup to the interface
    # the NetworkManager profile recorded, so a hotspot built for one
    # interface cannot touch another's rules; rules under a different
    # comment (or none) stay the user's.
    iface=$(recorded_iface)
    [[ -n $iface ]] || return 0
    subnet=$(shared_subnet)
    rules=$(ufw show added 2>/dev/null) || fail "could not read active UFW rules"
    for tag in "${FIREWALL_TAGS[@]}"; do
      if [[ -n $state ]]; then
        state+=$'\n'
      fi
      state+="$iface"$'\t'"$subnet"$'\t'"$tag"
    done
    # Also recover any egress-scoped owner-commented forward rules for this
    # interface and subnet.
    while IFS= read -r line; do
      if [[ $line =~ ^ufw\ route\ allow\ in\ on\ ([^ ]+)\ out\ on\ ([^ ]+)\ from\ ([^ ]+)\ comment\ \'omarchy-hotspot:forward\'$ ]]; then
        if [[ ${BASH_REMATCH[1]} == "$iface" && ${BASH_REMATCH[3]} == "$subnet" ]]; then
          found_egress=${BASH_REMATCH[2]}
          if firewall_iface_valid "$found_egress"; then
            state+=$'\n'"$iface"$'\t'"$subnet"$'\tforward\t'"$found_egress"
          fi
        fi
      fi
    done <<<"$rules"
  else
    rules=$(ufw show added 2>/dev/null) || fail "could not read active UFW rules"
  fi
  mapfile -t records <<<"$state"
  # Keep going past a failed rule so one bad delete doesn't strand the rest.
  for record in "${records[@]}"; do
    IFS=$'\t' read -r iface subnet tag egress <<<"$record"
    firewall_remove_record "$rules" "$iface" "$subnet" "$tag" "${egress:-}" || failed+=("$tag")
  done
  ((${#failed[@]} == 0)) || fail "could not remove hotspot firewall rule ${failed[*]}"
}

firewall_warn_unsupported() {
  local backend=$1 iface=$2
  echo "hotspot: $backend is active but unsupported; configure DHCP (UDP/67), DNS (TCP/UDP/53), and forwarding for $iface manually" >&2
}

privileged_function() {
  case "$1" in
    firewall-apply) printf 'firewall_apply\n' ;;
    firewall-rollback) printf 'firewall_rollback\n' ;;
    forwarding-enable) printf 'forwarding_enable\n' ;;
    forwarding-restore) printf 'forwarding_restore\n' ;;
    routing-apply) printf 'routing_apply\n' ;;
    routing-rollback) printf 'routing_rollback\n' ;;
    host-prepare) printf 'host_prepare\n' ;;
    release) printf 'hotspot_release\n' ;;
    dispatcher-down) printf 'dispatcher_down\n' ;;
    lock-init) printf 'lock_init\n' ;;
    *) return 1 ;;
  esac
}

# Root's one job here: leave the shared lock in the state directory.
lock_init() {
  require_privileged
  hotspot_state_prepare
}

privileged_run() {
  local action=$1 function helper
  shift
  function=$(privileged_function "$action") || return 2
  if (( EUID == 0 )); then
    # A subshell, so a helper's fail() ends that step rather than the caller,
    # just as it would in the separate sudo/pkexec process.
    ("$function" "$@")
  else
    helper=$(resolve_priv_helper)
    if has_terminal; then
      sudo "$helper" "$action" "$@"
    else
      pkexec "$helper" "$action" "$@"
    fi
  fi
}

firewall_ensure() {
  local backend iface subnet egress output tag duplicate
  FIREWALL_ADDED_TAGS=()
  backend=$(firewall_backend)
  iface=$(ap_iface)
  [[ -n $iface ]] || fail "no Wi-Fi interface to scope firewall setup"
  case $backend in
    ufw)
      subnet=$(shared_subnet)
      egress=$(upstream_egress_iface "$iface")
      firewall_rules_present "$iface" "$subnet" "$egress" && return
      output=$(privileged_run firewall-apply) || fail "could not apply hotspot firewall rules"
      while IFS= read -r tag; do
        [[ -n $tag ]] || continue
        if ! firewall_tag_valid "$tag"; then
          firewall_rollback_if_needed || fail "invalid firewall helper response; rollback also failed"
          fail "invalid firewall helper response"
        fi
        duplicate=0
        local existing
        for existing in "${FIREWALL_ADDED_TAGS[@]}"; do
          [[ $existing != "$tag" ]] || duplicate=1
        done
        if (( duplicate != 0 )); then
          firewall_rollback_if_needed || fail "duplicate firewall helper response; rollback also failed"
          fail "duplicate firewall helper response"
        fi
        FIREWALL_ADDED_TAGS+=("$tag")
      done <<<"$output"
      ;;
    firewalld | nftables)
      fail "$backend is active but unsupported; configure DHCP (UDP/67), DNS (TCP/UDP/53), and forwarding for $iface before retrying"
      ;;
    none) ;;
    *) fail "unrecognized firewall backend '$backend'" ;;
  esac
}

firewall_rollback_if_needed() {
  ((${#FIREWALL_ADDED_TAGS[@]} > 0)) || return 0
  privileged_run firewall-rollback "${FIREWALL_ADDED_TAGS[@]}"
}

ipv4_forwarding_enabled() {
  [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null) == "1" ]]
}

# Lists overlay/VPN tunnel interfaces currently present so forwarding_enable can
# snapshot those that already existed while net.ipv4.ip_forward was 0.
forwarding_tunnel_links() {
  local link
  while IFS= read -r link; do
    case $link in
      wg* | tun* | tap* | tailscale* | zt*)
        firewall_iface_valid "$link" && printf '%s\n' "$link"
        ;;
    esac
  done < <(ip -o link show 2>/dev/null | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }' || true)
}

# Validates and parses forwarding.state into FORWARDING_PRIOR_VALUE and
# FORWARDING_IGNORED_IFACES. Accepts both legacy `enabled` and structured
# `prior=0` (+ optional `ignored_ifaces=...`) formats.
forwarding_state_read() {
  local line key val item first=1
  FORWARDING_PRIOR_VALUE="0"
  FORWARDING_IGNORED_IFACES=""
  [[ -e $FORWARDING_STATE_FILE || -L $FORWARDING_STATE_FILE ]] || return 1
  hotspot_state_file_usable "$FORWARDING_STATE_FILE" "invalid hotspot forwarding state file"
  while IFS= read -r line; do
    if (( first )); then
      first=0
      if [[ $line == "enabled" ]]; then
        FORWARDING_PRIOR_VALUE="0"
        continue
      elif [[ $line == "prior=0" ]]; then
        FORWARDING_PRIOR_VALUE="0"
        continue
      else
        fail "invalid hotspot forwarding state"
      fi
    fi
    key=${line%%=*}
    val=${line#*=}
    if [[ $key == "ignored_ifaces" ]]; then
      if [[ -n $val ]]; then
        local IFS=,
        for item in $val; do
          firewall_iface_valid "$item" || fail "invalid hotspot forwarding state"
        done
      fi
      FORWARDING_IGNORED_IFACES=$val
    else
      fail "invalid hotspot forwarding state"
    fi
  done <"$FORWARDING_STATE_FILE"
  (( first == 0 )) || fail "invalid hotspot forwarding state"
}

forwarding_state_owned() {
  forwarding_state_read
}

forwarding_state_write() {
  local prior=${1:-0} ignored=${2:-} tmp
  [[ $prior == "0" ]] || return 1
  hotspot_state_prepare
  tmp=$(mktemp "$HOTSPOT_STATE_DIR/.forwarding.state.XXXXXX") || return 1
  {
    printf 'prior=%s\n' "$prior"
    [[ -z $ignored ]] || printf 'ignored_ifaces=%s\n' "$ignored"
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  if ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$FORWARDING_STATE_FILE"; then
    rm -f "$tmp"
    return 1
  fi
}

forwarding_state_clear() {
  rm -f "$FORWARDING_STATE_FILE"
}

# shellcheck disable=SC2120
forwarding_enable() {
  local current preexisting=""
  require_privileged
  (($# == 0)) || fail "invalid internal forwarding-enable arguments"
  resolve_hotspot_profile_scope
  current=$(sysctl -n net.ipv4.ip_forward 2>/dev/null) || fail "could not read IPv4 forwarding state"
  [[ $current == "0" || $current == "1" ]] || fail "invalid IPv4 forwarding state '$current'"
  if [[ $current == "1" ]]; then
    return
  fi
  # Snapshot VPN/tunnel links that already existed with ip_forward=0 so normal
  # client tunnels (e.g. tailscale0, wg0 client) do not keep ip_forward=1 stuck
  # on after the hotspot stops.
  preexisting=$(forwarding_tunnel_links | paste -sd, - || true)
  sysctl -q -w net.ipv4.ip_forward=1 >/dev/null || fail "could not enable IPv4 forwarding"
  ipv4_forwarding_enabled || fail "IPv4 forwarding did not become enabled"
  if ! forwarding_state_write "$current" "$preexisting"; then
    sysctl -q -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true
    fail "could not record hotspot forwarding ownership"
  fi
}

SYSCTL_CONFIG_FILES=(/etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf)

# Another router that may have come up after the hotspot claimed forwarding:
# a sysctl config asking for forwarding at boot (which Tailscale exit nodes and
# subnet routers require), a second NetworkManager shared connection, a
# container/VM bridge, or a newly-created VPN/overlay router interface (wg*,
# tun*, tap*, zt*) that was NOT already present when ip_forward was 0. Normal
# tailscale* client interfaces do not need IPv4 forwarding and therefore do not
# keep ip_forward=1 stuck on when no sysctl router config is present.
forwarding_other_user() {
  local ignored=${1:-} name method link file
  for file in "${SYSCTL_CONFIG_FILES[@]}"; do
    [[ -r $file ]] || continue
    if grep -Eq '^[[:space:]]*net[./]ipv4[./]ip_forward[[:space:]]*=[[:space:]]*1[[:space:]]*$' "$file"; then
      printf 'the sysctl setting in %s\n' "$file"
      return 0
    fi
  done
  while IFS= read -r name; do
    [[ -n $name && $name != "$PROFILE" ]] || continue
    for method in ipv4.method ipv6.method; do
      [[ $(nm_get "$method" connection show "$name" | head -n 1) != "shared" ]] || {
        printf 'NetworkManager connection %s\n' "$name"
        return 0
      }
    done
  done < <(LC_ALL=C nmcli -e no -g NAME connection show --active 2>/dev/null || true)
  while IFS= read -r link; do
    case $link in
      docker* | br-* | virbr* | podman* | cni* | lxcbr* | incusbr* | lxdbr*)
        printf 'interface %s\n' "$link"
        return 0
        ;;
      wg* | tun* | tap* | zt*)
        case ",$ignored," in
          *",$link,"*) continue ;;
        esac
        printf 'interface %s\n' "$link"
        return 0
        ;;
    esac
  done < <(ip -o link show 2>/dev/null | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }' || true)
  return 1
}

# shellcheck disable=SC2120
forwarding_restore() {
  local current other
  require_privileged
  (($# == 0)) || fail "invalid internal forwarding-restore arguments"
  forwarding_state_read || return 0
  current=$(sysctl -n net.ipv4.ip_forward 2>/dev/null) || fail "could not read IPv4 forwarding state"
  [[ $current == "0" || $current == "1" ]] || fail "invalid IPv4 forwarding state '$current'"
  if [[ $current == "1" ]] && other=$(forwarding_other_user "$FORWARDING_IGNORED_IFACES"); then
    echo "hotspot: leaving IPv4 forwarding on; still routing for $other" >&2
  elif [[ $current == "1" ]]; then
    sysctl -q -w "net.ipv4.ip_forward=$FORWARDING_PRIOR_VALUE" >/dev/null || fail "could not restore IPv4 forwarding"
    ipv4_forwarding_enabled && fail "IPv4 forwarding did not become disabled"
  fi
  forwarding_state_clear || fail "could not clear hotspot forwarding ownership"
}

forwarding_ensure() {
  ipv4_forwarding_enabled && return 0
  privileged_run forwarding-enable || return 1
  ipv4_forwarding_enabled
}

forwarding_restore_if_owned() {
  [[ -e $FORWARDING_STATE_FILE || -L $FORWARDING_STATE_FILE ]] || return 0
  privileged_run forwarding-restore
}

# Full-tunnel VPN clients (Cloudflare WARP, Tailscale exit nodes, WireGuard)
# install IPv4 policy rules ahead of `main` (priority < 32766) that pull
# forwarded AP client packets into the tunnel, where consumer clients drop
# them. Adding `iif <iface> lookup main priority 1 protocol 207` keeps only
# forwarded packets arriving on the AP interface on the main routing table;
# the host's own traffic keeps using the VPN, priority 0 (`local`) still
# handles DHCP/DNS to the host itself, and `protocol 207` tags ownership so
# lost state files can still be recovered without touching user rules.
routing_rule_present() {
  local iface=$1 rules
  firewall_iface_valid "$iface" || return 1
  rules=$(ip -4 rule show 2>/dev/null) || return 1
  awk -v iface="$iface" -v prio="$ROUTING_PRIORITY" '
    {
      p = $1
      sub(/:$/, "", p)
      if (p + 0 != prio + 0) next
      has_iif = 0; has_main = 0
      for (i = 2; i <= NF; i++) {
        if ($i == "iif" && $(i + 1) == iface) has_iif = 1
        if ($i == "lookup" && $(i + 1) == "main") has_main = 1
      }
      if (has_iif && has_main) { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }
  ' <<<"$rules"
}

# Matches ONLY a priority-1 bypass rule carrying omarchy-hotspot's protocol tag.
routing_owner_rule_present() {
  local iface=$1 rules
  firewall_iface_valid "$iface" || return 1
  rules=$(ip -4 rule show 2>/dev/null) || return 1
  awk -v iface="$iface" -v prio="$ROUTING_PRIORITY" -v proto="$ROUTING_PROTO" '
    {
      p = $1
      sub(/:$/, "", p)
      if (p + 0 != prio + 0) next
      has_iif = 0; has_main = 0; has_proto = 0
      for (i = 2; i <= NF; i++) {
        if ($i == "iif" && $(i + 1) == iface) has_iif = 1
        if ($i == "lookup" && $(i + 1) == "main") has_main = 1
        if (($i == "proto" || $i == "protocol") && $(i + 1) == proto) has_proto = 1
      }
      if (has_iif && has_main && has_proto) { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }
  ' <<<"$rules"
}

# True when a non-default IPv4 policy rule (such as a full-tunnel VPN) sits
# ahead of `main` (priority 32766). On a plain host without policy routing,
# no bypass rule is needed and no extra privilege is requested.
routing_policy_active() {
  local rules
  rules=$(ip -4 rule show 2>/dev/null) || return 1
  awk -v prio="$ROUTING_PRIORITY" '
    {
      p = $1
      sub(/:$/, "", p)
      if (p !~ /^[0-9]+$/) next
      n = p + 0
      if (n == 0 || n >= 32766) next
      if (n == prio + 0 && index($0, "lookup main") > 0) next
      found = 1
      exit
    }
    END { exit(found ? 0 : 1) }
  ' <<<"$rules"
}

routing_state_iface() {
  local iface
  [[ -e $ROUTING_STATE_FILE || -L $ROUTING_STATE_FILE ]] || return 1
  hotspot_state_file_usable "$ROUTING_STATE_FILE" "invalid hotspot routing state file"
  iface=$(<"$ROUTING_STATE_FILE")
  [[ -n $iface ]] || return 1
  firewall_iface_valid "$iface" || fail "invalid hotspot routing state"
  printf '%s\n' "$iface"
}

routing_state_write() {
  local iface=$1 tmp
  hotspot_state_prepare
  tmp=$(mktemp "$HOTSPOT_STATE_DIR/.routing.state.XXXXXX") || return 1
  if ! printf '%s\n' "$iface" >"$tmp" || ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$ROUTING_STATE_FILE"; then
    rm -f "$tmp"
    return 1
  fi
}

routing_state_clear() {
  rm -f "$ROUTING_STATE_FILE"
}

# shellcheck disable=SC2120
routing_apply() {
  local iface
  require_privileged
  (($# == 0)) || fail "invalid internal routing-apply arguments"
  resolve_hotspot_profile_scope
  iface=$HOTSPOT_RESOLVED_IFACE
  if routing_rule_present "$iface"; then
    return 0
  fi
  if ! main_has_default_route "$iface"; then
    fail "routing table 'main' has no usable default route; cannot install VPN bypass for $iface"
  fi
  ip -4 rule add iif "$iface" lookup main priority "$ROUTING_PRIORITY" protocol "$ROUTING_PROTO" >/dev/null ||
    fail "could not add hotspot VPN bypass route rule for $iface"
  if ! routing_state_write "$iface"; then
    ip -4 rule del iif "$iface" lookup main priority "$ROUTING_PRIORITY" protocol "$ROUTING_PROTO" >/dev/null 2>&1 || true
    fail "could not record hotspot routing ownership"
  fi
  printf '%s\n' "$iface"
}

routing_remove() {
  local iface
  require_privileged
  if iface=$(routing_state_iface); then
    if routing_owner_rule_present "$iface"; then
      ip -4 rule del iif "$iface" lookup main priority "$ROUTING_PRIORITY" protocol "$ROUTING_PROTO" >/dev/null ||
        fail "could not remove hotspot VPN bypass route rule for $iface"
    elif routing_rule_present "$iface"; then
      ip -4 rule del iif "$iface" lookup main priority "$ROUTING_PRIORITY" >/dev/null ||
        fail "could not remove hotspot VPN bypass route rule for $iface"
    fi
    routing_state_clear || fail "could not clear hotspot routing ownership"
    return 0
  fi
  # Safe ownership-verified fallback when routing.state is missing: only delete
  # a priority-1 rule on the profile's interface that carries our protocol tag,
  # leaving any pre-existing user priority-1 rule completely untouched.
  iface=$(recorded_iface)
  [[ -n $iface ]] || return 0
  if routing_owner_rule_present "$iface"; then
    ip -4 rule del iif "$iface" lookup main priority "$ROUTING_PRIORITY" protocol "$ROUTING_PROTO" >/dev/null ||
      fail "could not remove hotspot VPN bypass route rule for $iface"
  fi
}

# shellcheck disable=SC2120
routing_rollback() {
  local recorded iface
  require_privileged
  (($# == 0)) || fail "invalid internal routing-rollback arguments"
  recorded=$(routing_state_iface) || return 0
  iface=$(recorded_iface)
  [[ -z $iface || $recorded == "$iface" ]] || return 0
  routing_remove
}

routing_ensure() {
  local iface output
  HOTSPOT_ROUTING_ADDED_IFACE=""
  iface=$(ap_iface)
  [[ -n $iface ]] || return 0
  routing_policy_active || return 0
  routing_rule_present "$iface" && return 0
  if ! main_has_default_route "$iface"; then
    echo "hotspot: VPN policy routing is active, but routing table 'main' has no usable default route; VPN bypass not installed" >&2
    return 0
  fi
  output=$(privileged_run routing-apply) || fail "could not add hotspot VPN bypass route rule"
  [[ -z $output || $output == "$iface" ]] || fail "invalid routing helper response"
  HOTSPOT_ROUTING_ADDED_IFACE=$output
}

routing_rollback_if_needed() {
  [[ -n $HOTSPOT_ROUTING_ADDED_IFACE ]] || return 0
  privileged_run routing-rollback
}

# Combines firewall, IPv4 forwarding, and VPN-bypass routing setup into one
# privileged step so starting the hotspot from the GUI only asks for polkit
# once. Resolves interface, subnet, egress, and VPN bypass necessity directly
# from NetworkManager and kernel state (never from caller arguments), and rolls
# back any earlier step on error or signal via an EXIT trap.
# shellcheck disable=SC2120
host_prepare() {
  local backend iface subnet egress fw_output="" tag route_output=""
  local -a added_fw=()
  local added_fwd=0 added_route=0 committed=0
  require_privileged
  (($# == 0)) || fail "invalid internal host-prepare arguments"
  resolve_hotspot_profile_scope
  iface=$HOTSPOT_RESOLVED_IFACE
  subnet=$HOTSPOT_RESOLVED_SUBNET
  egress=$(upstream_egress_iface "$iface")
  backend=$(firewall_backend)

  _host_prepare_cleanup() {
    (( committed == 0 )) || return 0
    if (( added_route )); then
      routing_remove >/dev/null 2>&1 || true
    fi
    if (( added_fwd )); then
      forwarding_restore >/dev/null 2>&1 || true
    fi
    if ((${#added_fw[@]} > 0)); then
      firewall_remove_installed_tags "$iface" "$subnet" "--egress=$egress" "${added_fw[@]}" >/dev/null 2>&1 || true
    fi
  }
  trap '_host_prepare_cleanup' EXIT

  case $backend in
    ufw)
      if ! firewall_rules_present "$iface" "$subnet" "$egress"; then
        fw_output=$(firewall_apply) || exit 1
        while IFS= read -r tag; do
          [[ -n $tag ]] || continue
          added_fw+=("$tag")
          printf 'fw:%s\n' "$tag"
        done <<<"$fw_output"
      fi
      ;;
    firewalld | nftables)
      fail "$backend is active but unsupported; configure DHCP (UDP/67), DNS (TCP/UDP/53), and forwarding for $iface before retrying"
      ;;
    none) ;;
    *) fail "unrecognized firewall backend '$backend'" ;;
  esac

  if ! ipv4_forwarding_enabled; then
    forwarding_enable || fail "could not enable IPv4 forwarding for hotspot"
    added_fwd=1
    printf 'fwd:1\n'
  fi

  if routing_policy_active && ! routing_rule_present "$iface"; then
    if main_has_default_route "$iface"; then
      route_output=$(routing_apply) || fail "could not add hotspot VPN bypass route rule"
      if [[ -n $route_output ]]; then
        added_route=1
        printf 'route:%s\n' "$route_output"
      fi
    else
      echo "hotspot: VPN policy routing is active, but routing table 'main' has no usable default route; VPN bypass not installed" >&2
    fi
  fi

  committed=1
  trap - EXIT
}

host_prepare_ensure() {
  local backend iface subnet egress want_fw=0 want_fwd=0 want_route=0 output line tag duplicate existing
  FIREWALL_ADDED_TAGS=()
  HOTSPOT_ROUTING_ADDED_IFACE=""

  backend=$(firewall_backend)
  iface=$(ap_iface)
  [[ -n $iface ]] || fail "no Wi-Fi interface to scope firewall setup"
  subnet=$(shared_subnet)
  egress=$(upstream_egress_iface "$iface")

  case $backend in
    ufw)
      if ! firewall_rules_present "$iface" "$subnet" "$egress"; then
        want_fw=1
      fi
      ;;
    firewalld | nftables)
      fail "$backend is active but unsupported; configure DHCP (UDP/67), DNS (TCP/UDP/53), and forwarding for $iface before retrying"
      ;;
    none) ;;
    *) fail "unrecognized firewall backend '$backend'" ;;
  esac

  if ! ipv4_forwarding_enabled; then
    want_fwd=1
  fi

  if routing_policy_active && ! routing_rule_present "$iface"; then
    if main_has_default_route "$iface"; then
      want_route=1
    else
      echo "hotspot: VPN policy routing is active, but routing table 'main' has no usable default route; VPN bypass not installed" >&2
    fi
  fi

  if (( want_fw == 0 && want_fwd == 0 && want_route == 0 )); then
    return 0
  fi

  output=$(privileged_run host-prepare) ||
    fail "could not prepare host networking for hotspot"

  while IFS= read -r line; do
    [[ -n $line ]] || continue
    case $line in
      fw:*)
        tag=${line#fw:}
        if ! firewall_tag_valid "$tag"; then
          rollback_start "invalid firewall helper response" 0
        fi
        duplicate=0
        for existing in "${FIREWALL_ADDED_TAGS[@]}"; do
          [[ $existing != "$tag" ]] || duplicate=1
        done
        if (( duplicate != 0 )); then
          rollback_start "duplicate firewall helper response" 0
        fi
        FIREWALL_ADDED_TAGS+=("$tag")
        ;;
      fwd:1) ;;
      route:*)
        HOTSPOT_ROUTING_ADDED_IFACE=${line#route:}
        ;;
      *)
        rollback_start "invalid host-prepare helper response" 0
        ;;
    esac
  done <<<"$output"

  if (( want_fwd )) && ! ipv4_forwarding_enabled; then
    rollback_start "could not enable IPv4 forwarding for hotspot" 0
  fi
}

rollback_start() {
  local message=$1 deactivate=$2 status=0
  if (( deactivate )) && profile_active; then
    nmcli connection down "$PROFILE" >/dev/null 2>&1 || status=1
  fi
  routing_rollback_if_needed || status=1
  firewall_rollback_if_needed || status=1
  forwarding_restore_if_owned || status=1
  (( status == 0 )) || fail "$message; rollback also failed"
  fail "$message"
}

# A freshly-generated hotspot passphrase: unambiguously typable (no O/0, I/l,
# 1) and drawn from /dev/urandom, since a WPA2 pre-shared key is the hotspot's
# only gate and Math.random() would be predictable.
generate_password() {
  local pw
  pw=$(LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 10 || true)
  (( ${#pw} == 10 )) || fail "could not generate hotspot password"
  printf '%s\n' "$pw"
}

# Splits start/apply arguments into positional operands (SSID, band, and any
# later operands) and the --save-data (auto|always|never) and --security
# (wpa2|mixed|wpa3) options, so an option can never be read as an operand and
# later operands keep their slots. Sets HOTSPOT_OPERANDS (array),
# HOTSPOT_SAVE_DATA and HOTSPOT_SECURITY.
parse_hotspot_args() {
  HOTSPOT_OPERANDS=()
  HOTSPOT_SAVE_DATA=""
  HOTSPOT_SECURITY=""
  while (($#)); do
    case $1 in
      --security=*)
        HOTSPOT_SECURITY=${1#--security=}
        shift
        ;;
      --security)
        (($# >= 2)) || fail "--security needs a value (wpa2, mixed or wpa3)"
        HOTSPOT_SECURITY=$2
        shift 2
        ;;
      --save-data=*)
        HOTSPOT_SAVE_DATA=${1#--save-data=}
        shift
        ;;
      --save-data)
        (($# >= 2)) || fail "--save-data needs a value (auto, always or never)"
        HOTSPOT_SAVE_DATA=$2
        shift 2
        ;;
      --)
        shift
        HOTSPOT_OPERANDS+=("$@")
        break
        ;;
      -*)
        fail "unknown option: $1"
        ;;
      *)
        HOTSPOT_OPERANDS+=("$1")
        shift
        ;;
    esac
  done
}

# Password arrives on stdin (never argv). band is optional, default 2.4;
# --save-data (auto|always|never) and --security (wpa2|mixed|wpa3) are optional
# and keep the saved choice.
# save_profile() writes the profile; start() then brings the AP up.
start() {
  local ssid band save_data security nm_up_error="" started=0
  local -a apply_args
  parse_hotspot_args "$@"
  ssid=${HOTSPOT_OPERANDS[0]:-}
  band=${HOTSPOT_OPERANDS[1]:-2.4}
  save_data=$HOTSPOT_SAVE_DATA
  security=$HOTSPOT_SECURITY
  hotspot_lock --shared

  # save_profile parses its arguments again, so the operands go after `--`: a name
  # starting with a dash stays a name the second time too.
  apply_args=()
  if [[ -n $save_data ]]; then
    apply_args+=("--save-data=$save_data")
  fi
  if [[ -n $security ]]; then
    apply_args+=("--security=$security")
  fi
  apply_args+=(-- "${HOTSPOT_OPERANDS[@]}")
  save_profile "${apply_args[@]}"

  _start_signal_cleanup() {
    trap - INT TERM
    (( started == 0 )) || exit 130
    if profile_active; then
      nmcli connection down "$PROFILE" >/dev/null 2>&1 || true
    fi
    routing_rollback_if_needed >/dev/null 2>&1 || true
    firewall_rollback_if_needed >/dev/null 2>&1 || true
    forwarding_restore_if_owned >/dev/null 2>&1 || true
    exit 130
  }
  trap '_start_signal_cleanup' INT TERM

  host_prepare_ensure
  # Keep NetworkManager's own error text: a failed activation may have
  # nothing to do with the band (busy radio, failed shared connection), and
  # the reason tells the user what to fix.
  if ! nm_up_error=$(nmcli connection up "$PROFILE" 2>&1 >/dev/null); then
    trap - INT TERM
    rollback_start "could not start hotspot (does this adapter allow AP mode on band '$band'?): $nm_up_error" 1
  fi
  # The AP now runs the saved settings.
  hotspot_pending_clear
  if ! ipv4_forwarding_enabled; then
    trap - INT TERM
    rollback_start "IPv4 forwarding is not enabled after hotspot activation" 1
  fi
  started=1
  trap - INT TERM
}

# Serialize everything that changes the profile, firewall rules or forwarding
# state, so a menu, terminal and panel action cannot interleave and roll each
# other back. Privileged helper re-execs run inside a held lock and never take
# it themselves; teardown and setup take it in their root instance, after
# require_root, so the unprivileged process never holds it across the exec.
# Two locks, always taken in this order so two actions can never wait on each
# other. The invoking user's lock, in their runtime directory, serializes
# every action that user starts (panel, menu, terminal, and the root instance
# of their teardown or setup). The shared lock, a root-owned file in the
# root-owned state directory, serializes actions across users: root creates
# it, and everyone else opens it read-only, which is enough for flock. A
# start (or a toggle, which may start) creates it in one privileged step
# before locking when it does not exist yet, so every start holds it from its
# first step and no two first starts run their root steps side by side. A
# stop that locked before the shared lock existed takes it once it appears.
hotspot_user_lock_path() {
  local uid
  if (( EUID != 0 )); then
    printf '%s\n' "${XDG_RUNTIME_DIR:-/run/user/$EUID}/omarchy-hotspot.lock"
    return
  fi
  uid=${PKEXEC_UID:-${SUDO_UID:-}}
  if [[ $uid =~ ^[1-9][0-9]*$ && -d /run/user/$uid ]]; then
    printf '%s\n' "/run/user/$uid/omarchy-hotspot.lock"
  fi
}

hotspot_shared_lock_path() {
  printf '%s\n' "$HOTSPOT_STATE_DIR/$HOTSPOT_SHARED_LOCK_NAME"
}

# The locks this action takes, in order, one per line.
hotspot_lock_paths() {
  local shared
  if [[ -n $HOTSPOT_LOCK_FILE ]]; then
    printf '%s\n' "$HOTSPOT_LOCK_FILE"
    return
  fi
  hotspot_user_lock_path
  shared=$(hotspot_shared_lock_path)
  if (( EUID == 0 )) || [[ -e $shared || -L $shared ]]; then
    printf '%s\n' "$shared"
  fi
}

hotspot_take_lock() {
  local lock=$1 fd
  if [[ $lock == "$(hotspot_shared_lock_path)" && -z $HOTSPOT_LOCK_FILE ]]; then
    (( EUID != 0 )) || hotspot_state_prepare
    hotspot_state_dir_usable "invalid hotspot state directory"
  fi
  # noclobber creates with O_EXCL, which never follows a symlink planted in
  # place of the lock; an existing lock is then only opened read-only.
  [[ -e $lock || -L $lock ]] || (set -C; umask 022; : >"$lock") 2>/dev/null || true
  [[ -f $lock && ! -L $lock ]] || fail "unsafe hotspot lock: $lock"
  if [[ $lock == "$(hotspot_shared_lock_path)" && -z $HOTSPOT_LOCK_FILE ]]; then
    [[ $(stat -c %u -- "$lock") == "0" ]] || fail "unsafe hotspot lock: $lock"
  fi
  exec {fd}<"$lock" || fail "could not open the hotspot lock"
  flock -w "$HOTSPOT_LOCK_WAIT" "$fd" || fail "another hotspot action is still running"
}

# Have root leave the shared lock behind when it does not exist yet. Root
# creates it while taking it, and the test override needs no shared lock.
hotspot_shared_lock_ensure() {
  local shared
  [[ -z $HOTSPOT_LOCK_FILE ]] && (( EUID != 0 )) || return 0
  shared=$(hotspot_shared_lock_path)
  [[ -e $shared || -L $shared ]] && return 0
  privileged_run lock-init || fail "could not create the shared hotspot lock"
}

# --shared: this action changes host state, so it must hold the shared lock
# from its first step even on a machine that has never run a root step.
hotspot_lock() {
  local lock shared
  (( HOTSPOT_LOCK_HELD == 0 )) || return 0
  [[ ${1:-} != --shared ]] || hotspot_shared_lock_ensure
  shared=$(hotspot_shared_lock_path)
  while IFS= read -r lock; do
    [[ -n $lock ]] || continue
    hotspot_take_lock "$lock"
    [[ $lock != "$shared" ]] || HOTSPOT_SHARED_LOCK_HELD=1
  done < <(hotspot_lock_paths)
  HOTSPOT_LOCK_HELD=1
}

# Take the shared lock after the fact when another action created it since
# this one locked. Succeeds only when it was taken now.
hotspot_take_late_shared_lock() {
  local shared
  (( HOTSPOT_LOCK_HELD == 1 && HOTSPOT_SHARED_LOCK_HELD == 0 )) || return 1
  [[ -z $HOTSPOT_LOCK_FILE ]] || return 1
  shared=$(hotspot_shared_lock_path)
  [[ -e $shared || -L $shared ]] || return 1
  hotspot_take_lock "$shared"
  HOTSPOT_SHARED_LOCK_HELD=1
}

ap_down() {
  if profile_active; then
    nmcli connection down "$PROFILE" >/dev/null 2>&1 || return 1
  fi
}

hotspot_host_state_owned() {
  local iface
  [[ -e $FORWARDING_STATE_FILE || -L $FORWARDING_STATE_FILE || -s $FIREWALL_STATE_FILE || -e $ROUTING_STATE_FILE || -L $ROUTING_STATE_FILE ]] && return 0
  firewall_owner_rules_present && return 0
  iface=$(recorded_iface)
  [[ -n $iface ]] && routing_owner_rule_present "$iface"
}

# Rules under the hotspot's owner comment for the profile's interface, read
# from UFW's world-readable rules file. They outlive lost ownership records,
# and firewall_remove recovers them by that comment, so stop() must still
# hand them to it rather than skip the privileged step.
firewall_owner_rules_present() {
  local rules iface subnet tag tag_egress
  rules=$(firewall_rules_file) || return 1
  iface=$(recorded_iface)
  [[ -n $iface ]] || return 1
  subnet=$(shared_subnet) || return 1
  firewall_scope_valid "$iface" "$subnet" || return 1
  for tag in "${FIREWALL_TAGS[@]}"; do
    tag_egress=""
    [[ $tag == "forward" ]] && tag_egress="*"
    firewall_rules_file_tag_present "$rules" "$iface" "$subnet" "$tag" "$tag_egress" && return 0
  done
  return 1
}

# Undo what start() turned on for the hotspot: VPN bypass route rule, global
# IPv4 forwarding, and the hotspot's UFW rules, each only where state records
# the hotspot as the owner.
hotspot_release() {
  require_privileged
  # Each step in a subshell, like teardown: a failed step cannot skip the
  # rest, and every failure is reported together at the end.
  local -a failed=()
  (routing_remove) || failed+=("VPN bypass route removal")
  (forwarding_restore) || failed+=("IPv4 forwarding restore")
  # UFW keeps its rules while disabled and brings them back when re-enabled,
  # so the hotspot's own rules go whether or not UFW is running right now.
  (firewall_remove) || failed+=("firewall rule removal")
  ((${#failed[@]} == 0)) || fail "could not release hotspot host state: ${failed[*]}"
}

# Invoked by the NetworkManager dispatcher on pre-down / down of
# omarchy-hotspot. Uses a non-blocking shared lock so an active `stop`,
# `apply`, `start`, or `teardown` owns its own lifecycle without deadlocking
# against synchronous NM pre-down hooks; external deactivations (`nmcli
# connection down`, radio off, crash, plugin removal) release host state
# immediately.
# shellcheck disable=SC2120
dispatcher_down() {
  local shared fd
  require_privileged
  (($# == 0)) || fail "invalid internal dispatcher-down arguments"
  hotspot_state_prepare
  shared=$(hotspot_shared_lock_path)
  if [[ -f $shared && ! -L $shared ]]; then
    exec {fd}<"$shared" || return 0
    if ! flock -n "$fd"; then
      exec {fd}<&-
      return 0
    fi
  fi
  if hotspot_host_state_owned; then
    hotspot_release
  fi
  if [[ -n ${fd:-} ]]; then
    exec {fd}<&-
  fi
}

# Install the root-owned privileged helper, NetworkManager dispatcher hook,
# and polkit policy/rule targeting ONLY the installed helper path.
install_helper() {
  require_root_bootstrap install-helper
  (($# == 0)) || fail "install-helper takes no arguments"
  local helper_dir dispatcher_dir policy_dir rule_dir tmp
  helper_dir=$(dirname "$PRIV_HELPER_PATH")
  dispatcher_dir=$(dirname "$NM_DISPATCHER_PATH")
  policy_dir=$(dirname "$POLKIT_POLICY_PATH")
  rule_dir=$(dirname "$POLKIT_RULE_PATH")

  install -d -o 0 -g 0 -m 0755 "$helper_dir" "$dispatcher_dir" "$policy_dir" "$rule_dir" ||
    fail "could not create helper installation directories"

  install -o 0 -g 0 -m 0755 "$(self_path)" "$PRIV_HELPER_PATH" ||
    fail "could not install privileged helper at $PRIV_HELPER_PATH"

  tmp=$(umask 022; mktemp "$dispatcher_dir/.90-omarchy-hotspot.XXXXXX") ||
    fail "could not stage NetworkManager dispatcher"
  cat >"$tmp" <<EOF
#!/bin/bash
# Installed by omarchy-hotspot install-helper.
# Cleans up hotspot firewall, forwarding, and VPN bypass state when the AP goes down.
set -euo pipefail
action="\${2:-}"
[[ \${CONNECTION_ID:-} == "$PROFILE" ]] || exit 0
case "\$action" in
  pre-down | down)
    [[ -x "$PRIV_HELPER_PATH" && ! -L "$PRIV_HELPER_PATH" ]] || exit 0
    exec "$PRIV_HELPER_PATH" dispatcher-down
    ;;
esac
EOF
  if ! chown 0:0 "$tmp" || ! chmod 0755 "$tmp" || ! mv -f "$tmp" "$NM_DISPATCHER_PATH"; then
    rm -f "$tmp"
    fail "could not install NetworkManager dispatcher at $NM_DISPATCHER_PATH"
  fi

  tmp=$(umask 022; mktemp "$policy_dir/.io.omarchy.hotspot.policy.XXXXXX") ||
    fail "could not stage polkit policy"
  cat >"$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE policyconfig PUBLIC
 "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/PolicyKit/1/policyconfig.dtd">
<policyconfig>
  <vendor>Omarchy</vendor>
  <vendor_url>https://github.com/ujo4eva/omarchy-hotspot</vendor_url>
  <action id="io.omarchy.hotspot.manage">
    <description>Manage Wi-Fi hotspot networking</description>
    <message>Authentication is required to configure Wi-Fi hotspot firewall, forwarding, and VPN bypass rules</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>auth_admin_keep</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">$PRIV_HELPER_PATH</annotate>
  </action>
</policyconfig>
EOF
  if ! chown 0:0 "$tmp" || ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$POLKIT_POLICY_PATH"; then
    rm -f "$tmp"
    fail "could not install polkit policy at $POLKIT_POLICY_PATH"
  fi

  tmp=$(umask 022; mktemp "$rule_dir/.90-omarchy-hotspot.rules.XXXXXX") ||
    fail "could not stage polkit rule"
  cat >"$tmp" <<EOF
// Installed by omarchy-hotspot install-helper.
// Targets only the root-owned hotspot helper binary.
polkit.addRule(function(action, subject) {
  if (action.id === "io.omarchy.hotspot.manage" &&
      action.lookup("program") === "$PRIV_HELPER_PATH" &&
      subject.local && subject.active &&
      (subject.isInGroup("wheel") || subject.isInGroup("sudo"))) {
    return polkit.Result.AUTH_ADMIN_KEEP;
  }
});
EOF
  if ! chown 0:0 "$tmp" || ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$POLKIT_RULE_PATH"; then
    rm -f "$tmp"
    fail "could not install polkit rule at $POLKIT_RULE_PATH"
  fi

  hotspot_state_prepare
  echo "hotspot: installed privileged helper at $PRIV_HELPER_PATH"
  echo "hotspot: installed NetworkManager dispatcher at $NM_DISPATCHER_PATH"
  echo "hotspot: installed polkit policy at $POLKIT_POLICY_PATH"
  echo "hotspot: installed polkit rule at $POLKIT_RULE_PATH"
}

# Remove the root-owned privileged helper, NetworkManager dispatcher, and
# polkit files installed by `install-helper`.
uninstall_helper() {
  require_root_bootstrap uninstall-helper
  (($# == 0)) || fail "uninstall-helper takes no arguments"
  rm -f -- "$PRIV_HELPER_PATH" "$NM_DISPATCHER_PATH" "$POLKIT_POLICY_PATH" "$POLKIT_RULE_PATH" ||
    fail "could not remove installed hotspot helper files"
  echo "hotspot: removed privileged helper, NetworkManager dispatcher, and polkit files"
}

# Turning the hotspot off releases what it turned on, in one privileged step.
# Leaving forwarding on would keep the host routing for every interface long
# after the AP is gone; the next start() turns both back on.
stop() {
  hotspot_lock
  ap_down || return 1
  # Down, the AP runs nothing; the next start uses the saved settings.
  hotspot_pending_clear
  # A first start elsewhere may have created the shared lock after this stop
  # took its locks. Wait for that start under the shared lock, then take down
  # whatever it brought up before releasing the host state it owns.
  if hotspot_take_late_shared_lock; then
    ap_down || return 1
  fi
  hotspot_host_state_owned || return 0
  privileged_run release
}

# Flip the current state. When nothing has been configured yet, hand over to
# the network panel instead of inventing credentials.
toggle() {
  # Nothing configured: only the panel opens, which changes no host state,
  # so it needs neither a lock nor the root step that creates one.
  if ! profile_active && ! profile_configured; then
    omarchy-shell shell summon omarchy.network 2>/dev/null || true
    return 0
  fi
  hotspot_lock --shared
  if profile_active; then
    stop
  elif profile_configured; then
    local ssid band password
    ssid=$(profile_ssid)
    band=$(profile_band)
    password=$(profile_secret)
    [[ -n $ssid ]] || fail "no hotspot SSID configured"
    [[ -n $password ]] || fail "no saved hotspot password"
    printf '%s\n' "$password" | start -- "$ssid" "$band"
  else
    omarchy-shell shell summon omarchy.network 2>/dev/null || true
  fi
}

qr() {
  local ssid password iface security payload ascii line row column
  iface=$(ap_iface)
  ssid=$(profile_ssid)
  password=$(profile_secret)
  [[ -n $ssid ]] || fail "no hotspot configured"
  [[ -n $password ]] || fail "no hotspot password"

  escape() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//;/\\;}
    value=${value//,/\\,}
    value=${value//:/\\:}
    value=${value//\"/\\\"}
    printf '%s' "$value"
  }

  if [[ $(profile_security) == "wpa3" ]]; then
    security=SAE
  else
    security=WPA
  fi
  payload="WIFI:T:$security;S:$(escape "$ssid");P:$(escape "$password");;"

  printf 'meta\t%s\t%s\t%s\n' "$(sanitize_status_value "$iface")" "$security" "$(sanitize_status_value "$ssid")"
  command -v qrencode >/dev/null 2>&1 || fail "qrencode is missing (install with: sudo pacman -S qrencode)"
  ascii=$(printf '%s' "$payload" | qrencode --type ASCII --margin 4 --output -)
  while IFS= read -r line; do
    row=""
    for ((column = 0; column < ${#line}; column += 2)); do
      [[ ${line:column:2} == *#* ]] && row+="1" || row+="0"
    done
    printf '%s\n' "$row"
  done <<<"$ascii"
}

# Persist credentials to the NetworkManager profile without starting the AP.
# Password arrives on stdin (never argv). Edits survive shell restarts even
# when the user never turns the hotspot on. Idempotent: it creates the profile
# on first use, then updates it. start() saves through here and brings the AP
# up itself.
save_profile() {
  local ssid band save_data security password device nm_band nm_channel metered=""
  local limit_given=0 limit=""
  local -a security_args
  parse_hotspot_args "$@"
  ssid=${HOTSPOT_OPERANDS[0]:-}
  band=${HOTSPOT_OPERANDS[1]:-2.4}
  save_data=$HOTSPOT_SAVE_DATA
  security=$HOTSPOT_SECURITY

  # The participant limit rides the third operand slot: "<ssid> <band> <limit>".
  # parse_hotspot_args keeps options (--save-data=…) out of the operand array,
  # so a save-data choice can never be read as a limit.
  if ((${#HOTSPOT_OPERANDS[@]} >= 3)); then
    limit_given=1
    limit=${HOTSPOT_OPERANDS[2]}
  fi
  hotspot_lock

  device=$(ap_iface)
  [[ -n $device ]] || fail "no Wi-Fi device found"
  require_phy_iface "$device"
  ap_capable "$device" || fail "no Wi-Fi adapter supports AP mode"
  band_supported "$device" "$band" || fail "band '$band' is not available on this adapter"

  IFS= read -r password || true
  [[ -n $ssid ]] || fail "SSID required"
  valid_hotspot_ssid "$ssid" || fail "SSID must be 1-32 UTF-8 bytes without control characters"
  valid_hotspot_password "$password" ||
    fail "password must be 8-63 printable ASCII characters"
  # A limit that cannot be applied fails before the profile changes at all,
  # so a rejected limit never leaves new credentials behind.
  if (( limit_given )); then
    case "$limit" in
      "" | unlimited) ;;
      *) dhcp_range_for "$limit" >/dev/null || return 1 ;;
    esac
  fi
  nm_band=$(nm_band_for "$band") || fail "unknown band '$band' (use 2.4, 5 or 6)"
  if [[ -n $save_data ]]; then
    metered=$(save_data_for "$save_data") || fail "unknown save-data choice '$save_data' (use auto, always or never)"
  fi
  # Unlike save-data, a missing choice still rewrites the saved mode, so every
  # start re-pins the ciphers on a profile an older version left unpinned.
  [[ -n $security ]] || security=$(profile_security)
  mapfile -t security_args < <(security_args_for "$security")
  ((${#security_args[@]})) || fail "unknown security '$security' (use wpa2, mixed or wpa3)"
  nm_channel=$(nm_channel_for "$band")

  if profile_configured; then
    # SSID/band ride argv (not secret); the passphrase goes through the
    # scriptable editor (properly quoted) so it never shows up in /proc. Band,
    # channel and width change together: NM rejects a band whose saved channel
    # or width belongs to another band (2.4 GHz with channel 149 or 80 MHz), so
    # the width returns to auto, and an empty channel lets NM pick. Pin
    # ipv6.method disabled so IPv6 never bypasses IPv4 firewall/VPN scoping.
    nmcli connection modify "$PROFILE" ssid "$ssid" 802-11-wireless.band "$nm_band" \
      802-11-wireless.channel "$nm_channel" 802-11-wireless.channel-width auto \
      ipv6.method disabled connection.interface-name "$device" >/dev/null 2>&1 ||
      fail "could not apply hotspot settings"
    if [[ -z $(profile_shared_address) ]]; then
      nmcli connection modify "$PROFILE" ipv4.method shared ipv4.addresses "$DEFAULT_SHARED_ADDRESS" >/dev/null 2>&1 ||
        fail "could not configure hotspot shared subnet"
    fi
    write_profile_psk "$password" ||
      fail "could not apply hotspot password"
  else
    nmcli connection add type wifi ifname "$device" con-name "$PROFILE" ssid "$ssid" \
      mode ap 802-11-wireless.band "$nm_band" 802-11-wireless.channel "$nm_channel" wifi-sec.key-mgmt wpa-psk \
      ipv4.method shared ipv4.addresses "$DEFAULT_SHARED_ADDRESS" ipv6.method disabled autoconnect no >/dev/null ||
      fail "could not create hotspot profile"
    write_profile_psk "$password" ||
      fail "could not set hotspot password"
  fi

  # Like save-data, NetworkManager reads key management when the AP comes up,
  # so a change reaches a running hotspot on its next start.
  nmcli connection modify "$PROFILE" "${security_args[@]}" >/dev/null 2>&1 ||
    fail "could not apply the hotspot's security"

  if [[ -n $metered ]]; then
    nmcli connection modify "$PROFILE" connection.metered "$metered" >/dev/null 2>&1 ||
      fail "could not apply the hotspot's save-data choice"
  fi

  apply_participant_limit "$limit_given" "$limit"
}

# The limit is a shared DHCP range, so NetworkManager and dnsmasq own it: a
# device past the last lease associates but never gets an address. Without the
# argument the profile keeps whatever it already has, which is what starting the
# hotspot must do; an explicit "unlimited" or empty value clears it. A changed
# range only reaches a running dnsmasq on a restart, which apply() gives a live
# AP after every save.
apply_participant_limit() {
  local given=$1 requested=$2 old_range new_range="" base

  (( given == 1 )) || return 0
  old_range=$(nm_get ipv4.shared-dhcp-range connection show "$PROFILE")
  [[ $old_range != "--" ]] || old_range=""

  case "$requested" in
    "" | unlimited) new_range="" ;;
    # Checked here too, not left to errexit: an empty range means unlimited,
    # so a failed calculation read as one would clear the saved limit.
    *) new_range=$(dhcp_range_for "$requested") || return 1 ;;
  esac

  if [[ -z $new_range ]]; then
    [[ -n $old_range ]] || return 0
  elif [[ $new_range == "$old_range" ]]; then
    return 0
  fi

  if [[ -n $new_range ]]; then
    if [[ -z $(profile_shared_address) ]]; then
      base=$(shared_base)
      nmcli connection modify "$PROFILE" ipv4.addresses "$base.1/24" >/dev/null 2>&1 ||
        fail "could not set the hotspot subnet for the participant limit"
    fi
    nmcli connection modify "$PROFILE" ipv4.shared-dhcp-range "$new_range" >/dev/null 2>&1 ||
      fail "could not apply the participant limit"
  else
    nmcli connection modify "$PROFILE" ipv4.shared-dhcp-range "" >/dev/null 2>&1 ||
      fail "could not clear the participant limit"
  fi
}

# What the running AP is built from: anything here only reaches the radio,
# dnsmasq or the firewall on a reactivation. Kept in memory only, since it
# includes the passphrase.
profile_live_settings() {
  local field
  profile_ssid
  profile_band
  for field in 802-11-wireless.channel connection.interface-name ipv4.addresses ipv4.shared-dhcp-range; do
    nm_get "$field" connection show "$PROFILE"
  done
  profile_secret
}

hotspot_pending_set() {
  [[ -n $HOTSPOT_PENDING_FILE && ! -L $HOTSPOT_PENDING_FILE ]] || return 0
  { : >"$HOTSPOT_PENDING_FILE"; } 2>/dev/null || true
}

hotspot_pending_clear() {
  [[ -n $HOTSPOT_PENDING_FILE ]] || return 0
  rm -f "$HOTSPOT_PENDING_FILE"
}

hotspot_pending() {
  [[ -n $HOTSPOT_PENDING_FILE && -e $HOTSPOT_PENDING_FILE ]]
}

# Save the settings, and put them on air when the AP is already up and they
# changed what it runs on. NetworkManager keeps an active connection on the
# settings it started with, while status and the QR card read the saved
# profile, so without a reactivation the panel would show a name, band and
# join code the radio is not using. Clients drop and rejoin, which they must
# do anyway for a new name or password; a save that changes none of these
# (a preference that waits for the next start) leaves them connected. The
# firewall is brought in line first, as start does, so a new subnet is
# allowed before clients get leases on it.
# The profile is written before the firewall step, which can stop at a
# cancelled password prompt. A pending mark, set before the write and cleared
# only once the AP runs the saved settings (or is down), lets a retry of the
# same save finish the restart instead of finding nothing changed. The mark
# is the only record of that: NetworkManager's applied connection can be read
# back, but it never includes the passphrase, so a password-only change
# cannot be told from the running settings.
apply() {
  local nm_up_error="" before="" after="" pending=0 save_status=0
  hotspot_lock
  hotspot_pending && pending=1
  if profile_active; then
    before=$(profile_live_settings)
    hotspot_pending_set
  fi
  # A subshell, so a save that fail()s comes back here: one rejected before
  # it wrote anything (a short password, an unsupported band) leaves the AP
  # on its saved settings, and must not leave a restart pending for the next
  # save to trip over. It runs as a plain command with errexit back on
  # inside, never left of || or in an if: bash ignores errexit there,
  # subshells included, so a failing step would no longer stop the save
  # before the writes after it.
  set +e
  (set -e; save_profile "$@")
  save_status=$?
  set -e
  if (( save_status != 0 )); then
    if (( pending == 0 )) && [[ $(profile_live_settings) == "$before" ]]; then
      hotspot_pending_clear
    fi
    exit "$save_status"
  fi
  if ! profile_active; then
    hotspot_pending_clear
    return 0
  fi
  after=$(profile_live_settings)
  if [[ $after == "$before" ]] && (( pending == 0 )); then
    hotspot_pending_clear
    return 0
  fi
  host_prepare_ensure
  if ! nm_up_error=$(nmcli connection up "$PROFILE" 2>&1 >/dev/null); then
    # The AP is down for good: give back the firewall rules and forwarding it
    # was holding, as turning it off would. stop clears the pending mark
    # once the AP is confirmed down; if that fails the AP may still be up on
    # its old settings, so the mark stays.
    stop || fail "saved the hotspot settings, but the hotspot did not come back up and releasing its host state failed: $nm_up_error"
    fail "saved the hotspot settings, but the hotspot did not come back up: $nm_up_error"
  fi
  hotspot_pending_clear
  forwarding_ensure || fail "hotspot restarted, but IPv4 forwarding is not enabled"
}

# Reversible counterpart to setup: drop the firewall rules, VPN bypass rule,
# and forwarding (and the AP if it is up). Privileged via sudo/pkexec.
teardown() {
  require_root teardown
  hotspot_lock
  local backend iface
  local -a failed=()
  # Each cleanup step runs in a subshell so one step's fail() cannot skip the
  # rest; every failure is reported together at the end.
  ap_down || failed+=("AP deactivation")
  (routing_remove) || failed+=("VPN bypass route removal")
  (forwarding_restore_if_owned) || failed+=("IPv4 forwarding restore")
  backend=$(firewall_backend)
  iface=$(recorded_iface)
  [[ -n $iface ]] || iface=$(ap_iface)
  # The hotspot's UFW rules go even while UFW is off: it would restore them
  # when re-enabled.
  (firewall_remove) || failed+=("firewall removal")
  case $backend in
    firewalld | nftables) firewall_warn_unsupported "$backend" "$iface" ;;
  esac
  ((${#failed[@]} == 0)) || fail "could not tear down hotspot: ${failed[*]}"
}

# One-time setup: ensure the firewall rules and VPN bypass rule a shared
# connection needs. Privileged via sudo/pkexec.
setup() {
  require_root setup
  hotspot_lock
  local backend iface
  backend=$(firewall_backend)
  iface=$(ap_iface)
  [[ -n $iface ]] || fail "no Wi-Fi interface to scope firewall setup"
  case $backend in
    ufw)
      firewall_apply >/dev/null
      echo "hotspot: firewall rules installed for $HOTSPOT_RESOLVED_IFACE"
      ;;
    firewalld | nftables) firewall_warn_unsupported "$backend" "$iface" ;;
    none)
      echo "hotspot: no active firewall found; nothing to configure"
      ;;
  esac
  if routing_policy_active; then
    if main_has_default_route "$iface"; then
      routing_apply >/dev/null
      echo "hotspot: VPN bypass route rule installed for $HOTSPOT_RESOLVED_IFACE"
    else
      echo "hotspot: VPN policy routing is active, but routing table 'main' has no usable default route; VPN bypass not installed" >&2
    fi
  fi
}

diagnose() {
  local iface phy="" egress devices
  iface=$(ap_iface)
  echo "== hotspot diagnose =="
  echo "kernel: $(uname -r)"
  echo "nmcli: $(nmcli --version 2>/dev/null || echo missing)"
  printf 'iw: %s\n' "$(iw --version 2>/dev/null || echo missing)"
  printf 'jq: %s\n' "$(jq --version 2>/dev/null || echo missing)"
  printf 'qrencode: %s\n' "$(qrencode --version 2>/dev/null || echo missing)"
  printf 'dnsmasq: %s\n' "$(dnsmasq --version 2>/dev/null | head -n 1 || echo missing)"
  if priv_helper_trusted "$PRIV_HELPER_PATH"; then
    if [[ $SCRIPT_PATH != "$PRIV_HELPER_PATH" ]] && ! cmp -s -- "$SCRIPT_PATH" "$PRIV_HELPER_PATH"; then
      echo "privileged helper: OUT OF DATE ($PRIV_HELPER_PATH — re-run: sudo $(self_path) install-helper)"
    else
      echo "privileged helper: installed ($PRIV_HELPER_PATH)"
    fi
  elif [[ -e $PRIV_HELPER_PATH || -L $PRIV_HELPER_PATH ]]; then
    echo "privileged helper: UNTRUSTED ($PRIV_HELPER_PATH)"
  else
    echo "privileged helper: not installed (run: sudo $(self_path) install-helper)"
  fi
  if [[ -x $NM_DISPATCHER_PATH && ! -L $NM_DISPATCHER_PATH ]]; then
    echo "nm dispatcher: installed ($NM_DISPATCHER_PATH)"
  else
    echo "nm dispatcher: not installed"
  fi
  echo "firewall: $(firewall_backend)"
  if ipv4_forwarding_enabled; then
    echo "ipv4 forwarding: yes"
  else
    echo "ipv4 forwarding: no"
  fi
  egress=$(upstream_egress_iface "$iface")
  echo "main default egress: ${egress:-none}"
  if [[ -n $iface ]] && routing_rule_present "$iface"; then
    echo "vpn bypass rule: yes (iif $iface lookup main priority $ROUTING_PRIORITY)"
  elif routing_policy_active; then
    if [[ -n $egress ]]; then
      echo "vpn bypass rule: no (policy routing detected; added on start)"
    else
      echo "vpn bypass rule: unavailable (policy routing detected, but table 'main' has no usable default route)"
    fi
  else
    echo "vpn bypass rule: not needed (no policy routing active)"
  fi
  if [[ -z $iface ]]; then
    echo "ap capable: no (no Wi-Fi interface found)"
  elif phy=$(phy_for_iface "$iface") && [[ -n $phy ]]; then
    if ap_capable "$iface"; then
      echo "ap capable: yes"
    else
      echo "ap capable: no"
    fi
    echo "ap bands: $(ap_bands "$iface")"
  else
    echo "ap capable: unknown (could not determine Wi-Fi PHY for $iface)"
    echo "ap bands: unknown"
  fi
  devices=$(wifi_devices | paste -sd, - || true)
  echo "wifi devices: ${devices:-none}"
  if profile_configured; then
    echo "profile: configured / $(profile_active && echo active || echo inactive)"
    echo "profile iface: $iface"
    echo "profile ssid: $(profile_ssid)"
    echo "profile band: $(profile_band)"
  else
    echo "profile: absent"
  fi
  if profile_active; then
    echo "ap freq: $(ap_freq "$iface")"
  fi
  echo "upstream: $(upstream_type)"
  echo "valid interface combinations:"
  if [[ -n $phy ]]; then
    iw phy "$phy" info 2>/dev/null
  else
    iw phy 2>/dev/null
  fi |
    awk '/valid interface combinations/ { in_block = 1 } in_block && /^[[:space:]]*\*/ { print } in_block && !/^[[:space:]]*\*/ && !/valid interface combinations/ { exit }' ||
    echo "unknown (iw could not read the PHYs)"
}

is_privileged_subcommand() {
  case "${1:-}" in
    setup | teardown | uninstall-helper | \
    firewall-apply | firewall-rollback | \
    forwarding-enable | forwarding-restore | \
    routing-apply | routing-rollback | \
    host-prepare | release | dispatcher-down | lock-init)
      return 0
      ;;
    *) return 1 ;;
  esac
}

usage() {
  echo "Usage: $(basename "$0") <status|secret|start|stop|toggle|qr|apply|setup|teardown|install-helper|uninstall-helper|alias-set|alias-remove|diagnose|generate-password> [ssid] [band] [--save-data=auto|always|never] [--security=wpa2|mixed|wpa3] [max-clients|unlimited]" >&2
}

if [[ $SCRIPT_PATH == "$PRIV_HELPER_DEFAULT" || $(basename -- "$SCRIPT_PATH") == "omarchy-hotspot-priv" ]]; then
  is_privileged_subcommand "${1:-}" ||
    fail "subcommand '${1:-}' is not permitted via the privileged helper"
fi

case "${1:-}" in
  status) status ;;
  secret) secret ;;
  start) shift; start "$@" ;;
  stop) stop ;;
  toggle) toggle ;;
  qr) qr ;;
  apply) shift; apply "$@" ;;
  setup) setup ;;
  teardown) teardown ;;
  install-helper) shift; install_helper "$@" ;;
  uninstall-helper) shift; uninstall_helper "$@" ;;
  firewall-apply)
    if (($# != 1)); then
      fail "invalid internal firewall-apply arguments"
    fi
    require_root firewall-apply
    firewall_apply
    ;;
  firewall-rollback)
    shift
    if (($# < 1 || $# > ${#FIREWALL_TAGS[@]})); then
      fail "invalid internal firewall-rollback arguments"
    fi
    for tag in "$@"; do
      if ! firewall_tag_valid "$tag"; then
        fail "invalid internal firewall-rollback arguments"
      fi
    done
    require_root firewall-rollback "$@"
    firewall_rollback "$@"
    ;;
  forwarding-enable)
    if (($# != 1)); then
      fail "invalid internal forwarding-enable arguments"
    fi
    require_root forwarding-enable
    forwarding_enable
    ;;
  forwarding-restore)
    if (($# != 1)); then
      fail "invalid internal forwarding-restore arguments"
    fi
    require_root forwarding-restore
    forwarding_restore
    ;;
  routing-apply)
    if (($# != 1)); then
      fail "invalid internal routing-apply arguments"
    fi
    require_root routing-apply
    routing_apply
    ;;
  routing-rollback)
    if (($# != 1)); then
      fail "invalid internal routing-rollback arguments"
    fi
    require_root routing-rollback
    routing_rollback
    ;;
  host-prepare)
    if (($# != 1)); then
      fail "invalid internal host-prepare arguments"
    fi
    require_root host-prepare
    host_prepare
    ;;
  dispatcher-down)
    if (($# != 1)); then
      fail "invalid internal dispatcher-down arguments"
    fi
    require_root dispatcher-down
    dispatcher_down
    ;;
  alias-set) shift; set_client_alias "$@" ;;
  alias-remove) shift; remove_client_alias "$@" ;;
  release)
    if (($# != 1)); then
      fail "invalid internal release arguments"
    fi
    require_root release
    hotspot_release
    ;;
  lock-init)
    if (($# != 1)); then
      fail "invalid internal lock-init arguments"
    fi
    require_root lock-init
    lock_init
    ;;
  diagnose) diagnose ;;
  generate-password) generate_password ;;
  *) usage; exit 2 ;;
esac
