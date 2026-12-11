#!/usr/bin/env bash
set -euo pipefail

# Reproducible Youdao X7 Pro (RK3562 Cortex-A53 AArch64, Buildroot glibc 2.36 / GLIBCXX 3.4.29)
# sysroot and static graphics dependency builder (FreeType + Pixman + Cairo, zero fontconfig/X11/Wayland).
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SYSROOT="${X7P_SYSROOT:-${ROOT_DIR}/build/x7p-sysroot}"
DEPS_DIR="${X7P_DEPS_DIR:-${ROOT_DIR}/build/x7p-deps}"
BOOKWORM_SYSROOT="${BOOKWORM_SYSROOT:-${ROOT_DIR}/build/bookworm-sysroot}"
OTA_IMG="${X7P_OTA_IMG:-${ROOT_DIR}/../images_from_ota/YDPY02-OTA.img}"
SCRATCH_X7P_STOCK="${X7P_STOCK_CACHE:-${ROOT_DIR}/build/.x7p-stock-cache}"
ADB_SERIAL="${ADB_SERIAL:-}"

DL_DIR="${ROOT_DIR}/build/.dl"
SRC_DIR="${ROOT_DIR}/build/.x7p-src"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-https://mirrors.tuna.tsinghua.edu.cn/debian/pool/main}"

CC="${CROSS_CC:-aarch64-linux-gnu-gcc}"
CXX="${CROSS_CXX:-aarch64-linux-gnu-g++}"
AR="${CROSS_AR:-aarch64-linux-gnu-ar}"
RANLIB="${CROSS_RANLIB:-aarch64-linux-gnu-ranlib}"
STRIP="${CROSS_STRIP:-aarch64-linux-gnu-strip}"
PKG_CONFIG_REAL="$(command -v pkg-config)"

STAMP_FILE="${DEPS_DIR}/.x7p_sdk_ready_v1"
if [ -f "${STAMP_FILE}" ] && \
   [ -f "${SYSROOT}/lib/libc.so.6" ] && \
   [ -f "${SYSROOT}/usr/lib/libstdc++.so.6" ] && \
   [ -f "${SYSROOT}/usr/lib/libdrm.so" ] && \
   [ -f "${SYSROOT}/usr/lib/libts.so" ] && \
   [ -f "${SYSROOT}/usr/lib/libjpeg.so" ] && \
   [ -f "${SYSROOT}/usr/lib/libpng16.so" ] && \
   [ -f "${SYSROOT}/usr/lib/libz.so" ] && \
   [ -f "${DEPS_DIR}/lib/libcairo.a" ] && \
   [ -f "${DEPS_DIR}/lib/libpixman-1.a" ] && \
   [ -f "${DEPS_DIR}/lib/libfreetype.a" ] && \
   [ -f "${DEPS_DIR}/include/cairo/cairo-ft.h" ] && \
   [ -f "${DEPS_DIR}/include/jpeglib.h" ] && \
   [ -f "${DEPS_DIR}/include/xf86drmMode.h" ] && \
   [ -f "${DEPS_DIR}/include/tslib.h" ]; then
    GPU_AMR_ZIP="${X7P_GPU_AMR_ZIP:-${ROOT_DIR}/../8001237796221269.1_1_2.amr.zip}"
    if [ -f "${GPU_AMR_ZIP}" ] && { \
       [ ! -f "${DEPS_DIR}/include/wayland-client.h" ] || \
       [ ! -f "${DEPS_DIR}/lib/libwayland-egl.so" ] || \
       [ ! -f "${ROOT_DIR}/build/x7p-gpu-runtime/bin/weston" ]; }; then
        X7P_GPU_AMR_ZIP="${GPU_AMR_ZIP}" X7P_DEPS_DIR="${DEPS_DIR}" X7P_SYSROOT="${SYSROOT}" \
            "${ROOT_DIR}/scripts/stage-x7p-gpu-runtime.sh"
    fi
    echo "[x7p-sdk] Already ready at ${SYSROOT} and ${DEPS_DIR}"
    exit 0
fi

# ---------------------------------------------------------------------------
# 1. Ensure base glibc 2.36 AArch64 C headers & CRT objects exist
# ---------------------------------------------------------------------------
if [ ! -f "${BOOKWORM_SYSROOT}/usr/lib/aarch64-linux-gnu/crt1.o" ]; then
    echo "[x7p-sdk] Bootstrapping Debian Bookworm (glibc 2.36) header sysroot..."
    "${ROOT_DIR}/scripts/setup-bookworm-sysroot.sh"
fi

mkdir -p "${DL_DIR}" "${SRC_DIR}" "${SCRATCH_X7P_STOCK}" "${DEPS_DIR}/include" "${DEPS_DIR}/lib/pkgconfig"

# ---------------------------------------------------------------------------
# 2. Extract X7P runtime shared libraries from OTA EROFS image, cache, or ADB
# ---------------------------------------------------------------------------
if [ ! -f "${SCRATCH_X7P_STOCK}/libc.so.6" ] && [ -f "${OTA_IMG}" ]; then
    echo "[x7p-sdk] Extracting X7P runtime libraries from ${OTA_IMG}..."
    python3 "${ROOT_DIR}/tools/ota-extract.py" extract "${OTA_IMG}" --part system_a --flat --dereference -o "${SCRATCH_X7P_STOCK}" \
        /usr/lib/ld-linux-aarch64.so.1 /usr/lib/libc.so.6 /usr/lib/libm.so.6 /usr/lib/libdl.so.2 \
        /usr/lib/libpthread.so.0 /usr/lib/librt.so.1 /usr/lib/libgcc_s.so.1 \
        /usr/lib/libatomic.so.1.2.0 /usr/lib/libstdc++.so.6.0.29 /usr/lib/libdrm.so.2.4.0 \
        /usr/lib/libts.so.0.10.4 /usr/lib/libfreetype.so.6.17.4 /usr/lib/libpng16.so.16.37.0 \
        /usr/lib/libjpeg.so.8.2.2 /usr/lib/libz.so.1.2.11 /usr/lib/libcurl.so.4.7.0
fi

fetch_x7p_lib() {
    local remote_path="$1"
    local local_dest="$2"
    local base_name
    base_name="$(basename "${remote_path}")"
    local cache_file="${SCRATCH_X7P_STOCK}/${base_name}"
    if [ -s "${cache_file}" ]; then
        cp -f "${cache_file}" "${local_dest}"
        return 0
    fi
    local adb_cmd=(adb)
    if [ -n "${ADB_SERIAL}" ]; then
        adb_cmd=(adb -s "${ADB_SERIAL}")
    fi
    if command -v adb >/dev/null 2>&1 && "${adb_cmd[@]}" get-state >/dev/null 2>&1; then
        "${adb_cmd[@]}" pull "${remote_path}" "${local_dest}" >/dev/null
        cp -f "${local_dest}" "${cache_file}"
        return 0
    fi
    echo "[x7p-sdk] ERROR: Missing ${remote_path} (no OTA image at '${OTA_IMG}', cache '${cache_file}', or ADB device)" >&2
    return 1
}

echo "[x7p-sdk] Assembling X7P sysroot at ${SYSROOT}..."
rm -rf "${SYSROOT}"
mkdir -p "${SYSROOT}/lib" "${SYSROOT}/usr/lib" "${SYSROOT}/usr/include"

# Copy clean glibc 2.36 & Linux UAPI headers from bookworm-sysroot (excluding library headers staged in DEPS_DIR)
cp -a "${BOOKWORM_SYSROOT}/usr/include/aarch64-linux-gnu" "${SYSROOT}/usr/include/"
for hdr_item in "${BOOKWORM_SYSROOT}/usr/include/"*; do
    hname="$(basename "${hdr_item}")"
    case "${hname}" in
        aarch64-linux-gnu|cairo|freetype2|libpng*|drm|libdrm|wayland*|EGL|GLES*|KHR|jpeglib.h|jconfig.h|jmorecfg.h|jerror.h|png.h|pngconf.h|pnglibconf.h|zlib.h|zconf.h|xf86drm*.h|tslib.h)
            continue
            ;;
        *)
            cp -a "${hdr_item}" "${SYSROOT}/usr/include/"
            ;;
    esac
done

# Copy CRT startup objects and libc_nonshared.a
for crt in crt1.o crti.o crtn.o Scrt1.o gcrt1.o libc_nonshared.a; do
    if [ -f "${BOOKWORM_SYSROOT}/usr/lib/aarch64-linux-gnu/${crt}" ]; then
        cp -f "${BOOKWORM_SYSROOT}/usr/lib/aarch64-linux-gnu/${crt}" "${SYSROOT}/usr/lib/${crt}"
    fi
done

# Populate X7P exact device shared libraries
fetch_x7p_lib "/usr/lib/ld-linux-aarch64.so.1" "${SYSROOT}/lib/ld-linux-aarch64.so.1"
ln -sfn ../../lib/ld-linux-aarch64.so.1 "${SYSROOT}/usr/lib/ld-linux-aarch64.so.1"

for core_so in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libgcc_s.so.1; do
    fetch_x7p_lib "/usr/lib/${core_so}" "${SYSROOT}/lib/${core_so}"
    ln -sfn "../../lib/${core_so}" "${SYSROOT}/usr/lib/${core_so}"
done
ln -sfn libm.so.6 "${SYSROOT}/usr/lib/libm.so"
ln -sfn libdl.so.2 "${SYSROOT}/usr/lib/libdl.so"
ln -sfn libpthread.so.0 "${SYSROOT}/usr/lib/libpthread.so"
ln -sfn librt.so.1 "${SYSROOT}/usr/lib/librt.so"
ln -sfn libgcc_s.so.1 "${SYSROOT}/usr/lib/libgcc_s.so"

cat > "${SYSROOT}/usr/lib/libc.so" << 'EOF'
OUTPUT_FORMAT(elf64-littleaarch64)
GROUP ( libc.so.6 libc_nonshared.a AS_NEEDED ( ld-linux-aarch64.so.1 ) )
EOF

fetch_x7p_lib "/usr/lib/libatomic.so.1.2.0" "${SYSROOT}/usr/lib/libatomic.so.1.2.0"
ln -sfn libatomic.so.1.2.0 "${SYSROOT}/usr/lib/libatomic.so.1"
ln -sfn libatomic.so.1 "${SYSROOT}/usr/lib/libatomic.so"

fetch_x7p_lib "/usr/lib/libstdc++.so.6.0.29" "${SYSROOT}/usr/lib/libstdc++.so.6.0.29"
ln -sfn libstdc++.so.6.0.29 "${SYSROOT}/usr/lib/libstdc++.so.6"
ln -sfn libstdc++.so.6 "${SYSROOT}/usr/lib/libstdc++.so"

fetch_x7p_lib "/usr/lib/libdrm.so.2.4.0" "${SYSROOT}/usr/lib/libdrm.so.2.4.0"
ln -sfn libdrm.so.2.4.0 "${SYSROOT}/usr/lib/libdrm.so.2"
ln -sfn libdrm.so.2 "${SYSROOT}/usr/lib/libdrm.so"

fetch_x7p_lib "/usr/lib/libts.so.0.10.4" "${SYSROOT}/usr/lib/libts.so.0.10.4"
ln -sfn libts.so.0.10.4 "${SYSROOT}/usr/lib/libts.so.0"
ln -sfn libts.so.0 "${SYSROOT}/usr/lib/libts.so"

fetch_x7p_lib "/usr/lib/libfreetype.so.6.17.4" "${SYSROOT}/usr/lib/libfreetype.so.6.17.4"
ln -sfn libfreetype.so.6.17.4 "${SYSROOT}/usr/lib/libfreetype.so.6"
ln -sfn libfreetype.so.6 "${SYSROOT}/usr/lib/libfreetype.so"

fetch_x7p_lib "/usr/lib/libpng16.so.16.37.0" "${SYSROOT}/usr/lib/libpng16.so.16.37.0"
ln -sfn libpng16.so.16.37.0 "${SYSROOT}/usr/lib/libpng16.so.16"
ln -sfn libpng16.so.16 "${SYSROOT}/usr/lib/libpng16.so"
ln -sfn libpng16.so "${SYSROOT}/usr/lib/libpng.so"

fetch_x7p_lib "/usr/lib/libjpeg.so.8.2.2" "${SYSROOT}/usr/lib/libjpeg.so.8.2.2"
ln -sfn libjpeg.so.8.2.2 "${SYSROOT}/usr/lib/libjpeg.so.8"
ln -sfn libjpeg.so.8 "${SYSROOT}/usr/lib/libjpeg.so"

fetch_x7p_lib "/usr/lib/libz.so.1.2.11" "${SYSROOT}/usr/lib/libz.so.1.2.11"
ln -sfn libz.so.1.2.11 "${SYSROOT}/usr/lib/libz.so.1"
ln -sfn libz.so.1 "${SYSROOT}/usr/lib/libz.so"

fetch_x7p_lib "/usr/lib/libcurl.so.4.7.0" "${SYSROOT}/usr/lib/libcurl.so.4.7.0"
ln -sfn libcurl.so.4.7.0 "${SYSROOT}/usr/lib/libcurl.so.4"
ln -sfn libcurl.so.4 "${SYSROOT}/usr/lib/libcurl.so"

# ---------------------------------------------------------------------------
# 3. Download upstream tarballs & stage headers / static libraries in DEPS_DIR
# ---------------------------------------------------------------------------
dl_pkg() {
    local subpath="$1"
    local filename
    filename="$(basename "${subpath}")"
    local local_name="${filename//%2B/+}"
    if [ ! -s "${DL_DIR}/${local_name}" ]; then
        echo "[x7p-sdk] Downloading ${local_name}..."
        curl -fsSL --retry 2 -o "${DL_DIR}/${local_name}.tmp" "${DEBIAN_MIRROR}/${subpath}"
        mv -f "${DL_DIR}/${local_name}.tmp" "${DL_DIR}/${local_name}"
    fi
}

dl_pkg "z/zlib/zlib_1.2.11.dfsg.orig.tar.gz"
dl_pkg "libp/libpng1.6/libpng1.6_1.6.37.orig.tar.gz"
dl_pkg "libj/libjpeg-turbo/libjpeg-turbo_2.1.5.orig.tar.gz"
dl_pkg "libd/libdrm/libdrm_2.4.114.orig.tar.xz"
dl_pkg "t/tslib/tslib_1.22.orig.tar.xz"
dl_pkg "f/freetype/freetype_2.13.3+dfsg.orig.tar.xz"
dl_pkg "p/pixman/pixman_0.42.2.orig.tar.gz"
dl_pkg "c/cairo/cairo_1.18.4.orig.tar.xz"

rm -rf "${SRC_DIR}"/*

GCC_INC_DIR="$("${CC}" -print-file-name=include)"
SYS_CFLAGS="-nostdinc -isystem ${GCC_INC_DIR} -isystem ${SYSROOT}/usr/include/aarch64-linux-gnu -isystem ${SYSROOT}/usr/include"
SYS_LDFLAGS="-B${SYSROOT}/usr/lib -L${SYSROOT}/usr/lib -L${SYSROOT}/lib -Wl,-rpath-link,${SYSROOT}/usr/lib:${SYSROOT}/lib"

# --- zlib headers + pkg-config (links against X7P libz.so.1) ---
tar -xf "${DL_DIR}/zlib_1.2.11.dfsg.orig.tar.gz" -C "${SRC_DIR}"
ZLIB_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'zlib-*' | head -n 1)"
cp -f "${ZLIB_SRC}/zlib.h" "${ZLIB_SRC}/zconf.h" "${DEPS_DIR}/include/"
cat > "${DEPS_DIR}/lib/pkgconfig/zlib.pc" << EOF
prefix=${DEPS_DIR}
exec_prefix=\${prefix}
libdir=${SYSROOT}/usr/lib
includedir=\${prefix}/include

Name: zlib
Description: zlib compression library
Version: 1.2.11
Libs: -L\${libdir} -lz
Cflags: -I\${includedir}
EOF

# --- libpng16 headers + pkg-config (links against X7P libpng16.so.16) ---
tar -xf "${DL_DIR}/libpng1.6_1.6.37.orig.tar.gz" -C "${SRC_DIR}"
PNG_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'libpng*' | head -n 1)"
mkdir -p "${DEPS_DIR}/include/libpng16"
cp -f "${PNG_SRC}/png.h" "${PNG_SRC}/pngconf.h" "${DEPS_DIR}/include/libpng16/"
cp -f "${PNG_SRC}/scripts/pnglibconf.h.prebuilt" "${DEPS_DIR}/include/libpng16/pnglibconf.h"
ln -sfn libpng16/png.h "${DEPS_DIR}/include/png.h"
ln -sfn libpng16/pngconf.h "${DEPS_DIR}/include/pngconf.h"
ln -sfn libpng16/pnglibconf.h "${DEPS_DIR}/include/pnglibconf.h"
cat > "${DEPS_DIR}/lib/pkgconfig/libpng16.pc" << EOF
prefix=${DEPS_DIR}
exec_prefix=\${prefix}
libdir=${SYSROOT}/usr/lib
includedir=\${prefix}/include/libpng16

Name: libpng
Description: Loads and saves PNG files
Version: 1.6.37
Requires.private: zlib
Libs: -L\${libdir} -lpng16
Libs.private: -lm -lz
Cflags: -I\${includedir}
EOF
ln -sfn libpng16.pc "${DEPS_DIR}/lib/pkgconfig/libpng.pc"

# --- libjpeg-turbo headers (-DWITH_JPEG8=ON -> JPEG_LIB_VERSION == 80, sizeof(jpeg_decompress_struct) == 656) ---
tar -xf "${DL_DIR}/libjpeg-turbo_2.1.5.orig.tar.gz" -C "${SRC_DIR}"
JPEG_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'libjpeg-turbo-*' | head -n 1)"
cmake -S "${JPEG_SRC}" -B "${SRC_DIR}/build-jpeg" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_SYSTEM_NAME=Linux \
    -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
    -DCMAKE_C_COMPILER="${CC}" \
    -DCMAKE_C_FLAGS="${SYS_CFLAGS}" \
    -DCMAKE_EXE_LINKER_FLAGS="${SYS_LDFLAGS}" \
    -DCMAKE_INSTALL_PREFIX="${DEPS_DIR}" \
    -DWITH_JPEG8=ON \
    -DENABLE_SHARED=OFF \
    -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=OFF \
    -DWITH_SIMD=OFF >/dev/null
cp -f "${JPEG_SRC}/jpeglib.h" "${JPEG_SRC}/jmorecfg.h" "${JPEG_SRC}/jerror.h" \
      "${SRC_DIR}/build-jpeg/jconfig.h" "${DEPS_DIR}/include/"

cat > "${SRC_DIR}/chk_jpeg_abi.c" << 'EOF'
#include <stdio.h>
#include <jpeglib.h>
_Static_assert(JPEG_LIB_VERSION == 80, "Expected JPEG_LIB_VERSION == 80 for X7P libjpeg.so.8");
_Static_assert(sizeof(struct jpeg_decompress_struct) == 656, "Expected 64-bit jpeg_decompress_struct == 656 bytes");
int main(void) { return 0; }
EOF
"${CC}" ${SYS_CFLAGS} -I"${DEPS_DIR}/include" -c "${SRC_DIR}/chk_jpeg_abi.c" -o "${SRC_DIR}/chk_jpeg_abi.o"
echo "[x7p-sdk] Verified X7P libjpeg.so.8 header ABI (JPEG_LIB_VERSION=80, sizeof=656)."

# --- libdrm + tslib headers ---
tar -xf "${DL_DIR}/libdrm_2.4.114.orig.tar.xz" -C "${SRC_DIR}"
DRM_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'libdrm-*' | head -n 1)"
mkdir -p "${DEPS_DIR}/include/libdrm" "${DEPS_DIR}/include/drm"
cp -f "${DRM_SRC}/xf86drm.h" "${DRM_SRC}/xf86drmMode.h" "${DEPS_DIR}/include/"
cp -f "${DRM_SRC}/include/drm/"*.h "${DEPS_DIR}/include/libdrm/"
cp -f "${DRM_SRC}/include/drm/"*.h "${DEPS_DIR}/include/drm/"

tar -xf "${DL_DIR}/tslib_1.22.orig.tar.xz" -C "${SRC_DIR}"
TS_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'tslib-*' | head -n 1)"
cp -f "${TS_SRC}/src/tslib.h" "${DEPS_DIR}/include/tslib.h"

# --- Common Meson cross-file and pkg-config wrapper ---
cat > "${SRC_DIR}/pkg-config-x7p.sh" << EOF
#!/usr/bin/env bash
export PKG_CONFIG_SYSROOT_DIR=""
export PKG_CONFIG_LIBDIR="${DEPS_DIR}/lib/pkgconfig"
export PKG_CONFIG_PATH="${DEPS_DIR}/lib/pkgconfig"
exec "${PKG_CONFIG_REAL}" "\$@"
EOF
chmod +x "${SRC_DIR}/pkg-config-x7p.sh"

cat > "${SRC_DIR}/x7p-cross.meson" << EOF
[binaries]
c = '${CC}'
cpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
pkg-config = '${SRC_DIR}/pkg-config-x7p.sh'

[built-in options]
c_args = ['-O2', '-fPIC', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections', '-mcpu=cortex-a53', '-mno-outline-atomics', '-nostdinc', '-iwithprefix', 'include', '-iwithprefix', 'include-fixed', '-isystem${DEPS_DIR}/include', '-isystem${SYSROOT}/usr/include/aarch64-linux-gnu', '-isystem${SYSROOT}/usr/include']
cpp_args = ['-O2', '-fPIC', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections', '-mcpu=cortex-a53', '-mno-outline-atomics']
c_link_args = ['-B${SYSROOT}/usr/lib', '-L${SYSROOT}/usr/lib', '-L${SYSROOT}/lib', '-Wl,-rpath-link,${SYSROOT}/usr/lib:${SYSROOT}/lib']
cpp_link_args = ['-B${SYSROOT}/usr/lib', '-L${SYSROOT}/usr/lib', '-L${SYSROOT}/lib', '-Wl,-rpath-link,${SYSROOT}/usr/lib:${SYSROOT}/lib']

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'cortex-a53'
endian = 'little'
EOF

# --- 4. Cross-compile static FreeType 2.13.3 ---
echo "[x7p-sdk] Building static libfreetype.a..."
tar -xf "${DL_DIR}/freetype_2.13.3+dfsg.orig.tar.xz" -C "${SRC_DIR}"
FT_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'freetype-*' | head -n 1)"
meson setup "${SRC_DIR}/build-freetype" "${FT_SRC}" \
    --cross-file "${SRC_DIR}/x7p-cross.meson" \
    --prefix="${DEPS_DIR}" \
    --libdir=lib \
    -Ddefault_library=static \
    -Dbuildtype=release \
    -Dzlib=system \
    -Dpng=enabled \
    -Dharfbuzz=disabled \
    -Dbzip2=disabled \
    -Dbrotli=disabled \
    -Dtests=disabled >/dev/null
ninja -C "${SRC_DIR}/build-freetype" install >/dev/null

# --- 5. Cross-compile static Pixman 0.42.2 (AArch64 NEON) ---
echo "[x7p-sdk] Building static libpixman-1.a (AArch64 NEON)..."
tar -xf "${DL_DIR}/pixman_0.42.2.orig.tar.gz" -C "${SRC_DIR}"
PIX_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'pixman-*' | head -n 1)"
meson setup "${SRC_DIR}/build-pixman" "${PIX_SRC}" \
    --cross-file "${SRC_DIR}/x7p-cross.meson" \
    --prefix="${DEPS_DIR}" \
    --libdir=lib \
    -Ddefault_library=static \
    -Dbuildtype=release \
    -Da64-neon=enabled \
    -Dgtk=disabled \
    -Dlibpng=disabled \
    -Dopenmp=disabled \
    -Dtests=disabled >/dev/null
ninja -C "${SRC_DIR}/build-pixman" install >/dev/null

# --- 6. Cross-compile static Cairo 1.18.4 (FreeType + PNG + Zlib, NO Fontconfig/X11/XCB) ---
echo "[x7p-sdk] Building static libcairo.a (no fontconfig, no X11)..."
tar -xf "${DL_DIR}/cairo_1.18.4.orig.tar.xz" -C "${SRC_DIR}"
CAIRO_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'cairo-*' | head -n 1)"
meson setup "${SRC_DIR}/build-cairo" "${CAIRO_SRC}" \
    --cross-file "${SRC_DIR}/x7p-cross.meson" \
    --prefix="${DEPS_DIR}" \
    --libdir=lib \
    -Ddefault_library=static \
    -Dbuildtype=release \
    -Dfreetype=enabled \
    -Dfontconfig=disabled \
    -Dpng=enabled \
    -Dzlib=enabled \
    -Dxlib=disabled \
    -Dxcb=disabled \
    -Dxlib-xcb=disabled \
    -Dtee=disabled \
    -Dglib=disabled \
    -Dlzo=disabled \
    -Dspectre=disabled \
    -Dsymbol-lookup=disabled \
    -Dtests=disabled \
    -Dgtk_doc=false >/dev/null
ninja -C "${SRC_DIR}/build-cairo" install >/dev/null

rm -rf "${SRC_DIR}"
GPU_AMR_ZIP="${X7P_GPU_AMR_ZIP:-${ROOT_DIR}/../8001237796221269.1_1_2.amr.zip}"
if [ -f "${GPU_AMR_ZIP}" ]; then
    X7P_GPU_AMR_ZIP="${GPU_AMR_ZIP}" X7P_DEPS_DIR="${DEPS_DIR}" X7P_SYSROOT="${SYSROOT}" \
        "${ROOT_DIR}/scripts/stage-x7p-gpu-runtime.sh"
fi
touch "${STAMP_FILE}"
echo "[x7p-sdk] Complete! Static archives in ${DEPS_DIR}/lib:"
ls -lh "${DEPS_DIR}/lib/"*.a
