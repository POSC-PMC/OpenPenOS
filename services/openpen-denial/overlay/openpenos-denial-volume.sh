#!/bin/sh
# SPDX-License-Identifier: MIT
# OpenPenOS shared ALSA & sys_config speaker volume adapter for Denial desktop
set -eu

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

STATE_FILE="${XDG_STATE_HOME:-/mnt/userdisk/denial/.local/state}/denial/last-speaker-volume"

is_p5() {
    tr -d '\0' </proc/device-tree/compatible 2>/dev/null | grep -q "youdao,p5"
}

read_level() {
    val="$(load_sys_cfg spk_volume 2>/dev/null || true)"
    case "${val}" in
        ''|*[!0-9]*)
            if is_p5; then
                raw="$(amixer -c 1 cget name='Master Playback Volume' 2>/dev/null | sed -n 's/.*: values=\([0-9]*\).*/\1/p' | head -n 1)"
            else
                raw="$(amixer -c 0 sget 'DAC' 2>/dev/null | sed -n 's/.*Playback \([0-9]*\) .*/\1/p' | head -n 1)"
            fi
            case "${raw:-}" in
                ''|*[!0-9]*) val=60 ;;
                *)
                    if [ "${raw}" -le 120 ]; then
                        val=0
                    else
                        val=$(( (raw - 120) * 100 / 135 ))
                        [ "${val}" -gt 100 ] && val=100
                    fi
                    ;;
            esac
            ;;
    esac
    [ "${val}" -le 100 ] || val=100
    printf '%s\n' "${val}"
}

write_level() {
    val="${1:-}"
    case "${val}" in ''|*[!0-9]*) exit 64 ;; esac
    [ "${val}" -le 100 ] || exit 64

    if [ "${val}" -eq 0 ]; then
        raw=0
    else
        raw=$(( 120 + (val * 135 + 50) / 100 ))
        [ "${raw}" -gt 255 ] && raw=255
    fi

    if is_p5; then
        amixer -c 1 cset name='Master Playback Volume' "${raw},${raw}" >/dev/null 2>&1 || true
    else
        amixer -c 0 sset 'DAC' "${raw}" >/dev/null 2>&1 || true
    fi

    save_sys_cfg spk_volume "${val}" 2>/dev/null || true

    if [ "${val}" -gt 0 ]; then
        mkdir -p "${STATE_FILE%/*}"
        printf '%s\n' "${val}" > "${STATE_FILE}.next"
        mv -f "${STATE_FILE}.next" "${STATE_FILE}"
    fi
    printf '%s\n' "${val}"
}

case "${1:-}" in
    get)
        read_level
        ;;
    set)
        [ "$#" -eq 2 ] || exit 64
        write_level "$2"
        ;;
    toggle)
        cur="$(read_level)"
        if [ "${cur}" -gt 0 ]; then
            mkdir -p "${STATE_FILE%/*}"
            printf '%s\n' "${cur}" > "${STATE_FILE}.next"
            mv -f "${STATE_FILE}.next" "${STATE_FILE}"
            write_level 0
        else
            restore=60
            [ -r "${STATE_FILE}" ] && read -r restore < "${STATE_FILE}" || true
            case "${restore}" in ''|0|*[!0-9]*) restore=60 ;; esac
            write_level "${restore}"
        fi
        ;;
    *)
        exit 64
        ;;
esac
