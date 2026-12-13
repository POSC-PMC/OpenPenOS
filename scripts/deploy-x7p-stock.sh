#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Non-destructive deployment & control helper for OpenFalcon on Youdao X7 Pro (YDPY02) stock OS.
# Stages all binaries under /userdisk/openfalcon (leaving read-only EROFS /, /userdata, Wi-Fi,
# and /var/run/miniapp-dbg.socket untouched) and provides reversible start / restore switching.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${X7P_BUILD_DIR:-${REPO_ROOT}/openfalcon/build/x7p-stock}"
PROFILE_JSON="${REPO_ROOT}/openfalcon/profiles/youdao-x7pro-stock.json"

X7P_SSH_HOST="${X7P_SSH_HOST:-root@192.168.55.1}"
X7P_SSH_PORT="${X7P_SSH_PORT:-22}"
X7P_PASS_FILE="${X7P_PASS_FILE:-}"
X7P_SSH_CTL="${X7P_SSH_CTL:-${HOME}/.ssh/master-${X7P_SSH_HOST}:${X7P_SSH_PORT}}"
ACTION="${1:-deploy}"

SSH_OPTS=(-o StrictHostKeyChecking=no -o ConnectTimeout=30 -p "${X7P_SSH_PORT}")

cleanup_askpass=""
cleanup() {
    if [[ -n "${cleanup_askpass}" && -f "${cleanup_askpass}" ]]; then
        rm -f "${cleanup_askpass}"
    fi
}
trap cleanup EXIT

run_ssh() {
    if [[ -S "${X7P_SSH_CTL}" ]] && ssh -S "${X7P_SSH_CTL}" -O check "${X7P_SSH_HOST}" >/dev/null 2>&1; then
        ssh -o ControlMaster=no -o ControlPath="${X7P_SSH_CTL}" "${SSH_OPTS[@]}" "${X7P_SSH_HOST}" "$@"
        return $?
    fi
    if [[ "${X7P_REUSE_ONLY:-0}" == "1" ]]; then
        echo "[!] Active SSH ControlMaster socket not found at ${X7P_SSH_CTL}" >&2
        return 255
    fi
    if [[ -n "${X7P_PASS_FILE}" && -f "${X7P_PASS_FILE}" ]]; then
        if [[ -z "${cleanup_askpass}" ]]; then
            cleanup_askpass="$(mktemp)"
            cat > "${cleanup_askpass}" <<EOF
#!/bin/sh
tr -d '\r\n' < "${X7P_PASS_FILE}"
EOF
            chmod 700 "${cleanup_askpass}"
        fi
        DISPLAY="${DISPLAY:-:0}" SSH_ASKPASS="${cleanup_askpass}" SSH_ASKPASS_REQUIRE=force \
            ssh "${SSH_OPTS[@]}" "${X7P_SSH_HOST}" "$@"
    else
        ssh "${SSH_OPTS[@]}" "${X7P_SSH_HOST}" "$@"
    fi
}

stage_and_upload() {
    for req in libfalcon.so libJQuickBase.so libjsapi_proxy.so libquickjs.so miniapp_cli vue.runtime.common.prod.js; do
        if [[ ! -f "${BUILD_DIR}/${req}" ]]; then
            echo "[!] Missing ${BUILD_DIR}/${req}. Run 'make -C openfalcon x7p-stock' first." >&2
            exit 1
        fi
    done

    local use_sidecar=0
    if grep -q '"useStockFalconSidecar"[[:space:]]*:[[:space:]]*true' "${PROFILE_JSON}"; then
        use_sidecar=1
        for req in miniapp libof_stock_sidecar.so; do
            if [[ ! -f "${BUILD_DIR}/${req}" ]]; then
                echo "[!] Missing ${BUILD_DIR}/${req} (required when useStockFalconSidecar=true). Run 'make -C openfalcon x7p-stock' first." >&2
                exit 1
            fi
        done
    fi

    local tmp_stage
    tmp_stage="$(mktemp -d)"
    mkdir -p "${tmp_stage}/lib" "${tmp_stage}/bin" "${tmp_stage}/logs"
    cp -f "${BUILD_DIR}/libfalcon.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/libJQuickBase.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/libjsapi_proxy.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/libquickjs.so" "${tmp_stage}/lib/"
    cp -f "${BUILD_DIR}/vue.runtime.common.prod.js" "${tmp_stage}/vue.runtime.common.prod.js"
    cp -f "${BUILD_DIR}/vue.runtime.common.prod.js" "${tmp_stage}/lib/vue.runtime.common.prod.js"
    cp -f "${BUILD_DIR}/miniapp_cli" "${tmp_stage}/bin/"
    chmod 0755 "${tmp_stage}/bin/miniapp_cli"
    if [[ -f "${BUILD_DIR}/miniapp" ]]; then
        cp -f "${BUILD_DIR}/miniapp" "${tmp_stage}/bin/miniapp"
        chmod 0755 "${tmp_stage}/bin/miniapp"
    fi
    if [[ -f "${BUILD_DIR}/libof_stock_sidecar.so" ]]; then
        cp -f "${BUILD_DIR}/libof_stock_sidecar.so" "${tmp_stage}/lib/libof_stock_sidecar.so"
        chmod 0755 "${tmp_stage}/lib/libof_stock_sidecar.so"
    fi
    if [[ -f "${BUILD_DIR}/libasound_module_pcm_ofshm.so" ]]; then
        mkdir -p "${tmp_stage}/lib/alsa-lib"
        cp -f "${BUILD_DIR}/libasound_module_pcm_ofshm.so" "${tmp_stage}/lib/alsa-lib/libasound_module_pcm_ofshm.so"
        chmod 0755 "${tmp_stage}/lib/alsa-lib/libasound_module_pcm_ofshm.so"
    fi
    cp -f "${PROFILE_JSON}" "${tmp_stage}/device_profile.json"

    for app_name in openpen-home openfalcon-sysui; do
        if [[ -d "${REPO_ROOT}/openfalcon/apps/${app_name}" ]]; then
            mkdir -p "${tmp_stage}/apps/${app_name}"
            cp -rf "${REPO_ROOT}/openfalcon/apps/${app_name}/." "${tmp_stage}/apps/${app_name}/"
        fi
    done

    if [[ "${X7P_SKIP_GPU_RUNTIME:-0}" != "1" ]]; then
        local gpu_rt="${X7P_GPU_RUNTIME_DIR:-${REPO_ROOT}/build/x7p-gpu-runtime}"
        if [[ ! -f "${gpu_rt}/bin/weston" ]] && [[ -x "${SCRIPT_DIR}/stage-x7p-gpu-runtime.sh" ]]; then
            "${SCRIPT_DIR}/stage-x7p-gpu-runtime.sh"
        fi
        if [[ ! -f "${gpu_rt}/bin/weston" ]]; then
            echo "[!] Missing X7P GPU runtime at ${gpu_rt}. Run scripts/stage-x7p-gpu-runtime.sh first." >&2
            exit 1
        fi
        cp -rL "${gpu_rt}" "${tmp_stage}/gpu-runtime"
        chmod 0755 "${tmp_stage}/gpu-runtime/bin/weston"
        find "${tmp_stage}/gpu-runtime" -type f \( -name '*.so' -o -name '*.so.*' \) -exec chmod 0755 {} +
    fi

    cat > "${tmp_stage}/bin/openfalcon-ctl" <<'EOF'
#!/bin/sh
set -e
OF_ROOT="/userdisk/openfalcon"
OF_SOCK="/tmp/openfalcon-dbg.socket"
OF_LOG="${OF_ROOT}/openfalcon.log"

stop_self_managed_weston() {
    for pid in $(ps -ef | awk '/weston/ && (/wayland-of-/ || /\/of-wayland\// || /\/openfalcon\//) && !/awk/ {print $1}'); do
        kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 0.2
    for pid in $(ps -ef | awk '/weston/ && (/wayland-of-/ || /\/of-wayland\// || /\/openfalcon\//) && !/awk/ {print $1}'); do
        kill -9 "$pid" 2>/dev/null || true
    done
    rm -f /tmp/of-wayland/wayland-of-* 2>/dev/null || true
}

stop_all_falcon() {
    if [ -f /tmp/guard_list ]; then
        grep -v 'runDictPen' /tmp/guard_list > /tmp/guard_list.tmp 2>/dev/null || true
        mv -f /tmp/guard_list.tmp /tmp/guard_list 2>/dev/null || true
    fi
    echo 0 > /tmp/app_crash_count 2>/dev/null || true
    for pid in $(ps -ef | awk '/guardian_run \/usr\/bin\/runDictPen/ && !/awk/ {print $1}'); do
        kill -9 "$pid" 2>/dev/null || true
    done
    for pid in $(ps -ef | awk '/\/usr\/bin\/runDictPen/ && !/guardian_run/ && !/awk/ {print $1}'); do
        kill -9 "$pid" 2>/dev/null || true
    done
    killall -TERM miniapp miniapp32 flutter_subengine 2>/dev/null || true
    sleep 0.3
    killall -9 miniapp miniapp32 flutter_subengine 2>/dev/null || true
    stop_self_managed_weston
    rm -f "${OF_SOCK}" /tmp/of-sub*.sock /tmp/of-stock-* /var/run/miniapp-dbg.socket.real
    echo 0 > /tmp/app_crash_count 2>/dev/null || true
}

case "${1:-status}" in
    start)
        stop_all_falcon
        sleep 0.2
        mkdir -p "${OF_ROOT}/logs"
        EXTRA_SOCK=""
        if ps -ef | grep -q '[p]m-guard'; then
            rm -f /var/run/miniapp-dbg.socket.real
            EXTRA_SOCK="/var/run/miniapp-dbg.socket.real"
        else
            rm -f /var/run/miniapp-dbg.socket
            EXTRA_SOCK="/var/run/miniapp-dbg.socket"
        fi

        if grep -q '"useStockFalconSidecar"[[:space:]]*:[[:space:]]*true' "${OF_ROOT}/device_profile.json" 2>/dev/null && [ -x "${OF_ROOT}/bin/miniapp" ]; then
            HOST_BIN="${OF_ROOT}/bin/miniapp"
            OF_LD_PATH="${OF_ROOT}/lib:/usr/lib"
        else
            HOST_BIN="/usr/bin/miniapp"
            OF_LD_PATH="${OF_ROOT}/lib:/oem/YoudaoDictPen/output/libs:/etc/miniapp/jsapis:/oem/secondary/etc/miniapp/jsapis:/etc/miniapp/messageknife:/usr/lib"
        fi

        if [ -r /proc/cmdline ]; then
            for tok in $(cat /proc/cmdline); do
                case "$tok" in
                    serialno=*)
                        val="${tok#serialno=}"
                        [ -n "$val" ] && export SN="$val" serialno="$val"
                        ;;
                    slot_suffix=*)
                        val="${tok#slot_suffix=}"
                        [ -n "$val" ] && export SLOT="$val" slot_suffix="$val"
                        ;;
                esac
            done
        fi

        cd /oem/YoudaoDictPen/output 2>/dev/null || cd "${OF_ROOT}"
        LD_LIBRARY_PATH="${OF_LD_PATH}" \
        XDG_RUNTIME_DIR="/var/run" \
        WAYLAND_DISPLAY="wayland-0" \
        LC_ALL="zh_CN.utf8" \
        OPENFALCON_VUE_RUNTIME="${OF_ROOT}/vue.runtime.common.prod.js" \
        OPENFALCON_PROFILE="${OF_ROOT}/device_profile.json" \
        OPENFALCON_SOCKET="${OF_SOCK}" \
        OPENFALCON_EXTRA_SOCKET="${EXTRA_SOCK}" \
            nohup "${HOST_BIN}" > "${OF_LOG}" 2>&1 < /dev/null &
        echo "OpenFalcon started (${HOST_BIN}, PID=$!, log=${OF_LOG}, socket=${OF_SOCK})"
        ;;
    stop)
        stop_all_falcon
        echo "OpenFalcon stopped."
        ;;
    restore)
        stop_all_falcon
        sleep 0.2
        cd /oem/YoudaoDictPen/output 2>/dev/null || true
        LC_ALL=zh_CN.utf8 nohup /usr/bin/guardian_run /usr/bin/runDictPen > /dev/null 2>&1 < /dev/null &
        echo "Restored stock Youdao miniapp supervisor (runDictPen)."
        ;;
    status)
        ps -ef | grep -E 'miniapp|runDictPen|weston' | grep -v grep || true
        if [ -S "${OF_SOCK}" ]; then
            "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" ps || true
            "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" memoryUsage || true
        fi
        ;;
    cli)
        shift
        exec "${OF_ROOT}/bin/miniapp_cli" --socket "${OF_SOCK}" "$@"
        ;;
    *)
        echo "Usage: $0 {start|stop|restore|status|cli ...}" >&2
        exit 1
        ;;
esac
EOF
    chmod 0755 "${tmp_stage}/bin/openfalcon-ctl"

    echo "[*] Uploading OpenFalcon bundle to ${X7P_SSH_HOST}:${X7P_SSH_PORT}:/userdisk/openfalcon ..."
    tar -C "${tmp_stage}" -czf - . | run_ssh 'mkdir -p /userdisk/openfalcon && gzip -dc | tar -xf - -C /userdisk/openfalcon && chown -R root:root /userdisk/openfalcon'
    rm -rf "${tmp_stage}"
    echo "[+] Upload complete."
}

case "${ACTION}" in
    deploy)
        stage_and_upload
        run_ssh '/userdisk/openfalcon/bin/openfalcon-ctl start'
        ;;
    upload)
        stage_and_upload
        ;;
    start|stop|restore|status)
        run_ssh "/userdisk/openfalcon/bin/openfalcon-ctl ${ACTION}"
        ;;
    cli)
        shift
        run_ssh "/userdisk/openfalcon/bin/openfalcon-ctl cli $*"
        ;;
    *)
        echo "Usage: [X7P_SSH_HOST=root@host] [X7P_SSH_PORT=12223] [X7P_PASS_FILE=/path] $0 {deploy|upload|start|stop|restore|status|cli ...}" >&2
        exit 1
        ;;
esac
