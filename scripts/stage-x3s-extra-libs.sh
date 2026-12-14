#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stages the P5 stock media/OpenCV shared libraries missing on Youdao X3S
# into `build/x3s-extra-libs` with self-contained relative SONAME symlinks and
# `$ORIGIN` RPATHs, ready to be bundled into `x3s-stock` OTA slots.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

X3S_EXTRA_LIBS_DIR="${X3S_EXTRA_LIBS_DIR:-${ROOT_DIR}/build/x3s-extra-libs}"
P5_SYSROOT_LIB_DIR="${ROOT_DIR}/build/p5-sysroot/usr/lib"

OPENCV_MODS=(core imgproc flann ml features2d calib3d)
REQ_FILES=(
    "librtmp.so.1"
    "gstreamer-1.0/libgstflv.so"
    "gstreamer-1.0/libgstrtmp.so"
)
for mod in "${OPENCV_MODS[@]}"; do
    REQ_FILES+=("libopencv_${mod}.so.3.4.12")
done

all_present() {
    local dir="$1"
    local rel
    for rel in "${REQ_FILES[@]}"; do
        [[ -f "${dir}/${rel}" ]] || return 1
    done
    return 0
}

stage_from_local_dir() {
    local src_dir="$1"
    local dst_dir="$2"
    local rel src_file dst_file
    for rel in "${REQ_FILES[@]}"; do
        src_file="${src_dir}/${rel}"
        [[ -f "${src_file}" ]] || return 1
        dst_file="${dst_dir}/${rel}"
        mkdir -p "$(dirname "${dst_file}")"
        cp -fL "${src_file}" "${dst_file}"
    done
    return 0
}

stage_from_adb() {
    local dst_dir="$1"
    command -v adb >/dev/null 2>&1 || return 1
    adb get-state >/dev/null 2>&1 || return 1
    adb shell "test -f /usr/lib/libopencv_core.so.3.4.12 && test -f /usr/lib/gstreamer-1.0/libgstflv.so" >/dev/null 2>&1 || return 1

    local rel dst_file
    for rel in "${REQ_FILES[@]}"; do
        dst_file="${dst_dir}/${rel}"
        mkdir -p "$(dirname "${dst_file}")"
        adb pull "/usr/lib/${rel}" "${dst_file}" >/dev/null || return 1
    done
    return 0
}

TMP_STAGE="${X3S_EXTRA_LIBS_DIR}.staging"
rm -rf "${TMP_STAGE}"
mkdir -p "${TMP_STAGE}"

if [[ -n "${P5_EXTRA_LIBS_SRC:-}" ]] && [[ -d "${P5_EXTRA_LIBS_SRC}" ]] && all_present "${P5_EXTRA_LIBS_SRC}"; then
    echo "[x3s-extra-libs] Staging from P5_EXTRA_LIBS_SRC=${P5_EXTRA_LIBS_SRC}..."
    stage_from_local_dir "${P5_EXTRA_LIBS_SRC}" "${TMP_STAGE}"
elif all_present "${X3S_EXTRA_LIBS_DIR}"; then
    echo "[x3s-extra-libs] Refreshing links/RPATH in ${X3S_EXTRA_LIBS_DIR}..."
    stage_from_local_dir "${X3S_EXTRA_LIBS_DIR}" "${TMP_STAGE}"
elif [[ -d "${P5_SYSROOT_LIB_DIR}" ]] && all_present "${P5_SYSROOT_LIB_DIR}"; then
    echo "[x3s-extra-libs] Staging from ${P5_SYSROOT_LIB_DIR}..."
    stage_from_local_dir "${P5_SYSROOT_LIB_DIR}" "${TMP_STAGE}"
elif stage_from_adb "${TMP_STAGE}"; then
    echo "[x3s-extra-libs] Pulled P5 stock libraries via ADB..."
else
    rm -rf "${TMP_STAGE}"
    echo "[x3s-extra-libs] ERROR: Could not locate source P5 libraries." >&2
    echo "  Checked: P5_EXTRA_LIBS_SRC, ${X3S_EXTRA_LIBS_DIR}, ${P5_SYSROOT_LIB_DIR}, and connected adb device." >&2
    exit 1
fi

ln -sfn librtmp.so.1 "${TMP_STAGE}/librtmp.so"
for mod in "${OPENCV_MODS[@]}"; do
    ln -sfn "libopencv_${mod}.so.3.4.12" "${TMP_STAGE}/libopencv_${mod}.so.3.4"
    ln -sfn "libopencv_${mod}.so.3.4" "${TMP_STAGE}/libopencv_${mod}.so"
done

find "${TMP_STAGE}" -type f \( -name '*.so' -o -name '*.so.*' \) -exec chmod 0755 {} +

if command -v patchelf >/dev/null 2>&1; then
    for f in "${TMP_STAGE}"/*.so*; do
        [[ -L "$f" || ! -f "$f" ]] && continue
        patchelf --set-rpath '$ORIGIN' "$f"
    done
    for f in "${TMP_STAGE}"/gstreamer-1.0/*.so*; do
        [[ -L "$f" || ! -f "$f" ]] && continue
        patchelf --set-rpath '$ORIGIN:$ORIGIN/..' "$f"
    done
fi

if ! all_present "${TMP_STAGE}"; then
    rm -rf "${TMP_STAGE}"
    echo "[x3s-extra-libs] ERROR: Verification of staged files failed." >&2
    exit 1
fi

rm -rf "${X3S_EXTRA_LIBS_DIR}"
mv "${TMP_STAGE}" "${X3S_EXTRA_LIBS_DIR}"
echo "[x3s-extra-libs] Ready at ${X3S_EXTRA_LIBS_DIR}"
