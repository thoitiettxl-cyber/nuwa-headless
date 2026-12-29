#!/bin/sh
# Build a flashable KernelSU Next / Magisk module zip in dist/.
set -e

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
VERSION=$(sed -n 's/^version=//p' "$REPO_DIR/module/module.prop" | head -n 1)
OUT_DIR="$REPO_DIR/dist"
OUT_ZIP="$OUT_DIR/nuwa-headless-${VERSION:-dev}.zip"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

cp "$REPO_DIR/module/module.prop" "$REPO_DIR/module/config.conf" \
   "$REPO_DIR/module/service.sh" "$REPO_DIR/module/daemon.sh" \
   "$REPO_DIR/module/ctl.sh" "$STAGE/"
chmod 644 "$STAGE/module.prop" "$STAGE/config.conf"
chmod 755 "$STAGE/service.sh" "$STAGE/daemon.sh" "$STAGE/ctl.sh"

if [ -f "$REPO_DIR/src/panel-power.c" ] && command -v gcc >/dev/null 2>&1; then
    gcc -static -O2 -Wall -Wextra -Werror -o "$STAGE/panel-power" "$REPO_DIR/src/panel-power.c"
    if command -v strip >/dev/null 2>&1; then
        strip "$STAGE/panel-power"
    fi
    chmod 755 "$STAGE/panel-power"
elif [ -x "$REPO_DIR/module/panel-power" ]; then
    cp "$REPO_DIR/module/panel-power" "$STAGE/panel-power"
    chmod 755 "$STAGE/panel-power"
else
    echo "ERROR: gcc not found and no prebuilt module/panel-power available." >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
rm -f "$OUT_ZIP"
(cd "$STAGE" && zip -r9 "$OUT_ZIP" module.prop config.conf service.sh daemon.sh ctl.sh panel-power)
echo "Built: $OUT_ZIP"
