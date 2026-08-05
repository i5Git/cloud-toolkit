#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

modules=(
  "AWS_EIP:modules/aws-rotator.sh"
  "AWS_GA:modules/aws-ga-rot.sh"
  "AZURE:modules/azure-rotator.sh"
  "VULTR:modules/vultr-cf-ip-rotator.sh"
  "TUNNEL:modules/reverse-tunnel-manager.sh"
)

scripts=(
  "cloud-toolkit.sh"
  "install.sh"
  "uninstall.sh"
  "scripts/build-bundle.sh"
  "scripts/validate.sh"
  "scripts/test-logic.sh"
  "modules/aws-rotator.sh"
  "modules/aws-ga-rot.sh"
  "modules/azure-rotator.sh"
  "modules/vultr-cf-ip-rotator.sh"
  "modules/reverse-tunnel-manager.sh"
)

for script in "${scripts[@]}"; do
  bash -n "$ROOT_DIR/$script"
  if LC_ALL=C grep -q $'\r' "$ROOT_DIR/$script"; then
    echo "CRLF line endings detected: $script" >&2
    exit 1
  fi
done

version="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
grep -q "^TOOLKIT_VERSION=\"$version\"$" "$ROOT_DIR/cloud-toolkit.sh" || {
  echo "VERSION does not match TOOLKIT_VERSION." >&2
  exit 1
}

decode_payload() {
  local marker="$1" output="$2"
  awk -v begin="__BEGIN_${marker}__" -v end="__END_${marker}__" '
    $0 == begin { inside=1; next }
    $0 == end   { found_end=1; exit }
    inside      { print }
    END         { if (!inside || !found_end) exit 1 }
  ' "$ROOT_DIR/cloud-toolkit.sh" | base64 --decode > "$output"
}

for entry in "${modules[@]}"; do
  marker="${entry%%:*}"
  relative_path="${entry#*:}"
  extracted="$TMP_DIR/$marker.sh"
  decode_payload "$marker" "$extracted"
  cmp --silent "$extracted" "$ROOT_DIR/$relative_path" || {
    echo "Embedded payload differs from $relative_path." >&2
    echo "Run ./scripts/build-bundle.sh." >&2
    exit 1
  }
done

awk '
  /^__BEGIN_AWS_EIP__$/ { exit }
  { print }
' "$ROOT_DIR/cloud-toolkit.sh" > "$TMP_DIR/launcher.sh"

if command -v shellcheck >/dev/null 2>&1; then
  shellcheck --severity=error \
    "$TMP_DIR/launcher.sh" \
    "$ROOT_DIR/install.sh" \
    "$ROOT_DIR/uninstall.sh" \
    "$ROOT_DIR/scripts/build-bundle.sh" \
    "$ROOT_DIR/scripts/validate.sh" \
    "$ROOT_DIR/modules/"*.sh
fi

echo "Validation passed: syntax, LF endings, version, and 5 embedded payloads."
