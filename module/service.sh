#!/system/bin/sh
MOD=${0%/*}
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done
[ ! -e "$MOD/disable" ] && [ ! -e "$MOD/remove" ] || exit 0
exec "$MOD/ctl.sh" boot-start
