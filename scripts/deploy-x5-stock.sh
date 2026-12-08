#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Non-destructive ADB deployment & control helper for OpenFalcon on Youdao X5 stock OS.
# Stages all binaries under /userdisk/openfalcon (leaving read-only / untouched)
# and provides reversible start / restore switching.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${X5_BUILD_DIR:-${REPO_ROOT}/openfalcon/build/x5-stock}"
PROFILE_JSON="${REPO_ROOT}/openfalcon/profiles/youdao-x5-stock.json"

ADB_BIN="${ADB_BIN:-adb}"
ADB_SERIAL="${ADB_SERIAL:-}"
ACTION="${1:-deploy}"

adb_cmd() {
    if [[ -n "${ADB_SERIAL}" ]]; then
        "${ADB_BIN}" -s "${ADB_SERIAL}" "$@"
    else
        "${ADB_BIN}" "$@"
    fi
}

run_shell() {
    adb_cmd shell "$@"
}

stage_and_upload() {
    for req in libfalcon.so libJQuickBase.so libjsapi_proxy.so libquickjs.so miniapp_cli vue.runtime.common.prod.js; do
        if [[ ! -f "${BUILD_DIR}/${req}" ]]; then
            echo "[!] Missing ${BUILD_DIR}/${req}. Run 'make -C openfalcon x5-stock' first." >&2
            exit 1
        fi
    done
    if [[ ! -f "${PROFILE_JSON}" ]]; then
        echo "[!] Missing device profile: ${PROFILE_JSON}" >&2
        exit 1
    fi

    local tmp_stage tmp_tar
    tmp_stage="$(mktemp -d)"
    tmp_tar="$(mktemp /tmp/openfalcon-x5-XXXXXX.tar.gz)"
    trap "rm -rf '${tmp_stage}' '${tmp_tar}'" RETURN

    mkdir -p "${tmp_stage}/lib" "${tmp_stage}/bin"
    cp -f "${BUILD_DIR}/libfalcon.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/libJQuickBase.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/libjsapi_proxy.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/libquickjs.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/vue.runtime.common.prod.js" "${tmp_stage}/vue.runtime.common.prod.js"
    cp -f "${BUILD_DIR}/vue.runtime.common.prod.js" "${tmp_stage}/lib/vue.runtime.common.prod.js"
    cp -f "${BUILD_DIR}/miniapp_cli" "${tmp_stage}/bin/"
    cp -f "${PROFILE_JSON}" "${tmp_stage}/device_profile.json"

    cat > "${tmp_stage}/bin/openfalcon-ctl" <<'EOF'
#!/bin/sh
set -e
OF_ROOT="/userdisk/openfalcon"
OF_SOCK="/tmp/openfalcon-dbg.socket"
OF_LOG="${OF_ROOT}/openfalcon.log"
OF_CRASH="${OF_ROOT}/last_crash.log"

find_pids() {
    pat="$1"
    ps -ef 2>/dev/null | awk -v p="$pat" '
        $0 ~ p && !/awk/ {
            if ($1 ~ /^[0-9]+$/) { print $1 }
            else if ($2 ~ /^[0-9]+$/) { print $2 }
        }'
}

stop_stock_dictpen() {
    for pid in $(find_pids 'guardian_run /usr/bin/runDictPen'); do
        kill -9 "$pid" 2>/dev/null || true
    done
    for pid in $(find_pids '/usr/bin/runDictPen'); do
        kill -9 "$pid" 2>/dev/null || true
    done
    killall -9 miniapp 2>/dev/null || true
    rm -f "${OF_SOCK}" /var/run/miniapp-dbg.socket.real
}

case "${1:-status}" in
    start)
        stop_stock_dictpen
        sleep 0.3
        EXTRA_SOCK=""
        if ps -ef 2>/dev/null | grep -q '[p]m-guard'; then
            rm -f /var/run/miniapp-dbg.socket.real
            EXTRA_SOCK="/var/run/miniapp-dbg.socket.real"
        fi
        cd /oem/YoudaoDictPen/output
        LC_ALL="zh_CN.utf8" \
        LD_LIBRARY_PATH="${OF_ROOT}/lib:/oem/YoudaoDictPen/output/libs:/etc/miniapp/jsapis" \
        OPENFALCON_PROFILE="${OF_ROOT}/device_profile.json" \
        OPENFALCON_SOCKET="${OF_SOCK}" \
        OPENFALCON_EXTRA_SOCKET="${EXTRA_SOCK}" \
            nohup /usr/bin/miniapp > "${OF_LOG}" 2>&1 < /dev/null &
        echo "OpenFalcon started (PID=$!, log=${OF_LOG}, socket=${OF_SOCK})"
        ;;
    stop)
        killall -9 miniapp 2>/dev/null || true
        rm -f "${OF_SOCK}" /var/run/miniapp-dbg.socket.real
        echo "OpenFalcon stopped."
        ;;
    restore)
        stop_stock_dictpen
        sleep 0.3
        cd /oem/YoudaoDictPen/output
        nohup /usr/bin/guardian_run /usr/bin/runDictPen > /dev/null 2>&1 < /dev/null &
        echo "Restored stock Youdao miniapp supervisor (runDictPen)."
        ;;
    status)
        ps -ef 2>/dev/null | grep -E 'miniapp|runDictPen' | grep -v grep || true
        if [ -s "${OF_CRASH}" ]; then
            echo "[!] Last crash log present at ${OF_CRASH}:"
            head -n 20 "${OF_CRASH}" || true
        fi
        if [ -S "${OF_SOCK}" ]; then
            "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" ps || true
            "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" memoryUsage || true
        fi
        ;;
    doctor)
        exec "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" doctor
        ;;
    logs)
        shift
        if [ "${1:-}" = "--file" ]; then
            exec tail -n "${2:-120}" "${OF_LOG}"
        elif [ "${1:-}" = "--crash" ]; then
            if [ -f "${OF_CRASH}" ]; then
                exec cat "${OF_CRASH}"
            fi
            exec cat /tmp/openfalcon_last_crash.log
        fi
        exec "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" logs "$@"
        ;;
    cli)
        shift
        exec "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" "$@"
        ;;
    *)
        echo "Usage: $0 {start|stop|restore|status|doctor|logs [--file [N]|--crash|...]|cli ...}" >&2
        exit 1
        ;;
esac
EOF
    chmod 0755 "${tmp_stage}/bin/openfalcon-ctl" "${tmp_stage}/bin/miniapp_cli"

    tar -C "${tmp_stage}" -czf "${tmp_tar}" .
    echo "[*] Uploading OpenFalcon X5 bundle via ADB to /userdisk/openfalcon ..."
    adb_cmd push "${tmp_tar}" /tmp/openfalcon-x5-bundle.tar.gz
    run_shell "mkdir -p /userdisk/openfalcon && tar -xzf /tmp/openfalcon-x5-bundle.tar.gz -C /userdisk/openfalcon && chown -R root:root /userdisk/openfalcon && rm -f /tmp/openfalcon-x5-bundle.tar.gz"
    echo "[+] Upload complete."
}

case "${ACTION}" in
    deploy)
        stage_and_upload
        run_shell "/userdisk/openfalcon/bin/openfalcon-ctl start"
        ;;
    upload)
        stage_and_upload
        ;;
    start|stop|restore|status|doctor)
        run_shell "/userdisk/openfalcon/bin/openfalcon-ctl ${ACTION}"
        ;;
    logs)
        shift
        run_shell "/userdisk/openfalcon/bin/openfalcon-ctl logs $*"
        ;;
    cli)
        shift
        run_shell "/userdisk/openfalcon/bin/openfalcon-ctl cli $*"
        ;;
    *)
        echo "Usage: [ADB_SERIAL=<id>] $0 {deploy|upload|start|stop|restore|status|doctor|logs ...|cli ...}" >&2
        exit 1
        ;;
esac
