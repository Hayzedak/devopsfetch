# devopsfetch

[![ci](https://github.com/Hayzedak/devopsfetch/actions/workflows/ci.yml/badge.svg)](https://github.com/Hayzedak/devopsfetch/actions/workflows/ci.yml)

A single Bash script that answers "what is running on this server?" in readable tables:
listening ports and the service behind each one, Docker images and containers, Nginx
virtual hosts, users and their last logins, and the system journal for a time window.
It can also run as a systemd service that writes a snapshot to a log file every few
minutes, with log rotation.

```text
$ devopsfetch -p

== Listening ports ==
PROTO  ADDRESS        PORT  SERVICE
tcp    0.0.0.0        22    sshd
tcp    127.0.0.1      25    -
tcp    127.0.0.53%lo  53    systemd-resolve
udp    127.0.0.53%lo  53    systemd-resolve
tcp    0.0.0.0        80    nginx
tcp    [::]           80    nginx
tcp    0.0.0.0        8080  docker-proxy
```

## Usage

| Command | Shows |
|---|---|
| `devopsfetch -p` | Every listening TCP/UDP socket: address, port, process |
| `devopsfetch -p 80` | Only port 80 (exact match, so 8080 isn't included) |
| `devopsfetch -d` | Docker images and all containers |
| `devopsfetch -d web` | One container: image, state, restarts, ports, networks, mounts |
| `devopsfetch -n` | Every Nginx `server` block: server names, listen ports, config file |
| `devopsfetch -n shop.example.com` | The server blocks for one domain (exact match) |
| `devopsfetch -u` | Login-capable users and their last login |
| `devopsfetch -u alice` | One user: UID/GID, home, shell, groups, last login |
| `devopsfetch -t "2024-07-21 10:00" "2024-07-21 12:00"` | Journal entries in that window (END defaults to now; `"1 hour ago"` works too) |
| `devopsfetch --monitor 300` | Append a full snapshot to `/var/log/devopsfetch.log` every 300 s |

`-` means the process isn't visible to you. Run as root (or with `sudo`) to see processes owned by other users in `-p`, and to
read the Nginx config in `-n`. `-d` needs access to the Docker daemon (root or the
`docker` group).

## Install as a service

```bash
git clone https://github.com/Hayzedak/devopsfetch && cd devopsfetch
sudo ./devopsfetch.sh --install
systemctl status devopsfetch
sudo tail -f /var/log/devopsfetch.log
```

`--install`:

- copies the script to `/usr/local/bin/devopsfetch`
- creates `/var/log/devopsfetch.log` as `root:adm 0640`
- adds `/etc/logrotate.d/devopsfetch` (daily, keep 7, compressed)
- installs and starts `devopsfetch.service`, which runs `devopsfetch --monitor 300` with
  `NoNewPrivileges`, `PrivateTmp` and a read-only `/home`

It only installs `iproute2` (for `ss`) if needed. It **does not** install Docker or
Nginx: those are reported on when present.

Remove it with `sudo devopsfetch --uninstall` (the log is kept).

## Requirements

Bash 4+, GNU coreutils/awk, `ss` (iproute2), `getent`. Optional: `docker`, `nginx`,
`lastlog` or `last`, `journalctl`. Every section works on its own, so a missing tool
only affects its own section. In `--monitor` mode the other sections are still logged.

## Tests

```bash
bats tests/          # 19 tests, runs anywhere: no root, Docker or Nginx needed
```

The tests put fake `ss`, `nginx -T`, `docker`, `getent`, `lastlog` and `journalctl` on
`PATH` (see `tests/stubs/`), so every parser is tested against known output. That
includes the edge cases: port 80 vs 8080, user `ad` vs `admin`, tcp and udp on the
same port, nested Nginx blocks, an unreachable Docker daemon.

CI runs shellcheck and the tests, then a smoke test on a real Ubuntu runner that
installs the service, checks it's running and writing snapshots with the right log
permissions, validates the logrotate config, and uninstalls it.

## What changed in 2.0

The first version (2024) was written for the HNG internship task. Version 2.0 fixes:

- **The service restart loop.** The unit ran the script with no arguments, which printed
  "Unknown option" and exited. `Restart=always` restarted it every 10 s forever and
  filled the log. The service now runs `--monitor`, a real long-running mode.
- **Partial matches.** `-p 80` also matched 8080, and `-u ad` matched `admin`.
  Both are exact now.
- **A world-writable log** (`chmod 666`). It's now `0640 root:adm` with log rotation.
- **A hard-coded path** (`/home/hayzedak/HNG5/...`) in the unit file. It's now `/usr/local/bin`.
- **Installing servers as "dependencies".** `--install` no longer installs nginx and
  docker.io on the host.
- **Ports without services.** `netstat -tuln` (deprecated net-tools) showed no process.
  It's now `ss -tulpn` with the process name.
- **Nginx ports.** `-n` now reads the effective config (`nginx -T`, includes resolved,
  any distro layout) and shows the listen ports per server block.

## License

[MIT](LICENSE)
