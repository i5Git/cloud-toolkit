#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$ROOT_DIR/cloud-toolkit.sh"
TMP_FILE="$(mktemp)"

cleanup() {
  rm -f "$TMP_FILE"
}
trap cleanup EXIT

modules=(
  "AWS_EIP:modules/aws-rotator.sh"
  "AWS_GA:modules/aws-ga-rot.sh"
  "AZURE:modules/azure-rotator.sh"
  "VULTR:modules/vultr-cf-ip-rotator.sh"
  "TUNNEL:modules/reverse-tunnel-manager.sh"
)

awk '
  /^__BEGIN_AWS_EIP__$/ { exit }
  { print }
' "$TARGET" > "$TMP_FILE"

for entry in "${modules[@]}"; do
  marker="${entry%%:*}"
  relative_path="${entry#*:}"
  source_file="$ROOT_DIR/$relative_path"

  [[ -f "$source_file" ]] || {
    echo "Missing module: $relative_path" >&2
    exit 1
  }

  printf '__BEGIN_%s__\n' "$marker" >> "$TMP_FILE"
  base64 < "$source_file" | tr -d '\n' | fold -w 76 >> "$TMP_FILE"
  printf '\n__END_%s__\n' "$marker" >> "$TMP_FILE"
done

mv "$TMP_FILE" "$TARGET"
trap - EXIT
chmod 755 "$TARGET"
bash -n "$TARGET"

echo "Rebuilt cloud-toolkit.sh with ${#modules[@]} embedded modules."
