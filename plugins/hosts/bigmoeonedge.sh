#!/usr/bin/env bash
# PLUGIN_ID: bigmoeonedge
# PLUGIN_NAME: BigMoeOnEdge
# PLUGIN_DESC: Install, update, manage service, and benchmark BigMoeOnEdge (Strata fork, MoE streaming)
# PLUGIN_PLATFORMS: all
# PLUGIN_BINS: bmoe-server,venv:bmoe-server

_BIGMOEONEDGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${_BIGMOEONEDGE_DIR}/_common.sh" ]] && source "${_BIGMOEONEDGE_DIR}/_common.sh"

register_host_plugin \
  --id "bigmoeonedge" \
  --name "BigMoeOnEdge" \
  --description "Install, update, manage service, and benchmark BigMoeOnEdge (Strata fork, MoE streaming)" \
  --platforms "all" \
  --url "https://github.com/Helldez/BigMoeOnEdge" \
  --strata-fork

_BMOE_UNIT="bigmoeonedge.service"
_BMOE_REPO="Helldez/BigMoeOnEdge"
_BMOE_PROC_RE='(^|/)bmoe-server([[:space:]]|$)'
_BMOE_BINS=(bmoe-server bmoe-cli)

BIGMOEONEDGE_BIN=""
BIGMOEONEDGE_VERSION=""
BIGMOEONEDGE_DOCKER=""
BIGMOEONEDGE_SOURCE="none"
BIGMOEONEDGE_PORT="${BIGMOEONEDGE_PORT:-8765}"
BIGMOEONEDGE_URL="http://127.0.0.1:${BIGMOEONEDGE_PORT}"

_bigmoeonedge_prefix() {
  echo "${TARGET_HOME:-$HOME}/.local/share/strata-hosts/bigmoeonedge"
}

_bigmoeonedge_bin_dir() {
  echo "${TARGET_HOME:-$HOME}/.local/bin"
}

_bigmoeonedge_refresh() {
  local pfx
  pfx="$(_bigmoeonedge_prefix)"
  BIGMOEONEDGE_BIN=""
  BIGMOEONEDGE_VERSION=""
  if [[ -x "${pfx}/lib/bmoe-server" ]]; then
    BIGMOEONEDGE_BIN="${pfx}/lib/bmoe-server"
  elif [[ -x "${pfx}/build/bin/bmoe-server" ]]; then
    BIGMOEONEDGE_BIN="${pfx}/build/bin/bmoe-server"
  else
    BIGMOEONEDGE_BIN="$(_host_find_bin bmoe-server || true)"
  fi
  if [[ -n "$BIGMOEONEDGE_BIN" ]]; then
    BIGMOEONEDGE_VERSION="$(run_as_user_exec "$BIGMOEONEDGE_BIN" --version 2>&1 | head -n 1 | grep -oE 'v?[0-9]+(\.[0-9]+)+' | head -n 1 || true)"
    if [[ -z "$BIGMOEONEDGE_VERSION" && -d "${pfx}/src/.git" ]]; then
      BIGMOEONEDGE_VERSION="$(run_as_user_exec git -C "${pfx}/src" describe --tags --abbrev=0 2>/dev/null || run_as_user_exec git -C "${pfx}/src" rev-parse --short HEAD 2>/dev/null || echo "installed")"
    fi
    [[ -z "$BIGMOEONEDGE_VERSION" ]] && BIGMOEONEDGE_VERSION="installed"
  fi
  BIGMOEONEDGE_DOCKER=""
  if [[ -z "$BIGMOEONEDGE_BIN" ]]; then
    BIGMOEONEDGE_DOCKER="$(_host_find_docker 'bigmoeonedge|bmoe-server' || true)"
  fi
  BIGMOEONEDGE_SOURCE="none"
  if [[ -n "$BIGMOEONEDGE_BIN" ]]; then
    if [[ "$BIGMOEONEDGE_BIN" == "${pfx}/"* ]]; then
      BIGMOEONEDGE_SOURCE="installer"
    else
      BIGMOEONEDGE_SOURCE="manual"
    fi
  fi
  HOST_INSTALL_SOURCE[bigmoeonedge]="$BIGMOEONEDGE_SOURCE"
  BIGMOEONEDGE_URL="$(_host_detect_url "http://127.0.0.1:${BIGMOEONEDGE_PORT}" "$_BMOE_PROC_RE" "$BIGMOEONEDGE_DOCKER" "$_BMOE_UNIT")"
}

_bigmoeonedge_running() {
  _host_endpoint_running "${BIGMOEONEDGE_URL}/health" "$_BMOE_PROC_RE" "$BIGMOEONEDGE_DOCKER" "$_BMOE_UNIT"
}

bigmoeonedge_init() {
  _bigmoeonedge_refresh
}

bigmoeonedge_menu_row() {
  local running=false
  _bigmoeonedge_running && running=true
  _host_std_menu_row "BIGMOEONEDGE" "BigMoeOnEdge" "${BIGMOEONEDGE_BIN:+$BIGMOEONEDGE_VERSION}" "$BIGMOEONEDGE_DOCKER" "$running" "${1:-false}"
}

bigmoeonedge_check_summary() {
  local running=false
  _bigmoeonedge_running && running=true
  _host_std_check_summary "BigMoeOnEdge" "${BIGMOEONEDGE_BIN:+$BIGMOEONEDGE_VERSION}" "$BIGMOEONEDGE_URL" "$BIGMOEONEDGE_DOCKER" "$running" "$BIGMOEONEDGE_BIN"
}

bigmoeonedge_hw_warnings() {
  if [[ "$IS_MACOS" == true && "$IS_APPLE_SILICON" != true ]]; then
    echo -e "  ${C_YELLOW}[BigMoeOnEdge]${C_RESET} Prebuilt macOS releases require Apple Silicon (arm64); Intel Macs must build from source."
  fi
}

bigmoeonedge_live_stats() {
  local running=false
  _bigmoeonedge_running && running=true
  _host_std_live_stats "BigMoeOnEdge" "$BIGMOEONEDGE_BIN" "$BIGMOEONEDGE_URL" "$running"
}

bigmoeonedge_running_summary() {
  local running=false
  _bigmoeonedge_running && running=true
  _host_std_running_summary "BigMoeOnEdge" "$BIGMOEONEDGE_URL" "$running" false
}

bigmoeonedge_table_status() {
  local running=false
  _bigmoeonedge_running && running=true
  _host_std_table_status "$BIGMOEONEDGE_BIN" "$BIGMOEONEDGE_DOCKER" "$running" "$_BMOE_UNIT"
}

bigmoeonedge_check_update() {
  if [[ -n "$BIGMOEONEDGE_BIN" && "$BIGMOEONEDGE_VERSION" =~ ^v?[0-9]+(\.[0-9]+)+$ ]]; then
    _host_check_update_by_source "bigmoeonedge" "$BIGMOEONEDGE_SOURCE" "$BIGMOEONEDGE_VERSION" "bigmoeonedge" "$_BMOE_REPO"
  else
    HOST_UPDATE_AVAIL[bigmoeonedge]="false"
    HOST_UPDATE_LATEST[bigmoeonedge]=""
  fi
}

bigmoeonedge_update() {
  _bigmoeonedge_dispatch update
}

_bigmoeonedge_install_or_update() {
  local pfx sys arch bin_dir tmp_sh
  pfx="$(_bigmoeonedge_prefix)"
  sys="$(uname -s)"
  arch="$(uname -m)"
  bin_dir="$(_bigmoeonedge_bin_dir)"
  run_as_user_exec mkdir -p "$pfx" "$bin_dir"

  case "${sys}-${arch}" in
    Darwin-arm64|Linux-x86_64|Linux-amd64|Linux-aarch64|Linux-arm64)
      if command -v curl >/dev/null 2>&1; then
        tmp_sh="${pfx}/install.sh"
        if run_as_user_exec curl -fsSL -o "$tmp_sh" "https://github.com/${_BMOE_REPO}/releases/latest/download/install.sh"; then
          if run_as_user_exec env BMOE_PREFIX="${pfx}/lib" BMOE_BIN_DIR="$bin_dir" sh "$tmp_sh"; then
            rm -f "$tmp_sh"
            _bigmoeonedge_refresh
            return 0
          fi
        fi
        rm -f "$tmp_sh"
      fi
      ;;
  esac

  if ! command -v git >/dev/null 2>&1 || ! command -v cmake >/dev/null 2>&1; then
    echo -e "${C_RED}git and cmake are required to build BigMoeOnEdge from source.${C_RESET}"
    return 1
  fi
  local src_dir="${pfx}/src" bld_dir="${pfx}/build" jobs
  jobs="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
  if [[ -d "${src_dir}/.git" ]]; then
    run_as_user_exec git -C "$src_dir" pull --ff-only || return 1
    run_as_user_exec git -C "$src_dir" submodule update --init --recursive || return 1
  else
    run_as_user_exec git clone --depth 1 --recurse-submodules "https://github.com/${_BMOE_REPO}.git" "$src_dir" || return 1
  fi
  run_as_user_exec cmake -S "$src_dir" -B "$bld_dir" -DCMAKE_BUILD_TYPE=Release || return 1
  run_as_user_exec cmake --build "$bld_dir" -j"$jobs" || return 1
  local b
  for b in "${_BMOE_BINS[@]}"; do
    if [[ -x "${bld_dir}/bin/${b}" ]]; then
      run_as_user_exec ln -sf "${bld_dir}/bin/${b}" "${bin_dir}/${b}"
    fi
  done
  _bigmoeonedge_refresh
}

_bigmoeonedge_dispatch() {
  case "$1" in
    install|update)
      _bigmoeonedge_install_or_update
      _host_clear_update_cache "bigmoeonedge"
      ;;
    latest)
      local latest
      latest="$(_host_github_latest_tag "$_BMOE_REPO" || true)"
      echo "  Installed: ${BIGMOEONEDGE_VERSION:-none}"
      echo "  Latest:    ${latest:-unavailable}"
      ;;
    service)
      local pfx q_bin cmd model_path=""
      pfx="$(_bigmoeonedge_prefix)"
      q_bin="$(_host_shell_quote "$BIGMOEONEDGE_BIN")"
      cmd="${q_bin} --port ${BIGMOEONEDGE_PORT}"
      if ! service_installed "$_BMOE_UNIT"; then
        read -r -p "Path to GGUF model file (optional, Enter for web UI only): " model_path
        if [[ -n "$model_path" ]]; then
          cmd+=" -m $(_host_shell_quote "$model_path") --auto"
        fi
      fi
      _host_manage_service_action "BigMoeOnEdge" "$_BMOE_UNIT" "BigMoeOnEdge LLM Inference Server" "$cmd" "$pfx"
      ;;
    bench)
      _host_openai_bench "BigMoeOnEdge" "$BIGMOEONEDGE_URL"
      ;;
    uninstall)
      local bin_dir b
      local -a extra_bins=()
      bin_dir="$(_bigmoeonedge_bin_dir)"
      for b in "${_BMOE_BINS[@]}"; do
        extra_bins+=("${bin_dir}/${b}")
      done
      _host_standard_uninstall "bigmoeonedge" "BigMoeOnEdge" "$_BMOE_UNIT" "$BIGMOEONEDGE_BIN" "$BIGMOEONEDGE_SOURCE" "bigmoeonedge" \
        "${extra_bins[@]}"
      _bigmoeonedge_refresh
      _host_clear_update_cache "bigmoeonedge"
      ;;
  esac
}

bigmoeonedge_open() {
  _host_run_options_page \
    --name "BigMoeOnEdge" \
    --unit "$_BMOE_UNIT" \
    --refresh "_bigmoeonedge_refresh" \
    --bin-var "BIGMOEONEDGE_BIN" \
    --ver-var "BIGMOEONEDGE_VERSION" \
    --docker-var "BIGMOEONEDGE_DOCKER" \
    --source-var "BIGMOEONEDGE_SOURCE" \
    --url "$BIGMOEONEDGE_URL" \
    --url-var "BIGMOEONEDGE_URL" \
    --is-running "_bigmoeonedge_running" \
    --dispatch "_bigmoeonedge_dispatch"
}
