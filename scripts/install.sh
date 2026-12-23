#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$HOME/.gemini/config/plugins/vision-cua"
BIN_DIR="$PLUGIN_DIR/bin"

echo "==> Building VisionCUA (macOS native Swift)..."
"$REPO_ROOT/macos/build.sh"

mkdir -p "$PLUGIN_DIR/rules" "$PLUGIN_DIR/agents" "$PLUGIN_DIR/assets"
cp "$REPO_ROOT/plugin/plugin.json" "$PLUGIN_DIR/plugin.json"
cp "$REPO_ROOT/plugin/rules/AGENTS.md" "$PLUGIN_DIR/rules/AGENTS.md"
cp "$REPO_ROOT/plugin/agents/desktop-cua.md" "$PLUGIN_DIR/agents/desktop-cua.md"
cp "$REPO_ROOT/plugin/policy.example.json" "$PLUGIN_DIR/policy.example.json"
if [ ! -f "$PLUGIN_DIR/policy.json" ]; then
  cp "$REPO_ROOT/plugin/policy.example.json" "$PLUGIN_DIR/policy.json"
  chmod 600 "$PLUGIN_DIR/policy.json"
  echo "Created default safety policy: $PLUGIN_DIR/policy.json (denies password managers; terminals and IDE/editor terminal hosts are read-only)"
fi
cp "$REPO_ROOT/assets/cursor.svg" "$PLUGIN_DIR/assets/cursor.svg"

BIN_PATH="$BIN_DIR/vision-cua"
sed "s|__BIN_PATH__|$BIN_PATH|g" "$REPO_ROOT/plugin/mcp_config.template.json" > "$PLUGIN_DIR/mcp_config.json"

echo ""
echo "Installed VisionCUA plugin to: $PLUGIN_DIR"
echo "Binary: $BIN_PATH"
echo "Note: Grant Accessibility & Screen Recording permissions to your host app (e.g. Antigravity), then restart it."
