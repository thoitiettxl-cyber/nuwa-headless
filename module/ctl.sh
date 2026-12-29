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
PANEL_BIN=$MOD/panel-power
PANEL_DPMS=/sys/class/drm/card0-DSI-1/dpms
PANEL_BL_POWER=/sys/class/backlight/panel0-backlight/bl_power

load_conf() {
    enabled=1
    boot_delay=90
    poll=30
    require_ds=1
    container_subnet=172.28.0.0/16
    wakelock=nuwa_headless
    panel_off=1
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
            PANEL_POWER_OFF) case $val in 0|1) panel_off=$val ;; esac ;;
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

# Even with a dead supervisor, run the same restore under the daemon's owner lock.
request_restore() {
    if daemon_running; then
        send_request "$1" || return 1
    elif [ "$(getprop init.svc.zygote)" != running ] || [ -f "$RUN/wpa.owner" ] ||
         grep -qx STATE=RESTORE_FAILED "$RUN/status" 2>/dev/null; then
        send_request start restore || return 1
    else
        print 'Already in full Android mode.'
        return 0
    fi
    print 'Android recovery requested; check status for completion.'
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
    print -r -- "config: ENABLED=$enabled BOOT_DELAY_SEC=$boot_delay POLL_SEC=$poll REQUIRE_DROIDSPACES=$require_ds SUBNET=$container_subnet PANEL_POWER_OFF=$panel_off"
    print -r -- "services: zygote=$(getprop init.svc.zygote) surfaceflinger=$(getprop init.svc.surfaceflinger) sensor_notifier=$(getprop init.svc.vendor.sensor-notifier) netd=$(getprop init.svc.netd) adbd=$(getprop init.svc.adbd) mi_thermald=$(getprop init.svc.mi_thermald)"

    typeset dpms= blp= rdir rname= vci= vddio= vddd=
    IFS= read -r dpms < "$PANEL_DPMS" 2>/dev/null || true
    IFS= read -r blp < "$PANEL_BL_POWER" 2>/dev/null || true
    for rdir in /sys/class/regulator/regulator.*; do
        rname=
        IFS= read -r rname < "$rdir/name" 2>/dev/null || [ -n "$rname" ] || continue
        case $rname in
            display_panel_vci) IFS= read -r vci < "$rdir/state" 2>/dev/null || true ;;
            display_panel_vddio) IFS= read -r vddio < "$rdir/state" 2>/dev/null || true ;;
            display_panel_vddd) IFS= read -r vddd < "$rdir/state" 2>/dev/null || true ;;
        esac
    done
    print -r -- "panel: dpms=${dpms:-?} bl_power=${blp:-?} vci=${vci:-?} vddio=${vddio:-?} vddd=${vddd:-?}"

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
    typeset rules
    if rules=$(ip -4 rule show) && print -r -- "$rules" |
        awk -v ds="$container_subnet" -v id="$st_tid" '$1=="6100:" {
            count++; if(NF==5 && $2=="from" && $3==ds && $4=="lookup" && ($5=="wlan0" || $5==id)) ok++
        } END {exit !(count==1 && ok==1)}'; then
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
    boot-start|on|off|enable|disable|refresh|handoff-upgrade|panel-off|panel-on)
        ;;
    *)
        print -u2 'Usage: nuwa-headless {status|on|off|enable|disable|refresh|handoff-upgrade|panel-off|panel-on}'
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
        request_restore off || exit 1
        ;;
    enable)
        set_enabled 1 || exit 1
        print 'Boot auto-headless ENABLED=1'
        ;;
    disable)
        set_enabled 0 || exit 1
        request_restore disable || exit 1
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
    panel-off|panel-on)
        if [ "$(getprop init.svc.surfaceflinger)" != stopped ] || [ "$(getprop init.svc.zygote)" != stopped ]; then
            print -u2 "Refusing $cmd while Android display stack is running."
            exit 1
        fi
        [ -x "$PANEL_BIN" ] || { print -u2 "Missing panel helper: $PANEL_BIN"; exit 1; }
        if [ "$cmd" = panel-off ]; then
            timeout 6 "$PANEL_BIN" off 8>&- 6>&- || exit 1
            dpms=
            IFS= read -r dpms < "$PANEL_DPMS" 2>/dev/null || true
            [ "$dpms" = Off ] || { print -u2 "Panel power-off unverified (dpms=${dpms:-?})"; exit 1; }
            print 'Display panel powered off (dpms=Off).'
        else
            blp=
            IFS= read -r blp < "$PANEL_BL_POWER" 2>/dev/null || true
            if [ -n "$blp" ] && [ "$blp" != 0 ]; then
                print -r -- 0 > "$PANEL_BL_POWER" 2>/dev/null || true
            fi
            timeout 6 "$PANEL_BIN" on 8>&- 6>&- || exit 1
            dpms=
            IFS= read -r dpms < "$PANEL_DPMS" 2>/dev/null || true
            print -r -- "Display panel powered on (dpms=${dpms:-?})."
            load_conf
            if daemon_running && [ "$panel_off" = 1 ]; then
                print -u2 'Note: PANEL_POWER_OFF=1; supervisor watchdog will power panel off again unless disabled in config.conf.'
            fi
        fi
        ;;
esac
