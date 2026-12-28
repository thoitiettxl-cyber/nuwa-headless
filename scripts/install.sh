#!/bin/sh
# Install nuwa-headless KernelSU Next module and optional Droidspaces CLI wrapper.
# Supported environments:
#   1) Inside a Droidspaces Linux container with `android-bridge`
#   2) Directly on Android as root (`su`)
set -e

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
MOD_SRC="$REPO_DIR/module"
MOD_DST="/data/adb/modules/nuwa-headless"

if command -v android-bridge >/dev/null 2>&1; then
    echo "[install] Detected Droidspaces container (using android-bridge)"
    android-bridge "su -c 'mkdir -p $MOD_DST && chmod 755 $MOD_DST'" </dev/null
    for f in module.prop config.conf service.sh daemon.sh ctl.sh; do
        android-bridge "su -c 'cat > $MOD_DST/$f'" < "$MOD_SRC/$f"
    done
    android-bridge "su -c '
chmod 644 $MOD_DST/module.prop $MOD_DST/config.conf
chmod 755 $MOD_DST/service.sh $MOD_DST/daemon.sh $MOD_DST/ctl.sh
for s in service.sh daemon.sh ctl.sh; do
    /system/bin/sh -n $MOD_DST/\$s || exit 1
done
'" </dev/null
    install -m 755 "$REPO_DIR/cli/nuwa-headless" /usr/local/bin/nuwa-headless
    echo "[install] Installed module to $MOD_DST and CLI to /usr/local/bin/nuwa-headless"
    echo "[install] Run 'nuwa-headless on' to switch now, or reboot (auto-activates after BOOT_DELAY_SEC)."
elif [ "$(id -u)" -eq 0 ] && [ -d /data/adb/modules ]; then
    echo "[install] Detected Android root shell"
    mkdir -p "$MOD_DST"
    chmod 755 "$MOD_DST"
    cp "$MOD_SRC/module.prop" "$MOD_SRC/config.conf" "$MOD_SRC/service.sh" "$MOD_SRC/daemon.sh" "$MOD_SRC/ctl.sh" "$MOD_DST/"
    chmod 644 "$MOD_DST/module.prop" "$MOD_DST/config.conf"
    chmod 755 "$MOD_DST/service.sh" "$MOD_DST/daemon.sh" "$MOD_DST/ctl.sh"
    for s in service.sh daemon.sh ctl.sh; do
        /system/bin/sh -n "$MOD_DST/$s"
    done
    echo "[install] Installed module to $MOD_DST"
    echo "[install] Run '$MOD_DST/ctl.sh on' to switch now, or reboot."
else
    echo "ERROR: Run this script either inside Droidspaces (with android-bridge) or as root on Android." >&2
    exit 1
fi
