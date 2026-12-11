#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Non-destructive ADB deployment & control helper for OpenFalcon on Youdao X6 Pro (YDPX6-1, CV1826) stock OS.
# Reuses the ABI-identical x5-stock ARMv7 glibc-2.23 runtime binaries paired with youdao-x6pro-stock.json.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
export X5_BUILD_DIR="${X6P_BUILD_DIR:-${REPO_ROOT}/openfalcon/build/x5-stock}"
PROFILE_JSON="${REPO_ROOT}/openfalcon/profiles/youdao-x6pro-stock.json"

ADB_BIN="${ADB_BIN:-adb}"
ADB_SERIAL="${ADB_SERIAL:-}"
ACTION="${1:-deploy}"

if [[ "${ACTION}" == "deploy" || "${ACTION}" == "upload" ]]; then
    for req in libfalcon.so libJQuickBase.so libjsapi_proxy.so libquickjs.so miniapp_cli vue.runtime.common.prod.js; do
        if [[ ! -f "${X5_BUILD_DIR}/${req}" ]]; then
            echo "[!] Missing ${X5_BUILD_DIR}/${req}. Run 'make -C openfalcon x6p-stock' first." >&2
            exit 1
        fi
    done
    # Delegate staging logic via temporary override? Wait - deploy-x5-stock.sh hardcodes PROFILE_JSON,
    # so stage and push directly cleanly here.
    adb_cmd() {
        if [[ -n "${ADB_SERIAL}" ]]; then
            "${ADB_BIN}" -s "${ADB_SERIAL}" "$@"
        else
            "${ADB_BIN}" "$@"
        fi
    }
    tmp_stage="$(mktemp -d)"
    tmp_tar="$(mktemp /tmp/openfalcon-x6p-XXXXXX.tar.gz)"
    trap "rm -rf '${tmp_stage}' '${tmp_tar}'" EXIT

    mkdir -p "${tmp_stage}/lib" "${tmp_stage}/bin"
    cp -f "${X5_BUILD_DIR}/libfalcon.so" "${tmp_stage}/lib/"
    cp -f "${X5_BUILD_DIR}/libJQuickBase.so" "${tmp_stage}/lib/"
    cp -f "${X5_BUILD_DIR}/libjsapi_proxy.so" "${tmp_stage}/lib/"
    cp -f "${X5_BUILD_DIR}/libquickjs.so" "${tmp_stage}/lib/"
    cp -f "${X5_BUILD_DIR}/vue.runtime.common.prod.js" "${tmp_stage}/vue.runtime.common.prod.js"
    cp -f "${X5_BUILD_DIR}/vue.runtime.common.prod.js" "${tmp_stage}/lib/vue.runtime.common.prod.js"
    cp -f "${X5_BUILD_DIR}/miniapp_cli" "${tmp_stage}/bin/"
    cp -f "${PROFILE_JSON}" "${tmp_stage}/device_profile.json"
    chmod 0755 "${tmp_stage}/bin/miniapp_cli"

    # Reuse the shared openfalcon-ctl template from deploy-x5-stock.sh? Keep self-contained for standalone use.
    sed -n '/cat > "\${tmp_stage}\/bin\/openfalcon-ctl" <<'\''EOF'\''/,/^EOF$/p' "${SCRIPT_DIR}/deploy-x5-stock.sh" \
        | sed '1d;$d' > "${tmp_stage}/bin/openfalcon-ctl"
    chmod 0755 "${tmp_stage}/bin/openfalcon-ctl"

    tar -C "${tmp_stage}" -czf "${tmp_tar}" .
    echo "[*] Uploading OpenFalcon X6 Pro bundle via ADB to /userdisk/openfalcon ..."
    adb_cmd push "${tmp_tar}" /tmp/openfalcon-x6p-bundle.tar.gz
    adb_cmd shell "mkdir -p /userdisk/openfalcon && tar -xzf /tmp/openfalcon-x6p-bundle.tar.gz -C /userdisk/openfalcon && chown -R root:root /userdisk/openfalcon && rm -f /tmp/openfalcon-x6p-bundle.tar.gz"
    echo "[+] Upload complete."
    if [[ "${ACTION}" == "deploy" ]]; then
        adb_cmd shell "/userdisk/openfalcon/bin/openfalcon-ctl start"
    fi
else
    exec "${SCRIPT_DIR}/deploy-x5-stock.sh" "$@"
fi
