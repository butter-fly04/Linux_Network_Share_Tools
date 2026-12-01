# Linux Network Share Tools

Three Bash scripts that make sharing files on a home or office network on Linux painless: set up a Samba (SMB) server, set up an FTP server, and find other shares on your network.

Each script opens a small graphical window when a desktop session is available, and falls back to a step-by-step terminal flow when it is not. Nothing is changed until you confirm.

| Script | What it does |
|---|---|
| [`setup-smb.sh`](setup-smb.sh) | Shares your home folder and mounted drives over SMB (Samba) |
| [`setup-ftp.sh`](setup-ftp.sh) | Shares your home folder and mounted drives over FTP (vsftpd) |
| [`discover-shares.sh`](discover-shares.sh) | Scans your LAN for SMB and FTP servers and lists their shares |

**Supported distros:** Fedora / RHEL / CentOS and Ubuntu / Debian based systems (detected from `/etc/os-release`).

## Quick start

```bash
git clone https://github.com/butter-fly04/Linux_Network_Share_Tools.git
cd Linux_Network_Share_Tools

# Share this machine's files
bash setup-smb.sh      # Windows / macOS / Linux file managers
bash setup-ftp.sh      # FTP clients

# Find shares on other machines
bash discover-shares.sh
```

The scripts are not marked executable in the repo. Run them with `bash`, or `chmod +x *.sh` first.

## setup-smb.sh

Sets up Samba so other devices can browse your files from a file manager (`smb://your-ip/home`).

- Adds a `[home]` share plus one share per mounted drive (`/mnt`, `/media`, `/run/media`), all writable
- Keeps your existing `smb.conf` and its global, printer and other settings; changes are written in a marked block, validated with `testparm`, and the old file is backed up with a timestamp
- Uses an explicit `[home]` share rather than the special `[homes]` one, which breaks Nautilus
- Lets you reuse your login password for Samba. Samba keeps its own password database, separate from `/etc/shadow`
- Handles SELinux (when enabled) and opens the firewall for firewalld or ufw (when active)
- Starts and enables the service so it runs at boot

```bash
bash setup-smb.sh            # window if possible, else terminal
bash setup-smb.sh --no-gui   # terminal only
bash setup-smb.sh --help
```

Optional flags: `--user`, `--ip`, `--zone` and `--drive PATH` (repeatable) preset values for the setup.

## setup-ftp.sh

Sets up vsftpd so FTP clients can log in with an existing system account.

- Shares your home folder and each mounted drive as bind mounts under `/srv/ftp` (saved in `/etc/fstab`)
- Users are chrooted to `/srv/ftp`, so the rest of the filesystem is not exposed
- Authenticates with your existing system password through PAM
- **Add mode (default)** changes only what sharing and login need in `vsftpd.conf`. **Rewrite mode** replaces the file with the script's own settings. Both back up the original
- Uses passive ports 40000 to 50000 when none are configured, and opens them along with port 21
- Handles SELinux and firewalld or ufw, including optional support for NTFS and other FUSE drives

```bash
bash setup-ftp.sh                          # window if possible, else terminal
bash setup-ftp.sh --no-gui                 # terminal only
bash setup-ftp.sh --config-mode rewrite    # replace vsftpd.conf (default: add)
bash setup-ftp.sh --help
```

> **Heads up:** FTP is not encrypted. Passwords and files travel in clear text, so only use it on a network you trust.

## discover-shares.sh

Finds file shares on the local network and lists each one with a ready-to-paste URL. It does not need root.

It combines several methods: mDNS/Avahi advertisements, the ARP neighbor table, a ping sweep of each active `/24`, NetBIOS name lookup, and port probes for FTP (21 and 2121 by default) and SMB (139 and 445). Shares are then enumerated with anonymous `smbclient -L`, and with an anonymous or authenticated FTP listing. The machine running the script is excluded from the results, and results are grouped by device.

Results are shown in the best way your system supports:

1. A GTK window with search, Open, Copy and Rescan (needs `python3` and PyGObject)
2. A simple Zenity list (needs `zenity`)
3. Boxed terminal output, which is always printed

```bash
bash discover-shares.sh                    # full scan, including ping sweep
bash discover-shares.sh --no-sweep         # faster, skips the ping sweep
bash discover-shares.sh --no-gui           # terminal output only
bash discover-shares.sh -u USER -p PASS    # authenticated FTP listing
bash discover-shares.sh --ftp-port 21 --ftp-port 2121
```

Paste any address it prints into your file manager (`Ctrl+L`, then paste), for example `smb://192.168.1.20/home` or `ftp://192.168.1.20/`.

## Requirements

| Script | Needs |
|---|---|
| `setup-smb.sh` / `setup-ftp.sh` | Administrator rights (asked for through `pkexec` or `sudo` only when you apply), and `apt-get` or `dnf` if packages must be installed |
| Setup window (optional) | `python3` with PyGObject and GTK 3 |
| `discover-shares.sh` | `ip` (iproute2). Recommended: `nc`, `smbclient`, `curl`, `avahi-browse`, `nmblookup` |

Missing optional tools are reported, and the related step is skipped rather than failing the whole run.

## Safety notes

- Existing configuration files (`smb.conf`, `vsftpd.conf`, `/etc/fstab`) are backed up as `*.bak.<timestamp>` before changes
- Sharing your home folder and drives exposes them to anyone who can log in on your network, so use strong passwords
- The optional "remove catch-all reject rule" firewall step is off by default because it loosens the firewall
- `discover-shares.sh` actively probes hosts on your network. Only run it on networks you own or are authorized to scan

## License

Released under the [GNU General Public License v3.0](LICENSE).
