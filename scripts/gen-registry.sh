#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_FILE="${REPO_ROOT}/plugins/registry.tsv"

_hash_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
  fi
}

tmp="${OUT_FILE}.tmp.$$"
trap 'rm -f "$tmp"' EXIT
: > "$tmp"

for cat in hosts tweaks; do
  dir="${REPO_ROOT}/plugins/${cat}"
  [[ -d "$dir" ]] || continue
  for f in "$dir"/*.sh; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f")"
    [[ "$base" == _* && "$base" != "_common.sh" ]] && continue
    id="${base%.sh}"
    name="$(sed -n 's/^# PLUGIN_NAME:[[:space:]]*//p; /^# PLUGIN_NAME:/q' "$f" || true)"
    desc="$(sed -n 's/^# PLUGIN_DESC:[[:space:]]*//p; /^# PLUGIN_DESC:/q' "$f" || true)"
    plat="$(sed -n 's/^# PLUGIN_PLATFORMS:[[:space:]]*//p; /^# PLUGIN_PLATFORMS:/q' "$f" || true)"
    bins="$(sed -n 's/^# PLUGIN_BINS:[[:space:]]*//p; /^# PLUGIN_BINS:/q' "$f" || true)"
    sha="$(_hash_file "$f")"
    printf '%s\t%s\t%s\t%s\tplugins/%s/%s\t%s\t%s\t%s\n' \
      "$cat" "$id" "${name:-$id}" "${desc:-}" "$cat" "$base" "$sha" "${plat:-all}" "$bins" >> "$tmp"
  done
done

mv -f "$tmp" "$OUT_FILE"
echo "Generated ${OUT_FILE} ($(wc -l < "$OUT_FILE") entries)."
