#!/usr/bin/env bash
# devopsfetch: quick, readable answers to "what is running on this box?"
# Ports and the services behind them, Docker images/containers, Nginx virtual
# hosts, users and their last logins, and system journal activity in a time
# window. --monitor writes a snapshot to a log file on a schedule (used by the
# systemd service that --install sets up).
set -euo pipefail

VERSION="2.0.0"
LOG_FILE="${DEVOPSFETCH_LOG:-/var/log/devopsfetch.log}"
INSTALL_PATH="/usr/local/bin/devopsfetch"
DEFAULT_INTERVAL=300

usage() {
  cat << EOF
Usage: devopsfetch [OPTION] [ARG]

  -p, --port [PORT]          Listening ports and the service behind each; or one port
  -d, --docker [CONTAINER]   Docker images and containers; or one container
  -n, --nginx [DOMAIN]       Nginx server names and their listen ports; or one domain's config
  -u, --users [USER]         Users and their last login; or details for one user
  -t, --time START [END]     System journal between START and END (default: now)
                             e.g. -t "2024-07-21" "2024-07-22 12:00"  or  -t "1 hour ago"
  -m, --monitor [SECONDS]    Append a full snapshot to ${LOG_FILE} every SECONDS (default ${DEFAULT_INTERVAL})
      --install              Install to ${INSTALL_PATH} with a systemd service and log rotation
      --uninstall            Remove the service, log rotation config and binary
  -h, --help                 Show this help
  -V, --version              Show the version
EOF
}

die() { echo "devopsfetch: $*" >&2; exit 1; }
have() { command -v "$1" > /dev/null 2>&1; }
header() { printf '\n== %s ==\n' "$*"; }
# Align tab-separated rows into columns (header row first). Plain awk, so it works
# where column(1) isn't installed (it's in bsdextrautils on newer Debian/Ubuntu).
table() {
  awk -F '\t' '
    { rows[NR] = $0; for (i = 1; i <= NF; i++) if (length($i) > w[i]) w[i] = length($i); if (NF > nf) nf = NF }
    END {
      for (r = 1; r <= NR; r++) {
        n = split(rows[r], f, "\t"); out = ""
        for (i = 1; i <= n; i++) out = out (i < n ? sprintf("%-" w[i] + 2 "s", f[i]) : f[i])
        print out
      }
    }'
}

# ---- Ports --------------------------------------------------------------------

# One row per listening socket: PROTO, ADDRESS, PORT, SERVICE (process name, or "-"
# when not visible: run as root to see other users' processes)
port_rows() {
  have ss || die "ss not found (package iproute2)"
  ss -tulpnH 2> /dev/null | awk '
    {
      proto = $1; local = $5
      port = local; sub(/.*:/, "", port)
      addr = local; sub(/:[^:]*$/, "", addr)
      svc = "-"
      if (match($0, /users:\(\("[^"]+"/)) { svc = substr($0, RSTART + 9, RLENGTH - 10) }
      printf "%s\t%s\t%s\t%s\n", proto, addr, port, svc
    }' | sort -t $'\t' -k3,3n -k1,1 -k2,2 | uniq
}

list_ports() {
  header "Listening ports"
  { printf 'PROTO\tADDRESS\tPORT\tSERVICE\n'; port_rows; } | table
}

port_details() {
  local port="$1" rows
  if ! [[ "${port}" =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
    die "invalid port: ${port}"
  fi
  # Exact match on the PORT column: port 80 must not match 8080
  rows="$(port_rows | awk -F '\t' -v p="${port}" '$3 == p')"
  header "Port ${port}"
  if [[ -z "${rows}" ]]; then
    echo "Nothing is listening on port ${port}."
    return 0
  fi
  { printf 'PROTO\tADDRESS\tPORT\tSERVICE\n'; echo "${rows}"; } | table
}

# ---- Docker -------------------------------------------------------------------

require_docker() {
  have docker || die "docker not found"
  docker info > /dev/null 2>&1 || die "cannot reach the Docker daemon (are you in the docker group?)"
}

list_docker() {
  require_docker
  header "Docker images"
  docker images --format 'table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.CreatedSince}}\t{{.Size}}'
  header "Docker containers"
  docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
}

container_details() {
  local name="$1"
  require_docker
  docker inspect --type container "${name}" > /dev/null 2>&1 || die "no such container: ${name}"
  header "Container ${name}"
  docker inspect --type container --format '
Name:           {{.Name}}
Image:          {{.Config.Image}}
State:          {{.State.Status}} (started {{.State.StartedAt}})
Restart count:  {{.RestartCount}}  policy: {{.HostConfig.RestartPolicy.Name}}
Command:        {{json .Config.Cmd}}
Ports:          {{range $p, $b := .NetworkSettings.Ports}}{{$p}}{{if $b}} -> {{(index $b 0).HostPort}}{{end}}  {{end}}
Networks:       {{range $n, $c := .NetworkSettings.Networks}}{{$n}} ({{$c.IPAddress}})  {{end}}
Mounts:         {{range .Mounts}}{{.Source}} -> {{.Destination}}  {{end}}' "${name}"
}

# ---- Nginx --------------------------------------------------------------------

# The full effective config (all includes resolved), as nginx itself sees it
nginx_config() {
  have nginx || die "nginx not found"
  nginx -T 2> /dev/null || die "nginx -T failed (run as root to read the config)"
}

# One row per server block: SERVER_NAME(s), LISTEN port(s), FILE
nginx_rows() {
  nginx_config | awk '
    /^# configuration file / { file = $4; sub(/:$/, "", file); next }
    { line = $0; sub(/#.*/, "", line) }
    depth == 0 && line ~ /(^|[[:space:]])server[[:space:]]*\{/ { in_server = 1; names = ""; listens = ""; sfile = file }
    in_server && line ~ /^[[:space:]]*listen[[:space:]]/ {
      l = line; sub(/^[[:space:]]*listen[[:space:]]+/, "", l); sub(/[;[:space:]].*/, "", l)
      listens = listens (listens ? "," : "") l
    }
    in_server && line ~ /^[[:space:]]*server_name[[:space:]]/ {
      n = line; sub(/^[[:space:]]*server_name[[:space:]]+/, "", n); sub(/;.*/, "", n); gsub(/[[:space:]]+/, ",", n)
      names = names (names ? "," : "") n
    }
    {
      opens = gsub(/\{/, "{", line); closes = gsub(/\}/, "}", line)
      depth += opens - closes
      if (in_server && depth == 0 && closes > 0) {
        printf "%s\t%s\t%s\n", (names ? names : "_"), (listens ? listens : "80"), sfile
        in_server = 0
      }
    }'
}

list_nginx() {
  header "Nginx server blocks"
  { printf 'SERVER_NAME\tLISTEN\tFILE\n'; nginx_rows; } | table
}

domain_details() {
  local domain="$1" rows
  rows="$(nginx_rows | awk -F '\t' -v d="${domain}" '
    { n = split($1, names, ","); for (i = 1; i <= n; i++) if (names[i] == d) { print; next } }')"
  header "Nginx: ${domain}"
  if [[ -z "${rows}" ]]; then
    echo "No server block has server_name ${domain}."
    return 0
  fi
  { printf 'SERVER_NAME\tLISTEN\tFILE\n'; echo "${rows}"; } | table
}

# ---- Users --------------------------------------------------------------------

last_login() {
  local user="$1" out=""
  if have lastlog; then
    out="$(lastlog -u "${user}" 2> /dev/null | awk 'NR == 2 { $1 = ""; sub(/^ +/, ""); print }')"
  elif have last; then
    out="$(last -n 1 -- "${user}" 2> /dev/null | awk 'NR == 1 && NF { $1 = ""; sub(/^ +/, ""); print }')"
  fi
  # lastlog prints "**Never logged in**" for users without a login
  [[ -n "${out}" && "${out}" != *"Never logged in"* ]] && echo "${out}" || echo "never"
}

# Login-capable accounts: root plus regular users (UID >= 1000), skipping nologin shells
login_users() {
  getent passwd | awk -F: '($3 == 0 || $3 >= 1000) && $3 != 65534 && $7 !~ /(nologin|false)$/ { print $1 }'
}

list_users() {
  local user
  header "Users"
  {
    printf 'USER\tLAST_LOGIN\n'
    while IFS= read -r user; do
      printf '%s\t%s\n' "${user}" "$(last_login "${user}")"
    done < <(login_users)
  } | table
}

user_details() {
  local user="$1" entry
  # Exact lookup by name: "ad" must not match "admin"
  entry="$(getent passwd "${user}")" || die "no such user: ${user}"
  IFS=: read -r name _ uid gid gecos home shell <<< "${entry}"
  header "User ${name}"
  printf 'UID/GID:     %s/%s\nName:        %s\nHome:        %s\nShell:       %s\nGroups:      %s\nLast login:  %s\n' \
    "${uid}" "${gid}" "${gecos:--}" "${home}" "${shell}" "$(id -nG "${name}" 2> /dev/null || echo '?')" \
    "$(last_login "${name}")"
}

# ---- Time range -----------------------------------------------------------------

time_range() {
  local start="$1" end="${2:-now}"
  date -d "${start}" > /dev/null 2>&1 || die "cannot parse start time: ${start}"
  date -d "${end}" > /dev/null 2>&1 || die "cannot parse end time: ${end}"
  have journalctl || die "journalctl not found (systemd journal required)"
  header "Journal from ${start} to ${end}"
  journalctl --no-pager --since "$(date -d "${start}" '+%F %T')" --until "$(date -d "${end}" '+%F %T')"
}

# ---- Monitoring -----------------------------------------------------------------

snapshot() {
  printf '\n######## devopsfetch snapshot %s ########\n' "$(date -u '+%FT%TZ')"
  # Each section is optional: a missing tool must not stop the others
  (list_ports) 2>&1 || true
  (list_docker) 2>&1 || true
  (list_nginx) 2>&1 || true
  (list_users) 2>&1 || true
}

monitor() {
  local interval="${1:-${DEFAULT_INTERVAL}}"
  if ! [[ "${interval}" =~ ^[0-9]+$ ]] || ((interval < 10)); then
    die "interval must be a number of seconds >= 10"
  fi
  touch "${LOG_FILE}" 2> /dev/null || die "cannot write ${LOG_FILE}"
  echo "devopsfetch: writing a snapshot to ${LOG_FILE} every ${interval}s"
  while true; do
    snapshot >> "${LOG_FILE}"
    sleep "${interval}"
  done
}

# ---- Install --------------------------------------------------------------------

require_root() {
  ((EUID == 0)) || die "$1 needs root: sudo $0 $1"
}

install_self() {
  require_root --install
  # Only the tools devopsfetch reads with; Docker and Nginx are reported on if present,
  # never installed by this tool
  if have apt-get; then
    apt-get install -y --no-install-recommends iproute2 > /dev/null || true
  fi
  install -m 0755 "$(readlink -f "$0")" "${INSTALL_PATH}"
  # Root-owned, readable by the adm group (not world-writable)
  install -m 0640 -o root -g adm /dev/null "${LOG_FILE}" 2> /dev/null || install -m 0640 /dev/null "${LOG_FILE}"
  cat > /etc/logrotate.d/devopsfetch << EOF
${LOG_FILE} {
    daily
    rotate 7
    compress
    missingok
    notifempty
    copytruncate
    # /var/log is group-writable (syslog) on Ubuntu; without su logrotate skips the file
    su root adm
}
EOF
  cat > /etc/systemd/system/devopsfetch.service << EOF
[Unit]
Description=devopsfetch - periodic system snapshot to ${LOG_FILE}
After=network-online.target docker.service

[Service]
ExecStart=${INSTALL_PATH} --monitor ${DEFAULT_INTERVAL}
Restart=on-failure
RestartSec=30
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=read-only

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now devopsfetch.service
  echo "Installed ${INSTALL_PATH}; service: systemctl status devopsfetch; log: ${LOG_FILE}"
}

uninstall_self() {
  require_root --uninstall
  systemctl disable --now devopsfetch.service 2> /dev/null || true
  rm -f /etc/systemd/system/devopsfetch.service /etc/logrotate.d/devopsfetch "${INSTALL_PATH}"
  systemctl daemon-reload
  echo "Removed devopsfetch (the log ${LOG_FILE} was kept)"
}

# ---- Main -------------------------------------------------------------------------

main() {
  [[ $# -gt 0 ]] || { usage; exit 1; }
  local opt="$1" arg="${2:-}"
  case "${opt}" in
    -p | --port) if [[ -n "${arg}" ]]; then port_details "${arg}"; else list_ports; fi ;;
    -d | --docker) if [[ -n "${arg}" ]]; then container_details "${arg}"; else list_docker; fi ;;
    -n | --nginx) if [[ -n "${arg}" ]]; then domain_details "${arg}"; else list_nginx; fi ;;
    -u | --users) if [[ -n "${arg}" ]]; then user_details "${arg}"; else list_users; fi ;;
    -t | --time)
      [[ -n "${arg}" ]] || die "--time needs a start time, e.g. -t \"2024-07-21 10:00\" \"2024-07-21 12:00\""
      time_range "${arg}" "${3:-now}" ;;
    -m | --monitor) monitor "${arg}" ;;
    --install) install_self ;;
    --uninstall) uninstall_self ;;
    -h | --help) usage ;;
    -V | --version) echo "devopsfetch ${VERSION}" ;;
    *) echo "devopsfetch: unknown option: ${opt}" >&2; usage >&2; exit 1 ;;
  esac
}

main "$@"
