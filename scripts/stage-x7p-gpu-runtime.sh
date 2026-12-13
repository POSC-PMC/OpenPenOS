#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Stages the Mali-G52 + Weston 10 Wayland runtime (`build/x7p-gpu-runtime`) and
# X7P cross-compile Wayland/EGL/GLES2 headers & link libs (`build/x7p-deps`)
# from the reference browser AMR package without committing proprietary binaries to git.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

X7P_GPU_AMR_ZIP="${X7P_GPU_AMR_ZIP:-${ROOT_DIR}/../8001237796221269.1_1_2.amr.zip}"
X7P_GPU_RUNTIME_DIR="${X7P_GPU_RUNTIME_DIR:-${ROOT_DIR}/build/x7p-gpu-runtime}"
BOOKWORM_SYSROOT="${BOOKWORM_SYSROOT:-${ROOT_DIR}/build/bookworm-sysroot}"
X7P_DEPS_DIR="${X7P_DEPS_DIR:-${ROOT_DIR}/build/x7p-deps}"
X7P_SYSROOT="${X7P_SYSROOT:-${ROOT_DIR}/build/x7p-sysroot}"

if [ ! -f "${X7P_GPU_AMR_ZIP}" ]; then
    echo "[x7p-gpu-runtime] ERROR: Missing source AMR archive at ${X7P_GPU_AMR_ZIP}" >&2
    exit 1
fi

if [ ! -f "${BOOKWORM_SYSROOT}/usr/include/wayland-client.h" ] || \
   [ ! -e "${BOOKWORM_SYSROOT}/usr/lib/aarch64-linux-gnu/libwayland-egl.so.1" ]; then
    echo "[x7p-gpu-runtime] Ensuring Debian Bookworm arm64 sysroot is ready..."
    "${ROOT_DIR}/scripts/setup-bookworm-sysroot.sh"
fi

echo "[x7p-gpu-runtime] Staging ${X7P_GPU_RUNTIME_DIR} and ${X7P_DEPS_DIR}..."
python3 - "${X7P_GPU_AMR_ZIP}" "${X7P_GPU_RUNTIME_DIR}" "${BOOKWORM_SYSROOT}" "${X7P_DEPS_DIR}" "${X7P_SYSROOT}" <<'PYEOF'
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

amr_zip, rt_dir, bookworm, deps_dir, x7p_sysroot = sys.argv[1:6]

# Build into a staging directory first and swap atomically.
stage_dir = rt_dir + ".staging"
if os.path.exists(stage_dir):
    shutil.rmtree(stage_dir)
os.makedirs(stage_dir, exist_ok=True)

with zipfile.ZipFile(amr_zip, "r") as z:
    names = set(z.namelist())

    def extract_file(src_zip_path: str, dst_rel: str, mode: int):
        if src_zip_path not in names:
            raise FileNotFoundError(f"Missing required entry in {amr_zip}: {src_zip_path}")
        dst_path = os.path.join(stage_dir, dst_rel)
        os.makedirs(os.path.dirname(dst_path), exist_ok=True)
        with z.open(src_zip_path, "r") as rf, open(dst_path, "wb") as wf:
            shutil.copyfileobj(rf, wf)
        os.chmod(dst_path, mode)

    def extract_prefix(src_prefix: str, dst_prefix: str, mode: int, required: bool = True):
        matched = [n for n in sorted(names) if n.startswith(src_prefix) and not n.endswith("/")]
        if required and not matched:
            raise FileNotFoundError(f"Missing required directory/prefix in {amr_zip}: {src_prefix}")
        for n in matched:
            rel = n[len(src_prefix):]
            extract_file(n, os.path.join(dst_prefix, rel), mode)

    # 1. Weston binary & modules
    extract_file("assets/browser-runtime/weston", "bin/weston", 0o755)
    for mod in ("drm-backend.so", "gl-renderer.so", "pen-shell.so"):
        extract_file(f"assets/browser-runtime/modules/{mod}", f"weston-modules/{mod}", 0o755)

    # 2. Kernel modules (5.10.160)
    for ko in ("pen_system_heap.ko", "pen_gpu_power.ko", "pen_gpu_platform.ko", "bifrost_kbase.ko"):
        extract_file(
            f"assets/browser-runtime/gpu/modules/5.10.160/{ko}",
            f"modules/5.10.160/{ko}",
            0o644,
        )

    # 3. Mali userspace blob + wrapper facades
    extract_file("assets/browser-runtime/gpu/mali/helper-build.json", "mali/helper-build.json", 0o644)
    for mlib in (
        "libmali.so.1",
        "libpen-mali-gbm-compat.so",
        "libEGL.so.1",
        "libGLESv2.so.2",
        "libgbm.so.1",
    ):
        extract_file(
            f"assets/browser-runtime/gpu/mali/lib/{mlib}",
            f"mali/lib/{mlib}",
            0o755,
        )

    # 4. Exact transitive Weston/Wayland shared library closure (regular files only, no symlinks)
    weston_libs = (
        "libwayland-client.so.0",
        "libwayland-server.so.0",
        "libexec_weston.so.0",
        "libweston-10.so.0",
        "libweston-desktop-10.so.0",
        "libpixman-1.so.0",
        "libxkbcommon.so.0",
        "libinput.so.10",
        "libevdev.so.2",
        "libmtdev.so.1",
        "libudev.so.1",
        "libffi.so.7",
        "libwacom.so.2",
        "libgudev-1.0.so.0",
        "libgobject-2.0.so.0",
        "libglib-2.0.so.0",
        "libpcre.so.3",
    )
    for wlib in weston_libs:
        extract_file(f"assets/browser-runtime/lib/{wlib}", f"lib/{wlib}", 0o755)

    # 5. libwayland-egl.so.1 copied as dereferenced regular file from bookworm-sysroot
    bw_wl_egl = os.path.realpath(os.path.join(bookworm, "usr/lib/aarch64-linux-gnu/libwayland-egl.so.1"))
    if not os.path.isfile(bw_wl_egl):
        raise FileNotFoundError(f"Missing libwayland-egl.so.1 in {bookworm}")
    wl_egl_dst = os.path.join(stage_dir, "lib/libwayland-egl.so.1")
    shutil.copy2(bw_wl_egl, wl_egl_dst)
    os.chmod(wl_egl_dst, 0o755)

    # 6. XKB data and license/provenance notices
    extract_prefix("assets/browser-runtime/share/X11/xkb/", "share/X11/xkb", 0o644)
    extract_prefix("assets/browser-runtime/share/licenses/mali/", "share/licenses/mali", 0o644)
    extract_prefix("assets/browser-runtime/licenses/", "share/licenses/weston", 0o644)
    extract_prefix("assets/browser-runtime/share/licenses/pen-gpu-kernel/", "share/licenses/pen-gpu-kernel", 0o644)
    extract_prefix("assets/browser-runtime/share/licenses/pen-system-heap/", "share/licenses/pen-system-heap", 0o644)

# 7. Stage Wayland/EGL/GLES2 cross-compile headers and link libs into deps_dir
deps_inc = os.path.join(deps_dir, "include")
deps_lib = os.path.join(deps_dir, "lib")
os.makedirs(deps_inc, exist_ok=True)
os.makedirs(deps_lib, exist_ok=True)

bw_inc = os.path.join(bookworm, "usr/include")
for fname in os.listdir(bw_inc):
    if fname.startswith("wayland-") and fname.endswith(".h"):
        shutil.copy2(os.path.join(bw_inc, fname), os.path.join(deps_inc, fname))
for dname in ("EGL", "GLES2", "KHR"):
    src_d = os.path.join(bw_inc, dname)
    dst_d = os.path.join(deps_inc, dname)
    if not os.path.isdir(src_d):
        raise FileNotFoundError(f"Missing include directory {src_d}")
    if os.path.exists(dst_d):
        shutil.rmtree(dst_d)
    shutil.copytree(src_d, dst_d, symlinks=False)

for src_rel in (
    "mali/lib/libmali.so.1",
    "mali/lib/libEGL.so.1",
    "mali/lib/libGLESv2.so.2",
    "mali/lib/libgbm.so.1",
    "lib/libwayland-client.so.0",
    "lib/libwayland-server.so.0",
    "lib/libwayland-egl.so.1",
    "lib/libffi.so.7",
):
    src_p = os.path.join(stage_dir, src_rel)
    dst_p = os.path.join(deps_lib, os.path.basename(src_p))
    shutil.copy2(src_p, dst_p)
    os.chmod(dst_p, 0o755)

for link_name, target_name in (
    ("libEGL.so", "libEGL.so.1"),
    ("libGLESv2.so", "libGLESv2.so.2"),
    ("libgbm.so", "libgbm.so.1"),
    ("libwayland-client.so", "libwayland-client.so.0"),
    ("libwayland-server.so", "libwayland-server.so.0"),
    ("libwayland-egl.so", "libwayland-egl.so.1"),
):
    lp = os.path.join(deps_lib, link_name)
    if os.path.lexists(lp):
        os.unlink(lp)
    os.symlink(target_name, lp)

# 8. Verify zero symlinks inside gpu-runtime and 100% DT_NEEDED closure
symlinks = []
elf_files = []
for root, dirs, files in os.walk(stage_dir, followlinks=False):
    for d in dirs:
        dp = os.path.join(root, d)
        if os.path.islink(dp):
            symlinks.append(dp)
    for f in files:
        fp = os.path.join(root, f)
        if os.path.islink(fp):
            symlinks.append(fp)
            continue
        rel = os.path.relpath(fp, stage_dir)
        if rel.startswith(("bin/", "mali/lib/", "weston-modules/", "lib/")):
            with open(fp, "rb") as rf:
                if rf.read(4) == b"\x7fELF":
                    elf_files.append(fp)

if symlinks:
    raise RuntimeError(f"Symlinks are disallowed in gpu-runtime: {symlinks}")

avail_libs = set(os.listdir(os.path.join(stage_dir, "mali/lib"))) | set(os.listdir(os.path.join(stage_dir, "lib")))
for sdir in (os.path.join(x7p_sysroot, "usr/lib"), os.path.join(x7p_sysroot, "lib")):
    if os.path.isdir(sdir):
        avail_libs |= set(os.listdir(sdir))

missing = []
for fp in elf_files:
    out = subprocess.check_output(["readelf", "-d", fp], text=True)
    for line in out.splitlines():
        if "(NEEDED)" in line:
            dep = line.split("[", 1)[1].split("]", 1)[0]
            if dep not in avail_libs:
                missing.append((os.path.relpath(fp, stage_dir), dep))

if missing:
    raise RuntimeError(f"Unresolved DT_NEEDED dependencies in x7p-gpu-runtime: {missing}")

if os.path.exists(rt_dir):
    shutil.rmtree(rt_dir)
os.rename(stage_dir, rt_dir)
print(f"[x7p-gpu-runtime] Verified {len(elf_files)} ELFs (0 symlinks, all DT_NEEDED satisfied) at {rt_dir}")
PYEOF
