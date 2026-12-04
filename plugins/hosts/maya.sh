#!/usr/bin/env bash
# PLUGIN_ID: maya
# PLUGIN_NAME: Project Maya
# PLUGIN_DESC: Install, update, manage service, and benchmark Project Maya (Strata fork)
# PLUGIN_PLATFORMS: all
# PLUGIN_BINS: maya,project-maya,venv:maya,venv:project-maya

_MAYA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${_MAYA_DIR}/_common.sh" ]] && source "${_MAYA_DIR}/_common.sh"

register_host_plugin \
  --id "maya" \
  --name "Project Maya" \
  --description "Install, update, manage service, and benchmark Project Maya (Strata fork)" \
  --platforms "all" \
  --url "https://github.com/mw00/project-maya" \
  --strata-fork

MAYA_BIN=""
MAYA_VERSION=""
MAYA_DOCKER=""
MAYA_SOURCE="none"
MAYA_PORT="${MAYA_PORT:-8080}"
MAYA_URL="http://127.0.0.1:${MAYA_PORT}"
_MAYA_PROC_RE='strata-hosts/maya/src/(maya\.py|serve/server\.py)|(^|/)maya\.(sh|py)([[:space:]]|$)'

_maya_prefix() {
  echo "${TARGET_HOME:-$HOME}/.local/share/strata-hosts/maya"
}

_maya_refresh() {
  local pfx src_dir py_bin=""
  pfx="$(_maya_prefix)"
  src_dir="${pfx}/src"
  MAYA_BIN=""
  MAYA_VERSION=""
  if [[ -x "${src_dir}/.venv/bin/python" && -f "${src_dir}/maya.py" ]]; then
    py_bin="${src_dir}/.venv/bin/python"
  elif [[ -x "${src_dir}/.venv/bin/python3" && -f "${src_dir}/maya.py" ]]; then
    py_bin="${src_dir}/.venv/bin/python3"
  else
    py_bin="$(_host_find_bin maya project-maya || true)"
  fi
  if [[ -n "$py_bin" ]]; then
    MAYA_BIN="$py_bin"
    if [[ -d "${src_dir}/.git" ]]; then
      MAYA_VERSION="$(run_as_user_exec git -C "$src_dir" describe --tags --abbrev=0 2>/dev/null || true)"
    fi
    if [[ -z "$MAYA_VERSION" && -f "${src_dir}/VERSION" ]]; then
      local ver_raw
      ver_raw="$(tr -d '[:space:]' < "${src_dir}/VERSION" 2>/dev/null || true)"
      if [[ -n "$ver_raw" ]]; then
        [[ "$ver_raw" == v* ]] && MAYA_VERSION="$ver_raw" || MAYA_VERSION="v${ver_raw}"
      fi
    fi
    if [[ -z "$MAYA_VERSION" && -d "${src_dir}/.git" ]]; then
      MAYA_VERSION="$(run_as_user_exec git -C "$src_dir" rev-parse --short HEAD 2>/dev/null || true)"
    fi
    [[ -z "$MAYA_VERSION" ]] && MAYA_VERSION="installed"
  fi
  MAYA_DOCKER=""
  if [[ -z "$MAYA_BIN" ]]; then
    MAYA_DOCKER="$(_host_find_docker 'project-maya|(^|/)maya$' || true)"
  fi
  MAYA_SOURCE="none"
  if [[ -n "$MAYA_BIN" ]]; then
    if [[ "$MAYA_BIN" == "${pfx}/"* ]]; then
      MAYA_SOURCE="installer"
    else
      MAYA_SOURCE="manual"
    fi
  fi
  HOST_INSTALL_SOURCE[maya]="$MAYA_SOURCE"
  MAYA_URL="$(_host_detect_url "http://127.0.0.1:${MAYA_PORT}" "$_MAYA_PROC_RE" "$MAYA_DOCKER" "maya.service")"
}

_maya_running() {
  _host_endpoint_running "${MAYA_URL}/v1/models" "$_MAYA_PROC_RE" "$MAYA_DOCKER" "maya.service"
}

maya_init() {
  _maya_refresh
}

maya_menu_row() {
  local running=false
  _maya_running && running=true
  _host_std_menu_row "MAYA" "Project Maya" "${MAYA_BIN:+$MAYA_VERSION}" "$MAYA_DOCKER" "$running" "${1:-false}"
}

maya_check_summary() {
  local running=false
  _maya_running && running=true
  _host_std_check_summary "Project Maya" "${MAYA_BIN:+$MAYA_VERSION}" "$MAYA_URL" "$MAYA_DOCKER" "$running" "$MAYA_BIN"
}

maya_hw_warnings() {
  if [[ "$IS_MACOS" == true && "$IS_APPLE_SILICON" != true ]]; then
    echo -e "  ${C_YELLOW}[Project Maya]${C_RESET} Apple Silicon (arm64) is required on macOS (experimental Metal backend)."
  elif [[ "$IS_MACOS" != true && "$HAS_NVIDIA" != true && "$HAS_AMD" != true ]]; then
    echo -e "  ${C_YELLOW}[Project Maya]${C_RESET} No NVIDIA or AMD GPU detected; Project Maya targets NVIDIA CUDA and AMD ROCm/HIP."
  fi
}

maya_live_stats() {
  local running=false
  _maya_running && running=true
  _host_std_live_stats "Project Maya" "$MAYA_BIN" "$MAYA_URL" "$running"
}

maya_running_summary() {
  local running=false
  _maya_running && running=true
  _host_std_running_summary "Project Maya" "$MAYA_URL" "$running" false
}

maya_table_status() {
  local running=false
  _maya_running && running=true
  _host_std_table_status "$MAYA_BIN" "$MAYA_DOCKER" "$running" "maya.service"
}

maya_check_update() {
  [[ -n "$MAYA_BIN" ]] && _host_check_update_by_source "maya" "$MAYA_SOURCE" "$MAYA_VERSION" "maya" "mw00/project-maya"
}

maya_update() {
  _maya_dispatch update
}

_maya_install_or_update() {
  if ! command -v git >/dev/null 2>&1; then
    echo -e "${C_RED}git is required to install/update Project Maya.${C_RESET}"
    return 1
  fi
  local pfx src_dir
  pfx="$(_maya_prefix)"
  src_dir="${pfx}/src"
  run_as_user_exec mkdir -p "$pfx"
  if [[ -d "${src_dir}/.git" ]]; then
    run_as_user_exec git -C "$src_dir" pull --ff-only || return 1
  else
    run_as_user_exec git clone --depth 1 https://github.com/mw00/project-maya.git "$src_dir" || return 1
  fi
  if [[ -x "${src_dir}/maya.sh" ]]; then
    run_as_user_exec sh "${src_dir}/maya.sh" --setup --no-start || return 1
  elif [[ -x "${src_dir}/setup.sh" ]]; then
    run_as_user_exec sh "${src_dir}/setup.sh" --setup --no-start || return 1
  fi
  _maya_refresh
}

_maya_dispatch() {
  case "$1" in
    install|update)
      _maya_install_or_update
      _host_clear_update_cache "maya"
      ;;
    latest)
      local latest
      latest="$(_host_github_latest_tag "mw00/project-maya" || true)"
      echo "  Installed: ${MAYA_VERSION:-none}"
      echo "  Latest:    ${latest:-unavailable}"
      ;;
    service)
      local pfx src_dir q_py q_maya
      pfx="$(_maya_prefix)"
      src_dir="${pfx}/src"
      q_py="$(_host_shell_quote "$MAYA_BIN")"
      if [[ -f "${src_dir}/maya.py" ]]; then
        q_maya="$(_host_shell_quote "${src_dir}/maya.py")"
        _host_manage_service_action "Project Maya" "maya.service" "Project Maya LLM Server" \
          "${q_py} ${q_maya} --plain --port ${MAYA_PORT}" "$src_dir"
      else
        _host_manage_service_action "Project Maya" "maya.service" "Project Maya LLM Server" \
          "${q_py} --plain --port ${MAYA_PORT}" "${TARGET_HOME:-$HOME}"
      fi
      ;;
    bench)
      _host_openai_bench "Project Maya" "$MAYA_URL"
      ;;
    uninstall)
      _host_standard_uninstall "maya" "Project Maya" "maya.service" "$MAYA_BIN" "$MAYA_SOURCE" "maya"
      _maya_refresh
      _host_clear_update_cache "maya"
      ;;
  esac
}

maya_open() {
  _host_run_options_page \
    --name "Project Maya" \
    --unit "maya.service" \
    --refresh "_maya_refresh" \
    --bin-var "MAYA_BIN" \
    --ver-var "MAYA_VERSION" \
    --docker-var "MAYA_DOCKER" \
    --source-var "MAYA_SOURCE" \
    --url "$MAYA_URL" \
    --url-var "MAYA_URL" \
    --is-running "_maya_running" \
    --dispatch "_maya_dispatch"
}
