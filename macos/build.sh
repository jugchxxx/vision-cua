#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_BIN_DIR="$HOME/.gemini/config/plugins/vision-cua/bin"

cd "$SCRIPT_DIR"
swift build --build-system native -c release
mkdir -p "$PLUGIN_BIN_DIR"
rm -f "$PLUGIN_BIN_DIR/vision-cua"
cp .build/release/vision-cua "$PLUGIN_BIN_DIR/vision-cua"
chmod +x "$PLUGIN_BIN_DIR/vision-cua"
echo "Built and installed: $PLUGIN_BIN_DIR/vision-cua"
