#!/usr/bin/env bash

# Common container launch script.

SCRIPT_DIR="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"
COMPOSE_FILE="${SCRIPT_DIR}/internal/compose/compose.yaml"
CURRENT_HOME="${HOME}"
CURRENT_USERNAME=$(id -u -n)
CURRENT_UID=$(id -u)
CURRENT_GID=$(id -g)

if [ "${PWD}" = "${CURRENT_HOME}" ]; then
  echo "tool cannot be run from \$HOME (${CURRENT_HOME})."
  echo "Please cd into a project directory and try again."
  exit 1
fi

function with_env() {
  # provide service name and host env vars for ezch docker compose invocation
  COMPOSE_SERVICE="${COMPOSE_SERVICE}" CURRENT_USERNAME="${CURRENT_USERNAME}" CURRENT_UID="${CURRENT_UID}" CURRENT_GID="${CURRENT_GID}" CURRENT_HOME="${CURRENT_HOME}" "$@"
}

function compose_cmd() {
  # issue a docker compose command against this repo's compose file, with the
  # env vars its interpolation expects already exported by with_env
  with_env docker compose --file "${COMPOSE_FILE}" "$@"
}

# host dir for this tool's home dir.
# $HOST_TOOL_HOME is mounted as the tool's home dir inside the container.
HOST_TOOLS_HOME="${HOME}/cli-tools"
HOST_TOOL_HOME="${HOST_TOOLS_HOME}/${COMPOSE_SERVICE}"
mkdir -p "${HOST_TOOL_HOME}"

# path in container that will be set to HOME (cli tools will write their local files here). this is mounted as $HOST_TOOL_HOME
CONTAINER_TOOL_HOME="${HOME}/cli-tool"

# --- allowed-hosts: the local proxy allow-list ------------------------------
# Squid blocks ALL external network calls from the CLI tools except the hosts
# listed in ${HOST_TOOLS_HOME}/allowed-hosts (mounted into the gateway at
# /etc/squid/allowed-hosts; squid fatal-errors on a missing file, so seed
# before anything starts). forwards.txt additionally defines raw TCP port
# forwards handled by socat in the gateway. Lives next to the per-tool home
# dirs so it survives repo re-clones; per-file seeding also restores deletions.
ALLOWED_HOSTS_DIR="${HOST_TOOLS_HOME}/allowed-hosts"
ALLOWED_HOSTS_SEEDS="${SCRIPT_DIR}/internal/allowed-hosts"
if [ ! -f "${ALLOWED_HOSTS_SEEDS}/domains.txt.example" ] || [ ! -f "${ALLOWED_HOSTS_SEEDS}/ips.txt.example" ]; then
  echo "error: allow-list seeds missing in ${ALLOWED_HOSTS_SEEDS}" >&2
  exit 1
fi
ALLOWED_HOSTS_SEEDED=0
mkdir -p "${ALLOWED_HOSTS_DIR}"
for ALLOWED_HOSTS_LIST in domains ips forwards; do
  if [ ! -f "${ALLOWED_HOSTS_DIR}/${ALLOWED_HOSTS_LIST}.txt" ]; then
    cp "${ALLOWED_HOSTS_SEEDS}/${ALLOWED_HOSTS_LIST}.txt.example" "${ALLOWED_HOSTS_DIR}/${ALLOWED_HOSTS_LIST}.txt"
    ALLOWED_HOSTS_SEEDED=1
  fi
  # squid (not the host user) reads these through the bind mount, so they
  # must stay world-readable; re-chmod on every run to self-heal restores.
  chmod 644 "${ALLOWED_HOSTS_DIR}/${ALLOWED_HOSTS_LIST}.txt"
done
if [ "${ALLOWED_HOSTS_SEEDED}" -eq 1 ]; then
  cat <<EOF

------------------------------------------------------------
Seeded ${ALLOWED_HOSTS_DIR} with default allow-list file(s).

ALL external network calls made by the LLM CLI tools are
blocked by the Squid proxy, EXCEPT for the hosts and TCP
port forwards listed in this directory:

  ${ALLOWED_HOSTS_DIR}/domains.txt   (domains, one per line)
  ${ALLOWED_HOSTS_DIR}/ips.txt       (IPs or CIDRs, one per line)
  ${ALLOWED_HOSTS_DIR}/forwards.txt  (raw TCP forwards: port:host:port)

Edit those files, then apply with:
  ${COMPOSE_SERVICE} :restart-gateway
------------------------------------------------------------
Press Enter to acknowledge...
EOF
  # Wait for Enter only when a human is attached; skip non-interactive runs.
  [ -t 0 ] && read -r _ || true
fi

# --- :doctor ---------------------------------------------------------------
# Verifies that this directory can build and run on the current host, so it can
# be copied/cloned to a new machine and work without extra setup.
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_CYAN=''
fi

DOCTOR_FAILURES=0
DOCTOR_WARNINGS=0

doctor_ok()   { printf '  %s[ ok ]%s %s\n' "${C_GREEN}"  "${C_RESET}" "$*"; }
doctor_info() { printf '  %s[info]%s %s\n' "${C_CYAN}"   "${C_RESET}" "$*"; }
doctor_warn() { printf '  %s[warn]%s %s\n' "${C_YELLOW}" "${C_RESET}" "$*"; DOCTOR_WARNINGS=$((DOCTOR_WARNINGS + 1)); }
doctor_fail() { printf '  %s[fail]%s %s\n' "${C_RED}"    "${C_RESET}" "$*"; DOCTOR_FAILURES=$((DOCTOR_FAILURES + 1)); }

# Pick the container runtime: explicit override wins, else first found on PATH.
detect_runtime() {
  if [ -n "${CLI_TOOLS_RUNTIME:-}" ]; then
    printf '%s' "${CLI_TOOLS_RUNTIME}"
    return
  fi
  local c
  for c in docker podman nerdctl; do
    if command -v "${c}" >/dev/null 2>&1; then
      printf '%s' "${c}"
      return
    fi
  done
}

# Host-side reachability check for a build host. Note: the sandbox proxy does
# NOT cover image builds, so builds need direct egress (or a build proxy).
check_build_host() {
  if command -v curl >/dev/null 2>&1; then
    if curl -fsS -o /dev/null --max-time 8 "https://$1" >/dev/null 2>&1; then
      doctor_ok "build egress: $1"
    else
      doctor_warn "cannot reach $1; image builds may fail (set a build proxy if you are behind one)"
    fi
  fi
}

run_doctor() {
  printf '%scli-tools doctor%s\n' "${C_BOLD}" "${C_RESET}"
  printf '  service: %s\n' "${COMPOSE_SERVICE}"
  printf '  repo:    %s\n' "${SCRIPT_DIR}"
  printf '  host:    %s\n\n' "$(uname -s)"

  # 1. Host user. The image is built for this uid/gid/home at build time.
  if [ -z "${CURRENT_USERNAME}" ] || [ "${CURRENT_USERNAME}" = "I have no name!" ]; then
    doctor_fail "no username for uid ${CURRENT_UID}; the image build needs one for useradd"
  elif printf '%s' "${CURRENT_USERNAME}" | grep -qE '^[a-z][-a-z0-9]*$'; then
    doctor_ok "host user ${CURRENT_USERNAME} (${CURRENT_UID}:${CURRENT_GID}), home ${CURRENT_HOME}"
  else
    doctor_warn "username '${CURRENT_USERNAME}' may be rejected by useradd (it expects ^[a-z][-a-z0-9]*\$)"
  fi

  # 2. Tools refuse to run from $HOME.
  if [ "${PWD}" = "${CURRENT_HOME}" ]; then
    doctor_fail "you are in \$HOME; tools refuse to run there (cd into a project dir)"
  else
    doctor_ok "working dir is not \$HOME (${PWD})"
  fi

  # 3. Per-tool data dir (mounted as the tool's HOME).
  if [ -w "${HOST_TOOL_HOME}" ]; then
    doctor_ok "tool home is writable: ${HOST_TOOL_HOME}"
  else
    doctor_fail "tool home is not writable: ${HOST_TOOL_HOME}"
  fi

  # 4. Container runtime + compose.
  local runtime
  runtime="$(detect_runtime)"
  if [ -n "${runtime}" ] && ! command -v "${runtime}" >/dev/null 2>&1; then
    doctor_fail "runtime '${runtime}' not found on PATH"
    runtime=""
  fi
  if [ -z "${runtime}" ]; then
    doctor_fail "no container runtime found (looked for docker, podman, nerdctl; override with CLI_TOOLS_RUNTIME)"
  elif [ -n "${runtime}" ]; then
    doctor_ok "runtime: ${runtime}"
    if "${runtime}" info >/dev/null 2>&1; then
      doctor_ok "${runtime} daemon reachable"
    else
      doctor_fail "cannot talk to the ${runtime} daemon (is it running, and are you permitted?)"
    fi

    if "${runtime}" compose version >/dev/null 2>&1; then
      local compose_ver
      compose_ver="$("${runtime}" compose version --short 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1)"
      if [ -z "${compose_ver}" ]; then
        doctor_warn "could not parse the 'compose version' output"
      else
        local major="${compose_ver%%.*}" minor="${compose_ver#*.}"
        if [ "${major}" -gt 2 ] || { [ "${major}" -eq 2 ] && [ "${minor}" -ge 24 ]; }; then
          doctor_ok "compose v${compose_ver} (supports --env-from-file)"
        else
          doctor_warn "compose v${compose_ver} is older than 2.24; --env-from-file (${HOST_TOOL_HOME}/.env) will not work"
        fi
      fi
    else
      doctor_fail "${runtime} compose (v2 plugin) is not available"
    fi
  fi

  # 5. The compose file parses.
  if [ -n "${runtime}" ]; then
    if with_env "${runtime}" compose --file "${COMPOSE_FILE}" config >/dev/null 2>&1; then
      doctor_ok "compose file validates"
    else
      doctor_fail "compose file failed to validate (${COMPOSE_FILE})"
    fi
  fi

  # 6. Is the tool's image already built?
  if [ -n "${runtime}" ] && "${runtime}" compose version >/dev/null 2>&1; then
    if with_env "${runtime}" compose --file "${COMPOSE_FILE}" images "${COMPOSE_SERVICE}" 2>/dev/null | grep -q "${COMPOSE_SERVICE}"; then
      doctor_ok "image for '${COMPOSE_SERVICE}' is built"
    else
      doctor_info "image for '${COMPOSE_SERVICE}' is not built yet; run '${COMPOSE_SERVICE} :build'"
    fi
  fi

  # 7. SELinux: bind-mount writes need a label relabel.
  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    doctor_warn "SELinux is enforcing; bind-mount writes may be denied. Add ':Z' to the volumes in launch.sh, or run with --security-opt label=disable."
  elif [ -r /sys/fs/selinux/enforce ] && [ "$(cat /sys/fs/selinux/enforce 2>/dev/null)" = "1" ]; then
    doctor_warn "SELinux is enforcing; bind-mount writes may be denied (add ':Z' to the volumes in launch.sh)."
  fi

  # 8. Interactive TTY (docker compose run -it needs one).
  if [ -t 0 ] && [ -t 1 ]; then
    doctor_ok "interactive TTY"
  else
    doctor_warn "no TTY; 'docker compose run -it' needs one (fine for :build/:doctor)"
  fi

  # 9. Wrappers on PATH.
  case ":${PATH}:" in
    *":${CURRENT_HOME}/bin:"*) doctor_ok "\$HOME/bin is on PATH" ;;
    *) doctor_warn "\$HOME/bin is not on PATH; symlink a tool there (or add it to PATH)" ;;
  esac
  if command -v "${COMPOSE_SERVICE}" >/dev/null 2>&1; then
    doctor_ok "'${COMPOSE_SERVICE}' resolves on PATH"
  else
    doctor_info "'${COMPOSE_SERVICE}' is not on PATH; run it as ./${COMPOSE_SERVICE}"
  fi

  # 10. Build egress (host-side; the sandbox proxy does not cover builds).
  if [ -n "${HTTPS_PROXY:-}${https_proxy:-}${HTTP_PROXY:-}${http_proxy:-}" ]; then
    doctor_info "host proxy env is set; docker build may need the same (see ~/.docker/config.json or --build-arg)"
  fi
  if command -v curl >/dev/null 2>&1; then
    check_build_host github.com
    check_build_host registry.npmjs.org
  else
    doctor_info "curl not found; skipping build-egress check"
  fi

  # 11. Optional conveniences.
  if [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ]; then
    doctor_ok "ssh-agent socket present (will be mounted)"
  else
    doctor_info "no ssh-agent socket; git over ssh will not use your agent"
  fi
  if [ -f "${CURRENT_HOME}/.gitconfig" ]; then
    doctor_ok "~/.gitconfig present (will be mounted read-only)"
  else
    doctor_info "no ~/.gitconfig; git commits will use container defaults"
  fi

  printf '\n'
  if [ "${DOCTOR_FAILURES}" -gt 0 ]; then
    printf '%s%d failure(s), %d warning(s). Fix the failures above and re-run :doctor.%s\n' \
      "${C_BOLD}" "${DOCTOR_FAILURES}" "${DOCTOR_WARNINGS}" "${C_RESET}"
    exit 1
  fi
  printf '%sall checks passed (%d warning(s)).%s\n' "${C_BOLD}" "${DOCTOR_WARNINGS}" "${C_RESET}"
  exit 0
}

# --- shared run args --------------------------------------------------------
# Mounts/env shared by the normal launch path and ':shell'. Defined before the
# meta-command dispatch so ':shell' can reuse them.
SSH_MOUNT=()
if [ -n "${SSH_AUTH_SOCK:-}" ]; then
  SSH_MOUNT=(
    --volume "${SSH_AUTH_SOCK}:/tmp/ssh-agent.sock"
    --env "SSH_AUTH_SOCK=/tmp/ssh-agent.sock"
  )
fi

GIT_MOUNT=()
if [ -f "${HOME}/.gitconfig" ]; then
  GIT_MOUNT=(--volume "${HOME}/.gitconfig:/etc/gitconfig:ro")
fi

ENV_FILE=()
if [ -f "${HOST_TOOL_HOME}/.env" ]; then
  ENV_FILE=(--env-from-file "${HOST_TOOL_HOME}/.env")
fi

RUN_ARGS=(
  --service-ports
  --user "${CURRENT_UID}:${CURRENT_GID}"
  --volume "${PWD}:${PWD}"
  --volume "${HOST_TOOL_HOME}:${CONTAINER_TOOL_HOME}"
  --env HOME="${CONTAINER_TOOL_HOME}"
  "${ENV_FILE[@]}"
  "${GIT_MOUNT[@]}"
  "${SSH_MOUNT[@]}"
)

case "$1" in
  :build)
    echo "Building ${COMPOSE_SERVICE}..."
    compose_cmd build ${COMPOSE_SERVICE}
    exit 0
    ;;
  :build-verbose)
    echo "Building ${COMPOSE_SERVICE}..."
    compose_cmd build ${COMPOSE_SERVICE} --progress plain
    exit 0
    ;;
  :rebuild)
    echo "Rebuilding ${COMPOSE_SERVICE}..."
    compose_cmd build ${COMPOSE_SERVICE} --no-cache
    exit 0
    ;;
  :upgrade)
    # perform an upgrade by re-running just the cli tool install layer
    echo "Upgrading ${COMPOSE_SERVICE}..."
    compose_cmd build ${COMPOSE_SERVICE} --build-arg UPGRADE_CACHE_BUST=$(date +%s)
    exit 0
    ;;
  :shell)
    echo "Entering shell..."
    compose_cmd run --rm -it "${RUN_ARGS[@]}" --entrypoint /bin/bash ${COMPOSE_SERVICE}
    exit 0
    ;;
  :exec)
    echo "Entering exec into ${COMPOSE_SERVICE}..."
    IDS=$(docker ps --filter "label=com.docker.compose.service=${COMPOSE_SERVICE}" --filter "status=running" --quiet)
    COUNT=$(printf '%s\n' "${IDS}" | grep -c .)
    case "${COUNT}" in
      1)
        FIRST_ID=$(printf '%s\n' "${IDS}" | head -n1)
        docker exec -it "${FIRST_ID}" /bin/bash
        ;;
      0)
        echo "${COMPOSE_SERVICE} is not currently running."
        echo "Launch it first, or use ':shell' to start a fresh container."
        ;;
      *)
        echo "${COUNT} instances of ${COMPOSE_SERVICE} are running; can't pick one:"
        printf '%s\n' "${IDS}"
        echo "Stop the extras and try again."
        ;;
    esac
    exit 0
    ;;
  :watch)
    echo "Tailing http proxy requests..."
    compose_cmd exec gateway lnav /var/log/squid/access.log
    exit 0
    ;;
  :restart-gateway)
    echo "Restarting gateway (re-reads ${ALLOWED_HOSTS_DIR})..."
    compose_cmd restart gateway
    exit 0
    ;;
  :doctor)
    run_doctor
    ;;
  :help)
    echo "Meta commands: :doctor, :build, :build-verbose, :rebuild, :upgrade, :shell, :exec, :watch, :restart-gateway"
    exit 0
    ;;
  *)
    # No meta-command, so we proceed as normal with "$@" intact
    ;;
esac

compose_cmd run --rm -it "${RUN_ARGS[@]}" "${COMPOSE_SERVICE}" "$@"

# docker compose --file "${COMPOSE_FILE}" stop gateway
