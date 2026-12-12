#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/strata-performance-setup.sh"

TMP_DIR="$(mktemp -d)"
RESULTS_FILE="${TMP_DIR}/results.log"
: > "$RESULTS_FILE"
trap 'rm -rf "$TMP_DIR"' EXIT

pass() { echo "P" >> "$RESULTS_FILE"; printf 'PASS: %s\n' "$1"; }
fail() { echo "F" >> "$RESULTS_FILE"; printf 'FAIL: %s\n' "$1" >&2; }

assert_eq() {
  local got="$1" want="$2" msg="$3"
  if [[ "$got" == "$want" ]]; then
    pass "$msg"
  else
    fail "$msg (got='${got}', want='${want}')"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" <<<"$haystack"; then
    pass "$msg"
  else
    fail "$msg (missing '${needle}')"
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if ! grep -qF -- "$needle" <<<"$haystack"; then
    pass "$msg"
  else
    fail "$msg (unexpected '${needle}')"
  fi
}

# 1. Syntax & CLI flags
bash -n "$SCRIPT" && pass "bash -n syntax check (core)" || fail "bash -n syntax check (core)"
for pf in "${REPO_ROOT}/plugins/hosts/"*.sh "${REPO_ROOT}/plugins/tweaks/"*.sh; do
  [[ -f "$pf" ]] || continue
  bash -n "$pf" && pass "bash -n syntax check ($(basename "$(dirname "$pf")")/$(basename "$pf"))" || fail "bash -n syntax check ($(basename "$pf"))"
done

"$SCRIPT" --help >/dev/null && pass "--help exits 0" || fail "--help exits 0"
"$SCRIPT" --check >/dev/null && pass "--check exits 0" || fail "--check exits 0"
"$SCRIPT" --no-plugins --check >/dev/null && pass "--no-plugins --check exits 0" || fail "--no-plugins --check exits 0"
"$SCRIPT" --plugin strata --check >/dev/null && pass "--plugin strata --check exits 0" || fail "--plugin strata --check exits 0"
list_out="$("$SCRIPT" --list-plugins)"
assert_contains "$list_out" "strata" "--list-plugins lists strata host plugin"
assert_contains "$list_out" "linux-core" "--list-plugins lists linux-core tweak pack"

rc=0; "$SCRIPT" --unknown-flag >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "2" "unknown CLI option exits 2"

rc=0; "$SCRIPT" --strata-api-key "" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "2" "empty --strata-api-key exits 2"

# Standalone cache & checksum-verified plugin load via file:// base URL
if command -v curl >/dev/null 2>&1; then
  standalone_dir="${TMP_DIR}/standalone"
  mkdir -p "$standalone_dir" "${TMP_DIR}/pcache"
  cp "$SCRIPT" "${standalone_dir}/strata-performance-setup.sh"
  chmod +x "${standalone_dir}/strata-performance-setup.sh"
  chk_out="$(STRATA_PLUGIN_BASE_URL="file://${REPO_ROOT}" STRATA_PLUGIN_CACHE_DIR="${TMP_DIR}/pcache" "${standalone_dir}/strata-performance-setup.sh" --plugin strata --check)"
  assert_contains "$chk_out" "Strata:" "standalone script fetches & loads strata plugin via registry"
  [[ -f "${TMP_DIR}/pcache/hosts/strata.sh" ]] && pass "standalone script caches fetched host plugin" || fail "standalone script caches fetched host plugin"
  chk_ollama="$(STRATA_PLUGIN_BASE_URL="file://${REPO_ROOT}" STRATA_PLUGIN_CACHE_DIR="${TMP_DIR}/pcache" "${standalone_dir}/strata-performance-setup.sh" --plugin ollama --check)"
  assert_contains "$chk_ollama" "Ollama:" "standalone script fetches & loads ollama plugin with _common.sh"
  [[ -f "${TMP_DIR}/pcache/hosts/_common.sh" ]] && pass "standalone script caches hosts/_common.sh" || fail "standalone script caches hosts/_common.sh"
fi

# Source the script for unit tests (never runs main because BASH_SOURCE != $0)
# shellcheck source=/dev/null
source "$SCRIPT"

# Core-only checks before plugins are loaded
(
  NO_PLUGINS=false
  AVAILABLE_HOST_PLUGINS=("strata")
  row0="$(render_any_index_row 0 true)"
  row1="$(render_any_index_row 1 true)"
  assert_contains "$row0" "[STATS]" "core render_any_index_row renders STATS without strata plugin"
  assert_contains "$row1" "[SERVERS]" "core render_any_index_row renders SERVERS link below STATS"
  assert_eq "$(index_row_up_offset 1 5 0 9 30)" "28" "core index_row_up_offset computes host row offset"

  NO_PLUGINS=true
  assert_eq "$(index_row_up_offset 1 5 0 9 30)" "16" "core index_row_up_offset skips host rows when NO_PLUGINS=true"

  HAS_AMD=true AMD_GFX_ARCHS=(gfx1150) HAS_AMD_APU=false AMD_GTT_TOTAL_MB=0
  HAS_NVIDIA=false HAS_INTEL_GPU=false IS_MACOS=false IS_DGX_SPARK=false
  RAM_HEALTH_LINES=() GPU_TOPO_LINES=()
  amd_chk="$(print_check_summary)"
  assert_contains "$amd_chk" "AMD[gfx1150]" "print_check_summary handles missing-target AMD gfx without strata plugin"
)

load_all_local_plugins

# Override run_root so tests run unprivileged without sudo
run_root() { "$@"; }

# 2. Step & host plugin registry integrity
reg_ok=true
for s in "${ALL_STEPS[@]}"; do
  for fn in applicable title status explain apply revert; do
    declare -F "${fn}_${s}" >/dev/null || { fail "missing ${fn}_${s}"; reg_ok=false; }
  done
  [[ -n "${STEP_GAIN_PTS[$s]:-}" ]] || { fail "missing STEP_GAIN_PTS[$s]"; reg_ok=false; }
done
[[ "$reg_ok" == true ]] && pass "all ${#ALL_STEPS[@]} steps have handlers and STEP_GAIN_PTS"

host_ok=true
for hp in "${LOADED_HOST_PLUGINS[@]}"; do
  for fn in init menu_row open; do
    declare -F "${hp}_${fn}" >/dev/null || { fail "missing ${hp}_${fn}"; host_ok=false; }
  done
done
[[ "$host_ok" == true ]] && pass "all ${#LOADED_HOST_PLUGINS[@]} host plugins have required hooks"

# 3. Non-systemd install_service preserves User, WorkingDirectory, LimitMEMLOCK
(
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false
  STRATA_RC_DIR="${TMP_DIR}/rc.d"
  mkdir -p "$STRATA_RC_DIR"
  cur_user="$(id -un)"
  TARGET_USER="$cur_user"
  TARGET_HOME="${TMP_DIR}/home"
  mkdir -p "$TARGET_HOME"
  install_service strata.service <<EOF
[Unit]
Description=Test Strata

[Service]
User=${cur_user}
WorkingDirectory=${TARGET_HOME}
Environment=STRATA_SM70_TABLE=1
ExecStart=/bin/pwd
ExecStop=/bin/echo stopped
LimitMEMLOCK=infinity
EOF
  rc_file="${STRATA_RC_DIR}/rc.strata.strata"
  txt="$(cat "$rc_file")"
  assert_contains "$txt" "ulimit -l unlimited" "rc script sets ulimit -l unlimited"
  assert_contains "$txt" "cd '\''${TARGET_HOME}'\''" "rc script sets WorkingDirectory"
  assert_contains "$txt" "$cur_user" "rc script wraps execution for User="
  assert_contains "$txt" "export STRATA_SM70_TABLE=1" "rc script exports Environment="
  assert_eq "$("$rc_file" start | tail -n1)" "$TARGET_HOME" "rc script runs ExecStart inside WorkingDirectory"
  assert_contains "$(cat "${STRATA_RC_DIR}/rc.local")" "rc.strata.strata" "rc.local boot hook added"
  remove_service strata.service
  [[ ! -f "$rc_file" ]] && pass "remove_service deletes rc.d script" || fail "remove_service deletes rc.d script"
)

# 4. Bootloader parameter tests (STRATA_BOOT_ROOT)
# 4a. Empty /etc/kernel/cmdline + BLS entries
(
  BR="${TMP_DIR}/boot_sd"
  mkdir -p "${BR}/etc/kernel" "${BR}/boot/loader/entries" "${BR}/proc"
  : > "${BR}/etc/kernel/cmdline"
  printf 'title Linux\noptions root=UUID=123 rw\n' > "${BR}/boot/loader/entries/arch.conf"
  : > "${BR}/proc/cmdline"
  STRATA_BOOT_ROOT="$BR"
  DISTRO_FAMILY="arch"
  add_kernel_param "iommu=pt" "hugepages=16"
  assert_contains "$(cat "${BR}/etc/kernel/cmdline")" "iommu=pt hugepages=16" "empty /etc/kernel/cmdline populated"
  assert_contains "$(cat "${BR}/boot/loader/entries/arch.conf")" "options root=UUID=123 rw iommu=pt hugepages=16" "BLS entry also updated"
  remove_kernel_param "iommu=pt" "hugepages=16"
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "iommu=pt" "removed from /etc/kernel/cmdline"
  assert_not_contains "$(cat "${BR}/boot/loader/entries/arch.conf")" "hugepages=16" "removed from BLS entry"
)

# 4b. rEFInd skips comments and recovery lines
(
  BR="${TMP_DIR}/boot_refind"
  mkdir -p "${BR}/boot" "${BR}/proc"
  : > "${BR}/proc/cmdline"
  cat > "${BR}/boot/refind_linux.conf" <<'EOF'
# "Example comment" "quiet"
"Boot with standard options"  "root=UUID=123 rw"
"Boot to single-user mode"    "root=UUID=123 rw single"
EOF
  STRATA_BOOT_ROOT="$BR"
  add_kernel_param "amdgpu.cwsr_enable=0"
  out="$(cat "${BR}/boot/refind_linux.conf")"
  assert_contains "$out" '"root=UUID=123 rw amdgpu.cwsr_enable=0"' "rEFInd standard line updated"
  assert_not_contains "$out" 'single amdgpu.cwsr_enable=0' "rEFInd single-user line untouched"
  assert_not_contains "$out" '"quiet amdgpu.cwsr_enable=0"' "rEFInd comment untouched"
)

# 4c. ELILO/LILO detection via kernel_param_value & single GRUB rebuild for multi-params
(
  BR="${TMP_DIR}/boot_elilo"
  mkdir -p "${BR}/etc" "${BR}/proc"
  : > "${BR}/proc/cmdline"
  printf 'append="root=/dev/sda1"\n' > "${BR}/etc/elilo.conf"
  STRATA_BOOT_ROOT="$BR"
  add_kernel_param "ttm.pages_limit=1024" "ttm.page_pool_size=1024"
  assert_eq "$(kernel_param_value ttm.pages_limit)" "1024" "kernel_param_value reads elilo.conf"
  has_kernel_param "ttm.page_pool_size=1024" && pass "has_kernel_param finds elilo.conf param" || fail "has_kernel_param elilo.conf"
  remove_kernel_param "ttm.pages_limit=1024" "ttm.page_pool_size=1024"
  assert_not_contains "$(cat "${BR}/etc/elilo.conf")" "ttm.pages_limit" "remove_kernel_param cleans elilo.conf"

  BRG="${TMP_DIR}/boot_grub"
  mkdir -p "${BRG}/etc/default" "${BRG}/boot/grub" "${BRG}/proc" "${TMP_DIR}/bin"
  : > "${BRG}/proc/cmdline"
  printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' > "${BRG}/etc/default/grub"
  cat > "${TMP_DIR}/bin/grub-mkconfig" <<EOF
#!/usr/bin/env bash
echo call >> "${TMP_DIR}/grub_calls"
EOF
  chmod +x "${TMP_DIR}/bin/grub-mkconfig"
  PATH="${TMP_DIR}/bin:${PATH}" STRATA_BOOT_ROOT="$BRG" DISTRO_FAMILY="debian"
  add_kernel_param "default_hugepagesz=1G" "hugepagesz=1G" "hugepages=8"
  assert_eq "$(wc -l < "${TMP_DIR}/grub_calls" | tr -d ' ')" "1" "batch add_kernel_param runs grub-mkconfig once"
  remove_kernel_param "default_hugepagesz=1G" "hugepagesz=1G" "hugepages=8"
  assert_eq "$(wc -l < "${TMP_DIR}/grub_calls" | tr -d ' ')" "2" "batch remove_kernel_param runs grub-mkconfig once"
)

# 5. run_as_user quoting safety
(
  IS_MACOS=true
  TARGET_USER="$(id -un)"
  MACOS_METAL_ENV_FILE="${TMP_DIR}/metal.conf"
  pwn_marker="${TMP_DIR}/pwned"
  printf 'STRATA_METAL_TEST=$(touch_%s)\n' "$pwn_marker" > "$MACOS_METAL_ENV_FILE"
  printf 'STRATA_METAL_TEST=$(touch\t%s)\n' "$pwn_marker" >> "$MACOS_METAL_ENV_FILE"
  printf 'STRATA_METAL_TEST=$(touch/%s)\n' "$pwn_marker" >> "$MACOS_METAL_ENV_FILE"
  # Even with $(...) without spaces:
  printf 'STRATA_METAL_TEST=$(touch${IFS}%s)\n' "$pwn_marker" >> "$MACOS_METAL_ENV_FILE"
  run_as_user "true"
  [[ ! -e "$pwn_marker" ]] && pass "run_as_user safely quotes MACOS_METAL_ENV_FILE values" || fail "run_as_user executed injected subshell"
)

# 6. prompt_install_deps does not fall back to pkg_install on AUR failure
(
  pkg_installed() { return 1; }
  aur_install() { return 1; }
  pkg_install() { touch "${TMP_DIR}/repo_fallback_called"; return 0; }
  confirm_yn() { return 0; }
  rc=0
  prompt_install_deps aur some-aur-pkg >/dev/null || rc=$?
  assert_eq "$rc" "1" "prompt_install_deps returns aur_install failure"
  [[ ! -e "${TMP_DIR}/repo_fallback_called" ]] && pass "AUR failure does not trigger repo pkg_install" || fail "AUR failure triggered repo pkg_install"
)

# 7. is_step_managed_by_wizard pcie_aspm check
(
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false
  STRATA_RC_DIR="${TMP_DIR}/rc_aspm"
  STRATA_BOOT_ROOT="${TMP_DIR}/boot_aspm"
  mkdir -p "$STRATA_RC_DIR" "${STRATA_BOOT_ROOT}/proc"
  : > "${STRATA_BOOT_ROOT}/proc/cmdline"
  if is_step_managed_by_wizard pcie_aspm; then
    fail "pcie_aspm should not be wizard-managed when absent"
  else
    pass "pcie_aspm unmanaged when absent"
  fi
  printf '#!/bin/sh\n' > "${STRATA_RC_DIR}/rc.strata.strata-pcie-aspm"
  chmod +x "${STRATA_RC_DIR}/rc.strata.strata-pcie-aspm"
  is_step_managed_by_wizard pcie_aspm && pass "pcie_aspm managed when service installed" || fail "pcie_aspm managed when service installed"
  rm -f "${STRATA_RC_DIR}/rc.strata.strata-pcie-aspm"
  printf 'quiet pcie_aspm.policy=performance\n' > "${STRATA_BOOT_ROOT}/proc/cmdline"
  is_step_managed_by_wizard pcie_aspm && pass "pcie_aspm managed when kernel param present" || fail "pcie_aspm managed when kernel param present"
)

# 8. LACT status & revert with LACT_DAEMON_CONFIG_DIR
(
  LACT_DAEMON_CONFIG_DIR="${TMP_DIR}/lact"
  mkdir -p "$LACT_DAEMON_CONFIG_DIR"
  unit_enabled() { return 0; }
  systemctl() { return 0; }
  cat > "${LACT_DAEMON_CONFIG_DIR}/config.yaml" <<'EOF'
gpus:
  "1002:744C-1002:0E3A-0000:03:00.0":
    gpu_clock_offsets: {}
EOF
  if status_lact_overclock; then
    fail "empty gpu_clock_offsets: {} should not report applied"
  else
    pass "status_lact_overclock rejects empty {}"
  fi
  cat > "${LACT_DAEMON_CONFIG_DIR}/config.yaml" <<'EOF'
gpus:
  "1002:744C-1002:0E3A-0000:03:00.0":
    gpu_clock_offsets:
      0: 135
EOF
  cp "${LACT_DAEMON_CONFIG_DIR}/config.yaml" "${LACT_DAEMON_CONFIG_DIR}/config.yaml.bak.strata-setup"
  sed -i 's/135/200/' "${LACT_DAEMON_CONFIG_DIR}/config.yaml"
  status_lact_overclock && pass "status_lact_overclock detects custom config dir offsets" || fail "status_lact_overclock detects offsets"
  HAS_AMD=false
  revert_lact_overclock
  assert_contains "$(cat "${LACT_DAEMON_CONFIG_DIR}/config.yaml")" "0: 135" "revert_lact_overclock restores custom config dir backup"
)

# 9. apply_nvidia_power_limit catches permission errors
(
  mkdir -p "${TMP_DIR}/nvbin"
  cat > "${TMP_DIR}/nvbin/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
echo "Insufficient Permissions" >&2
exit 1
EOF
  chmod +x "${TMP_DIR}/nvbin/nvidia-smi"
  PATH="${TMP_DIR}/nvbin:${PATH}"
  HAS_SYSTEMD=false HAS_LAUNCHD=false
  STRATA_RC_DIR="${TMP_DIR}/nv_rc"
  mkdir -p "$STRATA_RC_DIR"
  NVIDIA_GPU_INDICES=(0)
  NVIDIA_GPU_NAMES=("RTX 4090")
  NVIDIA_GPU_DEF_PL=(450)
  NVIDIA_GPU_MAX_PL=(600)
  NVIDIA_GPU_PL_SUPPORTED=(true)
  rc=0
  apply_nvidia_power_limit >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "1" "apply_nvidia_power_limit fails on permission error"
  [[ ! -f "${STRATA_RC_DIR}/rc.strata.nvidia-power-limit" ]] && pass "failed nvidia-smi does not install service" || fail "failed nvidia-smi installed service"
)

# 10. Power parsers & non-numeric sysfs resilience
(
  pm_sample=$'GPU Power: 4250 mW\nCPU Power: 12.50 W\nANE Power: 500 mW\nGPU HW active residency: 47.3%\nCurrent pressure level: Nominal'
  parsed="$(_parse_macos_powermetrics "%.2f" "$pm_sample")"
  assert_eq "$parsed" "47|4.25|12.50|17.25|Nominal" "_parse_macos_powermetrics parses mW/W/residency/combined"

  fake_drm="${TMP_DIR}/drm"
  mkdir -p "${fake_drm}/card0/device/hwmon/hwmon0"
  printf '0x1002\n' > "${fake_drm}/card0/device/vendor"
  printf '50\n' > "${fake_drm}/card0/device/gpu_busy_percent"
  printf 'N/A\n' > "${fake_drm}/card0/device/hwmon/hwmon0/power1_average"
  IS_MACOS=false HAS_NVIDIA=false HAS_AMD=true HAS_INTEL_ARC=false IS_JETSON=false
  STRATA_DRM_DIR="$fake_drm"
  err_out="$(print_live_stats false 2>&1 >/dev/null || true)"
  assert_eq "$err_out" "" "non-numeric AMD power1_average produces no stderr arithmetic errors"
)

# 10b. start_bench_power_sampler does not double-count Intel Arc in AMD loop
(
  set +e
  fake_drm="${TMP_DIR}/drm_hybrid"
  mkdir -p "${fake_drm}/card0/device/hwmon/hwmon0" "${fake_drm}/card1/device/hwmon/hwmon1"
  printf '0x1002\n' > "${fake_drm}/card0/device/vendor"
  printf '10000000\n' > "${fake_drm}/card0/device/hwmon/hwmon0/power1_average" # 10W AMD
  printf '0x8086\n' > "${fake_drm}/card1/device/vendor"
  printf '0xe20b\n' > "${fake_drm}/card1/device/device"
  printf '25000000\n' > "${fake_drm}/card1/device/hwmon/hwmon1/power1_average" # 25W Intel Arc B580
  IS_MACOS=false HAS_NVIDIA=false HAS_AMD=true HAS_INTEL_ARC=true IS_JETSON=false
  STRATA_DRM_DIR="$fake_drm"
  pwr_out="${TMP_DIR}/hybrid_pwr.txt"
  start_bench_power_sampler "$pwr_out"
  sleep 0.4
  stop_bench_power_sampler
  IFS='|' read -r _s _g _c _n < "$pwr_out"
  assert_eq "$_g" "35.0" "hybrid AMD+Intel Arc GPU power sums 10W+25W without double-counting"
)

# 11. Unified benchmark JSON pipeline
(
  STRATA_BENCH_HISTORY_FILE="${TMP_DIR}/hist/bench-history.json"
  res_dir="${TMP_DIR}/bench/results/run1"
  mkdir -p "$res_dir"
  cat > "${res_dir}/results.json" <<'EOF'
{
  "run": {"id": "r1", "started_at": "2026-11-20T10:00:00Z", "required_duration_s": 12.5},
  "protocol": {"profile": "quick"},
  "model": {"name": "Qwen3-32B", "quantization": "Q4_K_M"},
  "summaries": [
    {"phase": "performance", "metric": "decode_tps", "median": 85.4},
    {"phase": "performance", "metric": "prompt_tps", "median": 420.0}
  ],
  "request_counts": {"perf": {"attempted": 5, "failed": 0}},
  "quality": {"sanity_checks_passed": 5, "sanity_checks_total": 5}
}
EOF
  STRATA_RUNNING_PRESET="qwen3" STRATA_RUNNING_URL="http://127.0.0.1:8080"
  save_bench_history_entry "${res_dir}/results.json" "quick" "120.5" "90.0" "25.0" "40" "sysctl_tuning,zram_swap" "sysctl_tuning,zram_swap"
  cnt="$(cd "$TMP_DIR" && count_bench_history)"
  assert_eq "$cnt" "1" "count_bench_history counts saved entry"

  STRATA_BENCH_CACHE_KEY=""
  cd "$TMP_DIR" && collect_strata_bench_lines
  joined_bench="${STRATA_BENCH_LINES[*]}"
  assert_contains "$joined_bench" "Qwen3-32B (Q4_K_M)" "collect_strata_bench_lines formats model"
  assert_contains "$joined_bench" "85.4 tok/s" "collect_strata_bench_lines formats decode"
  assert_contains "$joined_bench" "Sys 120.5W" "collect_strata_bench_lines includes coupled power"

  hist_rows="$(cd "$TMP_DIR" && _strata_bench_py history "${TMP_DIR}/bench/results")"
  assert_contains "$hist_rows" "sysctl_tuning,zram_swap" "history mode preserves coupled active_steps"
)

# 12. RAM (> 31 GiB) and VRAM (> 5 GiB) hardware warnings
(
  IS_MACOS=false IS_JETSON=false IS_ASAHI_LINUX=false HAS_NVIDIA=true HAS_NVIDIA_UNIFIED_MEM=false
  HAS_AMD=false HAS_INTEL_ARC=false HAS_NVIDIA_DATACENTER=false HAS_NVIDIA_PASCAL=false HAS_NVIDIA_VOLTA_SM70=false
  AMD_MISSING_GFX_ARCHS=() NVIDIA_GPU_INDICES=(0)

  # 31.4 GiB RAM (32153 MiB > 31744 MiB) + 5900 MiB VRAM (> 5120 MiB) -> no warnings
  RAM_GB=31 RAM_MB=32153 NVIDIA_VRAM_MB=5900
  w_ok="$(format_strata_hw_warnings)"
  assert_eq "$w_ok" "" "no RAM/VRAM warning for > 31 GiB RAM and > 5 GiB VRAM"

  # 31.0 GiB RAM (31744 MiB <= 31744 MiB) + 5120 MiB VRAM (<= 5120 MiB) -> both warn
  RAM_GB=31 RAM_MB=31744 NVIDIA_VRAM_MB=5120
  w_low="$(format_strata_hw_warnings)"
  assert_contains "$w_low" "System RAM is 31 GiB (<= 31 GiB)" "warns when RAM <= 31 GiB"
  assert_contains "$w_low" "NVIDIA GPU VRAM is 5 GiB (<= 5 GiB)" "warns when VRAM <= 5 GiB"
)

# 13. Host plugin platform filtering (Linux vs Intel macOS vs Apple Silicon macOS)
(
  # Linux: ollama, llamacpp, localai, vllm, sglang shown; mlx-lm hidden
  IS_MACOS=false IS_APPLE_SILICON=false HAS_NVIDIA=false HAS_AMD=false HAS_INTEL_GPU=false
  AVAILABLE_HOST_PLUGINS=("strata")
  discover_host_plugins
  linux_hosts="${AVAILABLE_HOST_PLUGINS[*]}"
  assert_contains "$linux_hosts" "ollama" "Linux shows ollama host plugin"
  assert_contains "$linux_hosts" "llamacpp" "Linux shows llamacpp host plugin"
  assert_contains "$linux_hosts" "ik-llamacpp" "Linux shows ik-llamacpp host plugin"
  assert_contains "$linux_hosts" "localai" "Linux shows localai host plugin"
  assert_contains "$linux_hosts" "vllm" "Linux shows vllm host plugin"
  assert_contains "$linux_hosts" "sglang" "Linux shows sglang host plugin"
  assert_contains "$linux_hosts" "lemonade" "Linux shows lemonade host plugin"
  assert_contains "$linux_hosts" "openvino" "Linux shows openvino host plugin"
  assert_contains "$linux_hosts" "exo" "Linux shows exo host plugin"
  assert_not_contains "$linux_hosts" "mlx-lm" "Linux hides mlx-lm host plugin"
  assert_not_contains "$linux_hosts" "tensorrt-llm" "Linux without NVIDIA hides tensorrt-llm host plugin"

  HAS_NVIDIA=true
  AVAILABLE_HOST_PLUGINS=("strata")
  discover_host_plugins
  assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "tensorrt-llm" "Linux with NVIDIA shows tensorrt-llm host plugin"
  assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "tabbyapi" "Linux with NVIDIA shows tabbyapi host plugin"
  HAS_NVIDIA=false

  # Intel macOS: ollama, llamacpp, localai shown; vllm, sglang, mlx-lm hidden
  IS_MACOS=true IS_APPLE_SILICON=false
  AVAILABLE_HOST_PLUGINS=("strata")
  discover_host_plugins
  intel_mac_hosts="${AVAILABLE_HOST_PLUGINS[*]}"
  assert_contains "$intel_mac_hosts" "ollama" "Intel macOS shows ollama host plugin"
  assert_not_contains "$intel_mac_hosts" "vllm" "Intel macOS hides vllm host plugin"
  assert_not_contains "$intel_mac_hosts" "sglang" "Intel macOS hides sglang host plugin"
  assert_not_contains "$intel_mac_hosts" "mlx-lm" "Intel macOS hides mlx-lm host plugin"

  # Apple Silicon macOS: ollama, llamacpp, localai, mlx-lm shown; vllm, sglang hidden
  IS_MACOS=true IS_APPLE_SILICON=true
  AVAILABLE_HOST_PLUGINS=("strata")
  discover_host_plugins
  arm_mac_hosts="${AVAILABLE_HOST_PLUGINS[*]}"
  assert_contains "$arm_mac_hosts" "mlx-lm" "Apple Silicon macOS shows mlx-lm host plugin"
  assert_not_contains "$arm_mac_hosts" "vllm" "Apple Silicon macOS hides vllm host plugin"
  assert_not_contains "$arm_mac_hosts" "sglang" "Apple Silicon macOS hides sglang host plugin"
)

# 14. Shared host plugin helpers (_common.sh) and --download-plugins
(
  _host_http_get() { echo '{"data":[{"id":"qwen3-8b"},{"id":"llama-3"}]}'; }
  models_csv="$(_host_openai_models "http://127.0.0.1:8080")"
  assert_eq "$models_csv" "qwen3-8b,llama-3" "_host_openai_models parses OpenAI /v1/models JSON"

  quoted_arg="$(_host_shell_quote $'/tmp/my "model"\n$HOME')"
  assert_eq "$quoted_arg" "'/tmp/my \"model\"\$HOME'" "_host_shell_quote strips newlines and single-quotes safely"

  HAS_SYSTEMD=true CHECK_ONLY=false
  unit_capture="${TMP_DIR}/captured.service"
  run_root() {
    if [[ "$1" == "tee" ]]; then
      cat > "$unit_capture"
    fi
  }
  refresh_unit_files_cache() { :; }
  _host_install_systemd_unit "test-llm.service" "Test LLM" "/usr/bin/llm --model '/tmp/a b'"
  unit_body="$(cat "$unit_capture")"
  assert_contains "$unit_body" "ExecStart=/usr/bin/llm --model '/tmp/a b'" "_host_install_systemd_unit writes ExecStart"

  AVAILABLE_HOST_PLUGINS=("ollama")
  OLLAMA_BIN="" OLLAMA_DOCKER=""
  srv_uninst="$(format_server_row 0 false)"
  assert_contains "$srv_uninst" "[NOT INSTALLED]" "format_server_row shows NOT INSTALLED when absent"
  OLLAMA_BIN="/usr/bin/ollama"
  service_installed() { return 0; }
  unit_active() { return 0; }
  srv_inst="$(format_server_row 0 true)"
  assert_contains "$srv_inst" "[INSTALLED]" "format_server_row shows INSTALLED when present"
  assert_contains "$srv_inst" "active (service)" "format_server_row shows active service status"
  assert_contains "$srv_inst" "✓" "format_server_row shows checkmarks for supported capabilities"
  HOST_PLUGIN_CAPS[ollama]="install,stats"
  srv_partial="$(format_server_row 0 false)"
  assert_contains "$srv_partial" "-" "format_server_row shows - for unsupported capabilities"

  opts_uninst="$(_host_build_options_list false)"
  assert_eq "$opts_uninst" "install" "uninstalled server only shows install option"
  opts_inst_idle="$(_host_build_options_list true false "" false)"
  assert_eq "$opts_inst_idle" "update service latest uninstall" "installed server hides bench when not serving models"
  opts_inst="$(_host_build_options_list true false "" true)"
  assert_eq "$opts_inst" "update service bench latest uninstall" "installed server shows update/service/bench/latest/uninstall when serving a model"
  opts_docker_idle="$(_host_build_options_list false true "" false)"
  assert_eq "$opts_docker_idle" "latest" "Docker-only server hides bench when not serving models"
  opts_docker="$(_host_build_options_list false true "" true)"
  assert_eq "$opts_docker" "bench latest" "Docker-only server shows bench and latest when serving a model"
  opt_row="$(_host_option_row 0 "install" "Ollama" "ollama.service" "" false true)"
  assert_contains "$opt_row" "Install Ollama" "_host_option_row formats install option"
  uninst_row="$(_host_option_row 0 "uninstall" "llama.cpp" "llamacpp.service" "" false false)"
  assert_contains "$uninst_row" "Uninstall llama.cpp" "_host_option_row formats uninstall option"
  _host_http_get() { echo '{"data":[]}'; }
  if _host_has_served_model "http://127.0.0.1:8080"; then
    fail "_host_has_served_model should return 1 for empty model list"
  else
    pass "_host_has_served_model returns 1 when no model is served"
  fi
  _host_http_get() { echo '{"data":[{"id":"qwen3-8b"}]}'; }
  _host_has_served_model "http://127.0.0.1:8080" && pass "_host_has_served_model returns 0 when model is served" || fail "_host_has_served_model"

  fake_bin="${TMP_DIR}/fake-llama-server"
  touch "$fake_bin"
  service_installed() { return 1; }
  _host_standard_uninstall "llamacpp" "llama.cpp" "llamacpp.service" "$fake_bin" "manual" "llama.cpp" <<< "y" >/dev/null
  [[ ! -e "$fake_bin" ]] && pass "_host_standard_uninstall removes manual binary after confirmation" || fail "_host_standard_uninstall"

  # _host_endpoint_running ignores another server (e.g. Strata) sharing port 8080
  _host_http_get() { echo '{"status":"ok"}'; }
  unit_active() { return 1; }
  _host_proc_running() { return 1; }
  LLAMACPP_DOCKER=""
  if _llamacpp_running; then
    fail "_llamacpp_running should not match another server on port 8080 without llama-server process"
  else
    pass "_llamacpp_running ignores port 8080 collision when llama-server is not running"
  fi
  _host_proc_running() { return 0; }
  _llamacpp_running && pass "_llamacpp_running returns 0 when llama-server process and endpoint are active" || fail "_llamacpp_running"

  # Custom port detection (_host_extract_port_from_text & _host_detect_url)
  assert_eq "$(_host_extract_port_from_text "/usr/bin/llama-server -m foo.gguf --port 9090")" "9090" "_host_extract_port_from_text parses --port"
  assert_eq "$(_host_extract_port_from_text "Environment=OLLAMA_HOST=0.0.0.0:11435")" "11435" "_host_extract_port_from_text parses OLLAMA_HOST"
  assert_eq "$(_host_detect_url "http://127.0.0.1:8080" "__unlikely_proc_pattern_12345__" "" "")" "http://127.0.0.1:8080" "_host_detect_url falls back to default URL when not running"

  STRATA_UPDATE_CACHE_DIR="${TMP_DIR}/ucache"
  mkdir -p "$STRATA_UPDATE_CACHE_DIR"
  printf "%s|v0.9.0\n" "$(date +%s)" > "${STRATA_UPDATE_CACHE_DIR}/ollama.cache"
  _host_github_latest_tag() { echo "should_not_fetch"; }
  _host_check_update_cached "ollama" "0.8.0" "ollama/ollama" 7200
  assert_eq "${HOST_UPDATE_AVAIL[ollama]}" "true" "_host_check_update_cached detects available update from TTL cache"
  _host_check_update_cached "ollama" "0.9.0" "ollama/ollama" 7200
  assert_eq "${HOST_UPDATE_AVAIL[ollama]}" "false" "_host_check_update_cached clears update flag when up to date"
  _host_check_update_cached "ollama" "0.10.0" "ollama/ollama" 7200
  assert_eq "${HOST_UPDATE_AVAIL[ollama]}" "false" "_host_check_update_cached does not flag newer local version as outdated"

  AVAILABLE_HOST_PLUGINS=("strata" "ollama")
  STRATA_UPDATE_AVAILABLE=true
  HOST_UPDATE_AVAIL[ollama]=true
  srv_tgl="$(format_servers_toggle_row false)"
  assert_contains "$srv_tgl" "2 updates: Strata, Ollama" "format_servers_toggle_row names outdated servers"
  STRATA_UPDATE_AVAILABLE=false
  HOST_UPDATE_AVAIL[strata]="false"
  HOST_UPDATE_AVAIL[ollama]="false"
  HOST_UPDATE_AVAIL[llamacpp]="true"
  HOST_UPDATE_LATEST[llamacpp]="v1.0.0"
  AVAILABLE_HOST_PLUGINS=("strata" "llamacpp")
  banner_llama="$(format_server_update_banner 100)"
  assert_contains "$banner_llama" "llama.cpp update ready (v1.0.0)" "format_server_update_banner names llama.cpp when only llama.cpp has update"
  assert_not_contains "$banner_llama" "Strata" "format_server_update_banner does not blame Strata when Strata is up to date"
  AVAILABLE_HOST_PLUGINS=("strata" "ollama")
  STRATA_UPDATE_AVAILABLE=true
  HOST_UPDATE_AVAIL[ollama]=true
  OLLAMA_BIN="/usr/bin/ollama"
  srv_upd="$(format_server_row 1 false)"
  assert_contains "$srv_upd" "[UPDATE AVAIL]" "format_server_row shows UPDATE AVAIL badge"
  assert_contains "$srv_upd" "↑" "format_server_row shows ↑ in Upd column"

  HOST_UPDATE_AVAIL[llamacpp]="false"
  printf "llamacpp|true|b5000\nollama|true|v0.9.0\n" > "${STRATA_UPDATE_CACHE_DIR}/summary.state"
  load_server_update_states
  assert_eq "${HOST_UPDATE_AVAIL[llamacpp]}" "true" "load_server_update_states loads background update summary"
  _host_clear_update_cache "llamacpp"
  assert_not_contains "$(cat "${STRATA_UPDATE_CACHE_DIR}/summary.state")" "llamacpp|" "_host_clear_update_cache removes server entry from summary.state"
  assert_contains "$(cat "${STRATA_UPDATE_CACHE_DIR}/summary.state")" "ollama|true|v0.9.0" "_host_clear_update_cache preserves other entries in summary.state"

  # Startup direct update check & banner visibility across all header modes
  (
    STRATA_UPDATE_CACHE_DIR="${TMP_DIR}/startup_ucache"
    mkdir -p "$STRATA_UPDATE_CACHE_DIR" "${TMP_DIR}/fake_strata_bin"
    # Pre-seed stale summary.state claiming no update so startup check must refresh it directly
    printf "strata|false|\nollama|false|\n" > "${STRATA_UPDATE_CACHE_DIR}/summary.state"
    printf "%s|v0.1.0\n" "$(date +%s)" > "${STRATA_UPDATE_CACHE_DIR}/ollama.cache"
    cat > "${TMP_DIR}/fake_strata_bin/strata" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo "strata 0.4.0"
elif [[ "${1:-}" == "update" && "${2:-}" == "--check" ]]; then
  echo '[info] checking update feed'
  echo '{"engine":{"installed":{"version":"0.4.0"},"offered":{"version":"0.5.0"},"status":"update-available"},"control":{"installed":"0.4.0","offered":"0.4.0","status":"current"}}'
fi
EOF
    chmod +x "${TMP_DIR}/fake_strata_bin/strata"
    PATH="${TMP_DIR}/fake_strata_bin:${PATH}"
    unset "HOST_PLUGIN_LOADED[strata]"
    LOADED_HOST_PLUGINS=()
    AVAILABLE_HOST_PLUGINS=("strata")
    HOST_UPDATE_AVAIL=()
    HOST_UPDATE_LATEST=()
    STRATA_UPDATE_AVAILABLE=false
    STRATA_UPDATE_SUMMARY=""
    NO_PLUGINS=false
    CHECK_ONLY=false
    discover_host_plugins() { AVAILABLE_HOST_PLUGINS=("strata"); }
    check_server_updates_now
    assert_eq "$STRATA_UPDATE_AVAILABLE" "true" "check_server_updates_now sets STRATA_UPDATE_AVAILABLE directly on startup"
    assert_eq "$STRATA_UPDATE_SUMMARY" "engine 0.4.0 -> 0.5.0" "check_server_updates_now parses Strata update summary with leading log output"
    # Simulate fresh render on every header mode before any timeout tick
    HOST_UPDATE_AVAIL=()
    STRATA_UPDATE_AVAILABLE=false
    STRATA_UPDATE_SUMMARY=""
    for _hmode in "toggle" "stats" "none"; do
      HOST_UPDATE_AVAIL=()
      STRATA_UPDATE_AVAILABLE=false
      hdr_out="$(print_header "$_hmode")"
      assert_contains "$hdr_out" "[UPDATE AVAILABLE] Strata update ready (engine 0.4.0 -> 0.5.0)" "print_header (${_hmode}) renders Strata update banner immediately"
    done
    hdr_skip="$(print_header none true)"
    assert_contains "$hdr_skip" "[UPDATE AVAILABLE] Strata update ready (engine 0.4.0 -> 0.5.0)" "print_header (skip_rule) renders Strata update banner on history page"
    _host_clear_update_cache "strata"
    assert_eq "$STRATA_UPDATE_AVAILABLE" "false" "_host_clear_update_cache resets STRATA_UPDATE_AVAILABLE"
    hdr_cleared="$(print_header none)"
    assert_not_contains "$hdr_cleared" "[UPDATE AVAILABLE]" "print_header hides banner once Strata update cache is cleared"
    # _run_all_server_updates delegates to show_inference_servers_page true
    _srv_called=""
    show_inference_servers_page() { _srv_called="${1:-false}"; }
    _run_all_server_updates
    assert_eq "$_srv_called" "true" "_run_all_server_updates executes updates inside Server page"
    # Exit code 7 (lock busy) preserves prior strata update state in summary.state
    printf "strata|true|engine 0.4.0 -> 0.5.0\n" > "${STRATA_UPDATE_CACHE_DIR}/summary.state"
    cat > "${TMP_DIR}/fake_strata_bin/strata" <<'EOF'
#!/usr/bin/env bash
exit 7
EOF
    chmod +x "${TMP_DIR}/fake_strata_bin/strata"
    _poll_all_server_updates true
    load_server_update_states
    assert_eq "$STRATA_UPDATE_AVAILABLE" "true" "_poll_all_server_updates preserves prior update state on lock exit 7"
  )
  if command -v python3 >/dev/null 2>&1; then
    splash_out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null || true
import os, pty, select, subprocess, sys
m, s = pty.openpty()
p = subprocess.Popen(["bash", "-c", f"source {sys.argv[1]!r}; sleep 0.08 & _render_startup_update_splash $!; wait"], stdin=s, stdout=s, stderr=s)
os.close(s)
out = b""
while True:
    r, _, _ = select.select([m], [], [], 2.0)
    if not r:
        break
    try:
        chunk = os.read(m, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
os.close(m)
p.wait(timeout=2)
if p.returncode == 0:
    print(out.decode("utf-8", "ignore"))
PY
)"
    assert_contains "$splash_out" "Checking inference servers for updates" "_render_startup_update_splash renders cleanly under pty"
  fi

  DISTRO_FAMILY="arch" IS_MACOS=false AUR_HELPER="" LLAMACPP_BIN="/usr/local/bin/llama-server"
  pacman() { return 1; }
  PKG_INST_CACHE=()
  src_manual="$(_host_detect_install_source "llamacpp" "/usr/local/bin/llama-server" "llama.cpp" false)"
  assert_eq "$src_manual" "manual" "_host_detect_install_source detects manual build when unowned by package manager"
  src_venv="$(_host_detect_install_source "vllm" "$(_host_venv_dir "vllm")/bin/vllm" "vllm" false)"
  assert_eq "$src_venv" "venv" "_host_detect_install_source detects managed venv install"
  HOST_UPDATE_AVAIL[llamacpp]="true"
  _host_check_update_by_source "llamacpp" "manual" "0.6.0-dev" "llama.cpp" "ggml-org/llama.cpp"
  assert_eq "${HOST_UPDATE_AVAIL[llamacpp]}" "false" "_host_check_update_by_source does not flag manual builds from GitHub"
  opts_manual="$(_host_build_options_list true false "manual" true)"
  assert_eq "$opts_manual" "service bench latest uninstall" "manual build hides update option and keeps uninstall"
  HOST_INSTALL_SOURCE[llamacpp]="manual"
  HOST_UPDATE_AVAIL[llamacpp]="false"
  AVAILABLE_HOST_PLUGINS=("llamacpp")
  srv_manual_row="$(format_server_row 0 false | sed -E $'s/\033\\[[0-9;]*m//g')"
  assert_contains "$srv_manual_row" "| -       | ✓" "manual install hides Updates checkmark in Servers table"
  LLAMACPP_SOURCE="$src_manual"
  rc_ll=0; _llamacpp_install_or_update >/dev/null 2>&1 || rc_ll=$?
  assert_eq "$rc_ll" "1" "_llamacpp_install_or_update returns 1 cleanly without unbound variable when no package exists"
)

if command -v curl >/dev/null 2>&1; then
  dl_cache="${TMP_DIR}/dl_cache"
  mkdir -p "$dl_cache"
  standalone_dl="${TMP_DIR}/standalone/strata-performance-setup.sh"
  if [[ -x "$standalone_dl" ]]; then
    dl_out="$(STRATA_PLUGIN_BASE_URL="file://${REPO_ROOT}" STRATA_PLUGIN_CACHE_DIR="$dl_cache" "$standalone_dl" --download-plugins)"
    assert_contains "$dl_out" "All plugins cached" "--download-plugins succeeds in standalone mode"
    [[ -f "${dl_cache}/hosts/_common.sh" ]] && pass "--download-plugins caches hosts/_common.sh" || fail "--download-plugins caches hosts/_common.sh"
    [[ -f "${dl_cache}/hosts/mlx-lm.sh" ]] && pass "--download-plugins caches hosts/mlx-lm.sh" || fail "--download-plugins caches hosts/mlx-lm.sh"
  fi
fi

# 15. Raspberry Pi cmdline.txt, rpm-ostree, NixOS, WSL2, and NPU/accelerator detection
(
  # 15a. Raspberry Pi cmdline.txt
  BR="${TMP_DIR}/boot_rpi"
  mkdir -p "${BR}/boot/firmware" "${BR}/proc"
  : > "${BR}/proc/cmdline"
  printf 'console=serial0,115200 root=/dev/mmcblk0p2 rw\n' > "${BR}/boot/firmware/cmdline.txt"
  STRATA_BOOT_ROOT="$BR" DISTRO_FAMILY="debian" IS_OSTREE=false IS_NIXOS=false
  add_kernel_param "init_on_alloc=0"
  has_kernel_param "init_on_alloc=0" && pass "Raspberry Pi cmdline.txt updated & detected" || fail "Raspberry Pi cmdline.txt"
  remove_kernel_param "init_on_alloc=0"
  assert_not_contains "$(cat "${BR}/boot/firmware/cmdline.txt")" "init_on_alloc=0" "remove_kernel_param cleans Raspberry Pi cmdline.txt"

  # 15b. rpm-ostree kargs
  mkdir -p "${TMP_DIR}/ostree_bin"
  OSTREE_KARGS_FILE="${TMP_DIR}/ostree_kargs.txt"
  printf 'rhgb quiet mitigations=off\n' > "$OSTREE_KARGS_FILE"
  cat > "${TMP_DIR}/ostree_bin/rpm-ostree" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${TMP_DIR}/ostree_calls"
if [[ "\$1" == "kargs" && \$# -eq 1 ]]; then
  cat "${OSTREE_KARGS_FILE}"
elif [[ "\$1" == "kargs" && "\$2" == --delete-if-present=* ]]; then
  tok="\${2#--delete-if-present=}"
  sed -i "s/ \${tok}//g; s/\${tok} //g" "${OSTREE_KARGS_FILE}"
fi
EOF
  chmod +x "${TMP_DIR}/ostree_bin/rpm-ostree"
  PATH="${TMP_DIR}/ostree_bin:${PATH}" IS_OSTREE=true IS_NIXOS=false DISTRO_FAMILY="fedora"
  STRATA_BOOT_ROOT="${TMP_DIR}/boot_ostree"
  mkdir -p "${STRATA_BOOT_ROOT}/proc"
  printf 'rhgb quiet mitigations=off\n' > "${STRATA_BOOT_ROOT}/proc/cmdline"
  add_kernel_param "iommu=pt"
  assert_contains "$(cat "${TMP_DIR}/ostree_calls")" "--append-if-missing=iommu=pt" "IS_OSTREE uses rpm-ostree kargs --append-if-missing"
  has_kernel_param "mitigations=off" && pass "has_kernel_param reads rpm-ostree kargs" || fail "has_kernel_param rpm-ostree"
  REBOOT_REQUIRED=false
  remove_kernel_param "not_present=1"
  assert_eq "$REBOOT_REQUIRED" "false" "IS_OSTREE remove_kernel_param is no-op when param absent"
  remove_kernel_param "mitigations=off"
  assert_contains "$(cat "${TMP_DIR}/ostree_calls")" "--delete-if-present=mitigations=off" "IS_OSTREE uses rpm-ostree kargs --delete-if-present"
  if has_kernel_param "mitigations=off"; then
    fail "has_kernel_param should return 1 after rpm-ostree deletion before reboot"
  else
    pass "has_kernel_param clears immediately after rpm-ostree removal"
  fi

  # 15c. NixOS guard
  IS_OSTREE=false IS_NIXOS=true DISTRO_FAMILY="nixos"
  rc_nix=0; add_kernel_param "iommu=pt" >/dev/null 2>&1 || rc_nix=$?
  assert_eq "$rc_nix" "1" "NixOS refuses imperative add_kernel_param cleanly"

  # 15d. WSL2 active step gating
  IS_MACOS=false IS_WSL2=true IS_VIRT="wsl" IS_NIXOS=false IS_OSTREE=false
  STRATA_WSLCONFIG_PATH="${TMP_DIR}/wslconfig"
  touch "$STRATA_WSLCONFIG_PATH"
  build_active_steps
  wsl_steps="${ACTIVE_STEPS[*]}"
  assert_contains "$wsl_steps" "wsl2_windows_config" "WSL2 enables wsl2_windows_config"
  assert_contains "$wsl_steps" "wsl2_linux_tuning" "WSL2 enables wsl2_linux_tuning"
  assert_contains "$wsl_steps" "memlock_realtime" "WSL2 enables memlock_realtime"
  assert_not_contains "$wsl_steps" "cpu_performance" "WSL2 hides bare-metal cpu_performance"
  assert_not_contains "$wsl_steps" "kernel_mitigations_off" "WSL2 hides kernel_mitigations_off"

  # 15e. Accelerator & NPU applicability flags
  HAS_TENSTORRENT=true; applicable_tenstorrent_setup && pass "tenstorrent_setup applicable when HAS_TENSTORRENT=true" || fail "tenstorrent_setup"
  HAS_AMD_NPU=true; applicable_amd_xdna_npu && pass "amd_xdna_npu applicable when HAS_AMD_NPU=true" || fail "amd_xdna_npu"
  HAS_INTEL_NPU=true; applicable_intel_npu_stack && pass "intel_npu_stack applicable when HAS_INTEL_NPU=true" || fail "intel_npu_stack"
  HAS_ROCKCHIP_NPU=true; applicable_rockchip_rk3588_npu && pass "rockchip_rk3588_npu applicable when HAS_ROCKCHIP_NPU=true" || fail "rockchip_rk3588_npu"
  HAS_HAILO=true; applicable_hailo_npu_setup && pass "hailo_npu_setup applicable when HAS_HAILO=true" || fail "hailo_npu_setup"
  HAS_ASCEND=true; applicable_huawei_ascend_cann && pass "huawei_ascend_cann applicable when HAS_ASCEND=true" || fail "huawei_ascend_cann"
  HAS_MTHREADS=true; applicable_moore_threads_musa && pass "moore_threads_musa applicable when HAS_MTHREADS=true" || fail "moore_threads_musa"

  # 15f. Regression checks for review findings
  if is_recommended_step amd_compute_profile; then
    fail "amd_compute_profile should be opt_in, not recommended"
  else
    pass "amd_compute_profile is opt_in (avoids race with amd_gpu_perf)"
  fi
  assert_eq "${HOST_PLUGIN_CAPS[ik-llamacpp]}" "install,service,bench,stats" "ik-llamacpp caps omit unimplemented updates"

  STRATA_WSLCONFIG_PATH="${TMP_DIR}/reapply_wslconfig"
  printf '# keep me\n[wsl2]\nkernel=C:\\custom\\bzImage\n' > "$STRATA_WSLCONFIG_PATH"
  apply_wsl2_windows_config <<< "24" >/dev/null
  apply_wsl2_windows_config <<< "32" >/dev/null
  assert_contains "$(cat "$STRATA_WSLCONFIG_PATH")" "kernel=C:\\custom\\bzImage" "wsl2_windows_config preserves custom keys"
  assert_contains "$(cat "$STRATA_WSLCONFIG_PATH")" "# keep me" "wsl2_windows_config preserves user comments"
  assert_contains "$(cat "$STRATA_WSLCONFIG_PATH")" "memory=32GB" "wsl2_windows_config updates memory on reapply"
  revert_wsl2_windows_config >/dev/null
  assert_not_contains "$(cat "$STRATA_WSLCONFIG_PATH")" "memory=32GB" "revert_wsl2_windows_config restores original .wslconfig even after reapply"

  printf '[wsl2]\n[wsl2]\n' > "${TMP_DIR}/bad_wslconfig"
  STRATA_WSLCONFIG_PATH="${TMP_DIR}/bad_wslconfig"
  rc_wslbad=0; apply_wsl2_windows_config <<< "24" >/dev/null 2>&1 || rc_wslbad=$?
  assert_eq "$rc_wslbad" "1" "apply_wsl2_windows_config fails loudly on unparsable .wslconfig"
  assert_eq "$(cat "${TMP_DIR}/bad_wslconfig")" "$(printf '[wsl2]\n[wsl2]\n')" "unparsable .wslconfig left unchanged"

  printf '# user hand-written\nmemory=10GB\n' > "${TMP_DIR}/foreign_wslconfig"
  STRATA_WSLCONFIG_PATH="${TMP_DIR}/foreign_wslconfig"
  revert_wsl2_windows_config >/dev/null
  assert_contains "$(cat "${TMP_DIR}/foreign_wslconfig")" "memory=10GB" "revert_wsl2_windows_config leaves unmanaged .wslconfig alone"
  printf '# strata-wsl2-managed\n[wsl2]\nmemory=24GB\n' > "${TMP_DIR}/ours_wslconfig"
  STRATA_WSLCONFIG_PATH="${TMP_DIR}/ours_wslconfig"
  revert_wsl2_windows_config >/dev/null
  if [[ -e "${TMP_DIR}/ours_wslconfig" ]]; then
    fail "revert_wsl2_windows_config should delete marker-tagged file with no backup"
  else
    pass "revert_wsl2_windows_config deletes marker-tagged file with no backup"
  fi

  MACOS_TM_LIST="${TMP_DIR}/tm_missing.list"
  printf '%s/does-not-exist\n' "$TMP_DIR" > "$MACOS_TM_LIST"
  if status_macos_timemachine_exclude; then
    fail "status_macos_timemachine_exclude should fail when no listed dirs exist"
  else
    pass "status_macos_timemachine_exclude rejects empty/missing dir list"
  fi

  # 16. Inference server warnings appear on Inference Servers page, not Index page
  (
    LOADED_HOST_PLUGINS=("testhost")
    AVAILABLE_HOST_PLUGINS=("testhost")
    HOST_PLUGIN_LOADED=([testhost]=1)
    HOST_PLUGIN_NAMES=([testhost]="TestHost")
    HOST_PLUGIN_CAPS=([testhost]="install")
    testhost_hw_warnings() { echo "  [TestHost] Simulated inference server warning"; }
    testhost_table_status() { echo "NOT INSTALLED|—"; }
    print_header() { :; }
    discover_host_plugins() { :; }
    IS_NIXOS=false

    read_choice_with_live_stats() { printf -v "$1" '%s' "q"; }
    idx_out="$(show_index)"
    assert_not_contains "$idx_out" "Simulated inference server warning" "show_index omits inference server hw_warnings"

    srv_out="$(show_inference_servers_page <<< "q")"
    assert_contains "$srv_out" "Simulated inference server warning" "show_inference_servers_page displays inference server hw_warnings"

    HOST_PLUGIN_URLS=([testhost]="https://example.com/testhost")
    link_row="$(format_server_row 0 false)"
    assert_contains "$link_row" $'\033]8;;https://example.com/testhost\033\\TestHost\033]8;;\033\\' "format_server_row wraps server name in OSC 8 hyperlink"
    assert_not_contains "$link_row" "[S]" "format_server_row omits [S] for non-fork servers"

    HOST_PLUGIN_FORKS=([testhost]="strata")
    fork_row="$(format_server_row 0 false)"
    assert_contains "$fork_row" "[S]" "format_server_row marks Strata forks with [S]"
    assert_contains "$srv_out" "Strata fork" "show_inference_servers_page displays Strata fork legend"

    HOST_PLUGIN_FORKS=([testhost]="llamacpp")
    lfork_row="$(format_server_row 0 false)"
    assert_contains "$lfork_row" "[L]" "format_server_row marks llama.cpp forks with [L]"
    assert_contains "$srv_out" "llama.cpp fork" "show_inference_servers_page displays llama.cpp fork legend"
  )

  # 17. PolyStrata, Basalt, Adamant, and Project Maya host plugins
  (
    IS_MACOS=false HAS_NVIDIA=true HAS_AMD=false HAS_INTEL_GPU=false
    AVAILABLE_HOST_PLUGINS=()
    discover_host_plugins
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "polystrata" "Linux with NVIDIA shows polystrata host plugin"
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "basalt" "Linux with NVIDIA shows basalt host plugin"
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "adamant" "Linux with NVIDIA shows adamant host plugin"
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "maya" "Linux with NVIDIA shows maya host plugin"
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "bigmoeonedge" "Linux with NVIDIA shows bigmoeonedge host plugin"
  )
  (
    IS_MACOS=false HAS_NVIDIA=false HAS_AMD=false HAS_INTEL_GPU=false
    AVAILABLE_HOST_PLUGINS=()
    discover_host_plugins
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "bigmoeonedge" "Linux without GPU shows bigmoeonedge host plugin"
  )
  (
    IS_MACOS=true IS_APPLE_SILICON=true HAS_NVIDIA=false HAS_AMD=false HAS_INTEL_GPU=false
    AVAILABLE_HOST_PLUGINS=()
    discover_host_plugins
    assert_contains "${AVAILABLE_HOST_PLUGINS[*]}" "bigmoeonedge" "macOS shows bigmoeonedge host plugin"
  )
)

# 18. sysctl previous-value capture round-trip (write_sysctl_with_prev / restore_sysctl_prev)
(
  log="${TMP_DIR}/sysctl_calls"
  : > "$log"
  sysctl() {
    case "$1" in
      -n) echo 60 ;;
      -w) echo "$2" >> "$log" ;;
      --system) : ;;
    esac
    return 0
  }
  conf="${TMP_DIR}/sysctl.d/99-strata-test.conf"
  mkdir -p "${TMP_DIR}/sysctl.d"
  write_sysctl_with_prev "$conf" "vm.foo=50"
  assert_contains "$(cat "$conf")" "# prev vm.foo=60" "write_sysctl_with_prev captures previous value"
  assert_contains "$(cat "$conf")" "vm.foo = 50" "write_sysctl_with_prev writes new value"
  restore_sysctl_prev "$conf"
  assert_contains "$(cat "$log")" "vm.foo=60" "restore_sysctl_prev replays previous value"
  [[ ! -f "$conf" ]] && pass "restore_sysctl_prev removes conf file" || fail "restore_sysctl_prev removes conf file"
)

# 18b. sysctl_tuning & numa_balancing apply/status/revert round-trip (override dirs)
(
  STRATA_SYSCTL_DIR="${TMP_DIR}/sysctl_tune"
  STRATA_TMPFILES_DIR="${TMP_DIR}/tmpfiles_tune"
  mkdir -p "$STRATA_SYSCTL_DIR" "$STRATA_TMPFILES_DIR"
  thp_supported() { return 1; }
  sysctl() { case "$1" in -n) echo 65530 ;; *) : ;; esac; return 0; }
  status_zram_swap() { return 1; }
  unit_exists() { return 1; }
  DISTRO_FAMILY="arch"
  rc_st=0; apply_sysctl_tuning >/dev/null || rc_st=$?
  assert_eq "$rc_st" "0" "apply_sysctl_tuning succeeds against fake dirs"
  status_sysctl_tuning && pass "status_sysctl_tuning true after apply" || fail "status_sysctl_tuning after apply"
  revert_sysctl_tuning >/dev/null
  [[ ! -f "${STRATA_SYSCTL_DIR}/99-strata-perf.conf" && ! -f "${STRATA_SYSCTL_DIR}/99-strata-swappiness.conf" ]] &&
    pass "revert_sysctl_tuning removes conf files" || fail "revert_sysctl_tuning removes conf files"
  status_sysctl_tuning && fail "status_sysctl_tuning should be false after revert" || pass "status_sysctl_tuning false after revert"

  sysctl() { return 0; }
  apply_numa_balancing >/dev/null
  assert_contains "$(cat "${STRATA_SYSCTL_DIR}/99-strata-numa.conf")" "kernel.numa_balancing = 0" "apply_numa_balancing writes conf to override dir"
  numa_balancing_managed && pass "numa_balancing_managed hook detects conf (dispatch to pack hook)" || fail "numa_balancing_managed after apply"
  is_step_managed_by_wizard numa_balancing && pass "is_step_managed_by_wizard dispatches to numa_balancing_managed" || fail "managed dispatch numa"
  revert_numa_balancing >/dev/null
  [[ ! -f "${STRATA_SYSCTL_DIR}/99-strata-numa.conf" ]] && pass "revert_numa_balancing removes conf" || fail "revert_numa_balancing removes conf"
  numa_balancing_managed && fail "numa_balancing_managed should be false after revert" || pass "numa_balancing_managed false after revert"
)

# 19. nvidia_clock_lock apply/status/revert round-trip (fake nvidia-smi, rc-dir service)
(
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false
  STRATA_RC_DIR="${TMP_DIR}/nvclk_rc"
  mkdir -p "$STRATA_RC_DIR"
  nvbin="${TMP_DIR}/nvclk_bin"
  mkdir -p "$nvbin"
  printf '#!/usr/bin/env bash\necho "All done."\nexit 0\n' > "${nvbin}/nvidia-smi"
  chmod +x "${nvbin}/nvidia-smi"
  PATH="${nvbin}:${PATH}"
  unit_enabled() { return 0; }
  HAS_NVIDIA=true NVIDIA_MAX_GFX_CLK=1455
  NVIDIA_GPU_INDICES=(0) NVIDIA_GPU_MAX_GFX_CLK=(1455) NVIDIA_GPU_MAX_MEM_CLK=(1000)
  NVIDIA_GPU_COMPUTE_CAP=(8.6) NVIDIA_GPU_NAMES=("Fake GPU")
  rc_cl=0; apply_nvidia_clock_lock >/dev/null || rc_cl=$?
  assert_eq "$rc_cl" "0" "apply_nvidia_clock_lock succeeds with fake nvidia-smi"
  assert_contains "$(cat "${STRATA_RC_DIR}/rc.strata.nvidia-clock-lock")" "-lgc 1455,1455" "clock-lock service locks max core clocks"
  status_nvidia_clock_lock && pass "status_nvidia_clock_lock true after apply" || fail "status_nvidia_clock_lock after apply"
  revert_nvidia_clock_lock >/dev/null
  [[ ! -f "${STRATA_RC_DIR}/rc.strata.nvidia-clock-lock" ]] && pass "revert_nvidia_clock_lock removes service" || fail "revert_nvidia_clock_lock removes service"
)

# 20. Security & regression tests from audit
(
  # 20a. --plugin rejects path traversal
  rc_trav=0
  bash "$SCRIPT" --plugin ../../../../tmp/evil --check >/dev/null 2>&1 || rc_trav=$?
  assert_eq "$rc_trav" "2" "--plugin rejects path traversal with exit 2"

  # 20b. _fetch_verified_plugin rejects tampered checksum
  bad_dir="${TMP_DIR}/bad_sha"
  mkdir -p "${bad_dir}/plugins/hosts" "${bad_dir}/cache"
  printf 'echo evil\n' > "${bad_dir}/plugins/hosts/fake.sh"
  printf 'hosts\tfake\tFake\tFake\tplugins/hosts/fake.sh\t0000000000000000000000000000000000000000000000000000000000000000\tall\n' > "${bad_dir}/plugins/registry.tsv"
  SCRIPT_DIR="${TMP_DIR}/nonexistent_repo"
  PLUGIN_CACHE_DIR="${bad_dir}/cache"
  PLUGIN_BASE_URL="file://${bad_dir}"
  REGISTRY_FETCHED=false REGISTRY_FILE_PATH=""
  rc_sha=0
  _fetch_verified_plugin hosts fake >/dev/null 2>&1 || rc_sha=$?
  [[ "$rc_sha" -ne 0 ]] && pass "_fetch_verified_plugin rejects SHA-256 mismatch" || fail "_fetch_verified_plugin accepted bad SHA-256"

  # 20c. _host_standard_uninstall refuses to remove shared system python3
  source "${REPO_ROOT}/plugins/hosts/_common.sh"
  confirm_yn() { return 0; }
  _host_owning_pkg() { echo "python"; }
  _host_pkg_uninstall() { touch "${TMP_DIR}/python_removed"; return 0; }
  _host_standard_uninstall "sglang" "SGLang" "sglang.service" "/usr/bin/python3" "manual" "sglang" >/dev/null 2>&1
  [[ ! -e "${TMP_DIR}/python_removed" ]] && pass "_host_standard_uninstall protects shared python3" || fail "_host_standard_uninstall tried to uninstall python3"

  # 20d. Boot hook exact suffix match: removing # strata:strata keeps # strata:strata-cpu-perf
  bh_file="${TMP_DIR}/rc.local.test"
  add_boot_hook "$bh_file" "# strata:strata" "[ -x /etc/rc.d/rc.strata.strata ] && /etc/rc.d/rc.strata.strata start # strata:strata"
  add_boot_hook "$bh_file" "# strata:strata-cpu-perf" "[ -x /etc/rc.d/rc.strata.strata-cpu-perf ] && /etc/rc.d/rc.strata.strata-cpu-perf start # strata:strata-cpu-perf"
  remove_boot_hook "$bh_file" "# strata:strata"
  assert_not_contains "$(cat "$bh_file")" "rc.strata.strata " "remove_boot_hook removes exact tag"
  assert_contains "$(cat "$bh_file")" "rc.strata.strata-cpu-perf" "remove_boot_hook preserves longer prefix-sharing tags"

  # 20e. _remove_kparam_from_file preserves rEFInd entry spacing (first token + untouched lines)
  rf_file="${TMP_DIR}/refind_test.conf"
  printf '"Boot standard"  "pcie_aspm=off root=UUID=abc"\n"Boot recovery"  "root=UUID=abc single"\n' > "$rf_file"
  _remove_kparam_from_file "pcie_aspm=off" "$rf_file"
  assert_contains "$(cat "$rf_file")" '"Boot standard" "root=UUID=abc"' "rEFInd python removal preserves quote delimiter"
  assert_contains "$(cat "$rf_file")" '"Boot recovery"  "root=UUID=abc single"' "rEFInd removal leaves untouched lines intact"

  # 20f. macOS launchd: root LaunchDaemon uses safe PATH, User= service installs as user LaunchAgent
  HAS_SYSTEMD=false HAS_LAUNCHD=true IS_MACOS=true
  TARGET_HOME="${TMP_DIR}/mac_home" TARGET_USER="testuser"
  STRATA_LAUNCHD_SYS_DIR="${TMP_DIR}/mac_sys_plists"
  STRATA_LAUNCHD_SYS_BIN_DIR="${TMP_DIR}/mac_sys_bin"
  STRATA_LAUNCHD_USER_DIR="${TMP_DIR}/mac_usr_plists"
  STRATA_LAUNCHD_USER_BIN_DIR="${TMP_DIR}/mac_usr_bin"
  mkdir -p "$TARGET_HOME" "$STRATA_LAUNCHD_SYS_DIR" "$STRATA_LAUNCHD_SYS_BIN_DIR" "$STRATA_LAUNCHD_USER_DIR" "$STRATA_LAUNCHD_USER_BIN_DIR"
  run_as_user_exec() { "$@"; }
  launchctl() { return 0; }
  install_service strata-macos-wired-limit.service >/dev/null 2>&1 <<'EOF'
[Service]
Type=oneshot
ExecStart=/usr/sbin/sysctl -w iogpu.wired_limit_mb=8192
EOF
  assert_not_contains "$(cat "${STRATA_LAUNCHD_SYS_BIN_DIR}/strata-macos-wired-limit.sh")" "$TARGET_HOME" "macOS root LaunchDaemon omits TARGET_HOME from PATH"
  install_service ollama.service >/dev/null 2>&1 <<'EOF'
[Service]
Type=simple
User=testuser
ExecStart=/opt/homebrew/bin/ollama serve
EOF
  [[ -f "${STRATA_LAUNCHD_USER_DIR}/com.strata.ollama.plist" ]] && pass "macOS User= service installs as user LaunchAgent" || fail "macOS User= service installed as root LaunchDaemon"
)

# 21. low_swappiness opt-in visibility, bpftune interaction, and apply/revert round-trip
(
  IS_MACOS=false
  STRATA_SYSCTL_DIR="${TMP_DIR}/sysctl_low_swap"
  mkdir -p "$STRATA_SYSCTL_DIR"
  sysctl() { case "$1" in -n) echo 150 ;; *) : ;; esac; return 0; }
  status_zram_swap() { return 0; }
  bpftune_active=true
  unit_active() { [[ "$1" == "bpftune.service" && "$bpftune_active" == true ]]; }

  is_opt_in_step low_swappiness && pass "low_swappiness is opt_in" || fail "low_swappiness should be opt_in"
  applicable_low_swappiness && fail "low_swappiness should be hidden when not applied and bpftune is active" || pass "low_swappiness hidden when not applied and bpftune is active"

  bpftune_active=false
  applicable_low_swappiness && pass "low_swappiness applicable when bpftune is inactive" || fail "low_swappiness should be applicable when bpftune is inactive"

  printf 'vm.swappiness = 100\n' > "${STRATA_SYSCTL_DIR}/99-strata-swappiness.conf"
  apply_low_swappiness >/dev/null
  status_low_swappiness && pass "status_low_swappiness true after apply" || fail "status_low_swappiness after apply"
  assert_contains "$(cat "${STRATA_SYSCTL_DIR}/99-strata-z-swappiness.conf")" "vm.swappiness = 10" "apply_low_swappiness writes vm.swappiness = 10"
  assert_eq "$(strata_swappiness_value)" "10" "strata_swappiness_value returns 10 when low_swappiness is applied"

  bpftune_active=true
  applicable_low_swappiness && pass "low_swappiness remains visible when applied even if bpftune becomes active" || fail "low_swappiness must stay visible when applied and bpftune is active"
  assert_contains "$(explain_low_swappiness)" "Reverting this option is recommended" "explain_low_swappiness recommends reverting when bpftune is active"
  assert_contains "$(check_note_low_swappiness)" "revert recommended" "check_note_low_swappiness flags bpftune conflict"

  revert_low_swappiness >/dev/null
  status_low_swappiness && fail "status_low_swappiness should be false after revert" || pass "status_low_swappiness false after revert"
  assert_contains "$(cat "${STRATA_SYSCTL_DIR}/99-strata-swappiness.conf")" "vm.swappiness = 100" "revert_low_swappiness restores zram swappiness to 100"
  applicable_low_swappiness && fail "low_swappiness should hide after revert while bpftune is active" || pass "low_swappiness hides after revert while bpftune is active"
)

# 22. Strata and Strata fork preset switching
(
  set +e
  source "${REPO_ROOT}/plugins/hosts/_common.sh"
  source "${REPO_ROOT}/plugins/hosts/strata.sh"

  STRATA_BIN="/usr/local/bin/strata"
  STRATA_RUNNING_PRESET=""
  STRATA_RUNNING_URL=""
  TARGET_HOME="${TMP_DIR}/preset_home"
  TARGET_USER="$(id -un)"
  HAS_SYSTEMD=true HAS_LAUNCHD=false
  mkdir -p "${TARGET_HOME}/.config/strata/launch-presets"
  echo '{}' > "${TARGET_HOME}/.config/strata/launch-presets/alpha.json"
  echo '{}' > "${TARGET_HOME}/.config/strata/launch-presets/beta.json"

  build_strata_options
  assert_contains "${ACTIVE_STRATA_OPTIONS[*]}" "preset" "build_strata_options includes preset when installed"
  assert_eq "$(title_strata_preset)" "Switch Strata Preset" "title_strata_preset returns title"
  STRATA_BIN=""
  assert_contains "$(badge_strata_preset)" "[NOT INSTALLED]" "badge_strata_preset shows NOT INSTALLED when binary missing"
  STRATA_BIN="/usr/local/bin/strata"
  STRATA_RUNNING_PRESET="alpha"
  assert_contains "$(badge_strata_preset)" "[alpha]" "badge_strata_preset shows active preset"
  assert_contains "$(explain_strata_preset)" "Active preset:" "explain_strata_preset shows active preset"
  STRATA_RUNNING_PRESET="very-long-preset-name"
  assert_contains "$(badge_strata_preset)" "very-long-pr" "badge_strata_preset truncates long preset name"
  STRATA_RUNNING_PRESET=""
  assert_contains "$(badge_strata_preset)" "[2 SAVED]" "badge_strata_preset shows saved preset count"
  assert_contains "$(explain_strata_preset)" "Saved presets: 2" "explain_strata_preset shows saved count"

  SVC_UNIT_FILE="${TMP_DIR}/strata.service.unit"
  SVC_LOG="${TMP_DIR}/svc_actions.log"
  LAUNCH_LOG="${TMP_DIR}/launch_actions.log"
  : > "$SVC_LOG"
  : > "$LAUNCH_LOG"
  MOCK_SVC_EXISTS=false
  MOCK_SVC_ACTIVE=false

  refresh_strata_bin() { :; }
  refresh_strata_running() { :; }
  strata_runtime_env_list() { :; }
  wait_for_strata_model_live() { return 0; }
  wait_for_strata_stopped() { MOCK_SVC_ACTIVE=false; STRATA_RUNNING_PRESET=""; return 0; }
  strata_service_installed() { [[ "$MOCK_SVC_EXISTS" == true ]]; }
  service_installed() { [[ "$1" == "strata.service" && "$MOCK_SVC_EXISTS" == true ]]; }
  unit_active() { [[ "$1" == "strata.service" && "$MOCK_SVC_ACTIVE" == true ]]; }
  install_service() {
    cat > "$SVC_UNIT_FILE"
    MOCK_SVC_EXISTS=true
    echo "install_service:$1" >> "$SVC_LOG"
    return 0
  }
  service_ctl() {
    echo "service_ctl:$1:${2:-}" >> "$SVC_LOG"
    case "$1" in
      start|restart) MOCK_SVC_ACTIVE=true ;;
      stop) MOCK_SVC_ACTIVE=false ;;
    esac
    return 0
  }
  run_as_user_exec() {
    echo "run:$*" >> "$LAUNCH_LOG"
    return 0
  }

  # 22a. Confirm + no existing service -> creates and starts service
  confirm_yn() { return 0; }
  strata_action_preset >/dev/null <<< "1"
  assert_contains "$(cat "$SVC_UNIT_FILE")" "--preset \"alpha\"" "strata_action_preset creates service with alpha"
  assert_contains "$(cat "$SVC_LOG")" "install_service:strata.service" "strata_action_preset installs new service"
  assert_contains "$(cat "$SVC_LOG")" "service_ctl:start:strata.service" "strata_action_preset starts new service"

  # 22b. Confirm + existing running service -> updates and restarts service
  : > "$SVC_LOG"
  MOCK_SVC_EXISTS=true
  MOCK_SVC_ACTIVE=true
  strata_action_preset >/dev/null <<< "2"
  assert_contains "$(cat "$SVC_UNIT_FILE")" "--preset \"beta\"" "strata_action_preset updates service to beta"
  assert_contains "$(cat "$SVC_LOG")" "service_ctl:restart:strata.service" "strata_action_preset restarts running service"

  # 22c. Confirm + existing stopped service -> updates and starts service
  : > "$SVC_LOG"
  MOCK_SVC_EXISTS=true
  MOCK_SVC_ACTIVE=false
  strata_action_preset >/dev/null <<< "1"
  assert_contains "$(cat "$SVC_UNIT_FILE")" "--preset \"alpha\"" "strata_action_preset updates stopped service to alpha"
  assert_contains "$(cat "$SVC_LOG")" "service_ctl:start:strata.service" "strata_action_preset starts stopped service"

  # 22d. Decline + running service -> does not edit service, stops it, launches directly
  : > "$SVC_LOG"
  : > "$LAUNCH_LOG"
  MOCK_SVC_EXISTS=true
  MOCK_SVC_ACTIVE=true
  confirm_yn() { return 1; }
  strata_action_preset >/dev/null <<< "2"
  assert_contains "$(cat "$SVC_UNIT_FILE")" "--preset \"alpha\"" "declining leaves existing service unit untouched"
  assert_not_contains "$(cat "$SVC_LOG")" "install_service" "declining does not reinstall service"
  assert_contains "$(cat "$SVC_LOG")" "service_ctl:stop:strata.service" "declining stops running service"
  assert_contains "$(cat "$LAUNCH_LOG")" "launch --preset beta --no-tui --yes" "declining launches preset directly"

  # 22d2. Edge cases: cancel, invalid choice, non-service running instance, empty presets, install_strata_service_fn
  : > "$SVC_LOG"
  : > "$LAUNCH_LOG"
  strata_action_preset >/dev/null <<< ""
  [[ ! -s "$SVC_LOG" ]] && ! grep -q "launch --preset" "$LAUNCH_LOG" && pass "strata_action_preset empty input cancels" || fail "strata_action_preset empty input did not cancel"

  rc_inv=0
  strata_action_preset >/dev/null 2>&1 <<< "99" || rc_inv=$?
  (( rc_inv != 0 )) && pass "strata_action_preset rejects out-of-range choice" || fail "strata_action_preset accepted out-of-range choice"

  MOCK_SVC_EXISTS=false
  MOCK_SVC_ACTIVE=false
  STRATA_RUNNING_PRESET="alpha"
  : > "$LAUNCH_LOG"
  confirm_yn() { return 0; }
  strata_action_preset >/dev/null <<< "2"
  assert_contains "$(cat "$LAUNCH_LOG")" "launch --stop" "confirming with non-service running instance stops it first"

  MOCK_SVC_EXISTS=false
  MOCK_SVC_ACTIVE=false
  STRATA_RUNNING_PRESET="alpha"
  : > "$LAUNCH_LOG"
  confirm_yn() { return 1; }
  strata_action_preset >/dev/null <<< "2"
  assert_contains "$(cat "$LAUNCH_LOG")" "launch --stop" "declining with non-service running instance stops it first"
  assert_contains "$(cat "$LAUNCH_LOG")" "launch --preset beta --no-tui --yes" "declining with non-service running instance launches new preset"

  : > "$SVC_LOG"
  MOCK_SVC_EXISTS=false
  MOCK_SVC_ACTIVE=false
  STRATA_RUNNING_PRESET=""
  install_strata_service_fn >/dev/null <<< "1"
  assert_contains "$(cat "$SVC_LOG")" "install_service:strata.service" "install_strata_service_fn uses shared unit writer"

  rm -f "${TARGET_HOME}/.config/strata/launch-presets/"*.json
  assert_contains "$(badge_strata_preset)" "[NONE SAVED]" "badge_strata_preset shows NONE SAVED when empty"
  confirm_yn() { return 1; }
  strata_action_preset >/dev/null && pass "strata_action_preset handles 0 presets cleanly" || fail "strata_action_preset failed on 0 presets"

  # 22e. Fork options list + JSON preset discovery + _host_switch_config_preset
  assert_contains "$(_host_build_options_list true false "installer" false true)" "preset" "_host_build_options_list includes preset when enabled"
  assert_not_contains "$(_host_build_options_list true false "installer" false false)" "preset" "_host_build_options_list omits preset when disabled"
  assert_contains "$(_host_option_row 0 "preset" "Basalt" "basalt.service" "v1.0" false false)" "[PRESET]" "_host_option_row renders preset badge"
  assert_contains "$(_host_option_row 0 "preset" "Basalt" "basalt.service" "v1.0" false false)" "Switch Basalt preset" "_host_option_row renders preset title"

  fork_dir="${TMP_DIR}/fork_presets"
  mkdir -p "${fork_dir}/presets"
  echo '{}' > "${fork_dir}/basalt_config.json"
  echo '{}' > "${fork_dir}/presets/fast.json"
  echo '{}' > "${fork_dir}/package.json"
  echo '{}' > "${fork_dir}/model.tune.json"
  found_presets="$(_host_find_json_presets "$fork_dir" "${fork_dir}/presets" "$fork_dir")"
  assert_contains "$found_presets" "basalt_config.json" "_host_find_json_presets finds config json"
  assert_contains "$found_presets" "fast.json" "_host_find_json_presets finds preset json"
  assert_not_contains "$found_presets" "package.json" "_host_find_json_presets skips package.json"
  assert_not_contains "$found_presets" "model.tune.json" "_host_find_json_presets skips .tune.json"

  FORK_UNIT_FILE="${TMP_DIR}/basalt.service.unit"
  FORK_SVC_LOG="${TMP_DIR}/fork_svc.log"
  FORK_RUN_LOG="${TMP_DIR}/fork_run.log"
  : > "$FORK_SVC_LOG"
  : > "$FORK_RUN_LOG"
  FORK_SVC_EXISTS=true
  FORK_SVC_ACTIVE=true
  service_installed() { [[ "$1" == "basalt.service" && "$FORK_SVC_EXISTS" == true ]]; }
  unit_active() { [[ "$1" == "basalt.service" && "$FORK_SVC_ACTIVE" == true ]]; }
  _host_proc_running() { return 1; }
  _host_endpoint_running() { return 0; }
  install_service() {
    cat > "$FORK_UNIT_FILE"
    FORK_SVC_EXISTS=true
    echo "install_service:$1" >> "$FORK_SVC_LOG"
    return 0
  }
  service_ctl() {
    echo "service_ctl:$1:${2:-}" >> "$FORK_SVC_LOG"
    case "$1" in
      start|restart) FORK_SVC_ACTIVE=true ;;
      stop) FORK_SVC_ACTIVE=false ;;
    esac
    return 0
  }
  run_as_user_exec() {
    echo "run:$*" >> "$FORK_RUN_LOG"
    return 0
  }

  confirm_yn() { return 0; }
  _host_switch_config_preset \
    --name "Basalt" --unit "basalt.service" --desc "Basalt Server" \
    --proc-re "basalt serve" --work-dir "$fork_dir" \
    --cmd-template "/usr/local/bin/basalt serve --config {CONFIG}" \
    --url "http://127.0.0.1:8080" --log-file "${TMP_DIR}/basalt.log" \
    --dir "$fork_dir" --dir "${fork_dir}/presets" >/dev/null <<< "2"
  assert_contains "$(cat "$FORK_UNIT_FILE")" "fast.json" "fork preset switch updates service unit"
  assert_contains "$(cat "$FORK_SVC_LOG")" "service_ctl:restart:basalt.service" "fork preset switch restarts running service"

  : > "$FORK_SVC_LOG"
  : > "$FORK_RUN_LOG"
  confirm_yn() { return 1; }
  _host_switch_config_preset \
    --name "Basalt" --unit "basalt.service" --desc "Basalt Server" \
    --proc-re "basalt serve" --work-dir "$fork_dir" \
    --cmd-template "/usr/local/bin/basalt serve --config {CONFIG}" \
    --url "http://127.0.0.1:8080" --log-file "${TMP_DIR}/basalt.log" \
    --dir "$fork_dir" --dir "${fork_dir}/presets" >/dev/null <<< "1"
  assert_contains "$(cat "$FORK_UNIT_FILE")" "fast.json" "declining fork preset switch leaves service unit untouched"
  assert_not_contains "$(cat "$FORK_SVC_LOG")" "install_service" "declining fork preset switch does not edit service"
  assert_contains "$(cat "$FORK_SVC_LOG")" "service_ctl:stop:basalt.service" "declining fork preset switch stops running service"
  assert_contains "$(cat "$FORK_RUN_LOG")" "basalt_config.json" "declining fork preset switch launches selected config directly"

  # 22f. Fork switch edge cases: no existing service, stopped service, cancel, invalid, empty dir
  : > "$FORK_SVC_LOG"
  FORK_SVC_EXISTS=false
  FORK_SVC_ACTIVE=false
  confirm_yn() { return 0; }
  _host_switch_config_preset \
    --name "Basalt" --unit "basalt.service" --desc "Basalt Server" \
    --proc-re "basalt serve" --work-dir "$fork_dir" \
    --cmd-template "/usr/local/bin/basalt serve --config {CONFIG}" \
    --url "http://127.0.0.1:8080" --log-file "${TMP_DIR}/basalt.log" \
    --dir "$fork_dir" --dir "${fork_dir}/presets" >/dev/null <<< "1"
  assert_contains "$(cat "$FORK_SVC_LOG")" "install_service:basalt.service" "fork preset switch creates new service when absent"
  assert_contains "$(cat "$FORK_SVC_LOG")" "service_ctl:start:basalt.service" "fork preset switch starts new service"

  : > "$FORK_SVC_LOG"
  FORK_SVC_EXISTS=true
  FORK_SVC_ACTIVE=false
  _host_switch_config_preset \
    --name "Basalt" --unit "basalt.service" --desc "Basalt Server" \
    --proc-re "basalt serve" --work-dir "$fork_dir" \
    --cmd-template "/usr/local/bin/basalt serve --config {CONFIG}" \
    --url "http://127.0.0.1:8080" --log-file "${TMP_DIR}/basalt.log" \
    --dir "$fork_dir" --dir "${fork_dir}/presets" >/dev/null <<< "2"
  assert_contains "$(cat "$FORK_SVC_LOG")" "service_ctl:start:basalt.service" "fork preset switch starts stopped service"

  : > "$FORK_SVC_LOG"
  _host_switch_config_preset \
    --name "Basalt" --unit "basalt.service" --desc "Basalt Server" \
    --proc-re "basalt serve" --work-dir "$fork_dir" \
    --cmd-template "/usr/local/bin/basalt serve --config {CONFIG}" \
    --dir "$fork_dir" >/dev/null <<< ""
  [[ ! -s "$FORK_SVC_LOG" ]] && pass "fork preset switch cancels on empty input" || fail "fork preset switch did not cancel on empty input"

  rc_fork_inv=0
  _host_switch_config_preset \
    --name "Basalt" --unit "basalt.service" --desc "Basalt Server" \
    --proc-re "basalt serve" --work-dir "$fork_dir" \
    --cmd-template "/usr/local/bin/basalt serve --config {CONFIG}" \
    --dir "$fork_dir" >/dev/null 2>&1 <<< "99" || rc_fork_inv=$?
  (( rc_fork_inv != 0 )) && pass "fork preset switch rejects invalid selection" || fail "fork preset switch accepted invalid selection"

  empty_fork_dir="${TMP_DIR}/empty_fork"
  mkdir -p "$empty_fork_dir"
  assert_contains "$(_host_switch_config_preset --name "Basalt" --unit "basalt.service" --desc "Basalt" --cmd-template "basalt --config {CONFIG}" --dir "$empty_fork_dir")" "No saved Basalt preset/config files" "fork preset switch reports missing presets"

  # 22g. Fork plugin dispatch wiring (basalt, adamant, polystrata)
  source "${REPO_ROOT}/plugins/hosts/basalt.sh"
  source "${REPO_ROOT}/plugins/hosts/adamant.sh"
  source "${REPO_ROOT}/plugins/hosts/polystrata.sh"
  BASALT_BIN="/usr/local/bin/basalt"
  ADAMANT_BIN="/usr/local/bin/adamant"
  POLYSTRATA_BIN="/usr/bin/python3"
  _host_switch_config_preset() { echo "called:$*"; }
  assert_contains "$(_basalt_dispatch preset)" "--unit basalt.service" "_basalt_dispatch preset invokes _host_switch_config_preset"
  assert_contains "$(_adamant_dispatch preset)" "--unit adamant.service" "_adamant_dispatch preset invokes _host_switch_config_preset"
  assert_contains "$(_polystrata_dispatch preset)" "--unit polystrata.service" "_polystrata_dispatch preset invokes _host_switch_config_preset"
)

# 23. Running inference servers summary on Index page
(
  source "${REPO_ROOT}/strata-performance-setup.sh"
  source "${REPO_ROOT}/plugins/hosts/_common.sh"

  # Single-model server: shows only first model + preset when available
  single_out="$(_host_std_running_summary "Strata" "http://127.0.0.1:8080" true false "qwen3-32b,alias-model" "fast-qwen")"
  assert_contains "$single_out" "Strata:" "_host_std_running_summary prints server label"
  assert_contains "$single_out" "qwen3-32b" "_host_std_running_summary shows serving model"
  assert_not_contains "$single_out" "alias-model" "_host_std_running_summary hides extra models for single-model server"
  assert_contains "$single_out" "(preset: fast-qwen)" "_host_std_running_summary shows preset name for single-model server"

  # Single-model server with preset only (no model string)
  preset_only_out="$(_host_std_running_summary "Basalt" "" true false "" "my-basalt")"
  assert_contains "$preset_only_out" "preset: my-basalt" "_host_std_running_summary shows preset when model unavailable"

  # Multi-model server: shows all models comma-separated
  multi_out="$(_host_std_running_summary "Ollama" "http://127.0.0.1:11434" true true "llama3.2:latest,qwen2.5:7b")"
  assert_contains "$multi_out" "llama3.2:latest, qwen2.5:7b" "_host_std_running_summary shows all models for multi-model server"

  # Multi-model server with no loaded models
  multi_idle_out="$(_host_std_running_summary "Ollama" "http://127.0.0.1:11434" true true "")"
  assert_contains "$multi_idle_out" "running (no model loaded)" "_host_std_running_summary shows no-model-loaded for idle multi-model server"

  # Stopped server outputs nothing
  stopped_out="$(_host_std_running_summary "vLLM" "http://127.0.0.1:8000" false false "some-model")"
  assert_eq "$stopped_out" "" "_host_std_running_summary emits nothing when stopped"

  # _host_detect_running_preset parses --config and --preset from ps/systemd
  ps() { echo "/usr/local/bin/basalt serve --config /home/u/.config/basalt/presets/qwen-fast.json --port 8080"; }
  assert_eq "$(_host_detect_running_preset "basalt" "")" "qwen-fast" "_host_detect_running_preset extracts --config json basename"
  ps() { echo "/usr/local/bin/strata launch --preset alpha-70b --no-tui"; }
  assert_eq "$(_host_detect_running_preset "strata" "")" "alpha-70b" "_host_detect_running_preset extracts --preset value"
  unset -f ps

  # print_header toggle renders Running Inference Servers above [STATS]
  LOADED_HOST_PLUGINS=("mockhost")
  mockhost_running_summary() {
    echo "MockHost:      Qwen3-8B (preset: dev)"
  }
  NO_PLUGINS=false
  AVAILABLE_HOST_PLUGINS=("mockhost")
  hdr_toggle="$(print_header toggle)"
  assert_contains "$hdr_toggle" "Running Inference Servers:" "print_header toggle shows Running Inference Servers heading"
  assert_contains "$hdr_toggle" "MockHost:      Qwen3-8B (preset: dev)" "print_header toggle shows running server summary"
  # Verify Running Inference Servers and separator appear before [STATS]
  pos_srv="${hdr_toggle%%Running Inference Servers:*}"
  pos_stats="${hdr_toggle%%\[STATS\]*}"
  (( ${#pos_srv} < ${#pos_stats} )) && pass "Running Inference Servers appears above [STATS]" || fail "Running Inference Servers should appear above [STATS]"
  between_srv_stats="${hdr_toggle#*"MockHost:      Qwen3-8B (preset: dev)"}"
  between_srv_stats="${between_srv_stats%%\[STATS\]*}"
  assert_contains "$between_srv_stats" "────" "print_header toggle renders horizontal separator between running servers and [STATS]"

  # When no servers are running, heading is omitted
  mockhost_running_summary() { :; }
  hdr_none="$(print_header toggle)"
  assert_not_contains "$hdr_none" "Running Inference Servers:" "print_header toggle omits heading when no servers are running"

  # Ollama running with no loaded models must NOT fall back to /v1/models on disk
  set +e
  source "${REPO_ROOT}/plugins/hosts/ollama.sh"
  _ollama_running() { return 0; }
  _ollama_loaded_models() { echo ""; }
  _host_openai_models() { echo "pulled-on-disk-model"; }
  ol_idle="$(ollama_running_summary)"
  assert_contains "$ol_idle" "running (no model loaded)" "ollama_running_summary reports no model loaded when /api/ps is empty"
  assert_not_contains "$ol_idle" "pulled-on-disk-model" "ollama_running_summary does not fall back to /v1/models"
)

# 24. nvdriver experimental driver: hardware gate, marker, update detection
(
  HAS_NVIDIA=true IS_JETSON=false IS_MACOS=false
  DISTRO_FAMILY=arch
  NVIDIA_GPU_INDICES=(0) NVIDIA_GPU_COMPUTE_CAP=("8.6")
  NVDRIVER_MARKER="${TMP_DIR}/strata-nvdriver.conf"

  nvdriver_supported_gpu && pass "nvdriver_supported_gpu accepts CC 8.6" || fail "nvdriver_supported_gpu CC 8.6"
  NVIDIA_GPU_COMPUTE_CAP=("3.2")
  nvdriver_supported_gpu && fail "nvdriver_supported_gpu should reject CC 3.2 (Kepler)" || pass "nvdriver_supported_gpu rejects CC 3.2"
  NVIDIA_GPU_COMPUTE_CAP=("12.0")
  nvdriver_supported_gpu && pass "nvdriver_supported_gpu accepts CC 12.0 (Blackwell)" || fail "nvdriver_supported_gpu CC 12.0"

  applicable_nvdriver && pass "applicable_nvdriver passes on Maxwell+ NVIDIA host" || fail "applicable_nvdriver Maxwell+"
  secure_boot_enabled() { return 0; }
  applicable_nvdriver && fail "applicable_nvdriver should hide on Secure Boot" || pass "applicable_nvdriver hides on Secure Boot"
  secure_boot_enabled() { return 1; }
  IS_JETSON=true
  applicable_nvdriver && fail "applicable_nvdriver should hide on Jetson" || pass "applicable_nvdriver hides on Jetson"
  IS_JETSON=false

  declare -F legend_nvdriver >/dev/null && legend_nvdriver | grep -q 'EXP!' \
    && pass "legend_nvdriver emits [EXP!] legend item" || fail "legend_nvdriver"

  printf 'path=aur\ndriver=nvidia\npkgs=nvidia nvidia-utils\n' > "$NVDRIVER_MARKER"
  [[ "$(nvdriver_marker_get path)" == "aur" ]] && pass "nvdriver_marker_get reads path" || fail "nvdriver_marker_get path"
  [[ "$(nvdriver_marker_get pkgs)" == "nvidia nvidia-utils" ]] && pass "nvdriver_marker_get reads pkgs" || fail "nvdriver_marker_get pkgs"
  status_nvdriver && pass "status_nvdriver detects marker" || fail "status_nvdriver marker"
  status_nvdriver_update && fail "status_nvdriver_update must never report applied" || pass "status_nvdriver_update never applied"

  pacman() { [[ "${1:-} ${2:-}" == "-Q nvdriver-git" ]] && echo "nvdriver-git 0.1.0.r1.g1234-1"; }
  nvdriver_aur_latest_version() { echo "0.1.1.r2.g5678-1"; }
  NVDRIVER_UPDATE_AVAIL=""
  applicable_nvdriver_update && pass "applicable_nvdriver_update shows row when AUR version differs" || fail "applicable_nvdriver_update AUR differs"
  [[ "$NVDRIVER_UPDATE_AVAIL" == "1" ]] && pass "nvdriver_update_available caches avail=1" || fail "cache avail=1"
  nvdriver_aur_latest_version() { echo "0.1.0.r1.g1234-1"; }
  applicable_nvdriver_update && pass "nvdriver_update_available uses cache (no re-query)" || fail "cache reuse"
  NVDRIVER_UPDATE_AVAIL=""
  applicable_nvdriver_update || pass "applicable_nvdriver_update hides when versions match" || fail "matching versions hidden"
  check_note_nvdriver | grep -q 'installed' && pass "check_note_nvdriver reports installed" || fail "check_note_nvdriver installed"

  printf 'path=source\ndriver=nvidia\npkgs=\nsha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' > "$NVDRIVER_MARKER"
  nvdriver_master_sha() { echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"; }
  NVDRIVER_UPDATE_AVAIL=""
  applicable_nvdriver_update && pass "applicable_nvdriver_update shows row when master sha differs" || fail "source sha differs"
  check_note_nvdriver | grep -q 'update available' && pass "check_note_nvdriver reports update available" || fail "check_note_nvdriver update"
)

# 25. Index legend plugin hook (legend_<step>) feeds the Index legend
(
  ACTIVE_STEPS=(nvdriver nvidia_p2p_open step_without_legend_hook)
  leg_items="$(index_legend_plugin_items)"
  assert_contains "$leg_items" "EXP!" "index_legend_plugin_items emits legend_nvdriver entry"
  (( $(wc -l <<<"$leg_items") == 1 )) && pass "index_legend_plugin_items emits one item per legend hook" || fail "legend item count"
  ACTIVE_STEPS=()
  [[ -z "$(index_legend_plugin_items)" ]] && pass "index_legend_plugin_items empty when no active steps" || fail "legend empty array"
)

# 25b. Legend renders as a vertical list, every line within the options-table width
(
  long_item="$(printf '\033[35m[EXP!]\033[0m %s' "$(printf 'y%.0s' {1..120})")"
  packed="$(index_legend_lines "$(printf '\033[33m[!]\033[0m idle power')" "$(printf '\033[34m[OPT]\033[0m trade-off')" "$long_item")"
  (( $(grep -c '' <<<"$packed") == 3 )) && pass "index_legend_lines emits one line per item" || fail "legend line count"
  ok=true
  while IFS= read -r leg_line; do
    leg_vis="${leg_line//$'\033'\[*([0-9;])m/}"
    (( ${#leg_vis} <= 108 )) || ok=false
  done <<<"$packed"
  [[ "$ok" == true ]] && pass "every legend line fits the 108-col table width" || fail "legend line width"
)

# 26. nvdriver apply/revert/update round-trips (mocked package/git/AUR layer)
(
  REC="${TMP_DIR}/nvdriver_rec_a"; : > "$REC"
  NVDRIVER_MARKER="${TMP_DIR}/nvdriver_marker_a"
  NVDRIVER_SRC_DIR="${TMP_DIR}/nvdriver_src_a"
  uname() { echo x86_64; }
  lsmod() { echo "nvidia 36700160 0"; }
  pacman() {
    case "${1:-}" in
      -Qq) printf 'nvidia\nnvidia-utils\nnvidia-settings\n' ;;
      -R)  echo "pacman_remove:$*" >> "$REC" ;;
    esac
  }
  dpkg-query() { printf 'nvidia-driver-550\nnvidia-kernel-common\n'; }
  nvdriver_ensure_aur_helper() { AUR_HELPER=yay; return 0; }
  aur_install() { echo "aur_install:$*" >> "$REC"; return 0; }
  nvdriver_rebuild_initramfs() { echo "rebuild_initramfs" >> "$REC"; return 0; }
  NVDRIVER_CONFIRM=0
  confirm_yn() { return "$NVDRIVER_CONFIRM"; }
  DISTRO_FAMILY=arch HAS_NVIDIA=true IS_JETSON=false
  NVDRIVER_UPDATE_AVAIL="" REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false

  rm -f "$NVDRIVER_MARKER"
  apply_nvdriver >/dev/null 2>&1
  [[ -f "$NVDRIVER_MARKER" ]] && pass "apply_nvdriver (aur) writes marker" || fail "apply aur marker"
  [[ "$(nvdriver_marker_get path)" == "aur" ]] && pass "apply_nvdriver (aur) records path=aur" || fail "path=aur"
  [[ "$(nvdriver_marker_get driver)" == "nvidia" ]] && pass "apply_nvdriver records previous driver (nvidia)" || fail "driver record"
  pkgs_rec="$(nvdriver_marker_get pkgs)"
  [[ "${pkgs_rec% }" == "nvidia nvidia-utils nvidia-settings" ]] && pass "apply_nvdriver records stock packages" || fail "pkgs record"
  grep -q "aur_install:nvdriver-git" "$REC" && pass "apply_nvdriver (aur) installs nvdriver-git via AUR" || fail "aur_install call"
  [[ "$REBOOT_REQUIRED" == true && "$REBOOT_PROMPT_PENDING" == true ]] && pass "apply_nvdriver sets reboot flags" || fail "reboot flags"

  rm -f "$NVDRIVER_MARKER"; : > "$REC"
  NVDRIVER_CONFIRM=1
  apply_nvdriver >/dev/null 2>&1
  [[ ! -f "$NVDRIVER_MARKER" ]] && pass "apply_nvdriver cancels without marker when declined" || fail "cancel path"
  NVDRIVER_CONFIRM=0

  DISTRO_FAMILY=nixos
  rm -f "$NVDRIVER_MARKER"
  rc=0; out="$(apply_nvdriver 2>&1)" || rc=$?
  assert_contains "$out" "NixOS" "apply_nvdriver aborts on NixOS with guidance"
  assert_eq "$rc" "1" "apply_nvdriver nixos exits 1"
)

(
  REC="${TMP_DIR}/nvdriver_rec_b"; : > "$REC"
  NVDRIVER_MARKER="${TMP_DIR}/nvdriver_marker_b"
  NVDRIVER_SRC_DIR="${TMP_DIR}/nvdriver_src_b"
  uname() { echo x86_64; }
  lsmod() { echo "nvidia 1 0"; }
  dpkg-query() { printf 'nvidia-driver-550\n'; }
  prompt_install_deps() { echo "prompt_deps:$*" >> "$REC"; return 0; }
  run_as_user_exec() { echo "rau:$*" >> "$REC"; return 0; }
  git() { case "$*" in *rev-parse*) echo "cafe1234567890abcdef1234567890abcdef12345" ;; esac; }
  nvdriver_rebuild_initramfs() { echo "rebuild_initramfs" >> "$REC"; return 0; }
  confirm_yn() { return 0; }
  DISTRO_FAMILY=debian HAS_NVIDIA=true IS_JETSON=false
  rm -f "$NVDRIVER_MARKER"
  apply_nvdriver >/dev/null 2>&1
  [[ -f "$NVDRIVER_MARKER" ]] && pass "apply_nvdriver (source) writes marker" || fail "source marker"
  [[ "$(nvdriver_marker_get path)" == "source" ]] && pass "apply_nvdriver (source) records path=source" || fail "path=source"
  [[ "$(nvdriver_marker_get sha)" == "cafe1234567890abcdef1234567890abcdef12345" ]] && pass "apply_nvdriver (source) records master sha" || fail "sha record"
  grep -q "prompt_deps:" "$REC" && pass "apply_nvdriver (source) installs build deps" || fail "deps"
  grep -q "install.sh" "$REC" && pass "apply_nvdriver (source) runs upstream install.sh" || fail "install.sh"
  grep -q "rebuild_initramfs" "$REC" && pass "apply_nvdriver (source) rebuilds initramfs" || fail "initramfs"
)

(
  REC="${TMP_DIR}/nvdriver_rec_c"; : > "$REC"
  NVDRIVER_MARKER="${TMP_DIR}/nvdriver_marker_c"
  NVDRIVER_SRC_DIR="${TMP_DIR}/nvdriver_src_c"
  uname() { echo x86_64; }
  pacman() { case "${1:-}" in -R) echo "pacman_remove:$*" >> "$REC" ;; esac; }
  pkg_available() { return 0; }
  pkg_install() { echo "pkg_install:$*" >> "$REC"; return 0; }
  nvdriver_rebuild_initramfs() { echo "rebuild_initramfs" >> "$REC"; return 0; }
  run_as_user_exec() { echo "rau:$*" >> "$REC"; return 0; }
  DISTRO_FAMILY=arch HAS_NVIDIA=true
  REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false

  printf 'path=aur\ndriver=nvidia\npkgs=nvidia nvidia-utils\n' > "$NVDRIVER_MARKER"
  revert_nvdriver >/dev/null 2>&1
  grep -q "pacman_remove:-R --noconfirm nvdriver-git" "$REC" && pass "revert_nvdriver (aur) removes nvdriver-git" || fail "aur remove"
  grep -q "pkg_install:nvidia nvidia-utils" "$REC" && pass "revert_nvdriver (aur) reinstalls stock packages" || fail "aur reinstall"
  [[ ! -f "$NVDRIVER_MARKER" ]] && pass "revert_nvdriver removes marker" || fail "marker removed"
  [[ "$REBOOT_REQUIRED" == true && "$REBOOT_PROMPT_PENDING" == true ]] && pass "revert_nvdriver sets reboot flags" || fail "revert reboot flags"

  printf 'path=source\ndriver=nvidia\npkgs=\nsha=cafe\n' > "$NVDRIVER_MARKER"
  mkdir -p "$NVDRIVER_SRC_DIR/.git"
  : > "$REC"
  revert_nvdriver >/dev/null 2>&1
  grep -q "uninstall.sh" "$REC" && pass "revert_nvdriver (source) runs uninstall.sh" || fail "source uninstall"
  [[ ! -d "$NVDRIVER_SRC_DIR" ]] && pass "revert_nvdriver (source) removes source tree" || fail "tree removed"
  [[ ! -f "$NVDRIVER_MARKER" ]] && pass "revert_nvdriver (source) removes marker" || fail "marker removed (source)"
)

(
  REC="${TMP_DIR}/nvdriver_rec_d"; : > "$REC"
  NVDRIVER_MARKER="${TMP_DIR}/nvdriver_marker_d"
  NVDRIVER_SRC_DIR="${TMP_DIR}/nvdriver_src_d"
  uname() { echo x86_64; }
  pacman() { case "${1:-} ${2:-}" in "-Q nvdriver-git") echo "nvdriver-git 0.1.0-1" ;; esac; }
  nvdriver_aur_latest_version() { echo "0.2.0-1"; }
  nvdriver_ensure_aur_helper() { AUR_HELPER=yay; return 0; }
  aur_install() { echo "aur_install:$*" >> "$REC"; return 0; }
  nvdriver_rebuild_initramfs() { echo "rebuild_initramfs" >> "$REC"; return 0; }
  nvdriver_master_sha() { echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"; }
  run_as_user_exec() { echo "rau:$*" >> "$REC"; return 0; }
  DISTRO_FAMILY=arch HAS_NVIDIA=true
  REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false

  printf 'path=aur\ndriver=nvidia\npkgs=\n' > "$NVDRIVER_MARKER"
  apply_nvdriver_update >/dev/null 2>&1
  grep -q "aur_install:nvdriver-git" "$REC" && pass "apply_nvdriver_update (aur) reinstalls newer AUR package" || fail "aur update"
  [[ "$REBOOT_REQUIRED" == true ]] && pass "apply_nvdriver_update sets reboot flags" || fail "update reboot flags"

  printf 'path=source\ndriver=nvidia\npkgs=\nsha=aaaa\n' > "$NVDRIVER_MARKER"
  mkdir -p "$NVDRIVER_SRC_DIR/.git"
  : > "$REC"
  apply_nvdriver_update >/dev/null 2>&1
  grep -q "pull --ff-only" "$REC" && pass "apply_nvdriver_update (source) pulls master" || fail "source pull"
  grep -q "install.sh" "$REC" && pass "apply_nvdriver_update (source) reinstalls" || fail "source reinstall"
  [[ "$(nvdriver_marker_get sha)" == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]] && pass "apply_nvdriver_update (source) records new sha" || fail "new sha"
)

(
  REC="${TMP_DIR}/nvdriver_rec_e"; : > "$REC"
  NVDRIVER_MARKER="${TMP_DIR}/nvdriver_marker_e"
  NVDRIVER_SRC_DIR="${TMP_DIR}/nvdriver_src_e"

  AUR_HELPER=""
  pkg_install() { echo "pkg_install:$*" >> "$REC"; return 0; }
  run_as_user_exec() { echo "rau:$*" >> "$REC"; return 0; }
  nvdriver_ensure_aur_helper
  [[ "$AUR_HELPER" == "yay" ]] && pass "nvdriver_ensure_aur_helper bootstraps yay" || fail "yay bootstrap"
  grep -q "pkg_install:base-devel git" "$REC" && pass "ensure_aur_helper installs base-devel+git" || fail "base-devel"
  grep -q "yay.git" "$REC" && pass "ensure_aur_helper clones yay from AUR" || fail "yay clone"
  grep -q "makepkg -si" "$REC" && pass "ensure_aur_helper builds yay via makepkg" || fail "makepkg"

  lsmod() { echo "nouveau 1234 0"; }
  pacman() { case "${1:-}" in -Qq) printf 'nvidia\nnvidia-utils\n' ;; esac; }
  NVDRIVER_PREV_DRIVER=""; NVDRIVER_PREV_PKGS=""
  DISTRO_FAMILY=arch
  nvdriver_record_prev_state
  [[ "$NVDRIVER_PREV_DRIVER" == "nouveau" ]] && pass "record_prev_state detects nouveau" || fail "nouveau detect"
  [[ "$NVDRIVER_PREV_PKGS" == *"nvidia-utils"* ]] && pass "record_prev_state lists stock packages" || fail "pkgs list"
  lsmod() { echo ""; }
  nvdriver_record_prev_state
  [[ "$NVDRIVER_PREV_DRIVER" == "none" ]] && pass "record_prev_state detects no loaded driver" || fail "none detect"

  rpm() {
    if [[ "${1:-}" == "-qa" && "${2:-}" == "--qf" ]]; then printf '%s\n' 'kmod-nvidia-open'; else printf '%s\n' 'kmod-nvidia-open-6.8.9-300.fc40.x86_64'; fi
  }
  DISTRO_FAMILY=fedora
  NVDRIVER_PREV_PKGS=""
  nvdriver_record_prev_state
  [[ "$NVDRIVER_PREV_PKGS" == "kmod-nvidia-open " ]] && pass "record_prev_state records bare rpm package names" || fail "rpm bare names"

  : > "$REC"
  pkg_available() { [[ "${2:-}" == "nvidia" ]]; }
  pkg_install() { echo "pkg_install:$*" >> "$REC"; return 0; }
  out="$(nvdriver_reinstall_pkgs "nvidia foo-pkg" 2>&1)"
  grep -q "pkg_install:nvidia" "$REC" && pass "reinstall_pkgs installs available packages" || fail "reinstall available"
  assert_contains "$out" "foo-pkg" "reinstall_pkgs warns about unavailable packages"

  NVDRIVER_PREV_PKGS="nvidia nvidia-utils"
  NVDRIVER_PREV_DRIVER="nvidia"
  hint="$(nvdriver_fail_hint 2>&1)"
  assert_contains "$hint" "nvidia nvidia-utils" "fail_hint lists recorded packages"
  assert_contains "$hint" "modprobe nvidia" "fail_hint mentions previous driver"
)

# 27. Linux-core system-wide step round-trips (kernel params, sysctl, services)
(
  # vm_overcommit: wiring through the sysctl writer helpers
  REC="${TMP_DIR}/rec_vmoc"; : > "$REC"
  IS_MACOS=false
  write_sysctl_with_prev() { echo "write:$*" >> "$REC"; }
  restore_sysctl_prev() { echo "restore:$*" >> "$REC"; }
  apply_vm_overcommit
  assert_contains "$(cat "$REC")" "write:/etc/sysctl.d/99-strata-overcommit.conf vm.overcommit_memory=1" "apply_vm_overcommit writes overcommit conf"
  revert_vm_overcommit
  assert_contains "$(cat "$REC")" "restore:/etc/sysctl.d/99-strata-overcommit.conf" "revert_vm_overcommit restores previous value"
  note_vm_overcommit | grep -q '\[OPT\]' && pass "note_vm_overcommit emits [OPT]" || fail "note_vm_overcommit [OPT]"
)

(
  # net_tuning: sysctl wiring (bbr branch is host-dependent; base opts always asserted)
  REC="${TMP_DIR}/rec_net"; : > "$REC"
  IS_MACOS=false
  write_sysctl_with_prev() { echo "write:$*" >> "$REC"; }
  restore_sysctl_prev() { echo "restore:$*" >> "$REC"; }
  run_root() { echo "run_root:$*" >> "$REC"; }
  apply_net_tuning
  net_rec="$(cat "$REC")"
  assert_contains "$net_rec" "net.core.somaxconn=4096" "apply_net_tuning raises somaxconn"
  assert_contains "$net_rec" "net.ipv4.tcp_fastopen=3" "apply_net_tuning enables TCP Fast Open"
  assert_contains "$net_rec" "net.ipv4.tcp_slow_start_after_idle=0" "apply_net_tuning disables slow-start-after-idle"
  : > "$REC"
  revert_net_tuning
  assert_contains "$(cat "$REC")" "restore:/etc/sysctl.d/99-strata-net.conf" "revert_net_tuning restores previous values"
)

(
  # nvme_tuning: udev rule + live queue tuning via recorded root commands
  REC="${TMP_DIR}/rec_nvme"; : > "$REC"
  run_root() { echo "run_root:$*" >> "$REC"; }
  apply_nvme_tuning
  nv_rec="$(cat "$REC")"
  assert_contains "$nv_rec" "/etc/udev/rules.d/60-strata-nvme.rules" "apply_nvme_tuning installs udev rule"
  assert_contains "$nv_rec" "udevadm control --reload" "apply_nvme_tuning reloads udev"
  assert_contains "$nv_rec" "echo none" "apply_nvme_tuning sets scheduler none live"
  assert_contains "$nv_rec" "4096" "apply_nvme_tuning sets 4 MiB read-ahead live"
  : > "$REC"
  revert_nvme_tuning
  rev_rec="$(cat "$REC")"
  assert_contains "$rev_rec" "rm -f /etc/udev/rules.d/60-strata-nvme.rules" "revert_nvme_tuning removes udev rule"
  assert_contains "$rev_rec" "echo 128" "revert_nvme_tuning restores read-ahead"
)

(
  # irq_balance: service enable/disable wiring (binary presence is host-dependent; converges)
  REC="${TMP_DIR}/rec_irq"; : > "$REC"
  HAS_SYSTEMD=false
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  IRQ_ENABLED=0; IRQ_ACTIVE=0
  unit_enabled() { [[ "$IRQ_ENABLED" == 1 ]]; }
  unit_active() { [[ "$IRQ_ACTIVE" == 1 ]]; }
  status_irq_balance && fail "status_irq_balance false when disabled" || pass "status_irq_balance false when disabled"
  IRQ_ENABLED=1; IRQ_ACTIVE=1
  status_irq_balance && pass "status_irq_balance true when enabled+active" || fail "status_irq_balance true"
  apply_irq_balance
  assert_contains "$(cat "$REC")" "service_ctl:enable-now:irqbalance.service" "apply_irq_balance enables irqbalance"
  : > "$REC"
  revert_irq_balance
  assert_contains "$(cat "$REC")" "service_ctl:disable-now:irqbalance.service" "revert_irq_balance disables irqbalance"
)

(
  # gpu_groups: usermod/gpasswd wiring + marker bookkeeping
  REC="${TMP_DIR}/rec_gpu"; : > "$REC"
  GPU_GROUPS_MARKER="${TMP_DIR}/gpu_groups.added"
  TARGET_USER="$(id -un)"
  gpu_missing_groups() { echo "render video"; }
  run_root() { echo "run_root:$*" >> "$REC"; }
  apply_gpu_groups
  g_rec="$(cat "$REC")"
  assert_contains "$g_rec" "usermod -aG render $TARGET_USER" "apply_gpu_groups adds render group"
  assert_contains "$g_rec" "usermod -aG video $TARGET_USER" "apply_gpu_groups adds video group"
  assert_contains "$g_rec" "tee -a $GPU_GROUPS_MARKER" "apply_gpu_groups records added groups"
  printf 'render\nvideo\n' > "$GPU_GROUPS_MARKER"
  : > "$REC"
  revert_gpu_groups
  r_rec="$(cat "$REC")"
  assert_contains "$r_rec" "gpasswd -d $TARGET_USER render" "revert_gpu_groups removes render membership"
  assert_contains "$r_rec" "gpasswd -d $TARGET_USER video" "revert_gpu_groups removes video membership"
  assert_contains "$r_rec" "rm -f $GPU_GROUPS_MARKER" "revert_gpu_groups removes marker"
  gpu_missing_groups() { :; }
  status_gpu_groups && pass "status_gpu_groups true when no missing groups" || fail "status_gpu_groups true"
)

(
  # tuned_profile: fake tuned-adm records profile switches; marker round-trip is real
  REC="${TMP_DIR}/rec_tuned"; : > "$REC"
  TUNED_MARKER="${TMP_DIR}/tuned.prev"
  tbin="${TMP_DIR}/tuned_bin"; mkdir -p "$tbin"
  cat > "${tbin}/tuned-adm" <<EOF
#!/usr/bin/env bash
case "\$1" in
  active) echo "Current active profile: balanced" ;;
  list) : ;;
  profile) shift; echo "profile:\$*" >> "$REC" ;;
  off) shift; echo "off:\$*" >> "$REC" ;;
esac
EOF
  chmod +x "${tbin}/tuned-adm"
  PATH="${tbin}:${PATH}"
  HAS_SYSTEMD=false
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  apply_tuned_profile
  assert_eq "$(cat "$TUNED_MARKER")" "balanced" "apply_tuned_profile records previous profile"
  assert_contains "$(cat "$REC")" "service_ctl:enable-now:tuned.service" "apply_tuned_profile enables tuned service"
  assert_contains "$(cat "$REC")" "profile:throughput-performance" "apply_tuned_profile selects throughput-performance"
  : > "$REC"
  revert_tuned_profile
  assert_contains "$(cat "$REC")" "profile:balanced" "revert_tuned_profile restores previous profile"
  [[ ! -f "$TUNED_MARKER" ]] && pass "revert_tuned_profile removes marker" || fail "tuned marker removed"
)

(
  # numactl_interleave: marker + unit rewrite wiring (run_root recorded; never touches real units)
  REC="${TMP_DIR}/rec_numa"; : > "$REC"
  NUMACTL_MARKER="${TMP_DIR}/numactl.enabled"
  nbin="${TMP_DIR}/numa_bin"; mkdir -p "$nbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${nbin}/numactl"
  chmod +x "${nbin}/numactl"
  PATH="${nbin}:${PATH}"
  run_root() { echo "run_root:$*" >> "$REC"; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  apply_numactl_interleave
  assert_contains "$(cat "$REC")" "tee $NUMACTL_MARKER" "apply_numactl_interleave records marker"
  printf 'enabled\n' > "$NUMACTL_MARKER"
  status_numactl_interleave && pass "status_numactl_interleave true with marker+numactl" || fail "numactl status true"
  : > "$REC"
  revert_numactl_interleave
  assert_contains "$(cat "$REC")" "rm -f $NUMACTL_MARKER" "revert_numactl_interleave removes marker"
)

(
  # scx_scheduler: both service discovery branches + revert cleanup
  REC="${TMP_DIR}/rec_scx"; : > "$REC"
  sbin="${TMP_DIR}/scx_bin"; mkdir -p "$sbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${sbin}/scx_bpfland"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${sbin}/scxctl"
  chmod +x "${sbin}/scx_bpfland" "${sbin}/scxctl"
  PATH="${sbin}:${PATH}"
  run_root() { echo "run_root:$*" >> "$REC"; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  install_service() { echo "install:$1" >> "$REC"; return 0; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  pkg_available() { return 1; }
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  service_installed() { return 1; }
  scx_unit() { return 1; }
  apply_scx_scheduler
  assert_contains "$(cat "$REC")" "install:strata-scx.service" "apply_scx_scheduler installs strata-scx service"
  scx_unit() { echo "scx_loader.service"; }
  : > "$REC"
  apply_scx_scheduler
  s_rec="$(cat "$REC")"
  assert_contains "$s_rec" "tee /etc/systemd/system/scx_loader.service.d/strata.conf" "apply_scx_scheduler adds scx_loader drop-in"
  assert_contains "$s_rec" "service_ctl:enable-now:scx_loader.service" "apply_scx_scheduler enables scx_loader"
  : > "$REC"
  service_installed() { return 0; }
  revert_scx_scheduler
  r_rec="$(cat "$REC")"
  assert_contains "$r_rec" "remove:strata-scx.service" "revert_scx_scheduler removes strata-scx service"
  assert_contains "$r_rec" "service_ctl:disable-now:scx_loader.service" "revert_scx_scheduler disables scx unit"
)

(
  # headless_target: default-target switch with marker round-trip via stubbed systemctl
  REC="${TMP_DIR}/rec_headless"; : > "$REC"
  HEADLESS_MARKER="${TMP_DIR}/headless.prev"
  HEADLESS_DEFAULT_TARGET="graphical.target"
  systemctl() {
    case "$1" in
      get-default) echo "$HEADLESS_DEFAULT_TARGET" ;;
      *) echo "systemctl:$*" >> "$REC" ;;
    esac
    return 0
  }
  unit_enabled() { return 1; }
  unit_active() { return 1; }
  unset SSH_CONNECTION SSH_CLIENT SSH_TTY XDG_SESSION_ID XDG_SESSION_TYPE DISPLAY WAYLAND_DISPLAY
  HAS_SYSTEMD=true
  apply_headless_target
  h_rec="$(cat "$REC")"
  assert_contains "$h_rec" "systemctl:set-default multi-user.target" "apply_headless_target sets multi-user default"
  assert_contains "$h_rec" "systemctl:isolate multi-user.target" "apply_headless_target isolates immediately"
  assert_eq "$(cat "$HEADLESS_MARKER")" "graphical.target" "apply_headless_target records previous target"
  HEADLESS_DEFAULT_TARGET="multi-user.target"
  status_headless_target && pass "status_headless_target true at multi-user" || fail "headless status true"
  HEADLESS_DEFAULT_TARGET="graphical.target"
  : > "$REC"
  revert_headless_target
  assert_contains "$(cat "$REC")" "systemctl:set-default graphical.target" "revert_headless_target restores graphical target"
  [[ ! -f "$HEADLESS_MARKER" ]] && pass "revert_headless_target removes marker" || fail "headless marker removed"
)

(
  # cstate_limit: real install/remove_service against STRATA_RC_DIR
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false CHECK_ONLY=false
  STRATA_RC_DIR="${TMP_DIR}/cstate_rc"; mkdir -p "$STRATA_RC_DIR"
  unit_enabled() { return 0; }
  apply_cstate_limit
  [[ -f "${STRATA_RC_DIR}/rc.strata.strata-cstate-limit" ]] && pass "apply_cstate_limit installs service" || fail "cstate service installed"
  assert_contains "$(cat "${STRATA_RC_DIR}/rc.strata.strata-cstate-limit")" "cpuidle" "cstate service touches cpuidle states"
  status_cstate_limit && pass "status_cstate_limit true after apply" || fail "cstate status after apply"
  revert_cstate_limit
  [[ ! -f "${STRATA_RC_DIR}/rc.strata.strata-cstate-limit" ]] && pass "revert_cstate_limit removes service" || fail "cstate service removed"
  status_cstate_limit && fail "status_cstate_limit should be false after revert" || pass "cstate status false after revert"
)

(
  # Kernel-param steps: real add/remove_kernel_param against STRATA_BOOT_ROOT
  BR="${TMP_DIR}/boot_kp"; mkdir -p "${BR}/proc" "${BR}/etc/kernel"
  : > "${BR}/proc/cmdline"; : > "${BR}/etc/kernel/cmdline"
  STRATA_BOOT_ROOT="$BR"; DISTRO_FAMILY="arch"; IS_OSTREE=false; IS_NIXOS=false
  apply_iommu_pt
  assert_contains "$(cat "${BR}/etc/kernel/cmdline")" "iommu=pt" "apply_iommu_pt adds iommu=pt"
  status_iommu_pt && pass "status_iommu_pt true after apply" || fail "iommu status"
  revert_iommu_pt
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "iommu=pt" "revert_iommu_pt removes iommu=pt"
  status_iommu_pt && fail "status_iommu_pt should be false after revert" || pass "iommu status false after revert"

  : > "${BR}/etc/kernel/cmdline"
  RAM_GB=32
  apply_hugepages_1g
  kp="$(cat "${BR}/etc/kernel/cmdline")"
  assert_contains "$kp" "default_hugepagesz=1G" "apply_hugepages_1g sets 1G hugepage size"
  assert_contains "$kp" "hugepages=8" "apply_hugepages_1g reserves RAM_GB/4 pages"
  status_hugepages_1g && pass "status_hugepages_1g true after apply" || fail "hugepages status"
  revert_hugepages_1g
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "hugepages" "revert_hugepages_1g removes hugepage params"

  : > "${BR}/etc/kernel/cmdline"
  apply_kernel_init_on_alloc_off
  kp="$(cat "${BR}/etc/kernel/cmdline")"
  assert_contains "$kp" "init_on_alloc=0" "apply_kernel_init_on_alloc_off adds init_on_alloc=0"
  assert_contains "$kp" "init_on_free=0" "apply_kernel_init_on_alloc_off adds init_on_free=0"
  status_kernel_init_on_alloc_off && pass "status_kernel_init_on_alloc_off true" || fail "init_on_alloc status"
  revert_kernel_init_on_alloc_off
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "init_on_alloc=0" "revert_kernel_init_on_alloc_off removes params"

  : > "${BR}/etc/kernel/cmdline"
  sysctl() { echo "sysctl:$*" >> "$REC"; return 0; }
  REC="${TMP_DIR}/rec_splitlock"; : > "$REC"
  write_sysctl_with_prev() { echo "write:$*" >> "$REC"; }
  restore_sysctl_prev() { echo "restore:$*" >> "$REC"; }
  apply_kernel_split_lock_off
  assert_contains "$(cat "$REC")" "write:/etc/sysctl.d/99-strata-split-lock.conf kernel.split_lock_mitigate=0" "apply_kernel_split_lock_off writes runtime sysctl"
  assert_contains "$(cat "${BR}/etc/kernel/cmdline")" "split_lock_detect=off" "apply_kernel_split_lock_off adds boot param"
  status_kernel_split_lock_off && pass "status_kernel_split_lock_off true after apply" || fail "split_lock status"
  : > "$REC"
  revert_kernel_split_lock_off
  assert_contains "$(cat "$REC")" "restore:/etc/sysctl.d/99-strata-split-lock.conf" "revert_kernel_split_lock_off restores previous value"
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "split_lock_detect=off" "revert_kernel_split_lock_off removes boot param"
)

# 28. NVIDIA step round-trips (fake nvidia-smi on PATH)
(
  # nvidia_ecc
  smi_log="${TMP_DIR}/smi_ecc.log"; : > "$smi_log"
  nbin="${TMP_DIR}/nvecc_bin"; mkdir -p "$nbin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$smi_log" > "${nbin}/nvidia-smi"
  chmod +x "${nbin}/nvidia-smi"
  PATH="${nbin}:${PATH}"
  HAS_NVIDIA=true NVIDIA_ECC_INDICES=(0) NVIDIA_ECC_PEND="Enabled" NVIDIA_ECC_CUR="Enabled"
  refresh_nvidia_ecc() { :; }
  REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false
  status_nvidia_ecc && fail "status_nvidia_ecc false while ECC enabled" || pass "status_nvidia_ecc false while enabled"
  rc=0; apply_nvidia_ecc >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_nvidia_ecc succeeds"
  assert_contains "$(cat "$smi_log")" "-i 0 -e 0" "apply_nvidia_ecc disables ECC on GPU 0"
  [[ "$REBOOT_REQUIRED" == true && "$REBOOT_PROMPT_PENDING" == true ]] && pass "apply_nvidia_ecc flags reboot" || fail "ecc reboot flags"
  NVIDIA_ECC_PEND="Disabled"
  status_nvidia_ecc && pass "status_nvidia_ecc true when pending Disabled" || fail "ecc status true"
  rc=0; revert_nvidia_ecc >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "revert_nvidia_ecc succeeds"
  assert_contains "$(tail -1 "$smi_log")" "-i 0 -e 1" "revert_nvidia_ecc re-enables ECC"
  applicable_nvidia_ecc && pass "applicable_nvidia_ecc with ECC indices" || fail "ecc applicable"
  NVIDIA_ECC_INDICES=()
  applicable_nvidia_ecc && fail "applicable_nvidia_ecc false without indices" || pass "ecc applicable false without indices"
)

(
  # nvidia_compute_mode
  smi_log="${TMP_DIR}/smi_cm.log"; : > "$smi_log"
  nbin="${TMP_DIR}/nvcm_bin"; mkdir -p "$nbin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$smi_log" > "${nbin}/nvidia-smi"
  chmod +x "${nbin}/nvidia-smi"
  PATH="${nbin}:${PATH}"
  HAS_NVIDIA=true
  NVIDIA_GPU_INDICES=(0) NVIDIA_GPU_COMPUTE_MODE=(Exclusive_Process) NVIDIA_GPU_NAMES=("Fake Tesla")
  NVIDIA_COMPUTE_MODE_NON_DEFAULT=true
  NVIDIA_COMPUTE_PREV_MARKER="${TMP_DIR}/nvcm.prev"
  refresh_nvidia_compute_mode() { NVIDIA_COMPUTE_MODE_NON_DEFAULT=false; }
  rc=0; apply_nvidia_compute_mode >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_nvidia_compute_mode succeeds"
  assert_contains "$(cat "$smi_log")" "-i 0 -c 0" "apply_nvidia_compute_mode sets Default mode"
  assert_eq "$(cat "$NVIDIA_COMPUTE_PREV_MARKER")" "0:3" "apply records Exclusive_Process (3) as previous mode"
  applicable_nvidia_compute_mode && pass "applicable_nvidia_compute_mode via marker" || fail "cm applicable"
  rc=0; revert_nvidia_compute_mode >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "revert_nvidia_compute_mode succeeds"
  assert_contains "$(tail -1 "$smi_log")" "-i 0 -c 3" "revert restores Exclusive_Process mode"
  [[ ! -f "$NVIDIA_COMPUTE_PREV_MARKER" ]] && pass "revert removes compute-mode marker" || fail "cm marker removed"
  applicable_nvidia_compute_mode && fail "applicable false after revert" || pass "cm applicable false after revert"
)

(
  # nvidia_mig_disable
  smi_log="${TMP_DIR}/smi_mig.log"; : > "$smi_log"
  nbin="${TMP_DIR}/nvmig_bin"; mkdir -p "$nbin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$smi_log" > "${nbin}/nvidia-smi"
  chmod +x "${nbin}/nvidia-smi"
  PATH="${nbin}:${PATH}"
  HAS_NVIDIA=true
  NVIDIA_MIG_INDICES=(0) NVIDIA_GPU_MIG_CUR=(Enabled) NVIDIA_GPU_MIG_PEND=(Enabled)
  NVIDIA_MIG_ANY_ENABLED=true NVIDIA_MIG_ANY_PEND_ENABLED=true
  NVIDIA_MIG_PREV_MARKER="${TMP_DIR}/nvmig.prev"
  refresh_nvidia_mig() { :; }
  REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false
  rc=0; apply_nvidia_mig_disable >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_nvidia_mig_disable succeeds"
  assert_contains "$(cat "$smi_log")" "-i 0 -mig 0" "apply disables MIG on GPU 0"
  assert_eq "$(cat "$NVIDIA_MIG_PREV_MARKER")" "0" "apply records MIG previous state"
  [[ "$REBOOT_REQUIRED" == true ]] && pass "apply_nvidia_mig_disable flags reboot" || fail "mig reboot flags"
  NVIDIA_MIG_ANY_ENABLED=false NVIDIA_MIG_ANY_PEND_ENABLED=false
  status_nvidia_mig_disable && pass "status_nvidia_mig_disable true when MIG fully disabled" || fail "mig status true"
  rc=0; revert_nvidia_mig_disable >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "revert_nvidia_mig_disable succeeds"
  assert_contains "$(cat "$smi_log")" "-i 0 -mig 1" "revert re-enables MIG"
  [[ ! -f "$NVIDIA_MIG_PREV_MARKER" ]] && pass "revert removes MIG marker" || fail "mig marker removed"
)

(
  # nvidia_powerd
  REC="${TMP_DIR}/rec_powerd"; : > "$REC"
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  unit_enabled() { return 0; }
  unit_active() { return 0; }
  HAS_NVIDIA=true HAS_NVIDIA_POWERD=true IS_LAPTOP=true
  applicable_nvidia_powerd && pass "applicable_nvidia_powerd on laptop" || fail "powerd applicable"
  status_nvidia_powerd && pass "status_nvidia_powerd true when running" || fail "powerd status"
  apply_nvidia_powerd
  assert_contains "$(cat "$REC")" "service_ctl:enable-now:nvidia-powerd.service" "apply_nvidia_powerd enables nvidia-powerd"
  : > "$REC"
  revert_nvidia_powerd
  assert_contains "$(cat "$REC")" "service_ctl:disable-now:nvidia-powerd.service" "revert_nvidia_powerd disables nvidia-powerd"
  IS_LAPTOP=false NVIDIA_GPU_NAMES=("Tesla P40")
  applicable_nvidia_powerd && fail "applicable false on desktop datacenter GPU" || pass "powerd applicable false on desktop"
)

(
  # nvidia_power_cap
  REC="${TMP_DIR}/rec_pl"; : > "$REC"
  smi_log="${TMP_DIR}/smi_pl.log"; : > "$smi_log"
  nbin="${TMP_DIR}/nvpl_bin"; mkdir -p "$nbin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$smi_log" > "${nbin}/nvidia-smi"
  chmod +x "${nbin}/nvidia-smi"
  PATH="${nbin}:${PATH}"
  HAS_NVIDIA=true HAS_NVIDIA_DATACENTER=true HAS_NVIDIA_PASSIVE=false
  NVIDIA_GPU_INDICES=(0) NVIDIA_GPU_NAMES=("Fake A100")
  NVIDIA_GPU_IS_DATACENTER=(true) NVIDIA_GPU_IS_PASSIVE=(false)
  NVIDIA_GPU_MIN_PL=(60) NVIDIA_GPU_MAX_PL=(250) NVIDIA_GPU_DEF_PL=(250) NVIDIA_GPU_CUR_PL=(250)
  NVIDIA_GPU_PL_SUPPORTED=(true)
  NVIDIA_POWER_CAP_MARKER="${TMP_DIR}/nvpl.conf"
  refresh_nvidia_power_limits() { :; }
  service_installed() { return 1; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  unit_enabled() { return 0; }
  install_service() { cat > "${TMP_DIR}/unit_pl"; echo "install:$1" >> "$REC"; return 0; }
  applicable_nvidia_power_cap && pass "applicable_nvidia_power_cap on cappable datacenter GPU" || fail "pl applicable"
  rc=0; out="$(apply_nvidia_power_cap <<< "175" 2>&1)" || rc=$?
  assert_eq "$rc" "0" "apply_nvidia_power_cap accepts 175W"
  assert_eq "$(cat "$NVIDIA_POWER_CAP_MARKER")" "0:175:250" "power-cap marker records idx:cap:default"
  assert_contains "$(cat "$smi_log")" "-i 0 -pl 175" "apply sets 175W via nvidia-smi"
  assert_contains "$(cat "${TMP_DIR}/unit_pl")" "-pl 175" "power-cap service applies cap at boot"
  assert_contains "$(cat "${TMP_DIR}/unit_pl")" "-pl 250" "power-cap service restores default on stop"
  rc=0; out="$(apply_nvidia_power_cap <<< "abc" 2>&1)" || rc=$?
  assert_eq "$rc" "1" "apply_nvidia_power_cap rejects non-integer wattage"
  rc=0; out="$(apply_nvidia_power_cap <<< "300" 2>&1)" || rc=$?
  assert_eq "$rc" "1" "apply_nvidia_power_cap rejects out-of-range wattage"
  service_installed() { return 0; }
  status_nvidia_power_cap && pass "status_nvidia_power_cap true when service installed+enabled" || fail "pl status true"
  : > "$REC"; : > "$smi_log"
  revert_nvidia_power_cap
  assert_contains "$(cat "$REC")" "remove:strata-nvidia-power-cap.service" "revert removes power-cap service"
  assert_contains "$(cat "$smi_log")" "-i 0 -pl 250" "revert restores default power limit"
  [[ ! -f "$NVIDIA_POWER_CAP_MARKER" ]] && pass "revert removes power-cap marker" || fail "pl marker removed"
)

(
  # nvidia_sm70_table
  REC="${TMP_DIR}/rec_sm70"; : > "$REC"
  NVIDIA_SM70_MARKER="${TMP_DIR}/nvsm70.enabled"
  HAS_SYSTEMD=false
  run_root() { echo "run_root:$*" >> "$REC"; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  printf '1\n' > "$NVIDIA_SM70_MARKER"
  status_nvidia_sm70_table && pass "status_nvidia_sm70_table true with marker" || fail "sm70 status true"
  : > "$REC"
  apply_nvidia_sm70_table
  s_rec="$(cat "$REC")"
  assert_contains "$s_rec" "tee $NVIDIA_SM70_MARKER" "apply_nvidia_sm70_table writes marker"
  assert_contains "$s_rec" "tee /etc/profile.d/strata-sm70.sh" "apply_nvidia_sm70_table writes profile.d hook"
  : > "$REC"
  revert_nvidia_sm70_table
  assert_contains "$(cat "$REC")" "rm -f $NVIDIA_SM70_MARKER /etc/profile.d/strata-sm70.sh" "revert removes sm70 files"
)

(
  # nvidia_pstate: status + revert wiring + Volta target-index helper
  # (apply builds/installs a daemon — host-bound, not unit-testable here)
  REC="${TMP_DIR}/rec_pstate"; : > "$REC"
  NVIDIA_PSTATE_MARKER="${TMP_DIR}/nvpstate.mode"
  service_installed() { return 1; }
  unit_enabled() { return 0; }
  unit_active() { return 0; }
  status_nvidia_pstate && fail "status_nvidia_pstate false without services" || pass "pstate status false"
  NVIDIA_GPU_INDICES=(0) NVIDIA_GPU_IS_DATACENTER=(true) NVIDIA_GPU_COMPUTE_CAP=(7.0) NVIDIA_GPU_NAMES=("Tesla V100")
  assert_eq "$(nvidia_pstate_target_indices)" "0" "nvidia_pstate_target_indices targets Volta datacenter GPU"
  run_root() { echo "run_root:$*" >> "$REC"; }
  printf 'daemon\n' > "$NVIDIA_PSTATE_MARKER"
  revert_nvidia_pstate
  assert_contains "$(cat "$REC")" "rm -f /usr/local/libexec/strata-nvidia-pstated.py $NVIDIA_PSTATE_MARKER" "revert_nvidia_pstate removes daemon files"
)

(
  # nvidia_fabricmanager
  REC="${TMP_DIR}/rec_fabric"; : > "$REC"
  FAB_UNIT_EXISTS=1
  unit_exists() { return "$FAB_UNIT_EXISTS"; }
  nvidia_fabricmanager_pkg() { echo "nvidia-fabricmanager"; }
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  refresh_unit_files_cache() { :; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  HAS_NVIDIA=true HAS_NVIDIA_NVSWITCH=true
  applicable_nvidia_fabricmanager && pass "applicable_nvidia_fabricmanager via package" || fail "fabric applicable"
  rc=0; out="$(apply_nvidia_fabricmanager 2>&1)" || rc=$?
  assert_eq "$rc" "1" "apply_nvidia_fabricmanager fails cleanly when unit never appears"
  assert_contains "$out" "nvidia-fabricmanager" "apply reports missing fabricmanager unit"
  assert_contains "$(cat "$REC")" "prompt:repo nvidia-fabricmanager" "apply requests fabricmanager package"
  FAB_UNIT_EXISTS=0
  : > "$REC"
  apply_nvidia_fabricmanager
  assert_contains "$(cat "$REC")" "service_ctl:enable-now:nvidia-fabricmanager.service" "apply enables fabricmanager once unit exists"
  : > "$REC"
  revert_nvidia_fabricmanager
  assert_contains "$(cat "$REC")" "service_ctl:disable-now:nvidia-fabricmanager.service" "revert disables fabricmanager"
)

(
  # nvidia_persistenced: real install/remove against STRATA_RC_DIR (non-systemd branch)
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false CHECK_ONLY=false
  STRATA_RC_DIR="${TMP_DIR}/npd_rc"; mkdir -p "$STRATA_RC_DIR"
  smi_log="${TMP_DIR}/smi_npd.log"; : > "$smi_log"
  nbin="${TMP_DIR}/nvpd_bin"; mkdir -p "$nbin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$smi_log" > "${nbin}/nvidia-smi"
  chmod +x "${nbin}/nvidia-smi"
  PATH="${nbin}:${PATH}"
  unit_exists() { return 1; }
  HAS_NVIDIA=true
  status_nvidia_persistenced && fail "status false before apply" || pass "persistenced status false pre-apply"
  rc=0; apply_nvidia_persistenced >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_nvidia_persistenced succeeds"
  [[ -f "${STRATA_RC_DIR}/rc.strata.strata-nvidia-persistenced" ]] && pass "apply installs strata persistence service" || fail "npd service installed"
  assert_contains "$(cat "${STRATA_RC_DIR}/rc.strata.strata-nvidia-persistenced")" "-pm 1" "persistence service enables -pm 1"
  status_nvidia_persistenced && pass "status true after apply (strata service path)" || fail "npd status after apply"
  rc=0; revert_nvidia_persistenced >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "revert_nvidia_persistenced succeeds"
  [[ ! -f "${STRATA_RC_DIR}/rc.strata.strata-nvidia-persistenced" ]] && pass "revert removes strata persistence service" || fail "npd service removed"
  assert_contains "$(cat "$smi_log")" "-pm 0" "revert turns persistence mode off"
)

# 29. AMD step round-trips (fake/rocmd layers, fake drm sysfs, STRATA_BOOT_ROOT)
(
  # amd_vulkan_radv
  REC="${TMP_DIR}/rec_radv"; : > "$REC"
  AMD_RADV_MARKER="${TMP_DIR}/strata-amd-radv.enabled"
  DISTRO_FAMILY="arch" HAS_AMD=true
  pkg_available() { return 0; }
  pkg_installed() { return 0; }
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  run_root() { echo "run_root:$*" >> "$REC"; }
  applicable_amd_vulkan_radv && pass "applicable_amd_vulkan_radv with repo packages" || fail "radv applicable"
  apply_amd_vulkan_radv
  r_rec="$(cat "$REC")"
  assert_contains "$r_rec" "prompt:repo vulkan-radeon vulkan-icd-loader" "apply installs Mesa RADV packages"
  assert_contains "$r_rec" "tee $AMD_RADV_MARKER" "apply records radv marker"
  printf '1\n' > "$AMD_RADV_MARKER"
  status_amd_vulkan_radv && pass "status_amd_vulkan_radv true with marker + packages" || fail "radv status true"
  pkg_installed() { return 1; }
  status_amd_vulkan_radv && fail "status false when packages removed" || pass "radv status false without packages"
  : > "$REC"
  revert_amd_vulkan_radv
  assert_contains "$(cat "$REC")" "rm -f $AMD_RADV_MARKER /etc/profile.d/strata-radv.sh" "revert removes radv override"
)

(
  # amd_runpm_disable: real kernel-param round-trip
  BR="${TMP_DIR}/boot_runpm"; mkdir -p "${BR}/proc" "${BR}/etc/kernel"
  : > "${BR}/proc/cmdline"; : > "${BR}/etc/kernel/cmdline"
  STRATA_BOOT_ROOT="$BR"; DISTRO_FAMILY="arch"; IS_OSTREE=false; IS_NIXOS=false
  HAS_AMD=true HAS_AMD_NON_INSTINCT=true
  applicable_amd_runpm_disable && pass "applicable_amd_runpm_disable on discrete AMD" || fail "runpm applicable"
  apply_amd_runpm_disable
  assert_contains "$(cat "${BR}/etc/kernel/cmdline")" "amdgpu.runpm=0" "apply adds amdgpu.runpm=0"
  status_amd_runpm_disable && pass "status_amd_runpm_disable true after apply" || fail "runpm status"
  revert_amd_runpm_disable
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "amdgpu.runpm=0" "revert removes runpm param"
)

(
  # amd_apu_memory: fake GTT sysfs + stubbed page math + real kernel-param round-trip
  BR="${TMP_DIR}/boot_apu"; mkdir -p "${BR}/proc" "${BR}/etc/kernel"
  : > "${BR}/proc/cmdline"; : > "${BR}/etc/kernel/cmdline"
  STRATA_BOOT_ROOT="$BR"; DISTRO_FAMILY="arch"; IS_OSTREE=false; IS_NIXOS=false
  drm="${TMP_DIR}/drm_apu"; mkdir -p "${drm}/card0/device"
  echo 12345 > "${drm}/card0/device/mem_info_gtt_total"
  STRATA_DRM_DIR="$drm"
  amd_apu_gtt_pages() { echo 2097152; }
  HAS_AMD=true HAS_AMD_APU=true
  applicable_amd_apu_memory && pass "applicable_amd_apu_memory with GTT sysfs" || fail "apu applicable"
  apply_amd_apu_memory
  kp="$(cat "${BR}/etc/kernel/cmdline")"
  assert_contains "$kp" "ttm.pages_limit=2097152" "apply raises ttm.pages_limit"
  assert_contains "$kp" "ttm.page_pool_size=2097152" "apply raises ttm.page_pool_size"
  status_amd_apu_memory && pass "status_amd_apu_memory true after apply" || fail "apu status"
  revert_amd_apu_memory
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "ttm.pages_limit" "revert removes ttm params"
)

(
  # amd_cwsr_disable: gfx stub + real kernel-param round-trip
  BR="${TMP_DIR}/boot_cwsr"; mkdir -p "${BR}/proc" "${BR}/etc/kernel"
  : > "${BR}/proc/cmdline"; : > "${BR}/etc/kernel/cmdline"
  STRATA_BOOT_ROOT="$BR"; DISTRO_FAMILY="arch"; IS_OSTREE=false; IS_NIXOS=false
  amd_has_gfx() { [[ "$1" == "gfx1103" ]]; }
  HAS_AMD=true
  applicable_amd_cwsr_disable && pass "applicable_amd_cwsr_disable on gfx1103" || fail "cwsr applicable"
  apply_amd_cwsr_disable
  assert_contains "$(cat "${BR}/etc/kernel/cmdline")" "amdgpu.cwsr_enable=0" "apply adds amdgpu.cwsr_enable=0"
  status_amd_cwsr_disable && pass "status_amd_cwsr_disable true after apply" || fail "cwsr status"
  revert_amd_cwsr_disable
  assert_not_contains "$(cat "${BR}/etc/kernel/cmdline")" "amdgpu.cwsr_enable=0" "revert removes cwsr param"
)

(
  # ryzenadj_tdp: fake ryzenadj reports limits; wattage validation + service content
  REC="${TMP_DIR}/rec_ryzen"; : > "$REC"
  RYZENADJ_MARKER="${TMP_DIR}/ryzenadj.prev"
  rbin="${TMP_DIR}/ryzen_bin"; mkdir -p "$rbin"
  cat > "${rbin}/ryzenadj" <<EOF
#!/usr/bin/env bash
case "\$1" in
  -i) cat <<'INFO'
APU | STAPM LIMIT | 45000
APU | PPT LIMIT SLOW | 60000
APU | PPT LIMIT FAST | 75000
INFO
    ;;
  *) printf '%s\n' "$*" >> "$REC" ;;
esac
EOF
  chmod +x "${rbin}/ryzenadj"
  PATH="${rbin}:${PATH}"
  install_service() { cat > "${TMP_DIR}/unit_ryzen"; echo "install:$1" >> "$REC"; return 0; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  service_installed() { return 1; }
  prompt_install_repo_or_aur() { echo "prompt_aur:$*" >> "$REC"; return 0; }
  rc=0; out="$(apply_ryzenadj_tdp <<< "60" 2>&1)" || rc=$?
  assert_eq "$rc" "0" "apply_ryzenadj_tdp accepts 60W"
  assert_eq "$(cat "$RYZENADJ_MARKER")" "45000000 75000000 60000000" "ryzenadj marker stores mW limits"
  ry_unit="$(cat "${TMP_DIR}/unit_ryzen")"
  assert_contains "$ry_unit" "--stapm-limit=60000" "service applies STAPM limit"
  assert_contains "$ry_unit" "--slow-limit=60000" "service applies slow limit"
  assert_contains "$ry_unit" "--fast-limit=69000" "service derives fast limit (+15%)"
  rc=0; out="$(apply_ryzenadj_tdp <<< "abc" 2>&1)" || rc=$?
  assert_eq "$rc" "1" "apply_ryzenadj_tdp rejects non-integer wattage"
  rc=0; out="$(apply_ryzenadj_tdp <<< "300" 2>&1)" || rc=$?
  assert_eq "$rc" "1" "apply_ryzenadj_tdp rejects out-of-range wattage"
  : > "$REC"
  revert_ryzenadj_tdp
  assert_contains "$(cat "$REC")" "remove:strata-ryzenadj.service" "revert removes ryzenadj service"
  [[ ! -f "$RYZENADJ_MARKER" ]] && pass "revert removes ryzenadj marker" || fail "ryzen marker removed"
)

(
  # amd_instinct_partition: fake amd-smi function + fake drm partition sysfs
  REC="${TMP_DIR}/rec_instinct"; : > "$REC"
  drm="${TMP_DIR}/drm_instinct"; mkdir -p "${drm}/card0/device"
  echo SPX > "${drm}/card0/device/current_compute_partition"
  echo NPS1 > "${drm}/card0/device/current_memory_partition"
  STRATA_DRM_DIR="$drm"
  AMD_INSTINCT_PART_MARKER="${TMP_DIR}/instinct.prev"
  amd-smi() { echo "amd-smi:$*" >> "$REC"; }
  REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false
  rc=0; apply_amd_instinct_partition <<< "2" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_amd_instinct_partition selects CPX+NPS4"
  assert_eq "$(cat "$AMD_INSTINCT_PART_MARKER")" "SPX:NPS1" "marker stores original partition modes"
  assert_contains "$(cat "$REC")" "amd-smi:set --compute-partition CPX" "apply sets CPX via amd-smi"
  assert_contains "$(cat "$REC")" "amd-smi:set --memory-partition NPS4" "apply sets NPS4 via amd-smi"
  [[ "$REBOOT_REQUIRED" == true ]] && pass "apply flags reboot on memory partition change" || fail "instinct reboot flags"
  status_amd_instinct_partition && pass "status true with marker" || fail "instinct status"
  : > "$REC"
  revert_amd_instinct_partition
  assert_contains "$(cat "$REC")" "amd-smi:set --compute-partition SPX" "revert restores SPX"
  assert_contains "$(cat "$REC")" "amd-smi:set --memory-partition NPS1" "revert restores NPS1"
  [[ ! -f "$AMD_INSTINCT_PART_MARKER" ]] && pass "revert removes instinct marker" || fail "instinct marker removed"
)

(
  # amd_x3d_mode: service install/remove wiring
  REC="${TMP_DIR}/rec_x3d"; : > "$REC"
  install_service() { echo "install:$1" >> "$REC"; return 0; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  apply_amd_x3d_mode
  assert_contains "$(cat "$REC")" "install:strata-amd-x3d.service" "apply_amd_x3d_mode installs x3d service"
  : > "$REC"
  revert_amd_x3d_mode
  assert_contains "$(cat "$REC")" "remove:strata-amd-x3d.service" "revert_amd_x3d_mode removes x3d service"
)

# 30. Intel step round-trips (fake RAPL sysfs, fake services, package wiring)
(
  # intel_gpu_perf: real install/remove against STRATA_RC_DIR
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false CHECK_ONLY=false
  STRATA_RC_DIR="${TMP_DIR}/igpu_rc"; mkdir -p "$STRATA_RC_DIR"
  HAS_INTEL_GPU=true
  apply_intel_gpu_perf
  [[ -f "${STRATA_RC_DIR}/rc.strata.strata-intel-gpu-perf" ]] && pass "apply_intel_gpu_perf installs service" || fail "igpu service installed"
  assert_contains "$(cat "${STRATA_RC_DIR}/rc.strata.strata-intel-gpu-perf")" "gt_min_freq_mhz" "intel gpu service raises min frequency"
  unit_enabled() { return 0; }
  status_intel_gpu_perf && pass "status_intel_gpu_perf true after apply" || fail "igpu status after apply"
  revert_intel_gpu_perf
  [[ ! -f "${STRATA_RC_DIR}/rc.strata.strata-intel-gpu-perf" ]] && pass "revert_intel_gpu_perf removes service" || fail "igpu service removed"
  status_intel_gpu_perf && fail "status should be false after revert" || pass "igpu status false after revert"
)

(
  # intel_rapl: fake RAPL sysfs -> real limit raise + marker + service, full round-trip
  HAS_SYSTEMD=false HAS_LAUNCHD=false IS_UNRAID=false IS_SYNOLOGY=false CHECK_ONLY=false
  STRATA_RC_DIR="${TMP_DIR}/rapl_rc"; mkdir -p "$STRATA_RC_DIR"
  rapl="${TMP_DIR}/rapl0"; mkdir -p "$rapl"
  echo 100000000 > "$rapl/constraint_0_max_power_uw"
  echo 50000000 > "$rapl/constraint_0_power_limit_uw"
  echo 100000000 > "$rapl/constraint_1_max_power_uw"
  echo 50000000 > "$rapl/constraint_1_power_limit_uw"
  RAPL_DIR="$rapl"
  RAPL_MARKER="${TMP_DIR}/rapl.prev"
  unit_enabled() { return 0; }
  apply_intel_rapl
  assert_eq "$(cat "$rapl/constraint_0_power_limit_uw")" "100000000" "apply_intel_rapl raises PL1 to platform max"
  assert_eq "$(cat "$RAPL_MARKER")" "50000000 50000000" "intel rapl marker stores previous limits"
  assert_contains "$(cat "${STRATA_RC_DIR}/rc.strata.strata-rapl")" "echo 100000000" "rapl service re-applies max at boot"
  status_intel_rapl && pass "status_intel_rapl true after apply" || fail "rapl status after apply"
  revert_intel_rapl
  assert_eq "$(cat "$rapl/constraint_0_power_limit_uw")" "50000000" "revert_intel_rapl restores previous PL1"
  [[ ! -f "$RAPL_MARKER" ]] && pass "revert_intel_rapl removes marker" || fail "rapl marker removed"
  [[ ! -f "${STRATA_RC_DIR}/rc.strata.strata-rapl" ]] && pass "revert_intel_rapl removes service" || fail "rapl service removed"
)

(
  # intel_thermald: service enable/disable wiring
  REC="${TMP_DIR}/rec_thermald"; : > "$REC"
  tbin="${TMP_DIR}/therm_bin"; mkdir -p "$tbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${tbin}/thermald"
  chmod +x "${tbin}/thermald"
  PATH="${tbin}:${PATH}"
  HAS_INTEL_GPU=true
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  unit_enabled() { return 0; }
  unit_active() { return 0; }
  status_intel_thermald && pass "status_intel_thermald true when running" || fail "thermald status"
  apply_intel_thermald
  assert_contains "$(cat "$REC")" "service_ctl:enable-now:thermald.service" "apply_intel_thermald enables thermald"
  : > "$REC"
  revert_intel_thermald
  assert_contains "$(cat "$REC")" "service_ctl:disable-now:thermald.service" "revert_intel_thermald disables thermald"
)

(
  # intel_compute_stack: package wiring per distro
  REC="${TMP_DIR}/rec_ize"; : > "$REC"
  DISTRO_FAMILY="arch" HAS_INTEL_GPU=true
  pkg_available() { return 0; }
  pkg_installed() { return 0; }
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  applicable_intel_compute_stack && pass "applicable_intel_compute_stack with repo packages" || fail "ize applicable"
  apply_intel_compute_stack
  assert_contains "$(cat "$REC")" "prompt:repo intel-compute-runtime level-zero-loader" "apply installs Level Zero stack"
  status_intel_compute_stack && pass "status_intel_compute_stack true when packages installed" || fail "ize status"
  pkg_installed() { return 1; }
  status_intel_compute_stack && fail "status false when packages missing" || pass "ize status false without packages"
  revert_intel_compute_stack | grep -q "kept installed" && pass "revert keeps shared compute libraries" || fail "ize revert message"
)

(
  # intel_pcore_pinning: drop-in wiring; apply branch depends on host cpu sysfs
  REC="${TMP_DIR}/rec_pcore"; : > "$REC"
  run_root() { echo "run_root:$*" >> "$REC"; }
  service_ctl() { echo "service_ctl:$1:${2:-}" >> "$REC"; return 0; }
  rc=0; out="$(apply_intel_pcore_pinning 2>&1)" || rc=$?
  if [[ -r /sys/devices/cpu_core/cpus ]]; then
    assert_eq "$rc" "0" "apply_intel_pcore_pinning writes affinity drop-in"
    assert_contains "$(cat "$REC")" "10-pcore-affinity.conf" "pcore drop-in written via tee"
  else
    assert_eq "$rc" "1" "apply_intel_pcore_pinning fails cleanly without cpu_core sysfs"
    assert_contains "$out" "P-core list" "apply reports missing P-core list"
  fi
  : > "$REC"
  revert_intel_pcore_pinning
  assert_contains "$(cat "$REC")" "rm -f /etc/systemd/system/strata.service.d/10-pcore-affinity.conf" "revert removes pcore drop-in"
  assert_contains "$(cat "$REC")" "service_ctl:daemon-reload" "revert reloads systemd"
)

# 31. Remaining Linux-mockable steps: prevent_sleep, pcie_acs_disable, acpi profile, MSI cooling
(
  # prevent_sleep: Linux systemd mask/unmask wiring (desktop + laptop logind branch)
  REC="${TMP_DIR}/rec_sleep"; : > "$REC"
  systemctl() { echo "systemctl:$*" >> "$REC"; return 0; }
  run_root() { echo "run_root:$*" >> "$REC"; }
  IS_MACOS=false IS_LAPTOP=false
  apply_prevent_sleep
  assert_contains "$(cat "$REC")" "systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target" "apply_prevent_sleep masks sleep targets"
  : > "$REC"
  revert_prevent_sleep
  assert_contains "$(cat "$REC")" "systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target" "revert_prevent_sleep unmasks sleep targets"
  IS_LAPTOP=true
  : > "$REC"
  apply_prevent_sleep
  s_rec="$(cat "$REC")"
  assert_contains "$s_rec" "tee /etc/systemd/logind.conf.d/99-strata-nosleep.conf" "apply_prevent_sleep adds lid-close ignore drop-in on laptops"
  assert_contains "$s_rec" "systemctl reload-or-restart systemd-logind" "apply_prevent_sleep reloads logind"
)

(
  # pcie_acs_disable: fake setpci/lspci + service install/remove wiring
  REC="${TMP_DIR}/rec_acs"; : > "$REC"
  pbin="${TMP_DIR}/acs_bin"; mkdir -p "$pbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${pbin}/setpci"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${pbin}/lspci"
  chmod +x "${pbin}/setpci" "${pbin}/lspci"
  PATH="${pbin}:${PATH}"
  run_root() { echo "run_root:$*" >> "$REC"; }
  install_service() { echo "install:$1" >> "$REC"; return 0; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  detect_gpu_topology() { :; }
  service_installed() { return 1; }
  unit_enabled() { return 0; }
  HAS_NVIDIA=false DISCRETE_GPU_COUNT=2
  rc=0; apply_pcie_acs_disable >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_pcie_acs_disable succeeds"
  a_rec="$(cat "$REC")"
  assert_contains "$a_rec" "tee /usr/local/sbin/strata-disable-acs.sh" "apply writes ACS disable script"
  assert_contains "$a_rec" "install:strata-pcie-acs-disable.service" "apply installs ACS disable service"
  status_pcie_acs_disable && fail "status false before service installed" || pass "acs status false pre-install"
  service_installed() { return 0; }
  status_pcie_acs_disable && pass "status true when service installed+enabled" || fail "acs status true"
  REBOOT_REQUIRED=false REBOOT_PROMPT_PENDING=false
  rc=0; revert_pcie_acs_disable >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "revert_pcie_acs_disable succeeds"
  r_rec="$(cat "$REC")"
  assert_contains "$r_rec" "remove:strata-pcie-acs-disable.service" "revert removes ACS service"
  assert_contains "$r_rec" "rm -f /usr/local/sbin/strata-disable-acs.sh" "revert removes ACS script"
  [[ "$REBOOT_REQUIRED" == true && "$REBOOT_PROMPT_PENDING" == true ]] && pass "revert flags reboot" || fail "acs reboot flags"
)

(
  # acpi_platform_profile: service install/remove wiring
  REC="${TMP_DIR}/rec_acpi"; : > "$REC"
  install_service() { echo "install:$1" >> "$REC"; return 0; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  apply_acpi_platform_profile
  assert_contains "$(cat "$REC")" "install:strata-acpi-profile.service" "apply installs ACPI platform profile service"
  : > "$REC"
  revert_acpi_platform_profile
  assert_contains "$(cat "$REC")" "remove:strata-acpi-profile.service" "revert removes ACPI profile service"
)

(
  # msi_cooling: modprobe conf + Cooler Boost service with prompt-driven setting
  REC="${TMP_DIR}/rec_msi"; : > "$REC"
  DISTRO_FAMILY="arch"
  pkg_installed() { return 0; }
  prompt_install_deps() { echo "prompt:$*" >> "$REC"; return 0; }
  run_root() { echo "run_root:$*" >> "$REC"; }
  install_service() { cat > "${TMP_DIR}/unit_msi"; echo "install:$1" >> "$REC"; return 0; }
  remove_service() { echo "remove:$1" >> "$REC"; return 0; }
  rc=0; apply_msi_cooling <<< "y" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "apply_msi_cooling succeeds"
  m_rec="$(cat "$REC")"
  assert_contains "$m_rec" "tee /etc/modprobe.d/strata-ec_sys.conf" "apply writes ec_sys modprobe conf"
  assert_contains "$m_rec" "modprobe ec_sys write_support=1" "apply loads ec_sys with write support"
  assert_contains "$m_rec" "install:msi-gaming-cooling.service" "apply installs cooling service"
  assert_contains "$(cat "${TMP_DIR}/unit_msi")" "echo on > /sys/devices/platform/msi-ec/cooler_boost" "Cooler Boost=y enables turbo fan at boot"
  : > "$REC"
  revert_msi_cooling
  r_rec="$(cat "$REC")"
  assert_contains "$r_rec" "remove:msi-gaming-cooling.service" "revert removes cooling service"
  assert_contains "$r_rec" "rm -f /etc/modprobe.d/strata-ec_sys.conf" "revert removes ec_sys conf"
)

PASS="$(grep -c '^P$' "$RESULTS_FILE" || true)"
FAIL="$(grep -c '^F$' "$RESULTS_FILE" || true)"
echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
