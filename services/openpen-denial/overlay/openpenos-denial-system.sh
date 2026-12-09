#!/bin/sh
# SPDX-License-Identifier: MIT
# OpenPenOS system power helper for Denial desktop Power Menu
set -eu

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

case "${1:-}" in
    status)
        printf '{"Reboot":"yes","PowerOff":"yes","Suspend":"na","Hibernate":"na"}\n'
        ;;
    Reboot|PowerOff)
        mkdir /run/denial-system-power.lock 2>/dev/null || exit 75
        if [ "$1" = "PowerOff" ]; then
            : > /run/denial-poweroff
        fi
        export DENIAL_PEN_REQUESTED_ACTION="$1"
        nohup /bin/sh -c '
            sleep 0.6
            sync
            case "$DENIAL_PEN_REQUESTED_ACTION" in
                Reboot)
                    systemctl reboot
                    ;;
                PowerOff)
                    for bl in /sys/class/backlight/*/brightness; do
                        [ -w "$bl" ] && echo 0 > "$bl" 2>/dev/null || true
                    done
                    systemctl poweroff
                    ;;
            esac
            rmdir /run/denial-system-power.lock 2>/dev/null || true
        ' </dev/null >/tmp/denial-system-power.log 2>&1 &
        ;;
    *)
        echo "Unsupported system action" >&2
        exit 64
        ;;
esac
