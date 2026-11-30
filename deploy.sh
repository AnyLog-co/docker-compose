#!/usr/bin/env bash
# deploy.sh — AnyLog node lifecycle manager
# Usage: bash deploy.sh <command> [OPTIONS]
# Run:   bash deploy.sh help

# ──────────────────────────────────────────────
# Defaults  (override via environment or flags)
# ──────────────────────────────────────────────
IS_MANUAL="${IS_MANUAL:-false}"
ANYLOG_TYPE="${ANYLOG_TYPE:-anylog-generic}"
TAG="${TAG:-1.4.2604}"
IMAGE="${IMAGE:-anylogco/anylog-network}"
TEST_CONN="${TEST_CONN:-}"
NODE_NAME="${NODE_NAME:-}"
CONTAINER_NAME="${CONTAINER_NAME:-}"
LICENSE_KEY="${LICENSE_KEY:-}"
LICENSE_KEY_PROVIDED=false
PROMPT_LICENSE="${PROMPT_LICENSE:-true}"

# ──────────────────────────────────────────────
# Helpers
# ──────────────────────────────────────────────
die() { echo "ERROR: $1" >&2; exit "${2:-1}"; }

# Resolve short-form aliases  (operator / operator1 → anylog-operator1)
_resolve_type() {
  case "$ANYLOG_TYPE" in
    operator) ANYLOG_TYPE="anylog-operator1" ;;
    generic|master|operator1|operator2|query|publisher|standalone-operator|standalone-publisher)
      ANYLOG_TYPE="anylog-${ANYLOG_TYPE}" ;;
  esac
}

# Detect container runtime
_detect_runtime() {
  if command -v podman >/dev/null 2>&1; then
    CONTAINER_CMD="podman"
  else
    CONTAINER_CMD="docker"
  fi

  if command -v podman-compose >/dev/null 2>&1; then
    DOCKER_COMPOSE_CMD="podman-compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    DOCKER_COMPOSE_CMD="docker-compose"
  else
    DOCKER_COMPOSE_CMD="docker compose"
  fi
}

# Detect platform
_detect_platform() {
  UNAME_M=$(uname -m)
  case "$UNAME_M" in
    x86_64)          DOCKER_PLATFORM="linux/amd64" ;;
    aarch64|arm64)   DOCKER_PLATFORM="linux/arm64" ;;
    *)               die "Unsupported architecture: ${UNAME_M}" ;;
  esac
  export DOCKER_PLATFORM
  export ANYLOG_UID=$(id -u)
  export ANYLOG_GID=$(id -g)
}

# Load IMAGE, NODE_NAME, and CONTAINER_NAME from config files
_load_configs() {
  local formatted_file="docker-makefiles/${ANYLOG_TYPE}/formatted_node_configs.env"
  local source_file="docker-makefiles/${ANYLOG_TYPE}/node_configs.env"
  local cfg_file

  # Prefer formatted (post-run, has resolved CONTAINER_NAME); fall back to source on first run
  if [[ -f "$formatted_file" ]]; then
    cfg_file="$formatted_file"
  elif [[ -f "$source_file" ]]; then
    cfg_file="$source_file"
  else
    die "Missing configuration file(s) for '${ANYLOG_TYPE}'"
  fi

  IMAGE=$(grep -m1 '^IMAGE=' "$cfg_file" | cut -d= -f2- | tr -d '"\r')
  NODE_NAME=$(grep -m1 '^NODE_NAME=' "$cfg_file" | cut -d= -f2- | tr -d '"\r')
  CONTAINER_NAME=$(grep -m1 '^CONTAINER_NAME=' "$cfg_file" | cut -d= -f2- | tr -d '"\r')

  # TARGET_NAME is what Docker actually uses — NODE_NAME wins if set, else CONTAINER_NAME
  TARGET_NAME="${NODE_NAME:-${CONTAINER_NAME}}"
}

# Resolve TEST_CONN if not set
_resolve_test_conn() {
  if [[ -z "$TEST_CONN" ]]; then
    local cfg_file="docker-makefiles/${ANYLOG_TYPE}/formatted_node_configs.env"
    [[ -f "$cfg_file" ]] || cfg_file="docker-makefiles/${ANYLOG_TYPE}/node_configs.env"
    local rest_port
    rest_port=$(grep -m1 '^ANYLOG_REST_PORT=' "$cfg_file" 2>/dev/null | cut -d= -f2- | tr -d '"\r' || echo "32549")
    TEST_CONN="127.0.0.1:${rest_port}"
  fi
}

# Validate that ANYLOG_TYPE directory exists
_check_configs() {
  [[ -n "$ANYLOG_TYPE" ]] || die "ANYLOG_TYPE is required"
  [[ -d "docker-makefiles/${ANYLOG_TYPE}" ]] || \
    die "Missing directory 'docker-makefiles/${ANYLOG_TYPE}' — run 'bash deploy.sh help' for valid types"
}

_get_config_value() {
  local file="$1"
  local key="$2"
  grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- | tr -d '"\r' || true
}

_resolve_scripts_volume() {
  local cfg_file="docker-makefiles/${ANYLOG_TYPE}/formatted_node_configs.env"
  [[ -f "$cfg_file" ]] || cfg_file="docker-makefiles/${ANYLOG_TYPE}/node_configs.env"
  local deployments_repo
  deployments_repo=$(_get_config_value "$cfg_file" "DEPLOYMENTS_REPO")

  SCRIPT_VOLUME_ARGS=()
  SCRIPT_VOLUME_DRY_RUN=""
  if [[ -n "$deployments_repo" && -d "$deployments_repo" ]]; then
    SCRIPT_VOLUME_ARGS=(-v "${deployments_repo}:/app/deployment-scripts")
    SCRIPT_VOLUME_DRY_RUN="-v ${deployments_repo}:/app/deployment-scripts"
  fi
}

DOCKER_COMPOSE_FILE="docker-makefiles/docker-compose-files/${ANYLOG_TYPE}-docker-compose.yaml"

# ──────────────────────────────────────────────
# Parse flags  (--is-manual, --type, --tag, etc.)
# ──────────────────────────────────────────────
COMMAND="${1:-help}"
shift || true

while [[ $# -gt 0 ]]; do
  case "$1" in
    --type|-t)        ANYLOG_TYPE="$2";  shift 2 ;;
    --tag)            TAG="$2";          shift 2 ;;
    --image)          IMAGE="$2";        shift 2 ;;
    --node-name)      NODE_NAME="$2";    shift 2 ;;
    --test-conn)      TEST_CONN="$2";    shift 2 ;;
    --license-key)    LICENSE_KEY="$2"; LICENSE_KEY_PROVIDED=true; shift 2 ;;
    --prompt-license) PROMPT_LICENSE="true"; shift ;;
    --manual)         IS_MANUAL="true";  shift   ;;
    --no-manual)      IS_MANUAL="false"; shift   ;;
    *) die "Unknown option: $1" ;;
  esac
done

# Apply alias resolution and common setup
_resolve_type
_detect_runtime
_detect_platform
DOCKER_COMPOSE_FILE="docker-makefiles/docker-compose-files/${ANYLOG_TYPE}-docker-compose.yaml"

# ──────────────────────────────────────────────
# Commands
# ──────────────────────────────────────────────

cmd_login() {
  echo "Note: this will replace any existing ${CONTAINER_CMD} credentials for docker.io with AnyLog's login."
  echo "If you need to restore your previous credentials afterward, run '${CONTAINER_CMD} login docker.io' again with your own username and password/token."
  read -r -p "To continue type 'confirm': " user_confirm

  if [[ "${user_confirm}" == "confirm" ]]; then
      DOCKER_USER="anyloguser"
    if [[ "${DOCKER_LOGIN}" == *:* ]]; then
      DOCKER_USER="${DOCKER_LOGIN%%:*}"
      DOCKER_LOGIN="${DOCKER_LOGIN#*:}"
    fi
    echo ${CONTAINER_CMD} login docker.io -u "${DOCKER_USER}" -p "${DOCKER_LOGIN}"
    ${CONTAINER_CMD} login docker.io -u "${DOCKER_USER}" -p "${DOCKER_LOGIN}"
    echo "Docker Hub credentials for docker.io have been updated to AnyLog's account."

  else
    echo "Login cancelled — no credentials were changed."
  fi
}


cmd_pull() {
  _check_configs
  _load_configs
  echo "Pulling ${IMAGE}:${TAG}..."
  ${CONTAINER_CMD} pull "docker.io/${IMAGE}:${TAG}"
}

cmd_dry_run() {
  _check_configs
  _load_configs
  if [[ "$IS_MANUAL" == "false" ]]; then
    echo "Dry Run ${ANYLOG_TYPE} - ${TARGET_NAME}"
    bash docker-makefiles/build_docker_compose.sh "${ANYLOG_TYPE}" "${TAG}"
  elif [[ "${IS_MANUAL}" == "true" ]]; then
    local single_file="docker-makefiles/${ANYLOG_TYPE}/node_configs.env"
    _resolve_scripts_volume

    echo "Manual mode — docker run command:"
    echo ""
    echo "  ${CONTAINER_CMD} run -it -d --detach-keys=ctrl-d \\"
    echo "    --name ${TARGET_NAME} \\"
    echo "    --network host \\"
    echo "    --env-file ${single_file} \\"
    echo "    -v ${TARGET_NAME}-anylog:/app/AnyLog-Network/anylog \\"
    echo "    -v ${TARGET_NAME}-blockchain:/app/AnyLog-Network/blockchain \\"
    echo "    -v ${TARGET_NAME}-data:/app/AnyLog-Network/data \\"
    [[ -n "${SCRIPT_VOLUME_DRY_RUN}" ]] && echo "    ${SCRIPT_VOLUME_DRY_RUN} \\"
    echo "    --restart always \\"
    echo "    ${IMAGE}:${TAG}"
    echo ""
  else
    echo "Dry Run skipped (manual mode)"
    bash docker-makefiles/prep_configs.sh "${ANYLOG_TYPE}"
  fi
}

cmd_up() {
  _check_configs
  _load_configs
  cmd_license_check
  cmd_dry_run

  # -e flag is only valid for `docker run`; docker compose reads LICENSE_KEY from the env file
  # array keeps the key in one argument (it contains spaces and quotes)
  local license_flag=()
  [[ -n "${LICENSE_KEY}" ]] && license_flag=(-e "LICENSE_KEY=${LICENSE_KEY}")

  if [[ "$IS_MANUAL" == "true" ]]; then
    echo "Deploying ${ANYLOG_TYPE} [manual / docker run]"
    local single_file="docker-makefiles/${ANYLOG_TYPE}/node_configs.env"
    _resolve_scripts_volume

    ${CONTAINER_CMD} run -it -d --detach-keys=ctrl-d \
      --name "${TARGET_NAME}" \
      --network host \
      --env-file "${single_file}" \
      "${license_flag[@]}" \
      -v "${TARGET_NAME}-anylog:/app/AnyLog-Network/anylog" \
      -v "${TARGET_NAME}-blockchain:/app/AnyLog-Network/blockchain" \
      -v "${TARGET_NAME}-data:/app/AnyLog-Network/data" \
      "${SCRIPT_VOLUME_ARGS[@]}" \
      --restart always \
      "${IMAGE}:${TAG}"
  else
    echo "Deploying ${ANYLOG_TYPE} - ${TARGET_NAME}"
    ${DOCKER_COMPOSE_CMD} -f "${DOCKER_COMPOSE_FILE}"  up -d
  fi
}

cmd_down() {
  _check_configs
  _load_configs
  if [[ "$IS_MANUAL" == "true" ]]; then
    echo "Stopping ${TARGET_NAME} [manual]"
    ${CONTAINER_CMD} stop "${TARGET_NAME}" && ${CONTAINER_CMD} rm "${TARGET_NAME}"
  else
    echo "Stopping ${ANYLOG_TYPE} - ${TARGET_NAME}"
    ${DOCKER_COMPOSE_CMD} -f "${DOCKER_COMPOSE_FILE}"  down
  fi
}

cmd_clean() {
  _check_configs
  _load_configs
  if [[ "$IS_MANUAL" == "true" ]]; then
    echo "Stopping + removing volumes: ${TARGET_NAME} [manual]"
    ${CONTAINER_CMD} stop "${TARGET_NAME}" && ${CONTAINER_CMD} rm "${TARGET_NAME}"
    ${CONTAINER_CMD} volume rm \
      "${TARGET_NAME}-anylog" \
      "${TARGET_NAME}-blockchain" \
      "${TARGET_NAME}-data" \
      "${TARGET_NAME}-local-scripts" 2>/dev/null || true
  else
    echo "Stopping + removing volumes: ${ANYLOG_TYPE} - ${TARGET_NAME}"
    echo ${DOCKER_COMPOSE_CMD} -f "${DOCKER_COMPOSE_FILE}"  down -v
    ${DOCKER_COMPOSE_CMD} -f "${DOCKER_COMPOSE_FILE}"  down -v
  fi
  bash docker-makefiles/clean_configs.sh "${ANYLOG_TYPE}"
}

cmd_clean_all() {
  _check_configs
  _load_configs
  if [[ "$IS_MANUAL" == "true" ]]; then
    echo "Stopping + removing volumes + image: ${TARGET_NAME} [manual]"
    ${CONTAINER_CMD} stop "${TARGET_NAME}" && ${CONTAINER_CMD} rm "${TARGET_NAME}"
    ${CONTAINER_CMD} volume rm \
      "${TARGET_NAME}-anylog" \
      "${TARGET_NAME}-blockchain" \
      "${TARGET_NAME}-data" \
      "${TARGET_NAME}-local-scripts" 2>/dev/null || true
    ${CONTAINER_CMD} rmi "${IMAGE}:${TAG}" 2>/dev/null || true
  else
    echo "Stopping + removing volumes + image: ${ANYLOG_TYPE} - ${TARGET_NAME}"
    ${DOCKER_COMPOSE_CMD} -f "${DOCKER_COMPOSE_FILE}"  down -v --rmi all
  fi
  bash docker-makefiles/clean_configs.sh "${ANYLOG_TYPE}"
}

cmd_logs() {
  _check_configs; _load_configs
  ${CONTAINER_CMD} logs "${TARGET_NAME}"
}

cmd_logs_f() {
  _check_configs; _load_configs
  ${CONTAINER_CMD} logs -f "${TARGET_NAME}"
}

cmd_attach() {
  _check_configs; _load_configs
  ${CONTAINER_CMD} attach --detach-keys=ctrl-d "${TARGET_NAME}"
}

cmd_exec() {
  _check_configs; _load_configs
  ${CONTAINER_CMD} exec -it "${TARGET_NAME}" /bin/bash
}

cmd_exec_root() {
  _check_configs; _load_configs
  ${CONTAINER_CMD} exec -u root -it "${TARGET_NAME}" /bin/bash
}

# ──────────────────────────────────────────────
# License Key logic
# ──────────────────────────────────────────────
# Precedence:
#   1. --license-key (e.g. `make up LICENSE_KEY=...`) — used for this run only, node_configs.env is not changed
#   2. LICENSE_KEY already set in the environment
#   3. LICENSE_KEY in docker-makefiles/<type>/node_configs.env
#   4. Interactive prompt (only when PROMPT_LICENSE=true and a terminal is available) — saved to node_configs.env
cmd_license_check() {
  local single_file="docker-makefiles/${ANYLOG_TYPE}/node_configs.env"
  local license_prompted=false

  case "${PROMPT_LICENSE}" in
    true|True|TRUE|1|yes|Yes|YES) PROMPT_LICENSE="true" ;;
    *) PROMPT_LICENSE="false" ;;
  esac

  # ── Fall back to node_configs.env when no key was passed in ───────
  if [[ -z "${LICENSE_KEY}" && -f "${single_file}" ]]; then
    # Read raw: _get_config_value strips ALL double quotes, which breaks the JSON inside the key
    LICENSE_KEY=$(grep -m1 '^LICENSE_KEY=' "$single_file" | cut -d= -f2- | tr -d '\r')
  fi

  LICENSE_KEY="${LICENSE_KEY#\"}" ; LICENSE_KEY="${LICENSE_KEY%\"}"
  LICENSE_KEY="${LICENSE_KEY#\'}" ; LICENSE_KEY="${LICENSE_KEY%\'}"

  # ── Still missing — prompt if allowed, otherwise stop ─────────────
  if [[ -z "${LICENSE_KEY}" ]]; then
    if [[ "${PROMPT_LICENSE}" == "true" ]] && [[ -t 0 || -r /dev/tty ]]; then
      echo "A license key is required to deploy AnyLog."
      read -r -p "License Key: " LICENSE_KEY </dev/tty
      license_prompted=true
    fi
  fi

  [[ -n "${LICENSE_KEY}" ]] || die "Missing license key, cannot deploy AnyLog. Set LICENSE_KEY in ${single_file} or pass LICENSE_KEY=<key> to make (--license-key <key> for deploy.sh)."

  export LICENSE_KEY

  # ── Save a prompted key to node_configs.env so it isn't asked for again ──
  if [[ "${license_prompted}" == "true" && -f "${single_file}" ]]; then
    if grep -q '^LICENSE_KEY=' "${single_file}"; then
      # escape sed replacement metacharacters (&, |, \) in the key
      local escaped_key
      escaped_key=$(printf '%s' "${LICENSE_KEY}" | sed -e 's/[\\&|]/\\&/g')
      if sed --version >/dev/null 2>&1; then
        sed -i "s|^LICENSE_KEY=.*|LICENSE_KEY=${escaped_key}|" "${single_file}"
      else
        sed -i '' "s|^LICENSE_KEY=.*|LICENSE_KEY=${escaped_key}|" "${single_file}"
      fi
    else
      printf 'LICENSE_KEY=%s\n' "${LICENSE_KEY}" >> "${single_file}"
    fi
  fi
}

# ──────────────────────────────────────────────
# Testing
# ──────────────────────────────────────────────
_curl_anylog() {
  local cmd="$1"
  curl -s -X POST "http://${TEST_CONN}" \
    -H "Content-Type: application/json" \
    -d "{\"command\": \"${cmd}\", \"User-Agent\": \"AnyLog/1.23\"}" \
    -w "\n\n"
}

cmd_test_status() {
  _check_configs; _load_configs; _resolve_test_conn
  echo "Check Status: ${TEST_CONN}"
  _curl_anylog "get status where format=json"
}

cmd_test_node() {
  _check_configs; _load_configs; _resolve_test_conn
  echo "Test Node: ${TEST_CONN}"
  _curl_anylog "test node"
}

cmd_test_network() {
  _check_configs; _load_configs; _resolve_test_conn
  echo "Test Network: ${TEST_CONN}"
  _curl_anylog "test network"
}

cmd_full_test() {
  cmd_test_status
  cmd_test_node
  cmd_test_network
}

cmd_check_processes() {
  _check_configs; _load_configs; _resolve_test_conn
  echo "Active/Inactive Services: ${TEST_CONN}"
  _curl_anylog "get processes"
}

# ──────────────────────────────────────────────
# check-vars / help
# ──────────────────────────────────────────────
cmd_check_vars() {
  _load_configs 2>/dev/null || true
  _resolve_test_conn 2>/dev/null || true
  printf "%-22s %-30s %s\n" "Variable" "Default" "Value"
  printf "%-22s %-30s %s\n" "--------" "-------" "-----"
  printf "%-22s %-30s %s\n" "IS_MANUAL"          "false"                    "$IS_MANUAL"
  printf "%-22s %-30s %s\n" "ANYLOG_TYPE"         "anylog-generic"           "$ANYLOG_TYPE"
  printf "%-22s %-30s %s\n" "IMAGE"               "anylogco/anylog-network"  "$IMAGE"
  printf "%-22s %-30s %s\n" "NODE_NAME"           ""                         "${NODE_NAME:-}"
  printf "%-22s %-30s %s\n" "CONTAINER_NAME"      ""                         "${CONTAINER_NAME:-}"
  printf "%-22s %-30s %s\n" "TARGET_NAME"         ""                         "${TARGET_NAME:-}"
  printf "%-22s %-30s %s\n" "TAG"                 "pre-develop"              "$TAG"
  printf "%-22s %-30s %s\n" "TEST_CONN"           "127.0.0.1:<rest-port>"    "$TEST_CONN"
}

cmd_help() {
  cat <<EOF

Usage: bash deploy.sh <command> [OPTIONS]

Commands:
  login                 Log into Docker Hub
  pull                  Pull image from Docker Hub
  dry-run               Generate docker-compose.yaml (skipped in manual mode)
  up                    Start AnyLog instance
  down                  Stop AnyLog instance
  clean                 Stop and remove volumes
  clean-all             Stop, remove volumes and image
  logs                  View container logs
  logs-f                Follow container logs
  attach                Attach to container (ctrl-d to detach)
  exec                  Shell into container (anylog user)
  exec-root             Shell into container (root)
  full-test             Run test-status + test-node + test-network
  test-status           GET status from node
  test-node             Test node configuration
  test-network          Test network connectivity
  check-processes       List active/inactive services
  check-vars            Show resolved variable values
  help                  Show this message

Options:
  --type,  -t <type>    Node type (generic, master, operator, operator1, operator2,
                        query, publisher, standalone-operator, standalone-publisher)
  --tag       <tag>     Image tag              (default: pre-develop)
  --image     <image>   Image repo             (default: anylogco/anylog-network)
  --node-name <name>    Override container name
  --test-conn <ip:port> REST endpoint for test commands
  --license-key <key>   License key for this run (overrides LICENSE_KEY in node_configs.env)
  --prompt-license      Prompt for a license key if none is passed or set in node_configs.env
  --manual              Use docker run instead of docker compose
  --no-manual           Use docker compose (default)

Examples:
  bash deploy.sh up --type operator
  bash deploy.sh up --type operator --manual
  bash deploy.sh down --type anylog-operator1
  bash deploy.sh full-test --test-conn 192.168.1.10:32149
  bash deploy.sh exec-root --type master
  bash deploy.sh check-vars --type query

EOF
}

# ──────────────────────────────────────────────
# Dispatch
# ──────────────────────────────────────────────
case "$COMMAND" in
  login)            cmd_login ;;
  pull)             cmd_pull ;;
  dry-run)          cmd_dry_run ;;
  up)               cmd_up ;;
  down)             cmd_down ;;
  clean)            cmd_clean ;;
  clean-all)        cmd_clean_all ;;
  logs)             cmd_logs ;;
  logs-f)           cmd_logs_f ;;
  attach)           cmd_attach ;;
  exec)             cmd_exec ;;
  exec-root)        cmd_exec_root ;;
  full-test)        cmd_full_test ;;
  test-status)      cmd_test_status ;;
  test-node)        cmd_test_node ;;
  test-network)     cmd_test_network ;;
  check-processes)  cmd_check_processes ;;
  check-vars)       cmd_check_vars ;;
  help|--help|-h)   cmd_help ;;
  *)                die "Unknown command '${COMMAND}' — run 'bash deploy.sh help'" ;;
esac