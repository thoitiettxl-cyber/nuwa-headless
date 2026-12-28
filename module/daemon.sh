#!/system/bin/sh
# Nuwa Android Headless Server Mode daemon & Wi-Fi watchdog
MOD=${0%/*}
RUN=/dev/nuwa-headless
CONF=$MOD/config.conf
LOG=$MOD/headless.log
WPA_BIN=/vendor/bin/hw/wpa_supplicant
WPA_CLI=/vendor/bin/wpa_cli
WPA_SOCK=/data/vendor/wifi/wpa/sockets
WPA_CONF=/data/vendor/wifi/wpa/nuwa_headless.conf
WIFI_XML=/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml
STOP_SVCS="surfaceflinger audioserver cameraserver media mediaextractor mediametrics media.swcodec wifidisplayhalservice"

mkdir -p "$RUN"
chmod 700 "$RUN"

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "0")
    echo "[$ts] $*" >> "$LOG"
    # Keep log bounded (~400 lines)
    if [ -f "$LOG" ] && [ "$(wc -l < "$LOG" 2>/dev/null || echo 0)" -gt 500 ]; then
        tail -n 300 "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"
    fi
}

load_conf() {
    ENABLED=1
    BOOT_DELAY_SEC=90
    POLL_SEC=30
    GW_FAIL_RECONNECT=2
    GW_FAIL_FALLBACK=5
    MAX_FALLBACKS_PER_HOUR=3
    WAKELOCK_NAME=nuwa_headless
    [ -f "$CONF" ] && . "$CONF"
}

write_status() {
    local now
    now=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
    cat > "$RUN/status.tmp" <<EOF
PID=$$
UPDATED_UPTIME=$now
MODE=$1
REASON=$2
WLAN_CIDR=$WLAN_CIDR
WLAN_GW=$WLAN_GW
SSID=$SSID
FAIL_COUNT=$FAIL_COUNT
FALLBACK_COUNT=$FALLBACK_COUNT
EOF
    mv -f "$RUN/status.tmp" "$RUN/status"
}

save_net_state() {
    cat > "$RUN/net.env" <<EOF
SSID="$SSID"
WLAN_CIDR="$WLAN_CIDR"
WLAN_IP="$WLAN_IP"
WLAN_GW="$WLAN_GW"
WLAN_NET="$WLAN_NET"
EOF
    chmod 600 "$RUN/net.env"
}

load_net_state() {
    [ -f "$RUN/net.env" ] && . "$RUN/net.env"
}

ensure_routes() {
    [ -n "$WLAN_CIDR" ] && [ -n "$WLAN_GW" ] && [ -n "$WLAN_NET" ] && [ -n "$WLAN_IP" ] || return 1
    ip -4 addr replace "$WLAN_CIDR" dev wlan0 2>/dev/null
    ip route replace "$WLAN_NET" dev wlan0 proto kernel scope link src "$WLAN_IP" table 1026 2>/dev/null
    ip route replace default via "$WLAN_GW" dev wlan0 proto static table 1026 2>/dev/null
    ip route replace "$WLAN_NET" dev wlan0 proto kernel scope link src "$WLAN_IP" table main 2>/dev/null
    ip route replace default via "$WLAN_GW" dev wlan0 proto static table main 2>/dev/null
    if ! ip rule show | grep -q "from 172.28.0.0/16 lookup 1026"; then
        ip rule add pref 6100 from 172.28.0.0/16 lookup 1026 2>/dev/null
    fi
}

capture_android_wifi() {
    SSID=$(sed -n 's/.*<string name="SSID">&quot;\(.*\)&quot;<\/string>.*/\1/p' "$WIFI_XML" | head -n 1)
    PSK=$(sed -n 's/.*<string name="PreSharedKey">&quot;\(.*\)&quot;<\/string>.*/\1/p' "$WIFI_XML" | head -n 1)
    if [ -z "$SSID" ] || [ -z "$PSK" ]; then
        log "ERROR: Cannot parse SSID/PSK from $WIFI_XML"
        unset PSK
        return 1
    fi
    WLAN_CIDR=$(ip -4 -o addr show dev wlan0 | awk '{print $4}' | head -n 1)
    if [ -z "$WLAN_CIDR" ]; then
        log "ERROR: wlan0 has no IPv4 address"
        unset PSK
        return 1
    fi
    WLAN_IP=${WLAN_CIDR%/*}
    WLAN_GW=$(ip route show table 1026 | awk '/^default via /{print $3; exit}')
    [ -z "$WLAN_GW" ] && WLAN_GW=$(ip route show table main | awk '/^default via /{print $3; exit}')
    [ -z "$WLAN_GW" ] && WLAN_GW=192.168.1.1
    WLAN_NET=$(ip route show table 1026 | awk '$1 ~ /\/[0-9]+$/ && $0 ~ /dev wlan0/ {print $1; exit}')
    [ -z "$WLAN_NET" ] && WLAN_NET="${WLAN_IP%.*}.0/24"

    umask 077
    cat > "$WPA_CONF" <<EOF
ctrl_interface=$WPA_SOCK
update_config=0
eapol_version=1
ap_scan=1
fast_reauth=1
pmf=1
sae_pwe=2
disable_scan_offload=1
p2p_disabled=1
driver_param="no_rrm=1"
network={
    ssid="$SSID"
    psk="$PSK"
    key_mgmt=WPA-PSK SAE
    scan_ssid=1
}
EOF
    unset PSK
    chown wifi:wifi "$WPA_CONF"
    chmod 600 "$WPA_CONF"
    chcon u:object_r:wpa_data_file:s0 "$WPA_CONF" 2>/dev/null
    save_net_state
    return 0
}

start_standalone_wpa() {
    pkill -f "nuwa_headless[.]conf" 2>/dev/null
    pkill -f "[w]pa_supplicant" 2>/dev/null
    rm -f "$WPA_SOCK/wlan0" 2>/dev/null
    sleep 1
    ip link set wlan0 up 2>/dev/null
    "$WPA_BIN" -B -i wlan0 -D nl80211 -c "$WPA_CONF"
    sleep 1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 enable_network 0 >/dev/null 2>&1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 select_network 0 >/dev/null 2>&1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 reassociate >/dev/null 2>&1

    local i=0
    while [ $i -lt 25 ]; do
        if ip link show wlan0 | grep -q "LOWER_UP"; then
            break
        fi
        sleep 1
        i=$((i + 1))
    done
    ensure_routes
    sleep 2
    /system/bin/ping -c 2 -W 2 "$WLAN_GW" >/dev/null 2>&1
}

restore_android() {
    local reason="$1"
    log "Restoring Android services (reason=$reason)..."
    pkill -f "nuwa_headless[.]conf" 2>/dev/null
    rm -f "$WPA_SOCK/wlan0" 2>/dev/null
    sleep 1
    for s in $STOP_SVCS zygote; do
        setprop ctl.start "$s"
    done
    echo "$WAKELOCK_NAME" > /sys/power/wake_unlock 2>/dev/null
    MODE="ANDROID"
    write_status "ANDROID" "$reason"
}

enter_headless() {
    if ! capture_android_wifi; then
        log "Abort entering headless: Wi-Fi precheck failed"
        write_status "ANDROID" "wifi_precheck_failed"
        return 1
    fi
    if ! /system/bin/ping -c 1 -W 3 "$WLAN_GW" >/dev/null 2>&1; then
        log "Abort entering headless: gateway $WLAN_GW unreachable"
        write_status "ANDROID" "gw_unreachable_precheck"
        return 1
    fi

    echo "$WAKELOCK_NAME" > /sys/power/wake_lock 2>/dev/null
    if ! grep -qw "$WAKELOCK_NAME" /sys/power/wake_lock 2>/dev/null; then
        log "Abort entering headless: failed to acquire kernel wake_lock"
        write_status "ANDROID" "wakelock_failed"
        return 1
    fi

    log "Entering headless mode (SSID=$SSID IP=$WLAN_CIDR GW=$WLAN_GW)..."
    setprop ctl.stop zygote
    sleep 2
    setprop ctl.stop wpa_supplicant
    for s in $STOP_SVCS; do
        setprop ctl.stop "$s"
    done
    sleep 2

    if start_standalone_wpa; then
        MODE="HEADLESS"
        FAIL_COUNT=0
        log "HEADLESS ACTIVE: Wi-Fi connected ($WLAN_CIDR -> $WLAN_GW)"
        write_status "HEADLESS" "stable"
        return 0
    else
        log "ERROR: Standalone Wi-Fi failed during headless entry! Rolling back to Android immediately."
        restore_android "entry_wifi_failed"
        return 1
    fi
}

# Acquire exclusive daemon lock
exec 9>"$RUN/daemon.lock"
if ! flock -n 0 <&9; then
    exit 0
fi
echo "$$" > "$RUN/daemon.pid"

MODE_ARG="${1:-start}"
load_conf
SSID=""
WLAN_CIDR=""
WLAN_IP=""
WLAN_GW="192.168.1.1"
WLAN_NET=""
FAIL_COUNT=0
FALLBACK_COUNT=0
FALLBACK_WINDOW_START=$(date +%s 2>/dev/null || echo 0)
MODE="ANDROID"

trap 'log "Daemon received stop signal"; rm -f "$RUN/daemon.pid"; exit 0' TERM INT

log "Daemon started PID=$$ arg=$MODE_ARG ENABLED=$ENABLED"

if [ "$MODE_ARG" = "boot" ]; then
    if [ "$ENABLED" != "1" ]; then
        log "ENABLED=0 at boot; staying in Android mode and exiting."
        write_status "ANDROID" "disabled_at_boot"
        exit 0
    fi
    write_status "ANDROID" "boot_grace_${BOOT_DELAY_SEC}s"
    log "Boot grace period: waiting ${BOOT_DELAY_SEC}s for Android/Droidspaces/Wi-Fi to settle..."
    sleep "$BOOT_DELAY_SEC"
    load_conf
    if [ "$ENABLED" != "1" ] || [ -e "$MOD/disable" ]; then
        log "Disabled during boot grace; staying in Android mode."
        write_status "ANDROID" "disabled"
        exit 0
    fi
fi

# Check if already headless (e.g. daemon restarted while headless)
if [ "$(getprop init.svc.zygote)" = "stopped" ] && pgrep -f "nuwa_headless[.]conf" >/dev/null 2>&1; then
    load_net_state
    MODE="HEADLESS"
    log "Adopted existing headless session (SSID=$SSID IP=$WLAN_CIDR GW=$WLAN_GW)"
    write_status "HEADLESS" "adopted"
else
    if ! enter_headless; then
        log "Initial headless entry failed; daemon exiting in Android mode."
        exit 1
    fi
fi

# Continuous Wi-Fi & wakelock watchdog loop
while true; do
    sleep "$POLL_SEC"
    load_conf
    if [ "$ENABLED" != "1" ] || [ -e "$MOD/disable" ]; then
        log "Disabled via config; restoring Android and exiting."
        restore_android "disabled"
        exit 0
    fi

    # Ensure wakelock stays held
    if ! grep -qw "$WAKELOCK_NAME" /sys/power/wake_lock 2>/dev/null; then
        echo "$WAKELOCK_NAME" > /sys/power/wake_lock 2>/dev/null
        log "Re-acquired wake_lock $WAKELOCK_NAME"
    fi

    # Check gateway connectivity
    if /system/bin/ping -c 1 -W 3 "$WLAN_GW" >/dev/null 2>&1; then
        if [ "$FAIL_COUNT" -gt 0 ]; then
            log "Gateway $WLAN_GW recovered after $FAIL_COUNT failed check(s)"
        fi
        FAIL_COUNT=0
        write_status "HEADLESS" "stable"
        continue
    fi

    FAIL_COUNT=$((FAIL_COUNT + 1))
    log "WARN: Gateway $WLAN_GW unreachable (fail $FAIL_COUNT/$GW_FAIL_FALLBACK)"
    write_status "HEADLESS" "gw_fail_$FAIL_COUNT"

    if [ "$FAIL_COUNT" -ge "$GW_FAIL_RECONNECT" ] && [ "$FAIL_COUNT" -lt "$GW_FAIL_FALLBACK" ]; then
        log "Attempting standalone Wi-Fi reconnect..."
        if pgrep -f "nuwa_headless[.]conf" >/dev/null 2>&1; then
            ensure_routes
            timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 reconnect >/dev/null 2>&1
        else
            log "Standalone wpa_supplicant died; restarting it..."
            start_standalone_wpa
        fi
    fi

    if [ "$FAIL_COUNT" -ge "$GW_FAIL_FALLBACK" ]; then
        now_s=$(date +%s 2>/dev/null || echo 0)
        if [ $((now_s - FALLBACK_WINDOW_START)) -gt 3600 ]; then
            FALLBACK_COUNT=0
            FALLBACK_WINDOW_START=$now_s
        fi
        FALLBACK_COUNT=$((FALLBACK_COUNT + 1))
        log "FALLBACK #$FALLBACK_COUNT: Gateway unreachable for $FAIL_COUNT checks; restoring Android for Wi-Fi/DHCP recovery!"
        restore_android "watchdog_wifi_fallback"

        # Wait up to 90s for Android to restore Wi-Fi
        w=0
        recovered=0
        while [ $w -lt 90 ]; do
            sleep 5
            w=$((w + 5))
            gw_now=$(ip route show table 1026 | awk '/^default via /{print $3; exit}')
            [ -z "$gw_now" ] && gw_now="$WLAN_GW"
            if /system/bin/ping -c 1 -W 2 "$gw_now" >/dev/null 2>&1; then
                recovered=1
                break
            fi
        done

        if [ "$recovered" = "0" ]; then
            log "Gateway still unreachable after 90s in Android mode (router down?); staying safely in Android mode."
            write_status "ANDROID" "router_unreachable"
            exit 0
        fi

        if [ "$FALLBACK_COUNT" -ge "$MAX_FALLBACKS_PER_HOUR" ]; then
            log "Circuit breaker: $FALLBACK_COUNT fallbacks in 1h (>= $MAX_FALLBACKS_PER_HOUR); staying safely in Android mode."
            write_status "ANDROID" "circuit_breaker"
            exit 0
        fi

        log "Android Wi-Fi recovered; waiting 20s before re-entering headless mode..."
        sleep 20
        if ! enter_headless; then
            log "Re-entry to headless failed; staying safely in Android mode."
            exit 0
        fi
    fi
done
