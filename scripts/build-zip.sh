#!/bin/sh
# Build a flashable KernelSU Next / Magisk module zip in dist/.
set -e

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
VERSION=$(sed -n 's/^version=//p' "$REPO_DIR/module/module.prop" | head -n 1)
OUT_DIR="$REPO_DIR/dist"
OUT_ZIP="$OUT_DIR/nuwa-headless-${VERSION:-dev}.zip"

mkdir -p "$OUT_DIR"
rm -f "$OUT_ZIP"
(cd "$REPO_DIR/module" && zip -r9 "$OUT_ZIP" module.prop config.conf service.sh daemon.sh ctl.sh)
echo "Built: $OUT_ZIP"
