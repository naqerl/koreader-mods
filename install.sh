#!/usr/bin/env bash
# Copy the patches in this repo to a KOReader installation.
#
#   ./install.sh [user@host] [koreader_dir]
#
# Defaults: root@kindle, /mnt/us/koreader
# This only copies files. Restart KOReader to load a new patch.
set -euo pipefail

HOST="${1:-root@kindle}"
KOREADER_DIR="${2:-/mnt/us/koreader}"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)/patches"

ssh "$HOST" "mkdir -p '$KOREADER_DIR/patches'"
scp "$SRC_DIR"/*.lua "$HOST:$KOREADER_DIR/patches/"

echo "Copied $(ls "$SRC_DIR" | wc -l) patch(es) to $HOST:$KOREADER_DIR/patches"
echo "Restart KOReader for them to take effect."
