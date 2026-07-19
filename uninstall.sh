#!/usr/bin/env bash

set -euo pipefail

APP_DIR="/opt/cloud-toolkit"
WRAPPER="/usr/local/bin/cloud-toolkit"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  exec sudo -E bash "$0" "$@"
fi

rm -f "$WRAPPER"
rm -rf "$APP_DIR"

echo "Cloud Toolkit launcher and module cache were removed."
echo
echo "Provider configurations, cloud resources, DNS records, timers, and"
echo "tunnel services were intentionally left untouched."
