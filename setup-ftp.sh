#!/usr/bin/env bash
#
# setup-ftp.sh — vsftpd setup for Fedora and Ubuntu/Debian based distros
#
#   * Shares your HOME + each mounted drive, all under /srv/ftp. The folders are
#     mounted inside the vsftpd service only (systemd BindPaths), so file managers
#     such as Dolphin never see extra mounts of your drives
#   * Users are chrooted to /srv/ftp, so the whole "/" is NOT exposed
#   * Authentication uses your EXISTING system login password (via PAM)
#   * Adds to your current vsftpd.conf (default), or rewrites it if you choose
#   * Handles SELinux (when enabled) and firewalld or ufw (when active)
#   * FTP is NOT encrypted: use it only on a network you trust
#
# With a desktop session and GTK 3 (python3 + PyGObject), a setup window opens.
# It runs as your user and asks for your password only when you press Apply.
# Otherwise the setup runs in the terminal, asking before each step.
#
# Usage:
#   ./setup-ftp.sh            # window if possible, else terminal
#   ./setup-ftp.sh --no-gui   # terminal only
#   ./setup-ftp.sh --config-mode rewrite   # replace vsftpd.conf (default: add)
#   ./setup-ftp.sh --help
#
set -uo pipefail

PATH="$PATH:/usr/sbin:/sbin"   # vsftpd and ufw live here; not always in a user's PATH
SCRIPT="$(readlink -f "$0" 2>/dev/null || echo "$0")"

# ---------- helpers ----------
c_blue=$'\033[1;34m'; c_yel=$'\033[1;33m'; c_red=$'\033[1;31m'; c_off=$'\033[0m'
info(){ printf '\n%s==>%s %s\n' "$c_blue" "$c_off" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$c_yel" "$c_off" "$*"; }
ok(){   printf '    ok: %s\n' "$*"; }
die(){  printf '%s[x]%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
FAILED=0
fail(){ warn "$*"; FAILED=1; }

usage(){ awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$SCRIPT"; }

# ---------- args ----------
GUI=1
APPLY=0                       # --apply: non-interactive, used by the window
STEPS=""; ARG_USER=""; ARG_IP=""; ARG_ZONE=""
CONFIG_MODE=add
declare -a DRIVES=()
ORIG_ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-gui) GUI=0; shift;;
    --apply)  APPLY=1; shift;;
    --steps)  STEPS="${2:-}";    shift; shift;;
    --user)   ARG_USER="${2:-}"; shift; shift;;
    --ip)     ARG_IP="${2:-}";   shift; shift;;
    --zone)   ARG_ZONE="${2:-}"; shift; shift;;
    --config-mode) CONFIG_MODE="${2:-}"; shift; shift;;
    --drive)  [[ -n "${2:-}" ]] && DRIVES+=("$2"); shift; shift;;
    -h|--help) usage; exit 0;;
    *) die "Unknown option: $1 (try --help)";;
  esac
done
[[ $CONFIG_MODE == add || $CONFIG_MODE == rewrite ]] || die "--config-mode must be 'add' or 'rewrite'."

# $1=step key, $2=question, $3=terminal default (y or n; y if omitted).
# Apply mode: yes if the step was selected in the window.
ask() {
  local key="$1" q="$2" def="${3:-y}" a hint="[Y/n]"
  [[ $def == n ]] && hint="[y/N]"
  if [[ $APPLY -eq 1 ]]; then
    [[ ",$STEPS," == *",$key,"* ]] && { printf '\n> %s\n' "${q%\?}"; return 0; }
    printf '\n- skipped: %s\n' "${q%\?}"; return 1
  fi
  printf '\n%s?%s %s %s ' "$c_blue" "$c_off" "$q" "$hint"
  if ! read -r a; then echo; die "Input closed (EOF). Aborting."; fi
  case "${a:-$def}" in [Nn]|[Nn][Oo]) return 1;; *) return 0;; esac
}

# ---------- distro family ----------
FAMILY=""
os_ids="$( . /etc/os-release 2>/dev/null; echo "${ID:-} ${ID_LIKE:-}" )"
case " $os_ids " in
  *" ubuntu "*|*" debian "*)              FAMILY=debian;;
  *" fedora "*|*" rhel "*|*" centos "*)   FAMILY=fedora;;
  *) if   command -v apt-get >/dev/null 2>&1; then FAMILY=debian
     elif command -v dnf     >/dev/null 2>&1; then FAMILY=fedora; fi;;
esac
case "$FAMILY" in
  debian)
    CONF=/etc/vsftpd.conf
    USERLIST=/etc/vsftpd.user_list
    ALLOWLIST=/etc/vsftpd.allowed_users
    FTPUSERS=/etc/ftpusers;;
  fedora)
    CONF=/etc/vsftpd/vsftpd.conf
    USERLIST=/etc/vsftpd/user_list
    ALLOWLIST=/etc/vsftpd/allowed_users
    FTPUSERS=/etc/vsftpd/ftpusers;;
  *) die "Unsupported distro. This script supports Fedora and Ubuntu/Debian based systems.";;
esac

pkg_install(){
  if [[ $FAMILY == debian ]]; then
    apt-get update || warn "apt-get update reported errors; trying to install anyway"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
  else
    dnf install -y "$@"
  fi
}

selinux_on(){ command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" != "Disabled" ]]; }

# firewalld, ufw (only if enabled) or none
detect_firewall(){
  if command -v firewall-cmd >/dev/null 2>&1 && timeout 5 firewall-cmd --state >/dev/null 2>&1; then
    echo firewalld
  elif command -v ufw >/dev/null 2>&1 && grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; then
    echo ufw
  else
    echo none
  fi
}

# ---------- detect invoking (normal) user ----------
REAL_USER=""
[[ ${EUID} -ne 0 ]] && REAL_USER="$(id -un)"
[[ -z "$REAL_USER" && -n "${PKEXEC_UID:-}" ]] && REAL_USER="$(getent passwd "$PKEXEC_UID" 2>/dev/null | cut -d: -f1)"
[[ -z "$REAL_USER" && -n "${SUDO_USER:-}" ]] && REAL_USER="$SUDO_USER"
[[ -z "$REAL_USER" ]] && REAL_USER="$(logname 2>/dev/null || true)"
[[ -z "$REAL_USER" ]] && REAL_USER="$(awk -F: '$3>=1000 && $3<65534{print $1;exit}' /etc/passwd)"
[[ -z "$REAL_USER" ]] && REAL_USER="root"

# ---------- LAN interface / IP ----------
detect_lan(){
  local ifc a ip4
  DEF_DEV="$(ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}')"
  LAN_IF=""; LAN_IP=""
  while read -r ifc; do
    [[ -z "$ifc" || "$ifc" == "lo" || "$ifc" == "$DEF_DEV" ]] && continue
    a="$(ip -4 -o addr show dev "$ifc" 2>/dev/null | awk '{print $4; exit}')"
    [[ -z "$a" ]] && continue
    ip4="${a%%/*}"
    case "$ip4" in
      10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) LAN_IF="$ifc"; LAN_IP="$ip4"; break;;
    esac
  done < <(ip -o -4 addr show 2>/dev/null | awk '{print $2}' | sort -u)
  if [[ -z "$LAN_IF" ]]; then
    LAN_IF="${DEF_DEV:-}"
    LAN_IP="$(ip -4 -o addr show dev "${LAN_IF:-lo}" 2>/dev/null | awk '{print $4; exit}')"
    LAN_IP="${LAN_IP%%/*}"
  fi
}

detect_zone(){
  ZONE=""
  [[ "$FIREWALL" == firewalld ]] || return 0
  ZONE="$(timeout 5 firewall-cmd --get-zone-of-interface="${LAN_IF:-}" 2>/dev/null || true)"
  [[ -z "$ZONE" || "$ZONE" == "no zone" ]] && ZONE="$(timeout 5 firewall-cmd --get-default-zone 2>/dev/null || true)"
}

# findmnt -r writes spaces as \x20, so each path is decoded.
detect_drives(){
  local raw d
  FOUND_DRIVES=()
  while IFS= read -r raw; do
    [[ -n "$raw" ]] || continue
    printf -v d '%b' "$raw"
    FOUND_DRIVES+=("$d")
  done < <(findmnt -rno TARGET 2>/dev/null | grep -E '^/(mnt|media|run/media)(/|$)' | sort -u)
}

# ====================================================================
#  Setup window (GTK 3)
# ====================================================================
read -r -d '' GTK_APP <<'PYTHON' || true
import os, re, signal, subprocess, sys, threading
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gtk, Gdk, GLib, Pango

script = sys.argv[1]
facts, users, drives = {}, [], []
for line in sys.stdin.buffer.read().decode("utf-8", "surrogateescape").split("\0"):
    key, _, value = line.partition("=")
    if key == "user_choice":
        users.append(value)
    elif key == "drive":
        drives.append(value)
    elif key:
        facts[key] = value

CSS = b"""
.banner { background-image: linear-gradient(to right, #14532d, #15803d); padding: 18px 22px; }
.banner label { color: #ffffff; }
.title { font-size: 20pt; font-weight: bold; }
entry, .card, .log { border-radius: 5px; }
.card { background-color: @theme_base_color;
        border: 1px solid alpha(@theme_fg_color, 0.18); padding: 14px 16px; }
.heading { font-size: 13pt; font-weight: bold; }
.log { border: 1px solid alpha(@theme_fg_color, 0.18); }
.footer { padding: 10px 16px; }
"""

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")

def style(widget, *classes):
    for c in classes:
        widget.get_style_context().add_class(c)
    return widget

def text(value, *classes, dim=False, wrap=False):
    label = Gtk.Label(label=value, xalign=0)
    if wrap:
        label.set_line_wrap(True)
        label.set_max_width_chars(60)
    if dim:
        style(label, "dim-label")
    return style(label, *classes)

def vbox(spacing=0):
    return Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=spacing)

def card(title):
    box = style(vbox(8), "card")
    box.pack_start(text(title, "heading"), False, False, 0)
    return box

class App(Gtk.Window):
    def __init__(self):
        super().__init__(title="FTP Server Setup")
        self.set_default_size(760, 720)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.set_icon_name("folder-remote")
        self.running = False
        self.steps = {}
        self.drive_checks = []

        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        root = vbox()
        self.add(root)
        banner = style(Gtk.Box(spacing=16), "banner")
        banner.pack_start(Gtk.Image.new_from_icon_name("folder-remote", Gtk.IconSize.DIALOG),
                          False, False, 0)
        heading = vbox(2)
        heading.pack_start(text("FTP Server Setup", "title"), False, False, 0)
        heading.pack_start(text("Share your home folder and drives on your local network  ·  "
                                + facts.get("distro", ""), wrap=True), False, False, 0)
        banner.pack_start(heading, True, True, 0)
        root.pack_start(banner, False, False, 0)

        self.stack = Gtk.Stack()
        self.stack.add_named(self.settings_page(), "settings")
        self.stack.add_named(self.log_page(), "log")
        root.pack_start(self.stack, True, True, 0)

        footer = style(Gtk.Box(spacing=8), "footer")
        self.status = text("Nothing changes until you press Apply.", dim=True)
        self.status.set_ellipsize(Pango.EllipsizeMode.END)
        footer.pack_start(self.status, True, True, 0)
        self.spinner = Gtk.Spinner()
        footer.pack_start(self.spinner, False, False, 0)
        self.copy_button = Gtk.Button(label="Copy address")
        self.copy_button.connect("clicked", self.copy)
        self.back_button = Gtk.Button(label="Back")
        self.back_button.connect("clicked", self.back)
        self.close_button = Gtk.Button(label="Close")
        self.close_button.connect("clicked", lambda _w: self.close())
        self.apply_button = style(Gtk.Button(label="Apply setup"), "suggested-action")
        self.apply_button.connect("clicked", self.confirm)
        for b in (self.copy_button, self.back_button, self.close_button, self.apply_button):
            footer.pack_start(b, False, False, 0)
        root.pack_end(footer, False, False, 0)

        self.connect("delete-event", self.on_delete)
        self.connect("destroy", Gtk.main_quit)
        self.show_all()
        self.copy_button.hide()
        self.back_button.hide()

    # ---------- pages ----------
    def settings_page(self):
        page = vbox(12)
        page.set_property("margin", 12)

        account = card("Account and network")
        grid = Gtk.Grid(column_spacing=12, row_spacing=8)
        self.user = Gtk.ComboBoxText.new_with_entry()
        for name in users:
            self.user.append_text(name)
        self.user.get_child().set_text(facts.get("user", ""))
        self.ip = Gtk.Entry(text=facts.get("ip", ""))
        fields = [("FTP user", self.user), ("Server IP (passive mode)", self.ip)]
        self.zone = None
        if facts.get("firewall") == "firewalld":
            self.zone = Gtk.Entry(text=facts.get("zone", ""))
            fields.append(("Firewall zone", self.zone))
        for row, (caption, widget) in enumerate(fields):
            widget.set_hexpand(True)
            grid.attach(text(caption), 0, row, 1, 1)
            grid.attach(widget, 1, row, 1, 1)
        account.pack_start(grid, False, False, 0)
        account.pack_start(text("Log in with this user's normal system password.", dim=True),
                           False, False, 0)
        page.pack_start(account, False, False, 0)

        shared = card("Folders to share")
        shared.pack_start(text("The user's home folder is always included.", dim=True),
                          False, False, 0)
        self.drive_box = vbox(4)
        for path in drives:
            self.add_drive(path)
        shared.pack_start(self.drive_box, False, False, 0)
        add = Gtk.Button(label="Add folder…")
        add.set_halign(Gtk.Align.START)
        add.connect("clicked", self.choose_folder)
        shared.pack_start(add, False, False, 0)
        page.pack_start(shared, False, False, 0)

        steps = card("Setup steps")
        if facts.get("have_vsftpd") != "1":
            self.step(steps, "install_pkg", "Install vsftpd", "The FTP server package")
        self.step(steps, "config", "Set up the server configuration",
                  facts.get("conf", "") + " (the old file is backed up)")
        modes = vbox(4)
        modes.set_margin_start(28)
        self.mode_add = Gtk.RadioButton.new_with_label(
            None, "Add to my current settings (recommended)")
        self.mode_rewrite = Gtk.RadioButton.new_with_label_from_widget(
            self.mode_add, "Rewrite the whole file")
        modes.pack_start(self.mode_add, False, False, 0)
        modes.pack_start(text("Changes only what sharing and login access need.",
                              dim=True, wrap=True), False, False, 0)
        modes.pack_start(self.mode_rewrite, False, False, 0)
        modes.pack_start(text("Replaces your settings with this script\u2019s own.",
                              dim=True, wrap=True), False, False, 0)
        steps.pack_start(modes, False, False, 0)
        self.steps["config"].connect("toggled", lambda c: modes.set_sensitive(c.get_active()))
        self.step(steps, "user", "Allow the user to log in",
                  "Updates the login lists for this user")
        self.step(steps, "mounts", "Create the shared folders",
                  "Visible to the FTP service only, under /srv/ftp. No extra mounts for other apps.")
        if facts.get("selinux") == "1":
            self.step(steps, "selinux_access", "Let FTP read and write shared files",
                      "Turns on ftpd_full_access (SELinux). Normal file permissions "
                      "still apply. File labels are not changed.")
            self.step(steps, "selinux_fuse", "Allow NTFS and other FUSE drives",
                      "Turns on ftpd_use_fusefs if a selected drive needs it")
        firewall = facts.get("firewall")
        if firewall in ("firewalld", "ufw"):
            self.step(steps, "firewall", "Open the firewall (" + firewall + ")",
                      "FTP port 21 and the passive port range")
        else:
            steps.pack_start(text("No active firewall found (firewalld or ufw).", dim=True),
                             False, False, 0)
        if firewall == "firewalld":
            self.step(steps, "reject_rule", "Remove a catch-all reject rule",
                      "Needs the firewall step. This loosens the firewall.", False)
        self.step(steps, "service", "Start the server", "Now and at every boot")
        page.pack_start(steps, False, False, 0)

        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.add(page)
        return scroller

    def log_page(self):
        scroller = style(Gtk.ScrolledWindow(), "log")
        scroller.set_property("margin", 12)
        self.view = Gtk.TextView(editable=False, cursor_visible=False, monospace=True)
        self.view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        for side in ("left", "right", "top", "bottom"):
            getattr(self.view, "set_%s_margin" % side)(8)
        scroller.add(self.view)
        return scroller

    def step(self, box, key, title, detail, active=True):
        check = Gtk.CheckButton()
        inner = vbox()
        inner.pack_start(text(title), False, False, 0)
        inner.pack_start(text(detail, dim=True, wrap=True), False, False, 0)
        check.add(inner)
        check.set_active(active)
        box.pack_start(check, False, False, 0)
        self.steps[key] = check

    def add_drive(self, path):
        shown = path.encode("utf-8", "replace").decode()
        check = Gtk.CheckButton(label=shown)
        check.set_active(True)
        check.show_all()
        self.drive_box.pack_start(check, False, False, 0)
        self.drive_checks.append((check, path))

    # ---------- actions ----------
    def choose_folder(self, _button):
        dialog = Gtk.FileChooserDialog(title="Add a folder to share", transient_for=self,
                                       action=Gtk.FileChooserAction.SELECT_FOLDER)
        dialog.add_buttons("Cancel", Gtk.ResponseType.CANCEL, "Add", Gtk.ResponseType.OK)
        if dialog.run() == Gtk.ResponseType.OK:
            path = dialog.get_filename()
            if path and path not in [p for _c, p in self.drive_checks]:
                self.add_drive(path)
        dialog.destroy()

    def message(self, kind, buttons, title, detail):
        dialog = Gtk.MessageDialog(transient_for=self, modal=True, message_type=kind,
                                   buttons=buttons, text=title)
        dialog.format_secondary_text(detail)
        response = dialog.run()
        dialog.destroy()
        return response

    def confirm(self, _button):
        user = self.user.get_active_text().strip()
        ip = self.ip.get_text().strip()
        chosen = [k for k, c in self.steps.items() if c.get_active()]
        problem = None
        if not user:
            problem = "Choose an FTP user."
        elif user == "root":
            problem = "FTP login as root is not allowed. Choose a normal user."
        elif ip and not re.fullmatch(r"((25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(25[0-5]|2[0-4]\d|1?\d?\d)", ip):
            problem = "The server IP must be an IPv4 address, or empty."
        elif not chosen:
            problem = "Select at least one setup step."
        if problem:
            self.message(Gtk.MessageType.WARNING, Gtk.ButtonsType.OK, "Check your settings", problem)
            return
        folders = [p for c, p in self.drive_checks if c.get_active()]
        detail = ("This changes system files for user “%s”, sharing the home folder "
                  "and %d more folder(s).\n\nFTP is not encrypted: passwords and files cross "
                  "the network in plain text. Use it only on a network you trust."
                  % (user, len(folders)))
        mode = "rewrite" if self.mode_rewrite.get_active() else "add"
        if mode == "rewrite" and "config" in chosen:
            detail += "\n\nYour current vsftpd settings will be replaced (a backup is kept)."
        if self.message(Gtk.MessageType.QUESTION, Gtk.ButtonsType.OK_CANCEL,
                        "Apply the setup?", detail) != Gtk.ResponseType.OK:
            return
        command = ["bash", script, "--apply", "--steps", ",".join(chosen),
                   "--user", user, "--ip", ip, "--config-mode", mode]
        if self.zone is not None:
            command += ["--zone", self.zone.get_text().strip()]
        for path in folders:
            command += ["--drive", path]
        if os.geteuid() != 0:
            command.insert(0, "pkexec")
        self.address = "ftp://%s/" % (ip or "<server-ip>")
        self.start(command)

    def start(self, command):
        self.running = True
        self.view.get_buffer().set_text("")
        self.stack.set_visible_child_name("log")
        self.apply_button.hide()
        self.back_button.hide()
        self.copy_button.hide()
        self.close_button.set_sensitive(False)
        self.spinner.start()
        self.status.set_text("Applying… enter your password if asked.")
        threading.Thread(target=self.work, args=(command,), daemon=True).start()

    def work(self, command):
        try:
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            for raw in process.stdout:
                GLib.idle_add(self.append, ANSI.sub("", raw.decode("utf-8", "replace")))
            code = process.wait()
        except OSError as error:
            GLib.idle_add(self.append, str(error) + "\n")
            code = 1
        GLib.idle_add(self.finished, code)

    def append(self, line):
        buffer = self.view.get_buffer()
        buffer.insert(buffer.get_end_iter(), line.replace("\r", "\n").replace("\0", ""))
        mark = buffer.create_mark(None, buffer.get_end_iter(), False)
        self.view.scroll_mark_onscreen(mark)
        buffer.delete_mark(mark)
        return False

    def finished(self, code):
        self.running = False
        self.spinner.stop()
        self.close_button.set_sensitive(True)
        self.back_button.show()
        if code == 0:
            self.status.set_text("✔ Done. Connect to " + self.address)
            if self.steps["service"].get_active():
                self.copy_button.show()
            else:
                self.status.set_text("✔ Done. The server was not restarted.")
        elif code == 2:
            self.status.set_text("⚠ Finished with problems. Check the log.")
        elif code in (126, 127):
            self.status.set_text("Permission was not granted, or the setup could not start.")
        else:
            self.status.set_text("✖ Setup failed. Check the log.")
        return False

    def back(self, _button):
        self.stack.set_visible_child_name("settings")
        self.back_button.hide()
        self.copy_button.hide()
        self.apply_button.show()
        self.status.set_text("Nothing changes until you press Apply.")

    def copy(self, _button):
        clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
        clipboard.set_text(self.address, -1)
        clipboard.store()
        self.status.set_text("Copied " + self.address)

    def on_delete(self, *_args):
        return self.running      # keep the window open while changes are in progress

signal.signal(signal.SIGINT, signal.SIG_DFL)
App()
Gtk.main()
PYTHON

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

gui_facts(){   # NUL-separated key=value pairs for the window
  local d name
  detect_lan; FIREWALL="$(detect_firewall)"; detect_zone; detect_drives
  printf '%s\0' "distro=$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-$FAMILY}" )" \
    "user=$REAL_USER" "ip=$LAN_IP" "zone=$ZONE" "firewall=$FIREWALL" "conf=$CONF" \
    "have_vsftpd=$(command -v vsftpd >/dev/null 2>&1 && echo 1 || echo 0)" \
    "selinux=$(selinux_on && echo 1 || echo 0)"
  while IFS= read -r name; do printf '%s\0' "user_choice=$name"; done \
    < <(awk -F: '$3>=1000 && $3<65534{print $1}' /etc/passwd)
  for d in "${FOUND_DRIVES[@]:-}"; do [[ -n "$d" ]] && printf '%s\0' "drive=$d"; done
}

if [[ $GUI -eq 1 && $APPLY -eq 0 && -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
  if [[ ${EUID} -ne 0 ]] && ! command -v pkexec >/dev/null 2>&1; then
    warn "pkexec not found; using the terminal setup."
  elif PY="$(find_gtk_python)"; then
    echo "Opening the setup window..."
    gui_facts | "$PY" -I -c "$GTK_APP" "$SCRIPT" && exit 0
    warn "The window failed; using the terminal setup."
  else
    warn "GTK 3 for Python is not available; using the terminal setup."
  fi
fi

# ====================================================================
#  Setup steps (terminal, or --apply from the window)
# ====================================================================

# ---------- elevate to root ----------
if [[ ${EUID} -ne 0 ]]; then
  [[ $APPLY -eq 1 ]] && die "--apply must run as root."
  echo "Root privileges are required. Re-launching..."
  if command -v pkexec >/dev/null 2>&1; then
    exec pkexec bash "$SCRIPT" --no-gui "${ORIG_ARGS[@]}"
  elif command -v sudo >/dev/null 2>&1; then
    exec sudo bash "$SCRIPT" --no-gui "${ORIG_ARGS[@]}"
  else
    echo "Please run as root: sudo bash $SCRIPT" >&2
    exit 1
  fi
fi

# Both markers must be present or both absent, or an edit could drop lines.
check_markers(){   # $1=file $2=begin $3=end
  [[ "$(grep -cxF "$2" "$1" 2>/dev/null)" == "$(grep -cxF "$3" "$1" 2>/dev/null)" ]] || \
    die "The setup markers in $1 are incomplete. Fix the file and run again."
}

# ---------- vsftpd.conf helpers ----------
CONF_BEGIN="# BEGIN setup-ftp settings"
CONF_END="# END setup-ftp settings"
OLD_PREFIX="#setup-ftp-old# "   # marks a setting that our block overrides

conf_has(){ grep -q "^$2=" "$1" 2>/dev/null; }
conf_get(){   # $1=file $2=key ; the last setting wins
  awk -v k="$2=" 'index($0,k)==1 {v=substr($0,length(k)+1)}
                  END {sub(/[ \t\r]+$/,"",v); print v}' "$1" 2>/dev/null
}
is_yes(){ case "${1^^}" in YES|TRUE|1) return 0;; *) return 1;; esac; }

# The config as it was before an earlier "add" run.
conf_base(){
  awk -v b="$CONF_BEGIN" -v e="$CONF_END" -v p="$OLD_PREFIX" '
    $0==b {skip=1; next}
    $0==e {skip=0; next}
    skip  {next}
    index($0,p)==1 {$0=substr($0,length(p)+1)}
    {print}
  ' "$1"
}

full_conf(){
  cat <<EOF
listen=YES
listen_ipv6=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=022
chroot_local_user=YES
allow_writeable_chroot=YES
local_root=/srv/ftp
pasv_enable=YES
pasv_min_port=40000
pasv_max_port=50000
dirmessage_enable=YES
use_localtime=YES
xferlog_enable=YES
connect_from_port_20=YES
pam_service_name=vsftpd
ssl_enable=NO
userlist_enable=YES
userlist_deny=NO
userlist_file=$ALLOWLIST
EOF
  [[ -n "$LAN_IP" ]] && echo "pasv_address=$LAN_IP"
  [[ $FAMILY == debian ]] && echo "secure_chroot_dir=/var/run/vsftpd/empty"
  true
}

# $1=base config. Prints it with only the settings sharing needs added.
merged_conf(){
  local base="$1" kv k list stock keys="," min max
  local -a set=(local_enable=YES write_enable=YES chroot_local_user=YES
                allow_writeable_chroot=YES local_root=/srv/ftp)
  [[ -n "$LAN_IP" ]] && set+=("pasv_address=$LAN_IP")
  # With chroot_local_user=YES, this list would name users who are NOT locked in.
  is_yes "$(conf_get "$base" chroot_list_enable)" && set+=(chroot_list_enable=NO)

  # Keep an existing allow list. Otherwise limit logins to our own list. A stock
  # list that names root was a deny list, so it is never kept as an allow list.
  list="$(conf_get "$base" userlist_file)"
  stock="${USERLIST}"
  list="${list:-$stock}"
  if is_yes "$(conf_get "$base" userlist_enable)" && conf_has "$base" userlist_deny \
     && ! is_yes "$(conf_get "$base" userlist_deny)" \
     && ! { [[ $list == "$stock" ]] && grep -qx root "$list" 2>/dev/null; }; then
    echo "    keeping your allow list: $list" >&2
  else
    set+=(userlist_enable=YES userlist_deny=NO "userlist_file=$ALLOWLIST")
    echo "    logins will be limited to the users in $ALLOWLIST" >&2
  fi

  # Added only when your config does not say anything about them.
  for kv in anonymous_enable=NO local_umask=022 pasv_enable=YES pam_service_name=vsftpd; do
    conf_has "$base" "${kv%%=*}" || set+=("$kv")
  done
  [[ $FAMILY == debian ]] && ! conf_has "$base" secure_chroot_dir && \
    set+=(secure_chroot_dir=/var/run/vsftpd/empty)
  min="$(conf_get "$base" pasv_min_port)"; max="$(conf_get "$base" pasv_max_port)"
  if ! [[ $min =~ ^[1-9][0-9]*$ && $max =~ ^[1-9][0-9]*$ ]] || (( min > max )); then
    set+=(pasv_min_port=40000 pasv_max_port=50000)
  fi
  is_yes "$(conf_get "$base" anonymous_enable)" && \
    warn "Anonymous login is enabled in your config. It was left as is." >&2

  for kv in "${set[@]}"; do k="${kv%%=*}"; keys+="$k,"; done
  awk -v keys="$keys" -v p="$OLD_PREFIX" '
    !/^#/ && index($0,"=") {
      k = substr($0, 1, index($0,"=")-1)
      if (index(keys, "," k ",")) $0 = p $0
    }
    {print}
  ' "$base"
  echo "$CONF_BEGIN"
  printf '%s\n' "${set[@]}"
  echo "$CONF_END"
}

write_config(){
  local new base mode="$CONFIG_MODE"
  mkdir -p "$(dirname "$CONF")"
  if [[ $mode == add && ! -s "$CONF" ]]; then
    warn "$CONF is missing or empty; writing a full config."
    mode=rewrite
  fi
  new="$(mktemp)" || die "mktemp failed"
  if [[ $mode == add ]]; then
    check_markers "$CONF" "$CONF_BEGIN" "$CONF_END"
    base="$(mktemp)" || die "mktemp failed"
    conf_base "$CONF" > "$base" || die "could not read $CONF"
    merged_conf "$base" > "$new" || die "could not build the new config"
    rm -f "$base"
  else
    full_conf > "$new" || die "could not build the new config"
  fi
  if [[ -f "$CONF" ]]; then
    cp -a "$CONF" "$CONF.bak.$(date +%F-%H%M%S)" || die "could not back up $CONF"
    ok "backup saved"
  fi
  cat "$new" > "$CONF" || die "could not write $CONF"
  rm -f "$new"
  chmod 644 "$CONF"
  if [[ $mode == add ]]; then ok "settings added to your config"; else ok "config rewritten"; fi
}

fstab_install_block() {   # $1=begin $2=end $3=blockfile
  local b="$1" e="$2" f="$3" new
  check_markers /etc/fstab "$b" "$e"
  new="$(mktemp)" || die "mktemp failed"
  cp -a /etc/fstab "/etc/fstab.bak.$(date +%F-%H%M%S)" || die "could not back up /etc/fstab"
  awk -v b="$b" -v e="$e" '
      $0==b {skip=1; next}
      $0==e {skip=0; next}
      skip!=1 {print}
  ' /etc/fstab > "$new" || die "could not read /etc/fstab"
  cat "$f" >> "$new"
  cat "$new" > /etc/fstab || die "could not write /etc/fstab"
  rm -f "$new"
}

info "FTP (vsftpd) setup ($FAMILY)"
echo "Will share: home of user + each mounted drive, under /srv/ftp (chrooted)."
echo "Login uses your EXISTING system password (PAM) — no separate FTP password."
warn "FTP is not encrypted. Use it only on a network you trust."

FTP_USER="$REAL_USER"
if [[ $APPLY -eq 1 ]]; then
  FTP_USER="$ARG_USER"
else
  printf '\nFTP user allowed to log in [%s]: ' "$FTP_USER"
  read -r _u || true
  [[ -n "${_u:-}" ]] && FTP_USER="$_u"
fi
id -u -- "$FTP_USER" >/dev/null 2>&1 || die "User '$FTP_USER' does not exist."
[[ "$(id -u -- "$FTP_USER")" -ne 0 ]] || die "FTP login as root is not allowed. Choose a normal user."
USER_HOME="$(getent passwd "$FTP_USER" | cut -d: -f6)"

detect_lan
if [[ $APPLY -eq 1 ]]; then
  LAN_IP="$ARG_IP"
else
  info "Detected LAN interface: ${LAN_IF:-?}  (IP ${LAN_IP:-?})"
  printf 'Server IP to advertise for passive FTP [%s]: ' "${LAN_IP:-}"
  read -r _ip || true
  [[ -n "${_ip:-}" ]] && LAN_IP="$_ip"
fi
[[ -z "$LAN_IP" || "$LAN_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Not an IPv4 address: $LAN_IP"

FIREWALL="$(detect_firewall)"
detect_zone
[[ -n "$ZONE" ]] && info "Detected firewalld zone: $ZONE"

# ---------- mounted drives ----------
if [[ $APPLY -eq 0 ]]; then
  detect_drives
  DRIVES=("${FOUND_DRIVES[@]}")
  if [[ ${#DRIVES[@]} -eq 0 ]]; then
    warn "No mounted drives found under /mnt, /media, /run/media."
    if ask drives_manual "Add drive mount points manually?"; then
      echo 'Enter full paths separated by spaces (write a space inside a path as "\ "):'
      IFS=' ' read -a DRIVES || true
    fi
  else
    info "Detected mounted drives:"
    for d in "${DRIVES[@]}"; do echo "   - $d"; done
    ask drives "Share these drives over FTP?" || DRIVES=()
  fi
fi
safe_to_share(){
  local real
  [[ "$1" == /* && "$1" != *[[:cntrl:]]* ]] || return 1
  real="$(realpath -m -- "$1")"
  [[ $real != / && $real != /srv && $real != /srv/ftp && $real != /srv/ftp/* ]]
}
safe_to_share "$USER_HOME" || die "The home folder '$USER_HOME' cannot be shared safely."
for d in "${DRIVES[@]:-}"; do
  [[ -z "$d" ]] || safe_to_share "$d" || die "This folder cannot be shared: $d"
done

# ---------- install packages ----------
if ! command -v vsftpd >/dev/null 2>&1; then
  if ask install_pkg "Install vsftpd now?"; then
    pkg_install vsftpd || die "Failed to install vsftpd"
    ok "vsftpd installed"
  else
    die "vsftpd is required. Aborting."
  fi
fi

# ---------- 1. vsftpd.conf ----------
info "vsftpd configuration"
echo "Target: $CONF  (chroot_local_user=YES, local_root=/srv/ftp)"
if ask config "Set up vsftpd.conf now?"; then
  if [[ $APPLY -eq 0 && -s "$CONF" ]]; then
    def=A; [[ $CONFIG_MODE == rewrite ]] && def=R
    printf 'Add to the current settings, or Rewrite the whole file? [a/r, Enter=%s] ' "$def"
    read -r _m || true
    case "${_m:-$def}" in [Rr]*) CONFIG_MODE=rewrite;; [Aa]*) CONFIG_MODE=add;;
      *) die "Please answer 'a' or 'r'.";; esac
  fi
  write_config
fi

# ---------- 2. allow the user ----------
# Follows whatever login lists the config now uses.
info "Allow FTP login for: $FTP_USER"
unlist(){   # $1=file $2=what it is
  grep -qxF "$FTP_USER" "$1" 2>/dev/null || return 0
  warn "$FTP_USER is listed in $1 ($2)."
  if ask user "Remove '$FTP_USER' from $1?"; then
    sed -i "\|^${FTP_USER//./\\.}$|d" "$1" && ok "removed from $1"
  fi
}
if ask user "Allow '$FTP_USER' to log in?"; then
  list="$(conf_get "$CONF" userlist_file)"; list="${list:-$USERLIST}"
  if ! is_yes "$(conf_get "$CONF" userlist_enable)"; then
    warn "No user list is active: every local user can log in."
  elif conf_has "$CONF" userlist_deny && ! is_yes "$(conf_get "$CONF" userlist_deny)"; then
    mkdir -p "$(dirname "$list")"; touch "$list"
    if ! grep -qxF "$FTP_USER" "$list"; then
      echo "$FTP_USER" >> "$list" || fail "could not update $list"
    fi
    ok "added to $list"
  else
    unlist "$list" "deny list"
    warn "The user list is a deny list: other local users can log in too."
  fi
  unlist "$FTPUSERS" "denied"
  ok "user allowed"
fi

# ---------- 3. share dirs (mounted inside the FTP service only) ----------
info "Set up the shared folders under /srv/ftp"
mkdir -p /srv/ftp
declare -a FTARGETS FDIRS
FTARGETS=("$USER_HOME"); FDIRS=("/srv/ftp/home")
i=0
for d in "${DRIVES[@]:-}"; do
  [[ -z "$d" ]] && continue
  i=$((i+1)); FTARGETS+=("$d"); FDIRS+=("/srv/ftp/drive$i")
done

DROPIN_DIR=/etc/systemd/system/vsftpd.service.d
DROPIN="$DROPIN_DIR/setup-ftp-shares.conf"

# systemd reads quoted values; \, " and % are special inside them.
unit_quote(){
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//%/%%}"
  printf '"%s"' "$s"
}

if ask mounts "Set up the shared folders for the FTP service (home + $i drive(s))?"; then
  command -v systemctl >/dev/null 2>&1 || die "systemd is required for this step."
  for t in "${FTARGETS[@]}"; do
    [[ "$t" != *:* ]] || die "Folders with a colon in the name cannot be shared: $t"
  done

  # Older versions mounted these in /etc/fstab, where every app (Dolphin, for one)
  # sees them. Remove those mounts first. Nothing is changed if one is busy.
  check_markers /etc/fstab "# BEGIN vsftpd-shares" "# END vsftpd-shares"
  mapfile -t OLD_DIRS < <(awk '$0=="# BEGIN vsftpd-shares" {b=1; next}
      $0=="# END vsftpd-shares" {b=0} b && $2 ~ /^\/srv\/ftp\// {print $2}' /etc/fstab)
  for m in "${OLD_DIRS[@]:-}" "${FDIRS[@]}"; do
    [[ -n "$m" ]] || continue
    while mountpoint -q "$m"; do
      umount "$m" || die "$m is in use. Close FTP connections, then run again. Nothing was changed."
    done
  done
  if [[ -n "${OLD_DIRS[*]:-}" ]]; then
    empty="$(mktemp)" || die "mktemp failed"
    fstab_install_block "# BEGIN vsftpd-shares" "# END vsftpd-shares" "$empty"
    rm -f "$empty"
    ok "old /etc/fstab entries removed (backup saved)"
  fi

  mkdir -p "$DROPIN_DIR"
  {
    echo "# Written by setup-ftp.sh. Mounts the shared folders inside vsftpd only."
    echo "# A leading '-' means: skip it if the folder is missing (drive unplugged)."
    echo "[Service]"
    for idx in "${!FTARGETS[@]}"; do
      t="${FTARGETS[$idx]}"; m="${FDIRS[$idx]}"
      if [[ ! -d "$t" ]]; then fail "target '$t' missing — skipping"; continue; fi
      mkdir -p "$m"
      echo "BindPaths=$(unit_quote "-$t:$m")"
    done
  } > "$DROPIN.new" || die "could not write $DROPIN"
  chmod 644 "$DROPIN.new"; mv -f "$DROPIN.new" "$DROPIN" || die "could not write $DROPIN"
  # Remove folders no longer used. rmdir only removes empty ones.
  for m in "${OLD_DIRS[@]:-}"; do
    [[ -n "$m" && " ${FDIRS[*]} " != *" $m "* ]] && rmdir "$m" 2>/dev/null
  done
  systemctl daemon-reload 2>/dev/null
  ok "shared folders set up in $DROPIN"
  echo "    They apply when vsftpd (re)starts. Restart it after plugging in a drive."
fi

# ---------- 4. SELinux ----------
info "SELinux"
if selinux_on; then
  # Booleans only: relabelling /srv/ftp would relabel the files mounted inside it.
  if ask selinux_access "Let FTP read and write the shared files (ftpd_full_access)?"; then
    if setsebool -P ftpd_full_access on; then ok "ftpd_full_access=on"; else fail "setsebool failed"; fi
  fi
  if command -v semanage >/dev/null 2>&1 && semanage fcontext -l -C 2>/dev/null | grep -q '^/srv/ftp'; then
    warn "An earlier version of this script added an SELinux rule for /srv/ftp and may"
    warn "have relabelled your files. To undo it:"
    echo "      sudo semanage fcontext -d '/srv/ftp(/.*)?'"
    echo "      sudo restorecon -Rv '$USER_HOME'      # not needed for drives under /mnt or /media"
  fi
  need_fuse=0
  for d in "${DRIVES[@]:-}"; do
    [[ -z "$d" ]] && continue
    fs="$(findmnt -rno FSTYPE "$d" 2>/dev/null | head -1)"
    case "$fs" in fuse*) need_fuse=1;; esac
  done
  if [[ $need_fuse -eq 1 ]]; then
    if ask selinux_fuse "Enable 'ftpd_use_fusefs' boolean (needed for fuseblk/NTFS drives)?"; then
      if setsebool -P ftpd_use_fusefs on; then ok "ftpd_use_fusefs=on"; else fail "setsebool failed"; fi
    fi
  fi
else
  echo "SELinux is not active; skipping SELinux steps."
fi

# ---------- 5. firewall ----------
info "Firewall"
PMIN="$(conf_get "$CONF" pasv_min_port)"; PMAX="$(conf_get "$CONF" pasv_max_port)"
if ! [[ $PMIN =~ ^[1-9][0-9]*$ && $PMAX =~ ^[1-9][0-9]*$ ]]; then PMIN=40000; PMAX=50000; fi
case "$FIREWALL" in
  firewalld)
    ZONE="${ZONE:-$(firewall-cmd --get-default-zone)}"
    if [[ $APPLY -eq 1 ]]; then
      [[ -n "$ARG_ZONE" ]] && ZONE="$ARG_ZONE"
    else
      printf '\nFirewalld zone to open [%s]: ' "$ZONE"
      read -r _z || true
      [[ -n "${_z:-}" ]] && ZONE="$_z"
    fi
    if ask firewall "Allow ftp + passive $PMIN-$PMAX/tcp in zone '$ZONE' (runtime + permanent)?"; then
      rc=0
      firewall-cmd --zone="$ZONE" --add-service=ftp                      || rc=1
      firewall-cmd --zone="$ZONE" --add-port="$PMIN-$PMAX/tcp"             || rc=1
      firewall-cmd --zone="$ZONE" --add-service=ftp --permanent          || rc=1
      firewall-cmd --zone="$ZONE" --add-port="$PMIN-$PMAX/tcp" --permanent || rc=1
      if [[ $rc -eq 0 ]]; then ok "firewall updated"; else fail "some firewall rules failed"; fi
      if firewall-cmd --zone="$ZONE" --list-rich-rules 2>/dev/null | grep -q 'priority="32767" reject'; then
        if ask reject_rule "Zone '$ZONE' has a catch-all reject rule; remove it (loosens the firewall)?" n; then
          firewall-cmd --zone="$ZONE" --remove-rich-rule='rule priority="32767" reject'             || true
          firewall-cmd --zone="$ZONE" --remove-rich-rule='rule priority="32767" reject' --permanent || true
        fi
      fi
    fi
    ;;
  ufw)
    if ask firewall "Allow 21/tcp + passive $PMIN:$PMAX/tcp in ufw?"; then
      rc=0
      ufw allow 21/tcp          || rc=1
      ufw allow "$PMIN:$PMAX/tcp" || rc=1
      if [[ $rc -eq 0 ]]; then ok "firewall updated"; else fail "ufw reported errors"; fi
    fi
    ;;
  *)
    echo "No active firewall (firewalld or ufw); skipping."
    ;;
esac

# ---------- 6. enable + restart ----------
info "Enable and start vsftpd"
if ask service "Enable vsftpd at boot and (re)start it now?"; then
  systemctl enable vsftpd 2>&1 || fail "enable failed"
  systemctl restart vsftpd || die "failed to start vsftpd"
  systemctl --no-pager --lines=0 status vsftpd || true
  ok "vsftpd running"
elif [[ -f "$DROPIN" ]]; then
  warn "Restart vsftpd to apply the shared folders: sudo systemctl restart vsftpd"
fi

# ---------- summary ----------
info "Done"
echo "Connect from another machine:"
echo "    ftp://${LAN_IP:-<server-ip>}/"
echo "    user: $FTP_USER   (your normal system password)"
echo
echo "Shares (chroot = /srv/ftp):"
for idx in "${!FTARGETS[@]}"; do
  printf '    %-22s ->  %s\n' "${FDIRS[$idx]}" "${FTARGETS[$idx]}"
done
[[ $FAILED -eq 0 ]] || exit 2
exit 0
