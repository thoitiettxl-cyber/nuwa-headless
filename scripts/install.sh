#!/bin/sh
# Install nuwa-headless v2 KernelSU Next module, optional Droidspaces CLI wrapper,
# and optional systemd drop-in to skip wifi-keepalive.service while headless.
set -e

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
MOD_SRC="$REPO_DIR/module"
PANEL_SRC="$REPO_DIR/src/panel-power.c"
MOD_DST="/data/adb/modules/nuwa-headless"

if command -v android-bridge >/dev/null 2>&1; then
    echo "[install] Detected Droidspaces container (using android-bridge)"
    android-bridge -T "su -c 'mkdir -p $MOD_DST && chmod 755 $MOD_DST'" </dev/null
    for f in module.prop config.conf service.sh daemon.sh ctl.sh; do
        android-bridge -T "su -c 'cat > $MOD_DST/$f'" < "$MOD_SRC/$f"
    done
    if [ -f "$PANEL_SRC" ] && command -v gcc >/dev/null 2>&1; then
        PANEL_TMP=$(mktemp)
        trap 'rm -f "$PANEL_TMP"' EXIT
        gcc -static -O2 -Wall -Wextra -Werror -o "$PANEL_TMP" "$PANEL_SRC"
        if command -v strip >/dev/null 2>&1; then
            strip "$PANEL_TMP"
        fi
        android-bridge -T "su -c 'cat > $MOD_DST/panel-power.new && chmod 755 $MOD_DST/panel-power.new && chcon u:object_r:adb_data_file:s0 $MOD_DST/panel-power.new && mv -f $MOD_DST/panel-power.new $MOD_DST/panel-power'" < "$PANEL_TMP"
        rm -f "$PANEL_TMP"
        trap - EXIT
        echo "[install] Built and installed static HWC2 helper $MOD_DST/panel-power"
    elif [ -x "$MOD_SRC/panel-power" ]; then
        android-bridge -T "su -c 'cat > $MOD_DST/panel-power.new && chmod 755 $MOD_DST/panel-power.new && chcon u:object_r:adb_data_file:s0 $MOD_DST/panel-power.new && mv -f $MOD_DST/panel-power.new $MOD_DST/panel-power'" < "$MOD_SRC/panel-power"
    else
        echo "[install] WARN: gcc not found; skipping panel-power helper (build src/panel-power.c statically for ARM64 to enable PANEL_POWER_OFF)." >&2
    fi
    android-bridge -T "su -c '
chmod 644 $MOD_DST/module.prop $MOD_DST/config.conf
chmod 755 $MOD_DST/service.sh $MOD_DST/daemon.sh $MOD_DST/ctl.sh
chcon u:object_r:adb_data_file:s0 $MOD_DST/module.prop $MOD_DST/config.conf $MOD_DST/service.sh $MOD_DST/daemon.sh $MOD_DST/ctl.sh
for s in service.sh daemon.sh ctl.sh; do
    /system/bin/sh -n $MOD_DST/\$s || exit 1
done
'" </dev/null
    install -m 755 "$REPO_DIR/cli/nuwa-headless" /usr/local/bin/nuwa-headless
    if [ -f /etc/systemd/system/wifi-keepalive.service ] && [ -f "$REPO_DIR/systemd/wifi-keepalive-override.conf" ]; then
        mkdir -p /etc/systemd/system/wifi-keepalive.service.d
        install -m 644 "$REPO_DIR/systemd/wifi-keepalive-override.conf" /etc/systemd/system/wifi-keepalive.service.d/10-nuwa-headless.conf
        systemctl daemon-reload
        echo "[install] Installed systemd drop-in for wifi-keepalive.service"
    fi
    echo "[install] Installed module to $MOD_DST and CLI to /usr/local/bin/nuwa-headless"
    echo "[install] Run 'nuwa-headless on' to switch now, or reboot (auto-activates after BOOT_DELAY_SEC)."
elif [ "$(id -u)" -eq 0 ] && [ -d /data/adb/modules ]; then
    echo "[install] Detected Android root shell"
    mkdir -p "$MOD_DST"
    chmod 755 "$MOD_DST"
    cp "$MOD_SRC/module.prop" "$MOD_SRC/config.conf" "$MOD_SRC/service.sh" "$MOD_SRC/daemon.sh" "$MOD_SRC/ctl.sh" "$MOD_DST/"
    if [ -x "$MOD_SRC/panel-power" ]; then
        cp "$MOD_SRC/panel-power" "$MOD_DST/panel-power"
        chmod 755 "$MOD_DST/panel-power"
        chcon u:object_r:adb_data_file:s0 "$MOD_DST/panel-power" 2>/dev/null || true
    else
        echo "[install] Note: prebuilt panel-power not in module/; build src/panel-power.c statically for ARM64 to enable PANEL_POWER_OFF." >&2
    fi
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
