#!/usr/bin/env bash
# Install the KOReader mods in this repo onto the Kindle, and wire the plan-submit plugin.
#
#   ./install.sh [user@host] [koreader_dir]
#
# Defaults: root@kindle, /mnt/us/koreader
# Environment:
#   PLANS_SUBMIT_URL  host endpoint the Kindle pushes reviewed plans to
#                     (default https://dsh.naqerl.com/plans-kindle/api/submit)
#   DSH_HOME          where the host keeps plugin data (default ~/.dsh)
#
# Patches only take effect after KOReader restarts; the plugin is loaded at the next
# KOReader start too. The bearer token is created on the host, copied to the device
# config over ssh stdin, and never printed.
set -euo pipefail

HOST="${1:-root@kindle}"
KOREADER_DIR="${2:-/mnt/us/koreader}"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
PLANS_SUBMIT_URL="${PLANS_SUBMIT_URL:-https://dsh.naqerl.com/plans-kindle/api/submit}"
TOKEN_FILE="${DSH_HOME:-$HOME/.dsh}/plugin-data/plans-kindle/submit-token"

# 1. The host token: generated once, reused on every reinstall so the device config and
#    the endpoint stay in sync. Rotating it means deleting this file and reinstalling.
mkdir -p "$(dirname "$TOKEN_FILE")"
if [ ! -s "$TOKEN_FILE" ]; then
    (umask 077 && openssl rand -hex 24 > "$TOKEN_FILE")
    echo "Created host submit token in $TOKEN_FILE"
fi
chmod 600 "$TOKEN_FILE"

# 2. Patches.
ssh "$HOST" "mkdir -p '$KOREADER_DIR/patches'"
scp -q "$REPO_DIR"/patches/*.lua "$HOST:$KOREADER_DIR/patches/"

# 3. Plugins.
ssh "$HOST" "mkdir -p '$KOREADER_DIR/plugins'"
for plugin in "$REPO_DIR"/plugins/*.koplugin; do
    name="$(basename "$plugin")"
    # scp -r into an existing directory nests the source; replace the target instead.
    ssh "$HOST" "rm -rf '$KOREADER_DIR/plugins/$name'"
    scp -qr "$plugin" "$HOST:$KOREADER_DIR/plugins/$name"
    echo "Copied $name to $HOST:$KOREADER_DIR/plugins/"
done

# 4. Device config for the plan-submit plugin (token arrives over stdin, not argv).
TOKEN="$(cat "$TOKEN_FILE")"
DEVICE_NAME="$(ssh "$HOST" 'tr -dc "A-Za-z0-9" < /proc/usid 2>/dev/null | head -c 32 || true')"
[ -n "$DEVICE_NAME" ] || DEVICE_NAME="kindle"
ssh "$HOST" "mkdir -p '$KOREADER_DIR/settings' && cat > '$KOREADER_DIR/settings/plansubmit.lua' <<'EOF'
return {
    url = \"$PLANS_SUBMIT_URL\",
    token = \"$TOKEN\",
    device = \"$DEVICE_NAME\",
}
EOF
chmod 600 '$KOREADER_DIR/settings/plansubmit.lua'"

echo "Installed patches + plugins on $HOST. Restart KOReader to load them."
echo "Plan submit target: $PLANS_SUBMIT_URL"
