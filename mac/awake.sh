#!/bin/sh
# BatteryBar "Stay Awake". Run as root (through the macOS admin prompt).
#   awake.sh start <seconds>   keep the Mac awake (lid closed too) for N seconds
#   awake.sh start battery     ...until the battery reaches 3%, then allow sleep again
#   awake.sh stop              allow sleep again now
# The timer runs as its own root process, so sleep is restored on time even if
# BatteryBar quits — no second password prompt.

PMSET="${PMSET:-/usr/bin/pmset}"
PIDFILE="${PIDFILE:-/var/run/batterybar-awake.pid}"

stop_timer() {
    if [ -f "$PIDFILE" ]; then
        kill "$(cat "$PIDFILE")" 2>/dev/null
        rm -f "$PIDFILE"
    fi
}

case "$1" in
    stop)
        stop_timer
        "$PMSET" -a disablesleep 0
        ;;
    start)
        case "$2" in
            battery) ;;
            ''|*[!0-9]*) echo "start needs seconds or 'battery'" >&2; exit 2 ;;
        esac
        stop_timer
        "$PMSET" -a disablesleep 1 || exit 1
        MODE="$2" PMSET="$PMSET" PIDFILE="$PIDFILE" nohup /bin/sh -c '
            echo $$ > "$PIDFILE"
            if [ "$MODE" = battery ]; then
                while :; do
                    p=$("$PMSET" -g batt | /usr/bin/grep -Eo "[0-9]+%" | /usr/bin/head -1 | /usr/bin/tr -d %)
                    [ -n "$p" ] && [ "$p" -le 3 ] && break
                    sleep 60
                done
            else
                sleep "$MODE"
            fi
            "$PMSET" -a disablesleep 0
            rm -f "$PIDFILE"
        ' >/dev/null 2>&1 &
        ;;
    *)
        echo "usage: $0 start <seconds|battery> | stop" >&2
        exit 2
        ;;
esac
