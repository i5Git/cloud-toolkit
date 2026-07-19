#!/usr/bin/env bash

set -euo pipefail

REPOSITORY="${CLOUD_TOOLKIT_REPOSITORY:-i5Git/cloud-toolkit}"
VERSION="${CLOUD_TOOLKIT_VERSION:-latest}"
TMP_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

if ! command -v curl >/dev/null 2>&1; then
  echo "Error: curl is required." >&2
  exit 1
fi

if ! command -v sha256sum >/dev/null 2>&1; then
  echo "Error: sha256sum is required." >&2
  exit 1
fi

if [[ "$VERSION" == "latest" ]]; then
  BASE_URL="https://github.com/$REPOSITORY/releases/latest/download"
else
  BASE_URL="https://github.com/$REPOSITORY/releases/download/$VERSION"
fi

echo "Downloading Cloud Toolkit ${VERSION}..."
curl -fsSL "$BASE_URL/cloud-toolkit.sh" -o "$TMP_DIR/cloud-toolkit.sh"
curl -fsSL "$BASE_URL/SHA256SUMS" -o "$TMP_DIR/SHA256SUMS"

(
  cd "$TMP_DIR"
  expected="$(grep -E '^[0-9a-fA-F]{64}[[:space:]]+\*?cloud-toolkit\.sh$' SHA256SUMS || true)"
  if [[ -z "$expected" ]]; then
    echo "Error: cloud-toolkit.sh checksum is missing." >&2
    exit 1
  fi
  printf '%s\n' "$expected" | sha256sum --check -
)

chmod 700 "$TMP_DIR/cloud-toolkit.sh"
bash "$TMP_DIR/cloud-toolkit.sh" install

echo
echo "Cloud Toolkit installed successfully."
echo "Run: cloud-toolkit"
