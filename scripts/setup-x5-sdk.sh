#!/usr/bin/env bash
set -euo pipefail

# Reproducible Youdao X5 (CV1826 ARMv7 Cortex-A53 32-bit + Buildroot glibc 2.23 / GLIBCXX 3.4.22)
# sysroot and static graphics dependency builder (FreeType + Pixman + Cairo, zero fontconfig/X11/Wayland/DRM/tslib).
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLCHAIN_URL="${TOOLCHAIN_URL:-https://toolchains.bootlin.com/downloads/releases/toolchains/armv7-eabihf/tarballs/armv7-eabihf--glibc--stable-2018.11-1.tar.bz2}"

TOOLCHAIN_DIR="${X5_TOOLCHAIN_DIR:-${ROOT_DIR}/build/x5-toolchain}"
SYSROOT="${X5_SYSROOT:-${ROOT_DIR}/build/x5-sysroot}"
DEPS_DIR="${X5_DEPS_DIR:-${ROOT_DIR}/build/x5-deps}"
DL_DIR="${ROOT_DIR}/build/.dl"
SRC_DIR="${ROOT_DIR}/build/.x5-src"
SCRATCH_X5_STOCK="${X5_STOCK_CACHE:-${ROOT_DIR}/build/.x5-stock-cache}"
OTA_IMG="${X5_OTA_IMG:-${ROOT_DIR}/../images_from_ota/YDPX6-1-OTA.img}"
ADB_SERIAL="${ADB_SERIAL:-}"

DEBIAN_MIRROR="${DEBIAN_MIRROR:-https://mirrors.tuna.tsinghua.edu.cn/debian/pool/main}"

STAMP_FILE="${DEPS_DIR}/.x5_sdk_ready_v1"
if [ -f "${STAMP_FILE}" ] && \
   [ -x "${TOOLCHAIN_DIR}/bin/arm-linux-g++" ] && \
   [ -f "${SYSROOT}/lib/libc.so.6" ] && \
   [ -f "${SYSROOT}/usr/lib/libstdc++.so.6" ] && \
   [ -f "${SYSROOT}/usr/lib/libjpeg.so" ] && \
   [ -f "${SYSROOT}/usr/lib/libpng16.so" ] && \
   [ -f "${SYSROOT}/usr/lib/libz.so" ] && \
   [ -f "${DEPS_DIR}/lib/libcairo.a" ] && \
   [ -f "${DEPS_DIR}/lib/libpixman-1.a" ] && \
   [ -f "${DEPS_DIR}/lib/libfreetype.a" ] && \
   [ -f "${DEPS_DIR}/include/cairo/cairo-ft.h" ] && \
   [ -f "${DEPS_DIR}/include/jpeglib.h" ]; then
    echo "[x5-sdk] Already ready at ${TOOLCHAIN_DIR}, ${SYSROOT}, ${DEPS_DIR}"
    exit 0
fi

mkdir -p "${DL_DIR}" "${SRC_DIR}" "${TOOLCHAIN_DIR}" "${SYSROOT}" "${DEPS_DIR}/include" "${DEPS_DIR}/lib/pkgconfig"

# ---------------------------------------------------------------------------
# 1. Toolchain: extract and relocate Bootlin armv7-eabihf glibc 2018.11-1 (GCC 7.3)
# ---------------------------------------------------------------------------
if [ ! -x "${TOOLCHAIN_DIR}/bin/arm-linux-g++" ]; then
    TAR_PATH="${DL_DIR}/armv7-eabihf--glibc--stable-2018.11-1.tar.bz2"
    if [ ! -s "${TAR_PATH}" ]; then
        echo "[x5-sdk] Downloading Bootlin armv7-eabihf glibc toolchain..."
        curl -fL --retry 3 -o "${TAR_PATH}.tmp" "${TOOLCHAIN_URL}"
        mv -f "${TAR_PATH}.tmp" "${TAR_PATH}"
    fi
    echo "[x5-sdk] Extracting toolchain ${TAR_PATH} -> ${TOOLCHAIN_DIR}..."
    tar -xjf "${TAR_PATH}" --strip-components=1 -C "${TOOLCHAIN_DIR}"
    (cd "${TOOLCHAIN_DIR}" && ./relocate-sdk.sh)
fi

CC="${TOOLCHAIN_DIR}/bin/arm-linux-gcc"
CXX="${TOOLCHAIN_DIR}/bin/arm-linux-g++"
AR="${TOOLCHAIN_DIR}/bin/arm-linux-ar"
RANLIB="${TOOLCHAIN_DIR}/bin/arm-linux-ranlib"
STRIP="${TOOLCHAIN_DIR}/bin/arm-linux-strip"
PKG_CONFIG_REAL="$(command -v pkg-config)"

# ---------------------------------------------------------------------------
# 2. Sysroot: Buildroot base headers/CRT + exact X5 device runtime libraries (glibc 2.23 + GLIBCXX 3.4.22)
# ---------------------------------------------------------------------------
echo "[x5-sdk] Preparing X5 sysroot at ${SYSROOT}..."
rm -rf "${SYSROOT}"
mkdir -p "${SYSROOT}"
cp -a "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/sysroot/." "${SYSROOT}/"

if [ ! -f "${SCRATCH_X5_STOCK}/syslibs/libc.so.6" ] && [ -f "${OTA_IMG}" ]; then
    echo "[x5-sdk] Extracting CV1826 ARMv7 runtime libraries from ${OTA_IMG}..."
    mkdir -p "${SCRATCH_X5_STOCK}/syslibs"
    python3 "${ROOT_DIR}/tools/ota-extract.py" extract "${OTA_IMG}" --part system_a --flat --dereference -o "${SCRATCH_X5_STOCK}/syslibs" \
        /lib/ld-2.23.so /lib/libc.so.6 /lib/libm.so.6 /lib/libdl.so.2 \
        /lib/libpthread.so.0 /lib/librt.so.1 /lib/libgcc_s.so.1 \
        /lib/libatomic.so.1 /lib/libstdc++.so.6 \
        /usr/lib/libpng16.so /usr/lib/libjpeg.so /usr/lib/libz.so /usr/lib/libcurl.so
fi

fetch_x5_lib() {
    local remote_path="$1"
    local local_dest="$2"
    local cache_hint="$3"
    local adb_cmd=(adb)
    if [ -n "${ADB_SERIAL}" ]; then
        adb_cmd=(adb -s "${ADB_SERIAL}")
    fi
    if [ -n "${cache_hint}" ] && [ -s "${cache_hint}" ]; then
        cp -fL "${cache_hint}" "${local_dest}"
        return 0
    fi
    if command -v adb >/dev/null 2>&1 && "${adb_cmd[@]}" get-state >/dev/null 2>&1; then
        "${adb_cmd[@]}" pull "${remote_path}" "${local_dest}" >/dev/null
        return 0
    fi
    echo "[x5-sdk] ERROR: Missing ${remote_path} (neither cached at '${cache_hint}' nor reachable via ADB${ADB_SERIAL:+ ${ADB_SERIAL}})" >&2
    return 1
}

rm -f "${SYSROOT}/lib/ld-"*.so "${SYSROOT}/lib/ld-linux-armhf.so.3" \
      "${SYSROOT}/lib/libc-"*.so "${SYSROOT}/lib/libc.so.6" \
      "${SYSROOT}/lib/libm-"*.so "${SYSROOT}/lib/libm.so.6" \
      "${SYSROOT}/lib/libdl-"*.so "${SYSROOT}/lib/libdl.so.2" \
      "${SYSROOT}/lib/libpthread-"*.so "${SYSROOT}/lib/libpthread.so.0" \
      "${SYSROOT}/lib/librt-"*.so "${SYSROOT}/lib/librt.so.1" \
      "${SYSROOT}/lib/libstdc++.so"* "${SYSROOT}/usr/lib/libstdc++.so"*

fetch_x5_lib "/lib/ld-2.23.so" "${SYSROOT}/lib/ld-2.23.so" "${SCRATCH_X5_STOCK}/syslibs/ld-2.23.so"
chmod 0755 "${SYSROOT}/lib/ld-2.23.so"
ln -sfn ld-2.23.so "${SYSROOT}/lib/ld-linux-armhf.so.3"

fetch_x5_lib "/lib/libc-2.23.so" "${SYSROOT}/lib/libc-2.23.so" "${SCRATCH_X5_STOCK}/syslibs/libc.so.6"
chmod 0755 "${SYSROOT}/lib/libc-2.23.so"
ln -sfn libc-2.23.so "${SYSROOT}/lib/libc.so.6"

fetch_x5_lib "/lib/libm-2.23.so" "${SYSROOT}/lib/libm-2.23.so" "${SCRATCH_X5_STOCK}/syslibs/libm.so.6"
chmod 0755 "${SYSROOT}/lib/libm-2.23.so"
ln -sfn libm-2.23.so "${SYSROOT}/lib/libm.so.6"
ln -sfn ../../lib/libm.so.6 "${SYSROOT}/usr/lib/libm.so"

fetch_x5_lib "/lib/libdl-2.23.so" "${SYSROOT}/lib/libdl-2.23.so" "${SCRATCH_X5_STOCK}/syslibs/libdl.so.2"
chmod 0755 "${SYSROOT}/lib/libdl-2.23.so"
ln -sfn libdl-2.23.so "${SYSROOT}/lib/libdl.so.2"
ln -sfn ../../lib/libdl.so.2 "${SYSROOT}/usr/lib/libdl.so"

fetch_x5_lib "/lib/libpthread-2.23.so" "${SYSROOT}/lib/libpthread-2.23.so" "${SCRATCH_X5_STOCK}/syslibs/libpthread.so.0"
chmod 0755 "${SYSROOT}/lib/libpthread-2.23.so"
ln -sfn libpthread-2.23.so "${SYSROOT}/lib/libpthread.so.0"

fetch_x5_lib "/lib/librt-2.23.so" "${SYSROOT}/lib/librt-2.23.so" "${SCRATCH_X5_STOCK}/syslibs/librt.so.1"
chmod 0755 "${SYSROOT}/lib/librt-2.23.so"
ln -sfn librt-2.23.so "${SYSROOT}/lib/librt.so.1"
ln -sfn ../../lib/librt.so.1 "${SYSROOT}/usr/lib/librt.so"

fetch_x5_lib "/lib/libgcc_s.so.1" "${SYSROOT}/lib/libgcc_s.so.1" "${SCRATCH_X5_STOCK}/syslibs/libgcc_s.so.1"
cp -f "${SYSROOT}/lib/libgcc_s.so.1" "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/lib/libgcc_s.so.1"

fetch_x5_lib "/lib/libatomic.so.1.2.0" "${SYSROOT}/lib/libatomic.so.1.2.0" "${SCRATCH_X5_STOCK}/syslibs/libatomic.so.1"
ln -sfn libatomic.so.1.2.0 "${SYSROOT}/lib/libatomic.so.1"
ln -sfn ../../lib/libatomic.so.1 "${SYSROOT}/usr/lib/libatomic.so"

# Replace /lib, /usr/lib, AND toolchain-internal libstdc++.so.6 with X5's exact libstdc++.so.6.0.22 (GLIBCXX_3.4.22)
fetch_x5_lib "/lib/libstdc++.so.6.0.22" "${SYSROOT}/usr/lib/libstdc++.so.6.0.22" "${SCRATCH_X5_STOCK}/syslibs/libstdc++.so.6"
chmod 0755 "${SYSROOT}/usr/lib/libstdc++.so.6.0.22"
ln -sfn libstdc++.so.6.0.22 "${SYSROOT}/usr/lib/libstdc++.so.6"
ln -sfn libstdc++.so.6 "${SYSROOT}/usr/lib/libstdc++.so"
cp -f "${SYSROOT}/usr/lib/libstdc++.so.6.0.22" "${SYSROOT}/lib/libstdc++.so.6.0.22"
ln -sfn libstdc++.so.6.0.22 "${SYSROOT}/lib/libstdc++.so.6"
rm -f "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/lib/libstdc++.so"* "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/lib/libstdc++.la"
cp -f "${SYSROOT}/usr/lib/libstdc++.so.6.0.22" "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/lib/libstdc++.so.6.0.22"
ln -sfn libstdc++.so.6.0.22 "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/lib/libstdc++.so.6"
ln -sfn libstdc++.so.6 "${TOOLCHAIN_DIR}/arm-buildroot-linux-gnueabihf/lib/libstdc++.so"

fetch_x5_lib "/usr/lib/libpng16.so.16.37.0" "${SYSROOT}/usr/lib/libpng16.so.16.37.0" "${SCRATCH_X5_STOCK}/syslibs/libpng16.so"
ln -sfn libpng16.so.16.37.0 "${SYSROOT}/usr/lib/libpng16.so.16"
ln -sfn libpng16.so.16 "${SYSROOT}/usr/lib/libpng16.so"
ln -sfn libpng16.so "${SYSROOT}/usr/lib/libpng.so"

fetch_x5_lib "/usr/lib/libjpeg.so.8.2.2" "${SYSROOT}/usr/lib/libjpeg.so.8.2.2" "${SCRATCH_X5_STOCK}/syslibs/libjpeg.so"
ln -sfn libjpeg.so.8.2.2 "${SYSROOT}/usr/lib/libjpeg.so.8"
ln -sfn libjpeg.so.8 "${SYSROOT}/usr/lib/libjpeg.so"

fetch_x5_lib "/usr/lib/libz.so.1.2.11" "${SYSROOT}/usr/lib/libz.so.1.2.11" "${SCRATCH_X5_STOCK}/syslibs/libz.so"
ln -sfn libz.so.1.2.11 "${SYSROOT}/usr/lib/libz.so.1"
ln -sfn libz.so.1 "${SYSROOT}/usr/lib/libz.so"

fetch_x5_lib "/usr/lib/libcurl.so.4.7.0" "${SYSROOT}/usr/lib/libcurl.so.4.7.0" "${SCRATCH_X5_STOCK}/syslibs/libcurl.so"
ln -sfn libcurl.so.4.7.0 "${SYSROOT}/usr/lib/libcurl.so.4"
ln -sfn libcurl.so.4 "${SYSROOT}/usr/lib/libcurl.so"

# Rewrite GNU ld scripts in usr/lib so linker works cleanly both with --sysroot and with -L/${SYSROOT}/...
cat > "${SYSROOT}/usr/lib/libc.so" << 'EOF'
OUTPUT_FORMAT(elf32-littlearm)
GROUP ( libc.so.6 libc_nonshared.a AS_NEEDED ( ld-linux-armhf.so.3 ) )
EOF

cat > "${SYSROOT}/usr/lib/libpthread.so" << 'EOF'
OUTPUT_FORMAT(elf32-littlearm)
GROUP ( libpthread.so.0 libpthread_nonshared.a )
EOF

# ---------------------------------------------------------------------------
# 3. Download upstream tarballs & stage headers / static libraries in DEPS_DIR
# ---------------------------------------------------------------------------
dl_pkg() {
    local subpath="$1"
    local filename
    filename="$(basename "${subpath}")"
    local local_name="${filename//%2B/+}"
    if [ ! -s "${DL_DIR}/${local_name}" ]; then
        echo "[x5-sdk] Downloading ${local_name}..."
        curl -fsSL --retry 2 -o "${DL_DIR}/${local_name}.tmp" "${DEBIAN_MIRROR}/${subpath}"
        mv -f "${DL_DIR}/${local_name}.tmp" "${DL_DIR}/${local_name}"
    fi
}

dl_pkg "z/zlib/zlib_1.2.11.dfsg.orig.tar.gz"
dl_pkg "libp/libpng1.6/libpng1.6_1.6.37.orig.tar.gz"
dl_pkg "libj/libjpeg-turbo/libjpeg-turbo_2.1.5.orig.tar.gz"
dl_pkg "f/freetype/freetype_2.13.3+dfsg.orig.tar.xz"
dl_pkg "p/pixman/pixman_0.42.2.orig.tar.gz"
dl_pkg "c/cairo/cairo_1.18.4.orig.tar.xz"

rm -rf "${SRC_DIR}"/*

CPU_FLAGS="-mcpu=cortex-a53 -mfpu=neon-fp-armv8 -mfloat-abi=hard"

# --- zlib headers + pkg-config (link dynamically against SYSROOT libz.so.1) ---
tar -xf "${DL_DIR}/zlib_1.2.11.dfsg.orig.tar.gz" -C "${SRC_DIR}"
ZLIB_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'zlib-*' | head -n 1)"
(
    cd "${ZLIB_SRC}"
    CHOST=arm-linux CC="${CC}" AR="${AR}" RANLIB="${RANLIB}" \
        CFLAGS="--sysroot=${SYSROOT} -O2 -fPIC ${CPU_FLAGS}" \
        ./configure --prefix="${DEPS_DIR}" --shared >/dev/null
    cp -f zlib.h zconf.h "${DEPS_DIR}/include/"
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
)

# --- libpng16 headers + pkg-config (link dynamically against SYSROOT libpng16.so.16) ---
tar -xf "${DL_DIR}/libpng1.6_1.6.37.orig.tar.gz" -C "${SRC_DIR}"
PNG_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'libpng*' | head -n 1)"
(
    cmake -S "${PNG_SRC}" -B "${SRC_DIR}/build-png" \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_SYSTEM_NAME=Linux \
        -DCMAKE_SYSTEM_PROCESSOR=arm \
        -DCMAKE_C_COMPILER="${CC}" \
        -DCMAKE_SYSROOT="${SYSROOT}" \
        -DCMAKE_INSTALL_PREFIX="${DEPS_DIR}" \
        -DCMAKE_C_FLAGS="-O2 -fPIC ${CPU_FLAGS}" \
        -DZLIB_INCLUDE_DIR="${DEPS_DIR}/include" \
        -DZLIB_LIBRARY="${SYSROOT}/usr/lib/libz.so" \
        -DPNG_SHARED=ON \
        -DPNG_STATIC=OFF \
        -DPNG_TESTS=OFF \
        -DPNG_HARDWARE_OPTIMIZATIONS=OFF >/dev/null
    cmake --build "${SRC_DIR}/build-png" --target genfiles --parallel >/dev/null 2>&1 || \
        cp -f "${PNG_SRC}/scripts/pnglibconf.h.prebuilt" "${SRC_DIR}/build-png/pnglibconf.h"
    mkdir -p "${DEPS_DIR}/include/libpng16"
    cp -f "${PNG_SRC}/png.h" "${PNG_SRC}/pngconf.h" "${SRC_DIR}/build-png/pnglibconf.h" "${DEPS_DIR}/include/libpng16/"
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
)

# --- libjpeg-turbo headers (-DWITH_JPEG8=ON so JPEG_LIB_VERSION == 80, sizeof(jpeg_decompress_struct) == 488) ---
tar -xf "${DL_DIR}/libjpeg-turbo_2.1.5.orig.tar.gz" -C "${SRC_DIR}"
JPEG_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'libjpeg-turbo-*' | head -n 1)"
cmake -S "${JPEG_SRC}" -B "${SRC_DIR}/build-jpeg" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_SYSTEM_NAME=Linux \
    -DCMAKE_SYSTEM_PROCESSOR=arm \
    -DCMAKE_C_COMPILER="${CC}" \
    -DCMAKE_SYSROOT="${SYSROOT}" \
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
_Static_assert(JPEG_LIB_VERSION == 80, "Expected JPEG_LIB_VERSION == 80 for X5 libjpeg.so.8");
_Static_assert(sizeof(struct jpeg_decompress_struct) == 488, "Expected 32-bit jpeg_decompress_struct == 488 bytes");
int main(void) { return 0; }
EOF
"${CC}" --sysroot="${SYSROOT}" -I"${DEPS_DIR}/include" -c "${SRC_DIR}/chk_jpeg_abi.c" -o "${SRC_DIR}/chk_jpeg_abi.o"
echo "[x5-sdk] Verified X5 libjpeg.so.8 header ABI (JPEG_LIB_VERSION=80, sizeof=488)."

# --- Common Meson cross-file and pkg-config wrapper ---
ARCH_FLAGS="'-O2', '-fPIC', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections', '-mcpu=cortex-a53', '-mfpu=neon-fp-armv8', '-mfloat-abi=hard', '--sysroot=${SYSROOT}'"
cat > "${SRC_DIR}/pkg-config-x5.sh" << EOF
#!/usr/bin/env bash
export PKG_CONFIG_SYSROOT_DIR=""
export PKG_CONFIG_LIBDIR="${DEPS_DIR}/lib/pkgconfig"
export PKG_CONFIG_PATH="${DEPS_DIR}/lib/pkgconfig"
exec "${PKG_CONFIG_REAL}" "\$@"
EOF
chmod +x "${SRC_DIR}/pkg-config-x5.sh"

cat > "${SRC_DIR}/x5-cross.meson" << EOF
[binaries]
c = '${CC}'
cpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
pkg-config = '${SRC_DIR}/pkg-config-x5.sh'

[built-in options]
c_args = [${ARCH_FLAGS}]
cpp_args = [${ARCH_FLAGS}]
c_link_args = ['--sysroot=${SYSROOT}', '-L${SYSROOT}/usr/lib', '-L${SYSROOT}/lib', '-Wl,-rpath-link,${SYSROOT}/usr/lib:${SYSROOT}/lib']
cpp_link_args = ['--sysroot=${SYSROOT}', '-L${SYSROOT}/usr/lib', '-L${SYSROOT}/lib', '-Wl,-rpath-link,${SYSROOT}/usr/lib:${SYSROOT}/lib']

[properties]
sys_root = '${SYSROOT}'

[host_machine]
system = 'linux'
cpu_family = 'arm'
cpu = 'cortex-a53'
endian = 'little'
EOF

# --- 4. Cross-compile static FreeType 2.13.3 ---
echo "[x5-sdk] Building static libfreetype.a..."
tar -xf "${DL_DIR}/freetype_2.13.3+dfsg.orig.tar.xz" -C "${SRC_DIR}"
FT_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'freetype-*' | head -n 1)"
meson setup "${SRC_DIR}/build-freetype" "${FT_SRC}" \
    --cross-file "${SRC_DIR}/x5-cross.meson" \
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

# --- 5. Cross-compile static Pixman 0.42.2 ---
echo "[x5-sdk] Building static libpixman-1.a (ARMv7 SIMD + NEON)..."
tar -xf "${DL_DIR}/pixman_0.42.2.orig.tar.gz" -C "${SRC_DIR}"
PIX_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'pixman-*' | head -n 1)"
meson setup "${SRC_DIR}/build-pixman" "${PIX_SRC}" \
    --cross-file "${SRC_DIR}/x5-cross.meson" \
    --prefix="${DEPS_DIR}" \
    --libdir=lib \
    -Ddefault_library=static \
    -Dbuildtype=release \
    -Darm-simd=enabled \
    -Dneon=enabled \
    -Dgtk=disabled \
    -Dlibpng=disabled \
    -Dopenmp=disabled \
    -Dtests=disabled >/dev/null
ninja -C "${SRC_DIR}/build-pixman" install >/dev/null

# --- 6. Cross-compile static Cairo 1.18.4 (FreeType + PNG + Zlib, NO Fontconfig/X11/XCB) ---
echo "[x5-sdk] Building static libcairo.a (no fontconfig, no X11)..."
tar -xf "${DL_DIR}/cairo_1.18.4.orig.tar.xz" -C "${SRC_DIR}"
CAIRO_SRC="$(find "${SRC_DIR}" -maxdepth 1 -type d -name 'cairo-*' | head -n 1)"
meson setup "${SRC_DIR}/build-cairo" "${CAIRO_SRC}" \
    --cross-file "${SRC_DIR}/x5-cross.meson" \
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
touch "${STAMP_FILE}"
echo "[x5-sdk] Complete! Static archives in ${DEPS_DIR}/lib:"
ls -lh "${DEPS_DIR}/lib/"*.a
