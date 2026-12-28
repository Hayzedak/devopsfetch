#!/usr/bin/env bats
# Tests for devopsfetch.sh with fake system commands (tests/stubs) first on PATH,
# so they run anywhere without root, Docker or Nginx.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${BATS_TEST_DIRNAME}/stubs:${PATH}"
  export DEVOPSFETCH_LOG="${BATS_TEST_TMPDIR}/devopsfetch.log"
  CMD="${ROOT}/devopsfetch.sh"
}

@test "no arguments prints usage and fails" {
  run "${CMD}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Usage: devopsfetch"* ]]
}

@test "unknown option fails with a message" {
  run "${CMD}" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown option: --bogus"* ]]
}

@test "help and version succeed without touching the log" {
  run "${CMD}" --help
  [ "$status" -eq 0 ]
  run "${CMD}" -V
  [ "$output" = "devopsfetch 2.0.0" ]
  [ ! -e "${DEVOPSFETCH_LOG}" ]
}

@test "ports: table with the service behind each port" {
  run "${CMD}" -p
  [ "$status" -eq 0 ]
  [[ "$output" == *"PROTO"*"ADDRESS"*"PORT"*"SERVICE"* ]]
  echo "$output" | grep -Eq '^tcp +0\.0\.0\.0 +22 +sshd$'
  echo "$output" | grep -Eq '^tcp +0\.0\.0\.0 +8080 +docker-proxy$'
  # no process info visible -> "-"
  echo "$output" | grep -Eq '^tcp +127\.0\.0\.1 +25 +-$'
}

@test "ports: tcp and udp on the same port are both listed" {
  run "${CMD}" -p
  echo "$output" | grep -Eq '^tcp .* 53 +systemd-resolve$'
  echo "$output" | grep -Eq '^udp .* 53 +systemd-resolve$'
}

@test "port 80 matches exactly, not 8080 (old grep bug)" {
  run "${CMD}" -p 80
  [ "$status" -eq 0 ]
  [[ "$output" == *"nginx"* ]]
  [[ "$output" != *"8080"* ]]
  [[ "$output" != *"docker-proxy"* ]]
}

@test "port with nothing listening says so" {
  run "${CMD}" -p 9999
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nothing is listening on port 9999"* ]]
}

@test "invalid port is rejected" {
  run "${CMD}" -p 70000
  [ "$status" -eq 1 ]
  run "${CMD}" -p abc
  [ "$status" -eq 1 ]
}

@test "nginx: one row per server block with names, listen ports and file" {
  run "${CMD}" -n
  [ "$status" -eq 0 ]
  echo "$output" | grep -Eq '^shop\.example\.com,www\.shop\.example\.com +80,\[::\]:80 +/etc/nginx/sites-enabled/shop$'
  echo "$output" | grep -Eq '^shop\.example\.com +443 +/etc/nginx/sites-enabled/shop$'
  echo "$output" | grep -Eq '^_ +8081 +/etc/nginx/sites-enabled/default$'
}

@test "nginx: domain lookup is exact" {
  run "${CMD}" -n www.shop.example.com
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | grep -c 'sites-enabled/shop')" -eq 1 ]
  run "${CMD}" -n example.com
  [[ "$output" == *"No server block has server_name example.com"* ]]
}

@test "users: login-capable accounts only, with last login" {
  run "${CMD}" -u
  [ "$status" -eq 0 ]
  echo "$output" | grep -Eq '^admin +pts/0 +10\.0\.0\.5'
  echo "$output" | grep -Eq '^root +never$'
  [[ "$output" != *"daemon"* ]]
  [[ "$output" != *"nobody"* ]]
}

@test "user lookup is exact: 'ad' is not 'admin' (old grep bug)" {
  run "${CMD}" -u ad
  [ "$status" -eq 0 ]
  [[ "$output" == *"User ad"* ]]
  [[ "$output" == *"Last login:  never"* ]]
  [[ "$output" != *"Admin User"* ]]
}

@test "unknown user fails" {
  run "${CMD}" -u nosuchuser
  [ "$status" -eq 1 ]
  [[ "$output" == *"no such user: nosuchuser"* ]]
}

@test "time range is validated and normalised for journalctl" {
  run "${CMD}" -t "2024-07-21 10:00" "2024-07-21 12:30"
  [ "$status" -eq 0 ]
  [[ "$output" == *"--since 2024-07-21 10:00:00 --until 2024-07-21 12:30:00"* ]]
  run "${CMD}" -t "not a date"
  [ "$status" -eq 1 ]
  run "${CMD}" -t
  [ "$status" -eq 1 ]
}

@test "docker: clear error when the daemon is unreachable" {
  run "${CMD}" -d
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot reach the Docker daemon"* ]]
}

@test "docker: images, containers and one container" {
  export FAKE_DOCKER=up
  run "${CMD}" -d
  [ "$status" -eq 0 ]
  [[ "$output" == *"Docker images"*"nginx"*"Docker containers"*"web"* ]]
  run "${CMD}" -d web
  [ "$status" -eq 0 ]
  run "${CMD}" -d nosuch
  [ "$status" -eq 1 ]
}

@test "monitor rejects tiny intervals" {
  run "${CMD}" --monitor 1
  [ "$status" -eq 1 ]
}

@test "monitor appends a snapshot even when some tools are missing" {
  # docker is "down": its section errors, the others still land in the log
  run timeout 2 "${CMD}" --monitor 10
  grep -q "devopsfetch snapshot" "${DEVOPSFETCH_LOG}"
  grep -q "Listening ports" "${DEVOPSFETCH_LOG}"
  grep -q "cannot reach the Docker daemon" "${DEVOPSFETCH_LOG}"
  grep -q "Users" "${DEVOPSFETCH_LOG}"
}

@test "install and uninstall refuse to run without root" {
  if [ "$(id -u)" -eq 0 ]; then skip "running as root"; fi
  run "${CMD}" --install
  [ "$status" -eq 1 ]
  [[ "$output" == *"needs root"* ]]
}
