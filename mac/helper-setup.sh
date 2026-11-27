#!/bin/sh
# BatteryBar one-time setup. Run as root through the macOS admin prompt.
#   helper-setup.sh install <user> <path-to-awake.sh>
#   helper-setup.sh uninstall
# Installs a root-owned copy of awake.sh and a sudoers rule letting <user> run ONLY:
#   pmset -a lowpowermode 0|1   and   the root-owned stay-awake helper
# without a password. Nothing else is allowed.
set -e
HELPER=/usr/local/libexec/batterybar-awake
RULE=/etc/sudoers.d/batterybar

case "$1" in
    install)
        USER_NAME="$2"
        SRC="$3"
        case "$USER_NAME" in ''|*[!A-Za-z0-9._-]*) echo "bad user name" >&2; exit 2 ;; esac
        [ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 2; }
        /usr/bin/install -d -m 755 -o root -g wheel /usr/local/libexec
        /usr/bin/install -m 755 -o root -g wheel "$SRC" "$HELPER"
        TMP=$(/usr/bin/mktemp)
        printf '# Installed by BatteryBar: Low Power Mode and Stay Awake without a password.\n%s ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1, %s\n' \
            "$USER_NAME" "$HELPER" > "$TMP"
        /usr/sbin/visudo -cf "$TMP" >/dev/null
        /usr/bin/install -m 440 -o root -g wheel "$TMP" "$RULE"
        rm -f "$TMP"
        ;;
    uninstall)
        rm -f "$RULE" "$HELPER"
        ;;
    *)
        echo "usage: $0 install <user> <awake.sh> | uninstall" >&2
        exit 2
        ;;
esac
