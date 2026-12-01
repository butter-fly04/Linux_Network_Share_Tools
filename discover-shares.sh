#!/usr/bin/env bash
#
# discover-shares.sh — discover SMB and FTP servers/shares on the local network
#
# Methods:
#   1. mDNS / Avahi   (_smb._tcp and _ftp._tcp service advertisements)
#   2. ARP / IPv4 neighbor table (hosts we've already talked to)
#   3. Ping sweep of every /24 on each active interface (LAN + WiFi)
#   4. NetBIOS name lookup (nmblookup) for SMB hosts
#   5. Port probes for FTP (21 and 2121 by default), 139 and 445 (SMB)
#   6. Share enumeration:
#        SMB: smbclient -L (anonymous — no credentials needed)
#        FTP: anonymous listing, or authenticated listing with -u/-p
#
# The machine running this script is excluded from the results.
# Results are grouped by device, with SMB and FTP inside each device,
# and every share is listed with its URL (ready to paste).
# Each SMB/FTP section also shows how this machine reaches that device:
# Wi-Fi, Ethernet, VPN, Mobile, Bridge, Virtual or Other (plus the interface).
#
# Results are shown in the best way this machine supports:
#   1. A GTK window with search, Open, Copy and Rescan  (python3 + PyGObject)
#   2. A simple Zenity list                             (zenity)
#   3. Boxed terminal output                            (always printed)
#
# Does NOT need root. Runs as your normal user.
#
# Usage:
#   ./discover-shares.sh                 # full scan (ping sweep included)
#   ./discover-shares.sh --no-sweep      # skip ping sweep (faster)
#   ./discover-shares.sh --no-gui        # terminal output only
#   ./discover-shares.sh -u USER -p PASS # authenticated FTP listing
#   ./discover-shares.sh --ftp-port 21 --ftp-port 2121
#   ./discover-shares.sh --help
#
set -uo pipefail

c_blue=$'\033[1;34m'; c_yel=$'\033[1;33m'; c_grn=$'\033[1;32m'; c_off=$'\033[0m'
c_cyan=$'\033[1;36m'; c_url=$'\033[1;97m'; c_dim=$'\033[2m'; c_title=$'\033[1;30;42m'
info(){ printf '\n%s==>%s %s\n' "$c_blue" "$c_off" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$c_yel" "$c_off" "$*"; }
host_hdr(){ printf '\n%s==== %s ====%s\n' "$c_grn" "$*" "$c_off"; }

usage(){
  awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"
}

# ---------- args ----------
SWEEP=1; GUI=1
FTP_USER=""; FTP_PASS=""
declare -a FTP_PORTS=(21 2121)   # some NAS/phone FTP servers listen on 2121
FTP_PORTS_SET=0                 # --ftp-port given => replace the defaults
SCRIPT="${BASH_SOURCE[0]}"; ORIG_ARGS=("$@")   # kept for the Rescan button
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-sweep) SWEEP=0; shift;;
    --no-gui)   GUI=0; shift;;
    -u|--user)  FTP_USER="${2:-}"; shift 2;;
    -p|--pass)  FTP_PASS="${2:-}"; shift 2;;
    -P|--ftp-port)
      p="${2:-}"
      if [[ ! "$p" =~ ^[0-9]+$ ]] || (( p < 1 || p > 65535 )); then
        warn "Ignoring invalid FTP port: '$p'"; shift 2; continue
      fi
      (( FTP_PORTS_SET )) || { FTP_PORTS=(); FTP_PORTS_SET=1; }
      FTP_PORTS+=("$p"); shift 2;;
    -h|--help)  usage; exit 0;;
    *) warn "Unknown option: $1"; shift;;
  esac
done

# ---------- tool checks ----------
command -v ip >/dev/null      || { echo "iproute2 (ip) is required" >&2; exit 1; }
command -v nc >/dev/null      || warn "nc (netcat) not found; port probing may fail"
command -v smbclient >/dev/null || warn "smbclient not found; SMB enumeration will be skipped"
command -v curl >/dev/null    || warn "curl not found; FTP enumeration will be skipped"

check_port(){ nc -z -w1 "$1" "$2" >/dev/null 2>&1; }

# Percent-encode the few characters that would break a URL.
urlencode(){
  local s="$1"
  s="${s//%/%25}"; s="${s// /%20}"; s="${s//#/%23}"; s="${s//\?/%3F}"
  printf '%s' "$s"
}

# Build an FTP URL; leave the port out when it is the default 21.
ftp_url(){
  local ip="$1" port="$2" path="${3:-}"
  if [[ "$port" == "21" ]]; then
    printf 'ftp://%s/%s' "$ip" "$path"
  else
    printf 'ftp://%s:%s/%s' "$ip" "$port" "$path"
  fi
}

# ---------- this machine (excluded from results) ----------
declare -a LOCAL_IPS=()
mapfile -t LOCAL_IPS < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1)

is_local_ip(){
  local ip="$1" x
  [[ "$ip" == "127."* || "$ip" == "::1" ]] && return 0
  for x in "${LOCAL_IPS[@]:-}"; do
    [[ "$ip" == "$x" ]] && return 0
  done
  return 1
}

# ---------- connection type (Wi-Fi / Ethernet / ...) ----------
# Which local interface does this machine use to reach the device?
iface_for_ip(){
  ip -4 route get "$1" 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# Classify an interface name -> "Wi-Fi (wlan0)", "Ethernet (eth0)", ...
conn_label(){
  local dev="${1:-}" sys kind
  [[ -n "$dev" ]] || { printf 'Unknown'; return; }
  sys="/sys/class/net/$dev"
  if   [[ -d "$sys/wireless" || -d "$sys/phy80211" ]]; then kind="Wi-Fi"
  elif [[ -f "$sys/tun_flags" || "$dev" =~ ^(tun|tap|wg|ppp|tailscale|zt) ]]; then kind="VPN"
  elif [[ "$dev" =~ ^(docker|veth|virbr|vboxnet|vmnet|lxc|lxd|podman) || "$dev" == br-* ]]; then kind="Virtual"
  elif [[ -d "$sys/bridge" ]]; then kind="Bridge"
  elif [[ "$dev" =~ ^(wwan|ww|rmnet) ]]; then kind="Mobile"
  elif [[ "$(cat "$sys/type" 2>/dev/null)" == "1" ]]; then kind="Ethernet"
  else kind="Other"
  fi
  printf '%s (%s)' "$kind" "$dev"
}

# ---------- discovered shares ----------
declare -a SMB_FOUND=()   # entries: ip|share|comment   (share empty => browse root)
declare -a FTP_FOUND=()   # entries: ip|port|path      (path empty  => root)
declare -A DEV_LABEL=()   # ip -> device name (NetBIOS)

# ---------- collect candidate hosts ----------
declare -a HOSTS=()
add_host(){
  local ip="${1:-}"
  [[ -n "$ip" ]] || return
  is_local_ip "$ip" && return
  HOSTS+=("$ip")
}

info "Collecting local addresses (this machine will be excluded)"
for ip in "${LOCAL_IPS[@]}"; do echo "    local: $ip"; done
echo "    local: 127.0.0.1"

# --- mDNS / Avahi ---
if command -v avahi-browse >/dev/null; then
  info "mDNS / Avahi browsing (_smb._tcp, _ftp._tcp)"
  mapfile -t MDNS < <(avahi-browse -trpt _smb._tcp _ftp._tcp 2>/dev/null \
      | awk -F';' '$1=="=" && ($5=="_smb._tcp"||$5=="_ftp._tcp"){print $8}' | sort -u)
  if [[ ${#MDNS[@]} -gt 0 ]]; then
    for h in "${MDNS[@]}"; do
      if is_local_ip "$h"; then
        echo "    mdns: $h (this machine — skipped)"
      else
        echo "    mdns: $h"; add_host "$h"
      fi
    done
  else
    echo "    (none advertised)"
  fi
else
  warn "avahi-browse not installed; skipping mDNS"
fi

# --- ARP / neighbor table ---
info "ARP / neighbor table"
while read -r ip; do
  [[ -z "$ip" ]] && continue
  if is_local_ip "$ip"; then
    echo "    neigh: $ip (this machine — skipped)"
  else
    echo "    neigh: $ip"; add_host "$ip"
  fi
done < <(ip -4 neigh show 2>/dev/null | awk '$0 ~ /lladdr/ {print $1}')
mapfile -t ARP2 < <(arp -an 2>/dev/null | awk -F'[()]' '/lladdr|ether/{print $2}')
for ip in "${ARP2[@]:-}"; do [[ -n "${ip:-}" ]] && add_host "$ip"; done

# --- ping sweep each /24 ---
sweep_subnet(){
  local base="$1"
  seq 1 254 | xargs -P 64 -I{} sh -c "ping -c1 -W1 ${base}.{} >/dev/null 2>&1 && echo ${base}.{}"
}
if [[ $SWEEP -eq 1 ]]; then
  declare -A BASES=()
  for ip in "${LOCAL_IPS[@]}"; do BASES["$(echo "$ip" | cut -d. -f1-3)"]=1; done
  for b in "${!BASES[@]}"; do
    info "Ping sweep ${b}.0/24"
    while read -r h; do [[ -n "$h" ]] && add_host "$h"; done < <(sweep_subnet "$b")
  done
else
  info "Ping sweep skipped (--no-sweep)"
fi

# ---------- dedupe ----------
mapfile -t HOSTS < <(printf '%s\n' "${HOSTS[@]:-}" | awk 'NF' | sort -u -V)
info "Candidates to probe: ${#HOSTS[@]}"

# ---------- SMB enumeration (anonymous) ----------
smb_report(){
  local ip="$1" out nb type name comment n=0
  if command -v nmblookup >/dev/null; then
    nb="$(timeout 4 nmblookup -A "$ip" 2>/dev/null | awk 'NR==2{print $1}')"
    if [[ -n "$nb" && "$nb" != "<00>" && "$nb" != "UNKNOWN" ]]; then
      echo "    NetBIOS name: $nb"
      DEV_LABEL["$ip"]="$nb"
    fi
  fi
  if ! command -v smbclient >/dev/null; then
    echo "    (smbclient not installed)"
    return
  fi
  out="$(timeout 10 smbclient -L "//$ip" -N -g 2>/dev/null)"
  while IFS='|' read -r type name comment; do
    [[ "$type" == "Disk" ]] || continue
    # Skip Samba's printer-driver share (print$) — not a user file share.
    [[ "${name,,}" == 'print$' ]] && continue
    SMB_FOUND+=("$ip|$name|$comment")
    n=$((n+1))
  done <<< "$out"
  if [[ $n -gt 0 ]]; then
    echo "    shares: $n"
  else
    echo "    shares: 0 (none visible)"
    SMB_FOUND+=("$ip||")
  fi
}

# ---------- FTP enumeration ----------
ftp_report(){
  local ip="$1" port="$2" banner listing="" source="" name n=0
  banner="$(timeout 5 bash -c "exec 3<>/dev/tcp/$ip/$port; IFS= read -r l <&3; printf '%s' \"\$l\"; exec 3<&-" 2>/dev/null | tr -d '\r')"
  [[ -n "$banner" ]] && echo "    banner: $banner"

  if command -v curl >/dev/null; then
    if [[ -n "$FTP_USER" ]]; then
      listing="$(curl -s --list-only --user "$FTP_USER:$FTP_PASS" \
                     --connect-timeout 4 --max-time 8 "ftp://$ip:$port/" 2>/dev/null)"
      [[ -n "$listing" ]] && source="$FTP_USER"
    fi
    if [[ -z "$listing" ]]; then
      listing="$(curl -s --list-only --user anonymous:anonymous \
                     --connect-timeout 4 --max-time 8 "ftp://$ip:$port/" 2>/dev/null)"
      [[ -n "$listing" ]] && source="anonymous"
    fi
  fi

  # Root is always a valid, pasteable address.
  FTP_FOUND+=("$ip|$port|")

  if [[ -n "$listing" ]]; then
    while IFS= read -r name; do
      [[ -z "$name" || "$name" == "." || "$name" == ".." ]] && continue
      FTP_FOUND+=("$ip|$port|$name")
      n=$((n+1))
    done <<< "$listing"
    echo "    $source: allowed — $n top-level entries"
  else
    echo "    listing: login required"
  fi
}

# ---------- probe all candidates ----------
found_smb=0; found_ftp=0
for ip in "${HOSTS[@]}"; do
  s139=0; s445=0
  check_port "$ip" 445 && s445=1
  check_port "$ip" 139 && s139=1

  ftp_ports_here=()
  for p in "${FTP_PORTS[@]}"; do
    check_port "$ip" "$p" && ftp_ports_here+=("$p")
  done

  [[ ${#ftp_ports_here[@]} -eq 0 && $s139 -eq 0 && $s445 -eq 0 ]] && continue

  host_hdr "$ip"
  echo "  via: $(conn_label "$(iface_for_ip "$ip")")"
  if [[ $s445 -eq 1 || $s139 -eq 1 ]]; then
    echo "  SMB (ports:$( [[ $s445 -eq 1 ]] && echo -n ' 445')$( [[ $s139 -eq 1 ]] && echo -n ' 139'))"
    smb_report "$ip"; found_smb=$((found_smb+1))
  fi
  for p in "${ftp_ports_here[@]}"; do
    echo "  FTP (port $p)"
    ftp_report "$ip" "$p"; found_ftp=$((found_ftp+1))
  done
done

# ---------- device name lookup ----------
device_name(){
  local ip="$1" n=""
  if [[ -n "${DEV_LABEL[$ip]:-}" ]]; then
    printf '%s' "${DEV_LABEL[$ip]}"; return
  fi
  if command -v avahi-resolve >/dev/null; then
    n="$(timeout 3 avahi-resolve -a "$ip" 2>/dev/null | awk '{print $2; exit}')"
  fi
  if [[ -z "$n" ]]; then
    n="$(timeout 2 getent hosts "$ip" 2>/dev/null | awk '{print $2; exit}')"
  fi
  printf '%s' "$n"
}

# ---------- collect result rows (grouped by device, SMB then FTP) ----------
# One row per share:  ip <TAB> device <TAB> conn <TAB> proto <TAB> label <TAB> comment <TAB> url

# Names come from other machines: drop control characters (tabs, escape codes).
clean(){ printf '%s' "${1//[[:cntrl:]]/}"; }

# Unique devices, in discovery order.
declare -a DEVICES=()
declare -A SEEN_DEV=()
for e in "${SMB_FOUND[@]:-}" "${FTP_FOUND[@]:-}"; do
  [[ -z "$e" ]] && continue
  ip="${e%%|*}"
  [[ -n "${SEEN_DEV[$ip]:-}" ]] && continue
  SEEN_DEV["$ip"]=1
  DEVICES+=("$ip")
done

declare -a ROWS=()
add_row(){
  local row
  printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$1" "$(clean "$2")" "$(clean "$3")" "$4" \
                "$(clean "$5")" "$(clean "$6")" "$(clean "$7")"
  ROWS+=("$row")
}

for ip in "${DEVICES[@]:-}"; do
  [[ -z "$ip" ]] && continue
  dname="$(device_name "$ip")"
  conn="$(conn_label "$(iface_for_ip "$ip")")"
  for e in "${SMB_FOUND[@]:-}"; do
    [[ -n "$e" && "${e%%|*}" == "$ip" ]] || continue
    IFS='|' read -r _ name comment <<< "$e"
    if [[ -z "$name" ]]; then
      add_row "$ip" "$dname" "$conn" SMB "browse server" "" "smb://$ip/"
    else
      add_row "$ip" "$dname" "$conn" SMB "$name" "$comment" "smb://$ip/$(urlencode "$name")"
    fi
  done
  for e in "${FTP_FOUND[@]:-}"; do
    [[ -n "$e" && "${e%%|*}" == "$ip" ]] || continue
    IFS='|' read -r _ port name <<< "$e"
    if [[ -z "$name" ]]; then
      pc=""; [[ "$port" != "21" ]] && pc="port $port"
      add_row "$ip" "$dname" "$conn" FTP "root" "$pc" "$(ftp_url "$ip" "$port")"
    else
      add_row "$ip" "$dname" "$conn" FTP "$name" "" "$(ftp_url "$ip" "$port" "$(urlencode "$name")")"
    fi
  done
done

SUMMARY="Devices: ${#DEVICES[@]}   SMB hosts: $found_smb   FTP hosts: $found_ftp"
TIP=""
[[ -z "$FTP_USER" ]] && TIP="Tip: run with  -u USER -p PASS  to list authenticated FTP folders."

# ---------- view 3: terminal (always printed, so there is a text record) ----------
show_terminal(){
  local row ip dname conn proto label comment url last_ip="" last_proto="" bar
  # Plain text when output is piped or redirected.
  bar="$(printf '%64s' '')"
  if [[ ! -t 1 ]]; then
    c_blue=""; c_yel=""; c_grn=""; c_off=""; c_cyan=""; c_url=""; c_dim=""; c_title=""
    bar="${bar// /=}"
  fi

  printf '\n\n%s%s%s\n' "$c_title" "$bar" "$c_off"
  printf '%s%-64s%s\n' "$c_title" "              *  SHARES FOUND ON YOUR NETWORK  *" "$c_off"
  printf '%s%s%s\n' "$c_title" "$bar" "$c_off"

  if [[ ${#ROWS[@]} -eq 0 ]]; then
    printf '\n  (no shares discovered on other devices)\n'
  else
    printf '  Paste any address below into your file manager (Ctrl+L, then paste).\n'
    for row in "${ROWS[@]}"; do
      # Split on tabs by hand: "read" would merge empty fields.
      ip="${row%%$'\t'*}";      row="${row#*$'\t'}"
      dname="${row%%$'\t'*}";   row="${row#*$'\t'}"
      conn="${row%%$'\t'*}";    row="${row#*$'\t'}"
      proto="${row%%$'\t'*}";   row="${row#*$'\t'}"
      label="${row%%$'\t'*}";   row="${row#*$'\t'}"
      comment="${row%%$'\t'*}"; url="${row#*$'\t'}"
      if [[ "$ip" != "$last_ip" ]]; then
        [[ -n "$last_ip" ]] && printf '%s┗━%s\n' "$c_cyan" "$c_off"
        printf '\n%s┏━ %s%s %s(%s)%s\n' "$c_cyan" "${dname:-$ip}" "$c_off" "$c_dim" "$ip" "$c_off"
        last_ip="$ip"; last_proto=""
      fi
      if [[ "$proto" != "$last_proto" ]]; then
        printf '%s┃%s  %s[%s]%s  %svia %s%s\n' "$c_cyan" "$c_off" "$c_grn" "$proto" "$c_off" "$c_dim" "$conn" "$c_off"
        last_proto="$proto"
      fi
      [[ -n "$comment" ]] && label="$label ($comment)"
      printf '%s┃%s    %s\n' "$c_cyan" "$c_off" "$label"
      printf '%s┃%s      %s→%s %s%s%s\n' "$c_cyan" "$c_off" "$c_dim" "$c_off" "$c_url" "$url" "$c_off"
    done
    printf '%s┗━%s\n' "$c_cyan" "$c_off"
  fi

  printf '\n  %s\n' "$SUMMARY"
  [[ -n "$TIP" ]] && echo "  $TIP"
}

# ---------- view 1: GTK window ----------
read -r -d '' GTK_APP <<'PYTHON' || true
import sys
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gtk, Gdk, Gio, GLib, Pango

summary, tip = sys.argv[1], sys.argv[2]
devices = {}
for line in sys.stdin.buffer.read().decode("utf-8", "replace").split("\n"):
    f = line.split("\t")
    if len(f) == 7:
        devices.setdefault((f[0], f[1]), []).append(f[2:])

CSS = b"""
.banner { background-image: linear-gradient(to right, #14532d, #15803d); padding: 18px 22px; }
.banner label { color: #ffffff; }
.title { font-size: 20pt; font-weight: bold; }
.search, .card { border-radius: 5px; }
.card { background-color: @theme_base_color;
        border: 1px solid alpha(@theme_fg_color, 0.18); padding: 14px 16px; }
.device { font-size: 14pt; font-weight: bold; }
.badge { color: #ffffff; border-radius: 9px; padding: 1px 10px; font-weight: bold; }
.smb { background-color: #1d4ed8; }
.ftp { background-color: #b45309; }
.conn { color: #ffffff; border-radius: 9px; padding: 1px 10px; }
.wifi { background-color: #7c3aed; }
.ethernet { background-color: #0f766e; }
.vpn { background-color: #be123c; }
.mobile { background-color: #0369a1; }
.bridge, .virtual, .other, .unknown { background-color: #6b7280; }
.share { font-weight: bold; }
.footer { padding: 10px 16px; }
"""

def style(widget, *classes):
    for c in classes:
        widget.get_style_context().add_class(c)
    return widget

def text(value, *classes, dim=False):
    label = Gtk.Label(label=value, xalign=0)
    label.set_ellipsize(Pango.EllipsizeMode.END)
    if dim:
        style(label, "dim-label")
    return style(label, *classes)

def icon(name, size):
    return Gtk.Image.new_from_icon_name(name, size)

def button(caption, tooltip, callback, *args):
    b = Gtk.Button(label=caption)
    b.set_tooltip_text(tooltip)
    b.set_valign(Gtk.Align.CENTER)
    b.connect("clicked", lambda _w: callback(*args))
    return b

class App(Gtk.Window):
    def __init__(self):
        super().__init__(title="Network Shares")
        self.set_default_size(780, 620)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.set_icon_name("network-workgroup")
        self.exit_code = 0
        self.cards = []

        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.add(root)

        banner = style(Gtk.Box(spacing=16), "banner")
        banner.pack_start(icon("network-workgroup", Gtk.IconSize.DIALOG), False, False, 0)
        heading = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        heading.pack_start(text("★  Shares Found on Your Network", "title"), False, False, 0)
        heading.pack_start(text(summary), False, False, 0)
        banner.pack_start(heading, True, True, 0)
        root.pack_start(banner, False, False, 0)

        self.search = style(Gtk.SearchEntry(), "search")
        self.search.set_placeholder_text("Filter by device, IP address or share name")
        self.search.set_property("margin", 12)
        self.search.connect("search-changed", self.filter)
        root.pack_start(self.search, False, False, 0)

        listing = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        listing.set_property("margin", 12)
        listing.set_margin_top(0)
        for (ip, name), shares in devices.items():
            listing.pack_start(self.card(ip, name, shares), False, False, 0)
        self.empty = text("No shares discovered on other devices." if not devices
                          else "Nothing matches your filter.", dim=True)
        self.empty.set_xalign(0.5)
        listing.pack_start(self.empty, False, False, 40)
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.add(listing)
        root.pack_start(scroller, True, True, 0)

        footer = style(Gtk.Box(spacing=8), "footer")
        self.status = text(tip.replace("  ", " "), dim=True)
        footer.pack_start(self.status, True, True, 0)
        footer.pack_start(button("Rescan", "Scan the network again", self.rescan), False, False, 0)
        footer.pack_start(button("Close", "Close this window", self.destroy), False, False, 0)
        root.pack_end(footer, False, False, 0)

        self.connect("destroy", Gtk.main_quit)
        self.connect("key-press-event", self.on_key)
        self.show_all()
        self.empty.set_visible(not devices)

    def card(self, ip, name, shares):
        card = style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8), "card")
        head = Gtk.Box(spacing=10)
        head.pack_start(icon("computer", Gtk.IconSize.DND), False, False, 0)
        head.pack_start(text(name or ip, "device"), False, False, 0)
        if name:
            head.pack_start(text(ip, dim=True), False, False, 0)
        card.pack_start(head, False, False, 0)

        sections = {}
        for conn, proto, label, comment, url in shares:
            if proto not in sections:
                section = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
                badges = Gtk.Box(spacing=6)
                badge = style(Gtk.Label(label=proto), "badge", proto.lower())
                kind = conn.split(" ")[0].lower().replace("-", "")
                via = style(Gtk.Label(label=conn), "conn", kind)
                via.set_tooltip_text("How this computer reaches the device")
                badges.pack_start(badge, False, False, 0)
                badges.pack_start(via, False, False, 0)
                badges.set_halign(Gtk.Align.START)
                section.pack_start(badges, False, False, 4)
                card.pack_start(section, False, False, 0)
                sections[proto] = (section, [])
            section, rows = sections[proto]

            row = Gtk.Box(spacing=10)
            row.pack_start(icon("folder-remote", Gtk.IconSize.LARGE_TOOLBAR), False, False, 4)
            info = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            first = Gtk.Box(spacing=8)
            first.pack_start(text(label, "share"), False, False, 0)
            if comment:
                first.pack_start(text(comment, dim=True), True, True, 0)
            info.pack_start(first, False, False, 0)
            address = text(url, dim=True)
            address.set_selectable(True)
            info.pack_start(address, False, False, 0)
            row.pack_start(info, True, True, 0)
            row.pack_end(button("Copy", "Copy " + url, self.copy, url), False, False, 0)
            opener = button("Open", "Open in the file manager", self.open, url)
            row.pack_end(style(opener, "suggested-action"), False, False, 0)
            section.pack_start(row, False, False, 0)
            haystack = " ".join((ip, name, conn, proto, label, comment, url)).lower()
            rows.append((row, haystack))

        self.cards.append((card, list(sections.values())))
        return card

    def filter(self, entry):
        words = entry.get_text().lower().split()
        any_card = False
        for card, sections in self.cards:
            any_section = False
            for section, rows in sections:
                any_row = False
                for row, haystack in rows:
                    match = all(w in haystack for w in words)
                    row.set_visible(match)
                    any_row = any_row or match
                section.set_visible(any_row)
                any_section = any_section or any_row
            card.set_visible(any_section)
            any_card = any_card or any_section
        self.empty.set_visible(not any_card)

    def copy(self, url, message=None):
        clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
        clipboard.set_text(url, -1)
        clipboard.store()
        self.status.set_text(message or "Copied " + url)

    def open(self, url):
        context = self.get_display().get_app_launch_context()
        try:
            manager = Gio.AppInfo.get_default_for_type("inode/directory", False)
            if not (manager and manager.launch_uris([url], context)):
                Gio.AppInfo.launch_default_for_uri(url, context)
            self.status.set_text("Opening " + url)
        except GLib.Error:
            self.copy(url, "Could not open it. Address copied: " + url)

    def rescan(self):
        self.exit_code = 10
        self.destroy()

    def on_key(self, _window, event):
        if event.keyval == Gdk.KEY_Escape:
            self.destroy()
            return True
        return False

app = App()
Gtk.main()
sys.exit(app.exit_code)
PYTHON

# First Python that can load GTK 3 and reach the display. The one first in PATH
# (pyenv, conda, ...) often lacks PyGObject, so the system ones are tried too.
find_gtk_python(){
  local py
  for py in python3 /usr/bin/python3 /usr/bin/python3.[0-9]*; do
    command -v "$py" >/dev/null 2>&1 || continue
    "$py" -I -c 'import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, Gdk
raise SystemExit(0 if Gdk.Display.get_default() else 1)' >/dev/null 2>&1 \
      && { printf '%s' "$py"; return 0; }
  done
  return 1
}

# ---------- view 2: Zenity list ----------
show_zenity(){
  local row url ip dname conn proto label comment status
  local -a cells=()
  # Zenity rejects non-ASCII text (share names) outside a UTF-8 locale.
  [[ "$(locale charmap 2>/dev/null)" == "UTF-8" ]] || local -x LC_ALL=C.UTF-8
  if [[ ${#ROWS[@]} -eq 0 ]]; then
    zenity --info --title="Network Shares" --width=360 \
           --text="No shares discovered on other devices." 2>/dev/null
    return
  fi
  for row in "${ROWS[@]}"; do
    ip="${row%%$'\t'*}";      row="${row#*$'\t'}"
    dname="${row%%$'\t'*}";   row="${row#*$'\t'}"
    conn="${row%%$'\t'*}";    row="${row#*$'\t'}"
    proto="${row%%$'\t'*}";   row="${row#*$'\t'}"
    label="${row%%$'\t'*}";   row="${row#*$'\t'}"
    comment="${row%%$'\t'*}"; url="${row#*$'\t'}"
    [[ -n "$comment" ]] && label="$label ($comment)"
    cells+=("${dname:+$dname }($ip)" "$conn" "$proto" "$label" "$url")
  done
  # Rows go through stdin so a share name can never be read as an option.
  # The window comes back after each Open until Close is pressed.
  while true; do
    url="$(printf '%s\n' "${cells[@]}" | zenity --list \
        --title="Shares Found on Your Network" --width=860 --height=520 \
        --text="$SUMMARY"$'\n'"Select a share, then press Open." \
        --column="Device" --column="Connection" --column="Type" --column="Share" --column="Address" \
        --print-column=5 --ok-label="Open" --cancel-label="Close" 2>/dev/null)"
    status=$?
    [[ $status -eq 1 ]] && break          # Close button
    [[ $status -eq 0 ]] || { warn "Zenity could not show the results list"; break; }
    [[ -n "$url" ]] || continue
    if command -v xdg-open >/dev/null; then
      xdg-open "$url" >/dev/null 2>&1 &
    else
      gio open "$url" >/dev/null 2>&1 &
    fi
  done
}

# ---------- show results ----------
show_terminal

[[ $GUI -eq 1 && -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] || exit 0

if PY="$(find_gtk_python)"; then
  printf '\n  Opening the results window (close it to finish)...\n'
  printf '%s\n' "${ROWS[@]:-}" | "$PY" -I -c "$GTK_APP" "$SUMMARY" "$TIP"
  status=$?
  [[ $status -eq 10 ]] && exec bash "$SCRIPT" "${ORIG_ARGS[@]}"
  [[ $status -eq 0 ]] && exit 0
  warn "The GTK window failed; trying Zenity"
fi

if command -v zenity >/dev/null; then
  printf '\n  Opening the results list (press Close to finish)...\n'
  show_zenity
else
  warn "For a results window, install PyGObject (python3-gi, GTK 3) or zenity."
fi
exit 0
