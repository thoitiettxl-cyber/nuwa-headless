#!/system/bin/sh
MOD=${0%/*}
RUN=/dev/nuwa-headless
CONF=$MOD/config.conf
LOG=$MOD/headless.log
WPA_SOCK=/data/vendor/wifi/wpa/sockets
WPA_CLI=/vendor/bin/wpa_cli
STOP_SVCS="surfaceflinger audioserver cameraserver media mediaextractor mediametrics media.swcodec wifidisplayhalservice"

load_conf() {
    ENABLED=1
    BOOT_DELAY_SEC=90
    POLL_SEC=30
    WAKELOCK_NAME=nuwa_headless
    [ -f "$CONF" ] && . "$CONF"
}

daemon_running() {
    [ -f "$RUN/daemon.lock" ] && ! flock -n 0 <"$RUN/daemon.lock" 2>/dev/null
}

set_enabled() {
    grep -q '^ENABLED=[01]$' "$CONF" || return 1
    sed "s/^ENABLED=.*/ENABLED=$1/" "$CONF" > "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
}

show_status() {
    load_conf
    if daemon_running; then
        echo "daemon=running pid=$(cat "$RUN/daemon.pid" 2>/dev/null)"
    else
        echo "daemon=stopped"
    fi
    if [ -f "$RUN/status" ]; then
        grep -E '^(MODE|REASON|WLAN_CIDR|WLAN_GW|SSID|FAIL_COUNT|FALLBACK_COUNT)=' "$RUN/status" | tr '\n' ' '
        echo
    fi
    echo "config: ENABLED=$ENABLED BOOT_DELAY_SEC=$BOOT_DELAY_SEC POLL_SEC=$POLL_SEC"
    echo "services: zygote=$(getprop init.svc.zygote) surfaceflinger=$(getprop init.svc.surfaceflinger) netd=$(getprop init.svc.netd) adbd=$(getprop init.svc.adbd) mi_thermald=$(getprop init.svc.mi_thermald)"
    echo "wpa_standalone: pid=$(pgrep -f 'nuwa_headless[.]conf' 2>/dev/null | tr '\n' ' ')"
    echo "wake_lock: $(cat /sys/power/wake_lock 2>/dev/null)"
    echo "wlan0: $(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}')"
    if [ -S "$WPA_SOCK/wlan0" ]; then
        echo -n "wifi_link: "
        timeout 3 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 status 2>/dev/null | grep -E '^(ssid|freq|wifi_generation|wpa_state)=' | tr '\n' ' '
        echo
    fi
    awk '/^(MemTotal|MemAvailable|AnonPages|SwapTotal|SwapFree):/{printf "%s %dMB  ", $1, $2/1024} END{print ""}' /proc/meminfo
    if [ -f "$LOG" ]; then
        echo "--- recent log ---"
        tail -n 8 "$LOG"
    fi
}

stop_daemon() {
    if [ -f "$RUN/daemon.pid" ]; then
        pid=$(cat "$RUN/daemon.pid" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        sleep 1
    fi
    pkill -f "$MOD/daemon[.]sh" 2>/dev/null
    rm -f "$RUN/daemon.pid"
}

do_restore() {
    load_conf
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "0")
    echo "[$ts] Manual restore to full Android started" >> "$LOG"
    stop_daemon
    pkill -f "nuwa_headless[.]conf" 2>/dev/null
    rm -f "$WPA_SOCK/wlan0" 2>/dev/null
    sleep 1
    for s in $STOP_SVCS zygote; do
        setprop ctl.start "$s"
    done
    echo "$WAKELOCK_NAME" > /sys/power/wake_unlock 2>/dev/null
    mkdir -p "$RUN"
    cat > "$RUN/status" <<EOF
PID=0
MODE=ANDROID
REASON=manual_off
EOF
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "0")
    echo "[$ts] Manual restore completed" >> "$LOG"
}

cmd="${1:-status}"
case "$cmd" in
    status)
        show_status
        ;;
    boot-start)
        if ! daemon_running; then
            nohup /system/bin/sh "$MOD/daemon.sh" boot </dev/null >/dev/null 2>&1 &
        fi
        ;;
    on)
        set_enabled 1
        if daemon_running; then
            echo "nuwa-headless daemon already running."
            show_status
        else
            nohup /system/bin/sh "$MOD/daemon.sh" now </dev/null >/dev/null 2>&1 &
            echo "Switching to Android Headless mode in background (Wi-Fi handoff ~5-10s)..."
        fi
        ;;
    off)
        nohup /system/bin/sh "$MOD/ctl.sh" _restore </dev/null >/dev/null 2>&1 &
        echo "Restoring full Android services in background (Wi-Fi will reconnect in ~15-25s)..."
        ;;
    _restore)
        do_restore
        ;;
    enable)
        set_enabled 1
        echo "Boot auto-headless ENABLED=1"
        ;;
    disable)
        set_enabled 0
        if [ "$(getprop init.svc.zygote)" = "stopped" ] || daemon_running; then
            nohup /system/bin/sh "$MOD/ctl.sh" _restore </dev/null >/dev/null 2>&1 &
            echo "Boot auto-headless ENABLED=0; restoring full Android in background (~15-25s)..."
        else
            echo "Boot auto-headless ENABLED=0 (already in Android mode)"
        fi
        ;;
    *)
        echo "Usage: nuwa-headless {status|on|off|enable|disable}" >&2
        exit 2
        ;;
esac
