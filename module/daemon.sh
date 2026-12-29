#!/system/bin/sh
# Android mksh. Single-owner supervisor for Nuwa Android Headless Server Mode v2.
MOD=${0%/*}
RUN=/dev/nuwa-headless
CONF=$MOD/config.conf
LOG=$MOD/headless.log
CLOCK=/proc/uptime
WPA_BIN=/vendor/bin/hw/wpa_supplicant
WPA_CLI=/vendor/bin/wpa_cli
WPA_SOCK=/data/vendor/wifi/wpa/sockets
WPA_CONF=/data/vendor/wifi/wpa/nuwa_headless.conf
WIFI_XML=/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml
RT_TABLES=/data/misc/net/rt_tables
IW_BIN=/system/bin/iw
PANEL_BIN=$MOD/panel-power
PANEL_DPMS=/sys/class/drm/card0-DSI-1/dpms
PANEL_BL_POWER=/sys/class/backlight/panel0-backlight/bl_power
# Never stop vendor.qti.hardware.display.composer-service (onrestart restarts surfaceflinger),
# netd (onrestart restarts zygote), sensors-hal-multihal, thermal, or KGSL/GPU services.
STOP_SVCS="surfaceflinger audioserver cameraserver media mediaextractor mediametrics media.swcodec wifidisplayhalservice vendor.sensor-notifier"

umask 077
mkdir -p "$RUN" || exit 1
# mksh sets FD_CLOEXEC on extra descriptors; pass the open descriptor as stdin for Toybox flock.
exec 9>>"$RUN/owner"
flock -n 0 <&9 || exit 1
for pipe in commands reply; do
    [ -p "$RUN/$pipe" ] || mkfifo "$RUN/$pipe" || exit 1
done
exec 7<>"$RUN/commands"

now_mono() {
    typeset up= rest
    read -r up rest < "$CLOCK" 2>/dev/null
    [ -n "$up" ] || return 1
    now=${up%%.*}
}

log() {
    print -r -- "[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || print -r -- "$now")] $*" >> "$LOG"
    typeset lines
    lines=$(wc -l < "$LOG" 2>/dev/null)
    if [ -n "$lines" ] && (( lines > 500 )); then
        tail -n 300 "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"
    fi
}

# Validate configuration safely without sourcing untrusted shell expressions.
load_conf() {
    enabled=1
    boot_delay=90
    poll=30
    gw_fail_reconnect=2
    gw_fail_fallback=5
    max_fallbacks=3
    require_ds=1
    container_subnet=172.28.0.0/16
    wakelock=nuwa_headless
    panel_off=1
    [ -f "$CONF" ] || return 0
    typeset key val
    while IFS='=' read -r key val; do
        case $key in ''|'#'*) continue ;; esac
        case $key in
            ENABLED)
                case $val in 0|1) enabled=$val ;; esac ;;
            BOOT_DELAY_SEC)
                case $val in ''|*[!0-9]*) ;; *) (( val <= 3600 )) && boot_delay=$val ;; esac ;;
            POLL_SEC)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 5 && val <= 300 )) && poll=$val ;; esac ;;
            GW_FAIL_RECONNECT)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 1 && val <= 20 )) && gw_fail_reconnect=$val ;; esac ;;
            GW_FAIL_FALLBACK)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 2 && val <= 60 )) && gw_fail_fallback=$val ;; esac ;;
            MAX_FALLBACKS_PER_HOUR)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 1 && val <= 20 )) && max_fallbacks=$val ;; esac ;;
            REQUIRE_DROIDSPACES)
                case $val in 0|1) require_ds=$val ;; esac ;;
            CONTAINER_SUBNET)
                case $val in [0-9]*.[0-9]*.[0-9]*.[0-9]*/[0-9]*) container_subnet=$val ;; esac ;;
            WAKELOCK_NAME)
                case $val in ''|*[!A-Za-z0-9_.-]*) ;; *) wakelock=$val ;; esac ;;
            PANEL_POWER_OFF)
                case $val in 0|1) panel_off=$val ;; esac ;;
        esac
    done < "$CONF"
    (( gw_fail_fallback <= gw_fail_reconnect )) && gw_fail_fallback=$((gw_fail_reconnect + 1))
}

ack() {
    [ -n "$token" ] || return 0
    print -r -- "$token $1" 6<>"$RUN/reply" >&6
    token=
}

# Only rewrite $RUN/status when state/fields change; update lightweight heartbeat every tick (0 forks).
publish() {
    now_mono || now=0
    print -r -- "$now" > "$RUN/heartbeat"
    typeset sig="$state|$reason|$wlan_cidr|$wlan_gw|$wlan_tbl_id|$ssid|$fail_count|$fallback_count|$wpa_pid|$ds_ok"
    if [ "$sig" != "$last_pub_sig" ]; then
        print -r -- "PID=$$
STATE=$state
REASON=$reason
UPDATED_MONO=$now
WLAN_CIDR=$wlan_cidr
WLAN_GW=$wlan_gw
WLAN_TABLE_ID=$wlan_tbl_id
WLAN_TABLE_NAME=$wlan_tbl_name
SSID=$ssid
WPA_PID=$wpa_pid
DS_OK=$ds_ok
FAIL_COUNT=$fail_count
FALLBACK_COUNT=$fallback_count" > "$RUN/status.tmp" && mv -f "$RUN/status.tmp" "$RUN/status"
        last_pub_sig=$sig
    fi
}

save_net_state() {
    print -r -- "ssid=$ssid
wlan_cidr=$wlan_cidr
wlan_ip=$wlan_ip
wlan_gw=$wlan_gw
wlan_net=$wlan_net
wlan_tbl_id=$wlan_tbl_id
wlan_tbl_name=$wlan_tbl_name" > "$RUN/net.state"
    chmod 600 "$RUN/net.state"
}

load_net_state() {
    [ -f "$RUN/net.state" ] || return 1
    typeset k v
    while IFS='=' read -r k v; do
        case $k in
            ssid) ssid=$v ;;
            wlan_cidr) wlan_cidr=$v ;;
            wlan_ip) wlan_ip=$v ;;
            wlan_gw) wlan_gw=$v ;;
            wlan_net) wlan_net=$v ;;
            wlan_tbl_id) wlan_tbl_id=$v ;;
            wlan_tbl_name) wlan_tbl_name=$v ;;
        esac
    done < "$RUN/net.state"
    return 0
}

# --- Pure-mksh zero-fork telemetry helpers ---

wakelock_held() {
    typeset wl=
    IFS= read -r wl < /sys/power/wake_lock 2>/dev/null
    case " $wl " in
        *" $wakelock "*) return 0 ;;
        *) return 1 ;;
    esac
}

iface_is_up() {
    typeset op=
    IFS= read -r op < "/sys/class/net/$1/operstate" 2>/dev/null
    [ "$op" = up ]
}

ip_forward_enabled() {
    typeset fwd=
    IFS= read -r fwd < /proc/sys/net/ipv4/ip_forward 2>/dev/null
    [ "$fwd" = 1 ]
}

panel_dpms_is_off() {
    typeset dpms=
    IFS= read -r dpms < "$PANEL_DPMS" 2>/dev/null || [ -n "$dpms" ] || return 1
    [ "$dpms" = Off ]
}

reset_panel_bl_power() {
    typeset blp=
    IFS= read -r blp < "$PANEL_BL_POWER" 2>/dev/null || [ -n "$blp" ] || return 0
    [ "$blp" = 0 ] && return 0
    print -r -- 0 > "$PANEL_BL_POWER" 2>/dev/null || true
}

# Best-effort hardware panel power-off via HWC2 IComposerClient::setPowerMode(0, OFF).
# Non-fatal: never abort headless mode or disturb Wi-Fi if panel control fails.
ensure_panel_off() {
    typeset tries=${1:-1} i=0 rc=1 dpms=
    [ "$panel_off" = 1 ] || return 0
    if panel_dpms_is_off; then
        panel_fail_count=0
        return 0
    fi
    if [ ! -x "$PANEL_BIN" ]; then
        if (( panel_fail_count == 0 )); then
            log "WARN: Panel power helper missing or not executable ($PANEL_BIN)"
        fi
        panel_fail_count=$((panel_fail_count + 1))
        return 1
    fi
    if [ "$(getprop init.svc.surfaceflinger)" != stopped ] || [ "$(getprop init.svc.zygote)" != stopped ]; then
        log "WARN: Deferring panel power-off while surfaceflinger/zygote is not stopped"
        return 1
    fi
    while (( i < tries )); do
        timeout 6 "$PANEL_BIN" off >/dev/null 2>&1 9>&- 7>&-
        rc=$?
        if [ "$rc" = 0 ] && panel_dpms_is_off; then
            panel_fail_count=0
            log "Display panel powered off (dpms=Off)"
            return 0
        fi
        i=$((i + 1))
        (( i < tries )) && sleep 1
    done
    IFS= read -r dpms < "$PANEL_DPMS" 2>/dev/null || true
    panel_fail_count=$((panel_fail_count + 1))
    log "WARN: Panel power-off failed (rc=$rc dpms=${dpms:-?} fail=$panel_fail_count)"
    return 1
}

proc_start_time() {
    typeset pid=$1 statline= after
    IFS= read -r statline < "/proc/$pid/stat" 2>/dev/null
    [ -n "$statline" ] || return 1
    after=${statline#*) }
    set -- $after
    # Field 22 of /proc/pid/stat is field 20 after "(comm) "
    [ -n "${20}" ] || return 1
    REPLY=${20}
}

# Verify owned standalone wpa_supplicant using PID + comm + starttime (0 forks, PID-reuse safe).
wpa_owned_alive() {
    case $wpa_pid in ''|0*|1|*[!0-9]*) return 1;; esac
    case $wpa_start in ''|*[!0-9]*) return 1;; esac
    typeset comm=
    IFS= read -r comm 2>/dev/null < "/proc/$wpa_pid/comm" || return 1
    [ "$comm" = wpa_supplicant ] || return 1
    proc_start_time "$wpa_pid" || return 1
    [ "$REPLY" = "$wpa_start" ]
}

save_wpa_owner() {
    if [ -n "$wpa_pid" ] && [ -n "$wpa_start" ]; then
        print -r -- "$wpa_pid $wpa_start" > "$RUN/wpa.owner"
    else
        rm -f "$RUN/wpa.owner"
    fi
}

# Only this module's exact standalone invocation is eligible for adoption or signals.
wpa_identity() {
    wpa_owned_alive || return 1
    typeset argv
    argv=$(tr '\000' '\n' < "/proc/$wpa_pid/cmdline") || return 1
    [ "$argv" = "$WPA_BIN
-B
-i
wlan0
-D
nl80211
-c
$WPA_CONF" ] && wpa_owned_alive
}

# Return 1 for absent, 2 for ambiguous or stale ownership. Never reclaim a reused PID.
find_owned_wpa_pid() {
    typeset path found= stamp= old= start=
    if [ -f "$RUN/wpa.owner" ]; then
        read -r old start < "$RUN/wpa.owner" || return 2
        case $old in ''|0*|1|*[!0-9]*) return 2;; esac
    fi
    wpa_pid= wpa_start=
    for path in /proc/[0-9]*/comm; do
        typeset name=
        IFS= read -r name 2>/dev/null < "$path" || continue
        [ "$name" = wpa_supplicant ] || continue
        wpa_pid=${path%/comm}
        wpa_pid=${wpa_pid##*/}
        proc_start_time "$wpa_pid" || return 2
        wpa_start=$REPLY
        if [ "$old" = "$wpa_pid" ]; then
            [ "$start" = "$wpa_start" ] && wpa_identity || return 2
        else
            wpa_identity || continue
        fi
        [ -z "$found" ] || return 2
        found=$wpa_pid stamp=$wpa_start
    done
    wpa_pid=$found wpa_start=$stamp
    [ -n "$wpa_pid" ] || return 1
    wpa_identity && save_wpa_owner || return 2
}

stop_owned_wpa() {
    if find_owned_wpa_pid; then
        wpa_identity && kill "$wpa_pid" || return 1
        typeset i=0
        while wpa_owned_alive && (( i < 5 )); do
            sleep 1
            i=$((i + 1))
        done
        if wpa_owned_alive; then
            wpa_identity && kill -9 "$wpa_pid" || return 1
            sleep 1
            wpa_owned_alive && return 1
        fi
        rm -f "$WPA_SOCK/wlan0" || return 1
    else
        [ "$?" = 1 ] || return 1
    fi
    wpa_pid= wpa_start=
    save_wpa_owner
}

# --- Dynamic routing table & rule matching (P0.1) ---

resolve_wlan_table() {
    wlan_tbl_name=wlan0
    wlan_tbl_id=
    typeset tid tname rest
    while read -r tid tname rest; do
        [ "$tname" = wlan0 ] || continue
        case $tid in ''|0*|*[!0-9]*|253|254|255) return 1;; esac
        [ -z "$wlan_tbl_id" ] || return 1
        wlan_tbl_id=$tid
    done < "$RT_TABLES" || return 1
    [ -n "$wlan_tbl_id" ]
}

# Only trust the current interface, its actual prefix, and an unambiguous gateway.
discover_wifi() {
    typeset rows
    resolve_wlan_table || return 1
    rows=$(ip -4 -o addr show dev wlan0) || return 1
    wlan_cidr=$(print -r -- "$rows" | awk '$3=="inet"{ip=$4; n++} END{if(n!=1) exit 1; print ip}') || return 1
    wlan_ip=${wlan_cidr%/*}
    wlan_net=$(awk -v ip="$wlan_ip" -v bits="${wlan_cidr#*/}" 'BEGIN {
        if (bits !~ /^[0-9]+$/ || bits<1 || bits>31 || split(ip,a,"[.]")!=4) exit 1
        for (i=1;i<=4;i++) {
            b=bits-8*(i-1); step=2^(b<0 ? 8 : (b>8 ? 0 : 8-b))
            a[i]=int(a[i]/step)*step
        }
        print a[1]"."a[2]"."a[3]"."a[4]"/"bits
    }') || return 1
    rows=$(ip -4 route show table "$wlan_tbl_id") || return 1
    wlan_gw=$(print -r -- "$rows" | awk '$1=="default" && $2=="via" && $4=="dev" && $5=="wlan0" {gw=$3; n++}
        END {if(n!=1) exit 1; print gw}') || return 1
}

# Classify all reads before any mutation. Never replace conflicting Android/VPN routes.
route_plan() {
    typeset addr rules uplink main fwd
    [ -n "$wlan_cidr" ] && [ -n "$wlan_gw" ] && [ -n "$wlan_net" ] && [ -n "$wlan_ip" ] || return 1
    addr=$(ip -4 -o addr show dev wlan0) || return 1
    rules=$(ip -4 rule show) || return 1
    uplink=$(ip -4 route show table "$wlan_tbl_id") || return 1
    main=$(ip -4 route show table main) || return 1
    # Android mksh may reach EOF after the first byte of this procfs sysctl.
    fwd=
    IFS= read -r fwd < /proc/sys/net/ipv4/ip_forward || [ -n "$fwd" ] || return 1
    case $fwd in 0|1) ;; *) return 1;; esac
    print -r -- "ADDR
$addr
RULE
$rules
UPLINK
$uplink
MAIN
$main" | awk -v net="$wlan_net" -v gw="$wlan_gw" -v cidr="$wlan_cidr" \
        -v ds="$container_subnet" -v id="$wlan_tbl_id" -v fwd="$fwd" '
        /^(ADDR|RULE|UPLINK|MAIN)$/ {section=$1; next}
        NF==0 {next}
        section=="ADDR" {
            if($3!="inet" || $4!=cidr || ++addresses>1) bad=1
            next
        }
        section=="RULE" {
            if($1=="6100:") {
                if(NF!=5 || $2!="from" || $3!=ds || $4!="lookup" || ($5!="wlan0" && $5!=id)) bad=1
                matches++
            } else if($2=="from" && $3==ds && ($1+0)<6100 &&
                !($1=="6095:" && NF==5 && $4=="lookup" && $5=="local_network")) bad=1
            next
        }
        $1==net {
            if($2!="dev" || $3!="wlan0" || ++link[section]>1) bad=1
        }
        $1=="default" {
            if($2=="via" && $4=="dev" && $5=="wlan0") {
                if($3!=gw || ++def[section]>1) bad=1
            } else if(section=="MAIN") foreign=1
            else bad=1
        }
        END {
            if(bad || matches>1) exit 1
            if(!addresses) print "address"
            if(!link["UPLINK"]) print "link"
            if(!def["UPLINK"]) print "gateway"
            if(!link["MAIN"]) print "main_link"
            if(!def["MAIN"] && !foreign) print "main_gateway"
            if(!matches) print "rule"
            if(!fwd) print "forward"
        }'
}

ensure_routes() {
    typeset plan action table
    resolve_wlan_table || return 1
    plan=$(route_plan) || return 1
    [ "$1" = --check ] && return 0
    [ -n "$plan" ] || return 0
    # An address add may also install a connected route. Re-plan before adding routes.
    if [ "${plan%%[[:space:]]*}" = address ]; then
        ip -4 addr add "$wlan_cidr" dev wlan0 || return 1
        plan=$(route_plan) || return 1
    fi
    for action in $plan; do
        table=$wlan_tbl_id
        case $action in main_*) table=main;; esac
        case $action in
            link|main_link) ip -4 route add "$wlan_net" dev wlan0 scope link src "$wlan_ip" table "$table" ;;
            gateway|main_gateway) ip -4 route add default via "$wlan_gw" dev wlan0 proto static table "$table" ;;
            rule) ip -4 rule add pref 6100 from "$container_subnet" lookup "$wlan_tbl_id" ;;
            forward) print -r -- 1 > /proc/sys/net/ipv4/ip_forward ;;
            *) return 1 ;;
        esac || return 1
    done
    plan=$(route_plan) && [ -z "$plan" ] || return 1
    log "Verified repaired routes and forwarding (table=$wlan_tbl_id)"
    return 0
}

ensure_wifi_low_latency() {
    [ -x "$IW_BIN" ] || return 0
    "$IW_BIN" dev wlan0 set power_save off >/dev/null 2>&1 || true
}

# --- Wi-Fi capture, standalone launch, and state transitions ---

# Parse a single paired profile. Keep the key out of command arguments, state and logs.
active_wifi_key() {
    NUWA_ACTIVE_SSID="$ssid" LC_ALL=C awk '
        function decode(s) {
            gsub(/&quot;/,"\"",s); gsub(/&apos;/,"\047",s)
            gsub(/&lt;/,"<",s); gsub(/&gt;/,">",s); gsub(/&amp;/,"\\&",s)
            return s
        }
        /^[[:space:]]*<Network>/ {inside=1; name=""; key=""; names=keys=0; next}
        inside && /<string name="(SSID|PreSharedKey)">/ {
            isname=($0 ~ /name="SSID"/)
            v=$0; sub(/^.*<string name="(SSID|PreSharedKey)">/,"",v); sub(/<\/string>.*/,"",v)
            v=decode(v)
            if (isname) {names++; name=v} else {keys++; key=v}
        }
        /^[[:space:]]*<\/Network>/ {
            if (inside && name=="\"" ENVIRON["NUWA_ACTIVE_SSID"] "\"") {
                count++; password=key; if(names!=1 || keys!=1) invalid=1
            }
            inside=0
        }
        END {
            if(count!=1 || invalid || inside || password ~ /[[:cntrl:]]/) exit 1
            if(password ~ /^[0-9a-fA-F]+$/ && length(password)==64) {print password; exit}
            if(password !~ /^".*"$/ || length(password)<10 || length(password)>65) exit 1
            if(index(substr(password,2,length(password)-2),"\"") && index(password,"#")) exit 1
            print password
        }' "$WIFI_XML"
}

capture_android_wifi() {
    typeset link psk hex tmp
    discover_wifi && ensure_routes --check || return 1
    link=$("$IW_BIN" dev wlan0 link) || return 1
    ssid=$(print -r -- "$link" | sed -n 's/^[[:space:]]*SSID: //p')
    [ -n "$ssid" ] || return 1
    hex=$(print -rn -- "$ssid" | od -An -v -tx1 | tr -d ' \n') || return 1
    [ -n "$hex" ] && [ "${#hex}" -le 64 ] || return 1
    psk=$(active_wifi_key) || { log "No unique supported profile for associated Wi-Fi"; return 1; }
    tmp=$(mktemp "$WPA_CONF.XXXXXX") || return 1
    if ! cat > "$tmp" <<EOF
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
    ssid=$hex
    psk=$psk
    key_mgmt=WPA-PSK SAE
    scan_ssid=1
}
EOF
    then
        rm -f "$tmp"
        return 1
    fi
    unset psk
    if ! (chown wifi:wifi "$tmp" && chmod 600 "$tmp" &&
          chcon u:object_r:wpa_data_file:s0 "$tmp" && mv -f "$tmp" "$WPA_CONF"); then
        rm -f "$tmp"
        return 1
    fi
    save_net_state
}

stop_android_wpa_service() {
    [ "$(getprop init.svc.wpa_supplicant)" = stopped ] && return 0
    setprop ctl.stop wpa_supplicant || return 1
    typeset i=0
    while (( i < 6 )); do
        [ "$(getprop init.svc.wpa_supplicant)" = stopped ] && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

start_standalone_wpa() {
    stop_owned_wpa || return 1
    stop_android_wpa_service || return 1
    ip link set wlan0 up 2>/dev/null || return 1
    "$WPA_BIN" -B -i wlan0 -D nl80211 -c "$WPA_CONF" 9>&- 7>&- || return 1
    sleep 1
    find_owned_wpa_pid || { log "Cannot verify standalone wpa_supplicant"; return 1; }
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 enable_network 0 >/dev/null 2>&1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 select_network 0 >/dev/null 2>&1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 reassociate >/dev/null 2>&1

    typeset i=0
    while (( i < 25 )); do
        if iface_is_up wlan0; then
            break
        fi
        sleep 1
        i=$((i + 1))
    done
    ensure_wifi_low_latency
    ensure_routes || return 1
    sleep 2
    /system/bin/ping -c 2 -W 2 "$wlan_gw" >/dev/null 2>&1
}

android_services_ready() {
    typeset svc
    for svc in zygote $STOP_SVCS; do
        [ "$(getprop "init.svc.$svc")" = running ] || return 1
    done
}

restore_failed() {
    state=RESTORE_FAILED reason=$1
    log "Android restore incomplete: $reason"
    publish
    exit 1
}

restore_android() {
    typeset why=$1 s i=0
    state=RESTORING reason=$why
    publish
    log "Restoring full Android services (reason=$why)..."
    if ! wakelock_held; then
        print -r -- "$wakelock" > /sys/power/wake_lock && wakelock_held || restore_failed wake_lock
    fi
    stop_owned_wpa || restore_failed wpa_ownership
    reset_panel_bl_power
    for s in $STOP_SVCS zygote; do
        [ "$(getprop "init.svc.$s")" = running ] || setprop ctl.start "$s" || restore_failed "start_$s"
    done
    until android_services_ready; do
        (( i++ < 30 )) || restore_failed services_timeout
        sleep 1
    done
    rm -f "$WPA_CONF" || restore_failed wifi_cleanup
    print -r -- "$wakelock" > /sys/power/wake_unlock || restore_failed wake_unlock
    if wakelock_held; then
        sleep 1
        wakelock_held && restore_failed wake_unlock
    fi
    state=ANDROID reason=$why fail_count=0
    publish
}

enter_headless() {
    state=PREFLIGHT reason=checking
    publish

    if [ "$require_ds" = 1 ]; then
        if ! iface_is_up ds-br0; then
            ds_ok=0
            log "Abort PREFLIGHT: Droidspaces bridge ds-br0 is not UP"
            state=ANDROID reason=droidspaces_not_ready
            publish
            return 1
        fi
        ds_ok=1
    fi

    if ! capture_android_wifi; then
        log "Abort PREFLIGHT: Wi-Fi capture failed"
        state=ANDROID reason=wifi_precheck_failed
        publish
        return 1
    fi
    if ! /system/bin/ping -c 1 -W 3 "$wlan_gw" >/dev/null 2>&1; then
        log "Abort PREFLIGHT: gateway $wlan_gw unreachable"
        state=ANDROID reason=gw_unreachable_precheck
        publish
        return 1
    fi

    print -r -- "$wakelock" > /sys/power/wake_lock 2>/dev/null
    if ! wakelock_held; then
        log "Abort PREFLIGHT: failed to acquire kernel wake_lock ($wakelock)"
        state=ANDROID reason=wakelock_failed
        publish
        return 1
    fi

    state=ENTERING reason=stopping_android
    publish
    log "Entering headless mode (SSID=$ssid IP=$wlan_cidr GW=$wlan_gw table=$wlan_tbl_id/$wlan_tbl_name)..."

    setprop ctl.stop zygote || { restore_android zygote_stop_failed; return 1; }
    sleep 2
    stop_android_wpa_service || { restore_android wpa_stop_failed; return 1; }
    typeset s
    for s in $STOP_SVCS; do
        setprop ctl.stop "$s" || { restore_android "stop_failed_$s"; return 1; }
    done
    sleep 2

    if start_standalone_wpa; then
        panel_fail_count=0
        ensure_panel_off 3 || true
        state=HEADLESS reason=stable fail_count=0
        log "HEADLESS ACTIVE: Wi-Fi connected ($wlan_cidr -> $wlan_gw, wpa_pid=$wpa_pid)"
        publish
        return 0
    else
        log "ERROR: Standalone Wi-Fi failed during ENTERING; rolling back to Android immediately."
        restore_android entry_wifi_failed
        return 1
    fi
}

adopt_existing_headless() {
    if ! load_net_state; then
        discover_wifi || restore_failed adoption_network
        ssid=$(timeout 3 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 status 2>/dev/null | sed -n 's/^ssid=//p' | head -n 1)
        save_net_state || restore_failed adoption_state
    fi
    # Ensure newly added P1 services (e.g. vendor.sensor-notifier) are also stopped on adoption
    typeset s
    for s in $STOP_SVCS; do
        [ "$(getprop "init.svc.$s")" = running ] && setprop ctl.stop "$s"
    done
    if ! wakelock_held; then
        print -r -- "$wakelock" > /sys/power/wake_lock 2>/dev/null
    fi
    panel_fail_count=0
    ensure_panel_off 3 || true
    iface_is_up ds-br0 && ds_ok=1 || ds_ok=0
    if ! ensure_routes; then
        state=DEGRADED reason=route_check_failed
        log "Adoption: cannot verify Droidspaces routes; retaining live Wi-Fi"
        publish
        return 1
    fi
    state=HEADLESS reason=adopted fail_count=0
    log "Adopted existing headless session (SSID=$ssid IP=$wlan_cidr GW=$wlan_gw table=$wlan_tbl_id/$wlan_tbl_name wpa_pid=$wpa_pid)"
    publish
}

check_and_recover_layers() {
    # Layer 1: Kernel wakelock (0 forks)
    if ! wakelock_held; then
        print -r -- "$wakelock" > /sys/power/wake_lock 2>/dev/null
        log "Re-acquired wake_lock $wakelock"
    fi

    # Layer 1b: Physical display panel power-off (0 forks when dpms=Off)
    if [ "$panel_off" = 1 ]; then
        if panel_dpms_is_off; then
            panel_fail_count=0
        elif (( panel_fail_count < 3 )); then
            ensure_panel_off 1 || true
        fi
    fi

    # Layer 2: Droidspaces bridge & IP forwarding (0 forks when healthy)
    if iface_is_up ds-br0; then
        ds_ok=1
    else
        ds_ok=0
        log "WARN: Droidspaces bridge ds-br0 is not UP (container stopped?)"
    fi
    if ! ip_forward_enabled; then
        if print -r -- 1 > /proc/sys/net/ipv4/ip_forward && ip_forward_enabled; then
            log "Repaired /proc/sys/net/ipv4/ip_forward=1"
        else
            ds_ok=0
            log "Cannot restore IPv4 forwarding"
        fi
    fi

    # Layer 3: Owned standalone wpa_supplicant & wlan0 operstate (0 forks when healthy)
    if ! wpa_owned_alive; then
        state=RECOVERING reason=wpa_died
        publish
        log "WARN: Owned wpa_supplicant exited; restarting locally..."
        if start_standalone_wpa; then
            state=HEADLESS reason=wpa_restarted fail_count=0
            log "Recovered standalone wpa_supplicant locally (pid=$wpa_pid)"
            publish
            return 0
        fi
    fi

    # Layer 4: Gateway reachability (single fork: ping)
    if /system/bin/ping -c 1 -W 3 "$wlan_gw" >/dev/null 2>&1; then
        if (( fail_count > 0 )); then
            log "Gateway $wlan_gw recovered after $fail_count failed check(s)"
        fi
        fail_count=0
        if [ "$reason" = route_check_failed ] && ! ensure_routes; then
            state=DEGRADED
            publish
            return 1
        fi
        state=HEADLESS
        if [ "$ds_ok" = 1 ]; then
            reason=stable
        else
            reason=stable_ds_down
        fi
        publish
        return 0
    fi

    # Gateway failed: diagnose and repair locally first before touching Android
    fail_count=$((fail_count + 1))
    state=DEGRADED reason="gw_fail_$fail_count"
    log "WARN: Gateway $wlan_gw unreachable (fail $fail_count/$gw_fail_fallback)"
    publish

    if (( fail_count >= gw_fail_reconnect && fail_count < gw_fail_fallback )); then
        state=RECOVERING reason="local_wifi_reconnect_$fail_count"
        publish
        log "Local recovery: verifying routes and triggering Wi-Fi reconnect..."
        if ! ensure_routes; then
            state=DEGRADED reason=route_check_failed
            log "Local recovery: route verification failed"
            publish
        fi
        if wpa_owned_alive; then
            timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 reconnect >/dev/null 2>&1
            ensure_wifi_low_latency
        else
            start_standalone_wpa || true
        fi
        return 0
    fi

    if (( fail_count >= gw_fail_fallback )); then
        now_mono || now=0
        if (( now - fallback_window_start > 3600 )); then
            fallback_count=0
            fallback_window_start=$now
        fi
        fallback_count=$((fallback_count + 1))
        log "FALLBACK #$fallback_count: Gateway unreachable for $fail_count checks; restoring Android for Wi-Fi/DHCP recovery."
        restore_android watchdog_wifi_fallback

        # Wait up to 90s for Android to reconnect Wi-Fi (interruptible via FIFO)
        typeset waited=0 recovered=0 gw_now
        while (( waited < 90 )); do
            if read -r -t 5 token action <&7; then
                handle_command "$action"
            fi
            waited=$((waited + 5))
            discover_wifi || continue
            gw_now=$wlan_gw
            if [ -n "$gw_now" ] && /system/bin/ping -c 1 -W 2 "$gw_now" >/dev/null 2>&1; then
                recovered=1
                break
            fi
        done

        if [ "$recovered" = 0 ]; then
            log "Gateway still unreachable after 90s in Android mode (router down?); staying safely in Android mode."
            state=ANDROID reason=router_unreachable
            publish
            exit 0
        fi

        if (( fallback_count >= max_fallbacks )); then
            log "Circuit breaker: $fallback_count fallbacks in 1h (>= $max_fallbacks); staying safely in Android mode."
            state=ANDROID reason=circuit_breaker
            publish
            exit 0
        fi

        log "Android Wi-Fi recovered; waiting 20s before re-entering headless mode..."
        if read -r -t 20 token action <&7; then
            handle_command "$action"
        fi
        if ! enter_headless; then
            log "Re-entry to headless failed; staying safely in Android mode."
            exit 0
        fi
    fi
}

handle_command() {
    typeset act=$1
    case $act in
        off)
            ack ok
            restore_android manual_off
            log "Daemon exiting after manual off."
            exit 0
            ;;
        disable)
            ack ok
            restore_android manual_disable
            log "Daemon exiting after disable."
            exit 0
            ;;
        stop)
            ack ok
            restore_android daemon_stop
            log "Daemon stopped."
            exit 0
            ;;
        handoff)
            # Exit without restoring Android so a new daemon version can adopt the live headless session.
            log "Daemon handoff requested; preserving live headless session."
            ack ok
            exit 0
            ;;
        on)
            ack ok
            if [ "$state" != HEADLESS ]; then
                enter_headless || exit 1
            fi
            ;;
        refresh)
            last_pub_sig=
            panel_fail_count=0
            ack ok
            ;;
        *)
            ack unknown_command
            ;;
    esac
}

# --- Main supervisor entrypoint ---

token=$1
mode_arg=${2:-now}
load_conf
now_mono || now=0
ssid= wlan_cidr= wlan_ip= wlan_gw= wlan_net= wlan_tbl_id= wlan_tbl_name=wlan0
wpa_pid= wpa_start=
ds_ok=1
fail_count=0
panel_fail_count=0
fallback_count=0
fallback_window_start=$now
state=ANDROID
[ "$mode_arg" = restore ] && state=RESTORING
reason=starting
last_pub_sig=

trap 'log "Daemon received signal; exiting without tearing down Wi-Fi"; exit 0' INT TERM

log "Supervisor v2 started pid=$$ mode=$mode_arg enabled=$enabled"
publish
# Acknowledge ctl.sh BEFORE boot grace or Wi-Fi handoff so SSH/CLI returns cleanly.
ack ok

if [ "$mode_arg" = restore ]; then
    restore_android emergency_restore
    exit 0
fi

if [ "$mode_arg" = boot ]; then
    if [ "$enabled" != 1 ]; then
        log "ENABLED=0 at boot; staying in Android mode and exiting."
        state=ANDROID reason=disabled_at_boot
        publish
        exit 0
    fi
    state=ANDROID reason="boot_grace_${boot_delay}s"
    log "Boot grace period: waiting ${boot_delay}s (interruptible via ctl.sh)..."
    publish
    if read -r -t "$boot_delay" token action <&7; then
        handle_command "$action"
    fi
    load_conf
    if [ "$enabled" != 1 ] || [ -e "$MOD/disable" ] || [ -e "$MOD/remove" ]; then
        log "Disabled during boot grace; staying in Android mode."
        state=ANDROID reason=disabled
        publish
        exit 0
    fi
fi

case $(getprop init.svc.zygote) in
    stopped)
        find_owned_wpa_pid || restore_failed adoption_ownership
        adopt_existing_headless ;;
    running) enter_headless || exit 1 ;;
    *) log "Cannot verify zygote state; refusing transition"; exit 1 ;;
esac

# Event-driven watchdog loop (0 sleep child, 1 fork/tick when healthy)
while true; do
    if read -r -t "$poll" token action <&7; then
        handle_command "$action"
    fi
    load_conf
    if [ "$enabled" != 1 ] || [ -e "$MOD/disable" ] || [ -e "$MOD/remove" ]; then
        log "Disabled via config/module flag; restoring Android and exiting."
        restore_android disabled
        exit 0
    fi
    check_and_recover_layers
done
