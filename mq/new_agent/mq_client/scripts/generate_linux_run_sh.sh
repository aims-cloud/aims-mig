#!/usr/bin/env bash
set -euo pipefail

OUTPUT_DIR="${1:?usage: generate_linux_run_sh.sh <output-dir>}"
mkdir -p "${OUTPUT_DIR}"

cat > "${OUTPUT_DIR}/run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_NAME="zcon.service"
UNIT_PATH="/etc/systemd/system/${UNIT_NAME}"
ARGS_FILE="${BASE_DIR}/.zcon-args"
LAUNCHER="${BASE_DIR}/zcon-service.sh"

require_systemd() {
  command -v systemctl >/dev/null 2>&1 || {
    echo "systemd/systemctl is required" >&2
    exit 1
  }
}

run_systemctl() {
  if [[ "${EUID}" -eq 0 ]]; then
    systemctl "$@"
  else
    sudo systemctl "$@"
  fi
}

install_service() {
  [[ $# -gt 0 ]] || {
    echo "usage: $0 <kafka-bootstrap-server> [group-id|--new-agent|--unregister]" >&2
    exit 1
  }
  [[ -x "${BASE_DIR}/agent_consumer" ]] || {
    echo "missing executable: ${BASE_DIR}/agent_consumer" >&2
    exit 1
  }
  [[ -f "${BASE_DIR}/librdkafka.so.1" ]] || {
    echo "missing library: ${BASE_DIR}/librdkafka.so.1" >&2
    exit 1
  }

  # Agent arguments are intentionally stored one per line. The expected broker,
  # group ID and flags contain no newlines, and this keeps them out of unit-file
  # shell parsing.
  printf '%s\n' "$@" > "${ARGS_FILE}"
  chmod 600 "${ARGS_FILE}"

  cat > "${LAUNCHER}" <<'LAUNCHER_EOF'
#!/usr/bin/env bash
set -euo pipefail
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
args=()
while IFS= read -r arg || [[ -n "${arg}" ]]; do
  args+=("${arg}")
done < "${BASE_DIR}/.zcon-args"
export LD_LIBRARY_PATH="${BASE_DIR}:${LD_LIBRARY_PATH:-}"
exec "${BASE_DIR}/agent_consumer" "${args[@]}"
LAUNCHER_EOF
  chmod 755 "${LAUNCHER}"

  local service_type="simple"
  local restart_config=$'Restart=always\nRestartSec=5'
  local unregister_only=false
  local arg
  for arg in "$@"; do
    if [[ "${arg}" == "--unregister" ]]; then
      unregister_only=true
      service_type="oneshot"
      restart_config=""
      break
    fi
  done

  # Stop the old process before replacing its unit definition.  Unregister is
  # deliberately a one-shot service: restarting it would repeat the REST call.
  run_systemctl stop zcon.service >/dev/null 2>&1 || true

  if [[ "${EUID}" -eq 0 ]]; then
    cat > "${UNIT_PATH}" <<UNIT_EOF
[Unit]
Description=ZConverter MQ Agent Consumer
Wants=network-online.target
After=network-online.target

[Service]
Type=${service_type}
WorkingDirectory=${BASE_DIR}
ExecStart=${LAUNCHER}
${restart_config}

[Install]
WantedBy=multi-user.target
UNIT_EOF
  else
    sudo tee "${UNIT_PATH}" >/dev/null <<UNIT_EOF
[Unit]
Description=ZConverter MQ Agent Consumer
Wants=network-online.target
After=network-online.target

[Service]
Type=${service_type}
WorkingDirectory=${BASE_DIR}
ExecStart=${LAUNCHER}
${restart_config}

[Install]
WantedBy=multi-user.target
UNIT_EOF
  fi

  run_systemctl daemon-reload
  if [[ "${unregister_only}" == true ]]; then
    run_systemctl disable zcon.service >/dev/null 2>&1 || true
    run_systemctl start zcon.service
    echo "started one-shot unregister service: zcon.service"
  else
    run_systemctl enable zcon.service >/dev/null
    run_systemctl start zcon.service
    echo "installed and started: zcon.service"
  fi
  echo "check with: systemctl status zcon"
}

unregister_saved_agent() {
  [[ -r "${ARGS_FILE}" ]] || {
    echo "no existing zcon configuration found: ${ARGS_FILE}" >&2
    echo "first install the service with: $0 <kafka-bootstrap-server>" >&2
    exit 1
  }

  local saved_args=()
  local arg
  while IFS= read -r arg || [[ -n "${arg}" ]]; do
    saved_args+=("${arg}")
  done < "${ARGS_FILE}"
  [[ ${#saved_args[@]} -gt 0 ]] || {
    echo "no Kafka bootstrap server is stored in ${ARGS_FILE}" >&2
    exit 1
  }

  # Keep a custom API port from the installed service. Group ID and --new-agent
  # are intentionally omitted: unregister needs only the broker and API port.
  local unregister_args=("${saved_args[0]}")
  local i
  for ((i = 1; i < ${#saved_args[@]}; i++)); do
    if [[ "${saved_args[i]}" == "--api-port" ]] && ((i + 1 < ${#saved_args[@]})); then
      unregister_args+=("--api-port" "${saved_args[i + 1]}")
      break
    fi
  done
  install_service "${unregister_args[@]}" "--unregister"
}

case "${1:-}" in
  status|start|stop|restart)
    require_systemd
    run_systemctl "$1" zcon.service
    ;;
  uninstall)
    require_systemd
    run_systemctl disable --now zcon.service || true
    if [[ "${EUID}" -eq 0 ]]; then
      rm -f "${UNIT_PATH}"
    else
      sudo rm -f "${UNIT_PATH}"
    fi
    run_systemctl daemon-reload
    rm -f "${ARGS_FILE}" "${LAUNCHER}"
    echo "removed: zcon.service"
    ;;
  --unregister)
    require_systemd
    [[ $# -eq 1 ]] || {
      echo "usage: $0 --unregister" >&2
      exit 1
    }
    unregister_saved_agent
    ;;
  ""|-h|--help)
    echo "usage: $0 <kafka-bootstrap-server> [group-id|--new-agent|--unregister]"
    echo "       $0 {status|start|stop|restart|uninstall|--unregister}"
    ;;
  *)
    require_systemd
    install_service "$@"
    ;;
esac
EOF

chmod 755 "${OUTPUT_DIR}/run.sh"
