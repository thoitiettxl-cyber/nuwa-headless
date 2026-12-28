#!/system/bin/sh
# Controller for Nuwa Android Headless Server Mode v2.
# Communicates with the single-owner daemon over FIFO; emergency restore only if daemon is dead.
MOD=${0%/*}
RUN=/dev/nuwa-headless
CONF=$MOD/config.conf
LOG=$MOD/headless.log
CLOCK=/proc/uptime
WPA_SOCK=/data/vendor/wifi/wpa/sockets
WPA_CLI=/vendor/bin/wpa_cli
RT_TABLES=/data/misc/net/rt_tables
STOP_SVCS="surfaceflinger audioserver cameraserver media mediaextractor mediametrics media.swcodec wifidisplayhalservice vendor.sensor-notifier"

load_conf() {
    enabled=1
    boot_delay=90
    poll=30
    require_ds=1
    container_subnet=172.28.0.0/16
    wakelock=nuwa_headless
    [ -f "$CONF" ] || return 0
    typeset key val
    while IFS='=' read -r key val; do
        case $key in ''|'#'*) continue ;; esac
        case $key in
            ENABLED) enabled=$val ;;
            BOOT_DELAY_SEC) boot_delay=$val ;;
            POLL_SEC) poll=$val ;;
            REQUIRE_DROIDSPACES) require_ds=$val ;;
            CONTAINER_SUBNET) container_subnet=$val ;;
            WAKELOCK_NAME) wakelock=$val ;;
        esac
    done < "$CONF"
}

daemon_running() {
    [ -f "$RUN/owner" ] && ! flock -n 0 <"$RUN/owner" 2>/dev/null
}

set_enabled() {
    grep -q '^ENABLED=[01]$' "$CONF" || return 1
    (umask 022; sed "s/^ENABLED=.*/ENABLED=$1/" "$CONF" > "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF")
}

send_request() {
    typeset action=$1 start_mode=$2
    if [ "$action" = start ]; then
        nohup /system/bin/sh "$MOD/daemon.sh" "$$" "$start_mode" </dev/null >/dev/null 2>&1 8>&- 6>&- &
    else
        print -r -- "$$ $action" 7<>"$RUN/commands" >&7 || return 1
    fi
    typeset tok res
    if ! read -r -t 6 tok res <&6 || [ "$tok" != "$$" ]; then
        print -u2 'No acknowledgement from supervisor; check status before retrying.'
        return 1
    fi
    if [ "$res" != ok ]; then
        print -u2 -r -- "Supervisor error: $res"
        return 1
    fi
    if [ "$action" = handoff ]; then
        timeout 5 flock 0 <"$RUN/owner" 2>/dev/null || return 1
    fi
    return 0
}

emergency_restore() {
    load_conf
    print -r -- "[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 0)] Emergency restore (daemon not running)" >> "$LOG"
    typeset wp
    wp=$(pgrep -f 'nuwa_headless[.]conf' 2>/dev/null | head -n 1)
    [ -n "$wp" ] && kill "$wp" 2>/dev/null
    rm -f "$WPA_SOCK/wlan0" "$RUN/wpa.owner" 2>/dev/null
    sleep 1
    typeset s
    for s in $STOP_SVCS zygote; do
        setprop ctl.start "$s"
    done
    print -r -- "$wakelock" > /sys/power/wake_unlock 2>/dev/null
    mkdir -p "$RUN"
    print -r -- "PID=0
STATE=ANDROID
REASON=emergency_restore" > "$RUN/status"
}

show_status() {
    load_conf
    typeset up rest now=0 hb=0 age=na
    read -r up rest < "$CLOCK" 2>/dev/null && now=${up%%.*}
    [ -f "$RUN/heartbeat" ] && read -r hb < "$RUN/heartbeat" 2>/dev/null
    if [ -n "$hb" ] && [ "$hb" != 0 ] && [ "$now" != 0 ]; then
        age=$((now - hb))
    fi

    typeset st_pid= st_state= st_reason= st_cidr= st_gw= st_tid= st_tname= st_ssid= st_wpid= st_ds= st_fails= st_fb=
    if [ -f "$RUN/status" ]; then
        typeset k v
        while IFS='=' read -r k v; do
            case $k in
                PID) st_pid=$v ;;
                STATE) st_state=$v ;;
                REASON) st_reason=$v ;;
                WLAN_CIDR) st_cidr=$v ;;
                WLAN_GW) st_gw=$v ;;
                WLAN_TABLE_ID) st_tid=$v ;;
                WLAN_TABLE_NAME) st_tname=$v ;;
                SSID) st_ssid=$v ;;
                WPA_PID) st_wpid=$v ;;
                DS_OK) st_ds=$v ;;
                FAIL_COUNT) st_fails=$v ;;
                FALLBACK_COUNT) st_fb=$v ;;
            esac
        done < "$RUN/status"
    fi

    if daemon_running; then
        typeset liveness=ok
        if [ "$age" != na ] && (( age > poll * 2 + 15 || age < 0 )); then
            liveness=STALE
        fi
        print -r -- "daemon=running pid=$st_pid state=$st_state reason=$st_reason age_s=$age liveness=$liveness"
        print -r -- "net: ssid=$st_ssid cidr=$st_cidr gw=$st_gw table=${st_tid}/${st_tname} ds_br0_ok=$st_ds fails=$st_fails fallbacks=$st_fb"
    else
        print -r -- "daemon=stopped last_state=${st_state:-ANDROID} reason=${st_reason:-none}"
    fi
    print -r -- "config: ENABLED=$enabled BOOT_DELAY_SEC=$boot_delay POLL_SEC=$poll REQUIRE_DROIDSPACES=$require_ds SUBNET=$container_subnet"
    print -r -- "services: zygote=$(getprop init.svc.zygote) surfaceflinger=$(getprop init.svc.surfaceflinger) sensor_notifier=$(getprop init.svc.vendor.sensor-notifier) netd=$(getprop init.svc.netd) adbd=$(getprop init.svc.adbd) mi_thermald=$(getprop init.svc.mi_thermald)"

    typeset wpa_live=stopped
    if [ -n "$st_wpid" ] && [ -r "/proc/$st_wpid/comm" ]; then
        typeset wc
        IFS= read -r wc < "/proc/$st_wpid/comm" 2>/dev/null
        [ "$wc" = wpa_supplicant ] && wpa_live="running(pid=$st_wpid)"
    fi
    typeset wl br_op fwd
    IFS= read -r wl < /sys/power/wake_lock 2>/dev/null
    IFS= read -r br_op < /sys/class/net/ds-br0/operstate 2>/dev/null
    IFS= read -r fwd < /proc/sys/net/ipv4/ip_forward 2>/dev/null
    print -r -- "wpa_owned=$wpa_live wake_lock=[$wl] ds-br0=${br_op:-missing} ip_forward=${fwd:-?}"

    typeset rule_ok=no
    typeset tbl_id=${st_tid:-1026} tbl_name=${st_tname:-wlan0}
    if ip rule show 2>/dev/null | grep -qE "from ${container_subnet} lookup (${tbl_name}|${tbl_id})([[:space:]]|$)"; then
        rule_ok=yes
    fi
    print -r -- "wlan0=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4; exit}') route_rule_ok=$rule_ok"

    if [ -S "$WPA_SOCK/wlan0" ]; then
        print -n -r -- "wifi_link: "
        timeout 3 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 status 2>/dev/null | grep -E '^(ssid|freq|wifi_generation|wpa_state)=' | tr '\n' ' '
        print
    fi
    awk '/^(MemTotal|MemAvailable|AnonPages|SwapTotal|SwapFree):/{printf "%s %dMB  ", $1, $2/1024} END{print ""}' /proc/meminfo
    if [ -f "$LOG" ]; then
        print -- "--- recent log ---"
        tail -n 8 "$LOG"
    fi
}

cmd=${1:-status}
case $cmd in
    status)
        show_status
        exit 0
        ;;
    _emergency_restore)
        emergency_restore
        exit 0
        ;;
    boot-start|on|off|enable|disable|refresh|handoff-upgrade)
        ;;
    *)
        print -u2 'Usage: nuwa-headless {status|on|off|enable|disable|refresh|handoff-upgrade}'
        exit 2
        ;;
esac

umask 077
mkdir -p "$RUN" || exit 1
exec 8>>"$RUN/control"
flock -n 0 <&8 || { print -u2 'Controller busy'; exit 1; }
for pipe in commands reply; do
    [ -p "$RUN/$pipe" ] || mkfifo "$RUN/$pipe" || exit 1
done
exec 6<>"$RUN/reply"

case $cmd in
    boot-start)
        if ! daemon_running; then
            send_request start boot || exit 1
        fi
        ;;
    on)
        set_enabled 1 || exit 1
        if daemon_running; then
            send_request on || exit 1
        else
            send_request start now || exit 1
        fi
        print 'Switching to Android Headless mode (Wi-Fi handoff ~5-10s)...'
        ;;
    off)
        if daemon_running; then
            send_request off || exit 1
            print 'Restoring full Android services (Wi-Fi will reconnect in ~15-25s)...'
        elif [ "$(getprop init.svc.zygote)" = stopped ] || pgrep -f 'nuwa_headless[.]conf' >/dev/null 2>&1; then
            nohup /system/bin/sh "$MOD/ctl.sh" _emergency_restore </dev/null >/dev/null 2>&1 8>&- 6>&- &
            print 'Supervisor not running; triggered emergency Android restore (~15-25s)...'
        else
            print 'Already in full Android mode.'
        fi
        ;;
    enable)
        set_enabled 1 || exit 1
        print 'Boot auto-headless ENABLED=1'
        ;;
    disable)
        set_enabled 0 || exit 1
        if daemon_running; then
            send_request disable || exit 1
            print 'Boot auto-headless ENABLED=0; restoring full Android (~15-25s)...'
        elif [ "$(getprop init.svc.zygote)" = stopped ] || pgrep -f 'nuwa_headless[.]conf' >/dev/null 2>&1; then
            nohup /system/bin/sh "$MOD/ctl.sh" _emergency_restore </dev/null >/dev/null 2>&1 8>&- 6>&- &
            print 'Boot auto-headless ENABLED=0; triggered emergency Android restore (~15-25s)...'
        else
            print 'Boot auto-headless ENABLED=0 (already in Android mode)'
        fi
        ;;
    refresh)
        if daemon_running; then
            send_request refresh || exit 1
        fi
        show_status
        ;;
    handoff-upgrade)
        if daemon_running; then
            send_request handoff || exit 1
        fi
        send_request start now || exit 1
        print 'Supervisor upgraded with live headless handoff.'
        ;;
esac
