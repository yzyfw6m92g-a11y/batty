#!/bin/sh
# BatteryBar one-time setup. Run as root through the macOS admin prompt.
#   helper-setup.sh install <user> <path-to-awake.sh> [path-to-batron-fan]
#   helper-setup.sh uninstall
# Installs root-owned copies of awake.sh and the fan helper, and a sudoers rule letting <user> run ONLY:
#   pmset -a lowpowermode 0|1,   the root-owned stay-awake helper   and   the root-owned fan helper
# without a password. Nothing else is allowed. (The copies are root-owned so that nobody can swap
# what the rule runs.)
set -e
HELPER=/usr/local/libexec/batterybar-awake
RULE=/etc/sudoers.d/batterybar
FAN=/usr/local/libexec/batron-fan

case "$1" in
    install)
        USER_NAME="$2"
        SRC="$3"
        case "$USER_NAME" in ''|*[!A-Za-z0-9._-]*) echo "bad user name" >&2; exit 2 ;; esac
        [ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 2; }
        /usr/bin/install -d -m 755 -o root -g wheel /usr/local/libexec
        /usr/bin/install -m 755 -o root -g wheel "$SRC" "$HELPER"
        FAN_SRC="${4:-}"
        ALLOWED="/usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1, $HELPER"
        if [ -n "$FAN_SRC" ] && [ -f "$FAN_SRC" ]; then
            # A running keeper holds the old copy: give the fans back before replacing it.
            [ -x "$FAN" ] && "$FAN" auto >/dev/null 2>&1 || true
            /usr/bin/install -m 755 -o root -g wheel "$FAN_SRC" "$FAN"
        fi
        [ -x "$FAN" ] && ALLOWED="$ALLOWED, $FAN"
        TMP=$(/usr/bin/mktemp)
        printf '# Installed by Batron: Low Power Mode, Stay Awake and fan speeds without a password.\n%s ALL=(root) NOPASSWD: %s\n' \
            "$USER_NAME" "$ALLOWED" > "$TMP"
        /usr/sbin/visudo -cf "$TMP" >/dev/null
        /usr/bin/install -m 440 -o root -g wheel "$TMP" "$RULE"
        rm -f "$TMP"
        ;;
    uninstall)
        [ -x "$FAN" ] && "$FAN" auto >/dev/null 2>&1 || true
        rm -f "$RULE" "$HELPER" "$FAN"
        ;;
    *)
        echo "usage: $0 install <user> <awake.sh> | uninstall" >&2
        exit 2
        ;;
esac
