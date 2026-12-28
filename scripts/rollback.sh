#!/bin/sh
# Nuwa v2: return to Android for this boot, never uninstall or downgrade.
set -eu
# Keep the program multiline. The controller acknowledges requests before recovery.
program='
set -eu
mod=/data/adb/modules/nuwa-headless
run=/dev/nuwa-headless
[ "$(id -u)" = 0 ] && grep -q "^version=v2[.]" "$mod/module.prop" || exit 1
[ -x "$mod/ctl.sh" ] || exit 1
lock=nuwa_headless
while IFS="=" read -r key value; do
    if [ "$key" = WAKELOCK_NAME ]; then lock=$value; fi
done < "$mod/config.conf"
case "$lock" in ""|*[!A-Za-z0-9_.-]*) exit 1;; esac
ready() {
    flock -n 0 < "$run/owner" || return 1
    [ ! -e "$run/wpa.owner" ] || return 1
    if [ -e "$run/status" ]; then grep -qx STATE=ANDROID "$run/status" || return 1; fi
    for service in zygote surfaceflinger vendor.sensor-notifier; do
        [ "$(getprop init.svc.$service)" = running ] || return 1
    done
    IFS= read -r locks </sys/power/wake_lock || return 1
    case " $locks " in *" $lock "*) return 1;; esac
    iw dev wlan0 link | grep -q "^Connected to " || return 1
    ip -4 -o addr show dev wlan0 | grep -q " inet " || return 1
    ip -4 route show table wlan0 | grep -q "^default via .* dev wlan0"
}
"$mod/ctl.sh" off </dev/null >&2 || exit 1
n=0
while ! ready; do
    n=$((n+1))
    [ "$n" -lt 75 ] || exit 1
    sleep 1
done
echo ANDROID_VERIFIED_V2_RETAINED
'
restore() {
    if command -v android-bridge >/dev/null 2>&1; then
        printf '%s\n' "$program" | android-bridge -T 'su -c "/system/bin/sh -s"'
    elif [ -x /system/bin/sh ] && [ -d /data/adb ]; then
        printf '%s\n' "$program" | /system/bin/sh -s
    else
        return 1
    fi
}
if result=$(restore) && [ "$result" = ANDROID_VERIFIED_V2_RETAINED ]; then
    echo 'Android and Wi-Fi verified. Nuwa v2 and its boot setting are retained.'
else
    echo 'Android recovery not confirmed. Check nuwa-headless status before retrying. No uninstall or downgrade.' >&2
    exit 1
fi
