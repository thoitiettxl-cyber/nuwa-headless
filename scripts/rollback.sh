#!/bin/sh
# One-command rollback: restore full Android services and remove nuwa-headless.
set -e

run_android_rollback() {
    cat <<'EOF'
if [ -x /data/adb/modules/nuwa-headless/ctl.sh ]; then
    /data/adb/modules/nuwa-headless/ctl.sh off || true
    sleep 2
fi
pkill -f "nuwa-headless/daemon" 2>/dev/null || true
pkill -f "nuwa_headless[.]conf" 2>/dev/null || true
rm -f /data/vendor/wifi/wpa/nuwa_headless.conf /data/vendor/wifi/wpa/sockets/wlan0
rm -rf /data/adb/modules/nuwa-headless /dev/nuwa-headless
echo nuwa_headless > /sys/power/wake_unlock 2>/dev/null || true
for s in surfaceflinger audioserver cameraserver media mediaextractor mediametrics media.swcodec wifidisplayhalservice vendor.sensor-notifier zygote; do
    setprop ctl.start "$s" || true
done
EOF
}

if command -v android-bridge >/dev/null 2>&1; then
    echo "[rollback] Restoring full Android via android-bridge..."
    android-bridge "su -c 'nohup /system/bin/sh -c \"$(run_android_rollback | tr '\n' ';')\" </dev/null >/dev/null 2>&1 &'" </dev/null
    rm -f /usr/local/bin/nuwa-headless
    if [ -f /etc/systemd/system/wifi-keepalive.service.d/10-nuwa-headless.conf ]; then
        rm -f /etc/systemd/system/wifi-keepalive.service.d/10-nuwa-headless.conf
        rmdir /etc/systemd/system/wifi-keepalive.service.d 2>/dev/null || true
        systemctl daemon-reload 2>/dev/null || true
    fi
    echo "[rollback] Triggered in background. Android and Wi-Fi will reconnect in ~15-25s."
elif [ "$(id -u)" -eq 0 ] && [ -d /data/adb ]; then
    echo "[rollback] Restoring full Android directly..."
    /system/bin/sh -c "$(run_android_rollback)"
    echo "[rollback] Done. Android services starting."
else
    echo "ERROR: Run either inside Droidspaces (with android-bridge) or as root on Android." >&2
    exit 1
fi
