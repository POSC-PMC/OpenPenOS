#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Deploy Denial Desktop Ecosystem onto an ADB-connected OpenPenOS dictionary pen
# into /mnt/userdisk/denial, keeping GPLv3 binaries isolated from the base rootfs.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_DIR="${ROOT_DIR}/build/denial-cache"
DEB_CACHE_DIR="${ROOT_DIR}/build/denial-host-debs"
PANFROST_DEB_DIR="${ROOT_DIR}/build/denial-panfrost-debs"
ROOTFS_STAGE="${ROOT_DIR}/build/debian-rootfs"
SESSION_BIN="${ROOT_DIR}/build/openpen-denial-aarch64/openpenos-denial-session"
OVERLAY_DIR="${ROOT_DIR}/services/openpen-denial/overlay"
DESKTOP_CLI="${ROOT_DIR}/services/openpen-denial/openpenos-desktop"

APPS="${DENIAL_APPS:-localsend,yeteasemusic}"
ADB="${ADB:-adb}"

mkdir -p "${CACHE_DIR}"

echo "[1/6] Building OpenPenOS Denial session supervisor..."
make -C "${ROOT_DIR}/services/openpen-denial"

echo "[2/6] Checking ADB connection to OpenPenOS device..."
DEV_INFO="$("${ADB}" shell 'printf "%s\n%s\n%s\n" "$(uname -m)" "$(uname -r)" "$(tr "\0" "\n" </proc/device-tree/compatible | head -n 1)"' | tr -d '\r')"
DEV_ARCH="$(printf '%s\n' "${DEV_INFO}" | sed -n '1p')"
DEV_KERNEL="$(printf '%s\n' "${DEV_INFO}" | sed -n '2p')"
DEV_COMPAT="$(printf '%s\n' "${DEV_INFO}" | sed -n '3p')"

if [ "${DEV_ARCH}" != "aarch64" ] || [ -z "${DEV_KERNEL}" ] || [ -z "${DEV_COMPAT}" ]; then
    echo "ERROR: Connected device is not an aarch64 OpenPenOS target (${DEV_INFO})" >&2
    exit 1
fi
PROFILE_ID="openpenos-$(echo "${DEV_COMPAT}" | tr ',_' '--')"
echo "      Target: arch=${DEV_ARCH}, kernel=${DEV_KERNEL}, compatible=${DEV_COMPAT} -> profile=${PROFILE_ID}"

echo "[3/6] Resolving upstream Denial release manifest & composing OpenPenOS packages..."
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

python3 - "${CACHE_DIR}" "${WORK_DIR}" "${OVERLAY_DIR}" "${SESSION_BIN}" \
          "${PROFILE_ID}" "${DEV_ARCH}" "${DEV_KERNEL}" "${DEV_COMPAT}" "${APPS}" << 'PY'
import gzip, hashlib, io, json, os, shutil, ssl, tarfile, urllib.request
from pathlib import Path

(cache_dir, work_dir, overlay_dir, session_bin,
 profile_id, dev_arch, dev_kernel, dev_compat, apps_csv) = [
    Path(x) if i < 4 else x for i, x in enumerate(__import__("sys").argv[1:])
]

resolve_url = (
    "https://cb.tesbin.top/denial/v1/resolve"
    "?arch=aarch64&kernel=5.10.160&protocol=1&compatible=rockchip%2Crk3562-orange-v10"
)
manifest_cache = cache_dir / "upstream-orange-resolve.json"
try:
    with urllib.request.urlopen(resolve_url, timeout=15) as resp:
        raw_manifest = resp.read()
    manifest_cache.write_bytes(raw_manifest)
except Exception as exc:
    if not manifest_cache.exists():
        raise RuntimeError(f"Cannot fetch upstream manifest and no cache found: {exc}")
    raw_manifest = manifest_cache.read_bytes()

reply = json.loads(raw_manifest)
block = reply["block"] if isinstance(reply["block"], dict) else json.loads(reply["block"])
mirrors = reply["mirrors"]
parts_by_name = {p["name"]: dict(p) for p in block["parts"]}

selected_apps = []
if apps_csv.strip() and apps_csv.strip() != "none":
    if apps_csv.strip() == "all":
        selected_apps = [a["part"] for a in block["apps"]]
    else:
        selected_apps = [x.strip() for x in apps_csv.split(",") if x.strip()]

needed = {"shared", "runtime", "desktop", "program"}
for app_id in selected_apps:
    if app_id not in parts_by_name:
        raise SystemExit(f"Unknown Denial app '{app_id}'")
    needed.add(app_id)

# Transitively include component dependencies
changed = True
while changed:
    changed = False
    for name in list(needed):
        for dep in parts_by_name[name].get("requires", []):
            if dep not in needed:
                needed.add(dep)
                changed = True

def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(262144), b""):
            h.update(chunk)
    return h.hexdigest()

def ensure_downloaded(part: dict) -> Path:
    dest = cache_dir / f"{part['hash']}.tar.gz"
    if dest.exists() and dest.stat().st_size == part["size"] and sha256_file(dest) == part["hash"]:
        print(f"      [cached] {part['name']} ({part['size']/1e6:.1f} MB)")
        return dest
    # Download from HTTPS mirror (prefer standard TLS mirrors first)
    ordered_mirrors = sorted(mirrors, key=lambda m: 1 if m.get("pin") else 0)
    for m in ordered_mirrors:
        if m.get("pin"):
            continue
        url = m["url"].rstrip("/") + "/" + part["hash"] + ".tar.gz"
        print(f"      [fetch]  {part['name']} ({part['size']/1e6:.1f} MB) <- {url}", flush=True)
        tmp = dest.with_suffix(".part")
        with urllib.request.urlopen(url, timeout=300) as resp, open(tmp, "wb") as out:
            h = hashlib.sha256()
            size = 0
            while True:
                chunk = resp.read(262144)
                if not chunk:
                    break
                out.write(chunk)
                h.update(chunk)
                size += len(chunk)
        if size != part["size"] or h.hexdigest() != part["hash"]:
            tmp.unlink(missing_ok=True)
            raise RuntimeError(f"Checksum mismatch downloading {part['name']}")
        tmp.rename(dest)
        return dest
    raise RuntimeError(f"No reachable mirror for {part['name']}")

for name in [p["name"] for p in block["parts"] if p["name"] in needed]:
    ensure_downloaded(parts_by_name[name])

# Build OpenPenOS-adapted 'program' archive from upstream 'program'
prog_unpack = work_dir / "program-src"
prog_unpack.mkdir()
with tarfile.open(cache_dir / f"{parts_by_name['program']['hash']}.tar.gz", "r:gz") as tf:
    tf.extractall(prog_unpack)

tree = prog_unpack / "tree"
for fname in ("run-denial-openpenos.sh", "desktop-app.sh", "openpenos-denial-system.sh",
              "openpenos-denial-volume.sh", "prepare-device.sh"):
    shutil.copy2(overlay_dir / fname, tree / fname)
    os.chmod(tree / fname, 0o755)

(tree / "run-denial.sh").write_text(
    "#!/bin/bash\nexec /bin/bash \"$(dirname \"$0\")/run-denial-openpenos.sh\" \"$@\"\n",
    encoding="utf-8",
)
os.chmod(tree / "run-denial.sh", 0o755)

shutil.copy2(session_bin, tree / "display-session")
os.chmod(tree / "display-session", 0o755)

shutil.copy2(overlay_dir / "install-profile.conf", tree / "app-center" / "install-profile.conf")
shutil.copy2(overlay_dir / "install-online.sh", tree / "app-center" / "install-online.sh")
os.chmod(tree / "app-center" / "install-online.sh", 0o755)
(tree / "openpenos-release-version").write_text(f"{block['version']}-openpenos\n", encoding="utf-8")

# Recompute checksums for program-src (respecting any shared-links)
linked = {}
sl_path = prog_unpack / "shared-links"
if sl_path.exists():
    kept_lines = []
    for line in sl_path.read_text(encoding="utf-8").splitlines():
        key, rel = line.split("\t")
        target = tree / rel
        if target.exists() or target.is_symlink():
            # Overridden by materialized file in tree
            continue
        linked[rel] = key
        kept_lines.append(line)
    if kept_lines:
        sl_path.write_text("\n".join(kept_lines) + "\n", encoding="utf-8")
    else:
        sl_path.unlink()

sums = {}
for p in sorted(tree.rglob("*")):
    if not p.is_symlink() and p.is_file():
        sums[p.relative_to(prog_unpack).as_posix()] = sha256_file(p)
for rel, key in linked.items():
    sums["tree/" + rel] = key[:64]

(prog_unpack / "checksums").write_text(
    "".join(f"{digest}  {rel}\n" for rel, digest in sorted(sums.items())),
    encoding="utf-8",
)

prog_tar = work_dir / "program-openpenos.tar.gz"
with open(prog_tar, "wb") as raw_out:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw_out, mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w") as tf:
            for item in sorted(prog_unpack.rglob("*")):
                arcname = item.relative_to(prog_unpack).as_posix()
                tf.add(item, arcname=arcname, recursive=False)

prog_hash = sha256_file(prog_tar)
prog_size = prog_tar.stat().st_size
shutil.copy2(prog_tar, cache_dir / f"{prog_hash}.tar.gz")

# Compose OpenPenOS release block (dropping proprietary gpu-orange)
new_parts = []
for p in block["parts"]:
    if p["name"] == "gpu-orange":
        continue
    entry = dict(p)
    if entry["name"] == "program":
        entry["hash"] = prog_hash
        entry["size"] = prog_size
    new_parts.append(entry)

new_block = {
    "apps": block["apps"],
    "arch": dev_arch,
    "compatible": dev_compat,
    "kernel": dev_kernel,
    "parts": new_parts,
    "previous": "0" * 64,
    "profile": profile_id,
    "protocol": 1,
    "sequence": 1,
    "version": block["version"],
}
block_bytes = json.dumps(new_block, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
block_hash = hashlib.sha256(block_bytes).hexdigest()

catalog_obj = {
    "block": json.loads(block_bytes.decode("utf-8")),
    "hash": block_hash,
    "launcher": reply["launcher"],
    "mirrors": mirrors,
}
# Encode catalog.json so 'block' raw JSON matches block_hash identically
catalog_text = (
    '{"block":' + block_bytes.decode("utf-8") +
    ',"hash":"' + block_hash + '"' +
    ',"launcher":' + json.dumps(reply["launcher"], ensure_ascii=False, separators=(",", ":")) +
    ',"mirrors":' + json.dumps(mirrors, ensure_ascii=False, separators=(",", ":")) +
    "}\n"
)
(work_dir / "catalog.json").write_text(catalog_text, encoding="utf-8")

# Write installation plan (parts to unpack onto device right now)
install_names = (needed - {"gpu-orange"}) | {"program"}
plan_lines = []
push_list = []
for p in new_parts:
    if p["name"] in install_names:
        plan_lines.append(f"{p['name']} {p['hash']} {p['size']}\n")
        push_list.append(f"{p['name']}\t{p['hash']}\t{p['size']}\n")

(work_dir / "installed.parts").write_text("".join(plan_lines), encoding="utf-8")
(work_dir / "push.tsv").write_text("".join(push_list), encoding="utf-8")
(work_dir / "release.id").write_text(block_hash + "\n", encoding="utf-8")
print(f"      Composed OpenPenOS catalog id={block_hash[:16]}... ({len(push_list)} parts selected)")
PY

echo "[4/6] Installing OpenPenOS desktop switcher, systemd services, Mesa 25 Panfrost & Audio/UPower..."
fetch_chroot_debs() {
    local out_dir="$1"
    local suite="$2"
    shift 2
    local pkgs=("$@")
    [ -x "${ROOTFS_STAGE}/bin/bash" ] || return 0
    mkdir -p "${out_dir}"
    unshare -Urmpf --map-auto bash -c "
        set -euo pipefail
        STAGE='${ROOTFS_STAGE}'
        OUT='${out_dir}'
        cleanup() {
            for mp in \"\$STAGE/dev/null\" \"\$STAGE/dev/zero\" \"\$STAGE/dev/full\" \"\$STAGE/dev/random\" \"\$STAGE/dev/urandom\" \"\$STAGE/dev/tty\" \"\$STAGE/proc\"; do
                umount -lf \"\$mp\" 2>/dev/null || true
            done
            rm -f \"\$STAGE/etc/apt/sources.list.d/denial-bpo.list\"
        }
        trap cleanup EXIT
        if [ '${suite}' = 'bookworm-backports' ]; then
            echo 'deb http://mirrors.tuna.tsinghua.edu.cn/debian bookworm-backports main' > \"\$STAGE/etc/apt/sources.list.d/denial-bpo.list\"
        fi
        cp -f /etc/resolv.conf \"\$STAGE/etc/resolv.conf\"
        mount -t proc proc \"\$STAGE/proc\"
        for d in null zero full random urandom tty; do
            touch \"\$STAGE/dev/\$d\" 2>/dev/null || true
            mount --bind \"/dev/\$d\" \"\$STAGE/dev/\$d\"
        done
        chroot \"\$STAGE\" /usr/bin/env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive \
            apt-get -o APT::Sandbox::User=root update >/dev/null
        rm -f \"\$STAGE/var/cache/apt/archives/\"*.deb
        SUITE_ARGS=()
        [ '${suite}' = 'bookworm-backports' ] && SUITE_ARGS=(-t bookworm-backports)
        chroot \"\$STAGE\" /usr/bin/env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive \
            apt-get -o APT::Sandbox::User=root \"\${SUITE_ARGS[@]}\" install -y --download-only --no-install-recommends ${pkgs[*]} >/dev/null
        cp -f \"\$STAGE/var/cache/apt/archives/\"*.deb \"\$OUT/\"
    "
}

if [ ! -d "${DEB_CACHE_DIR}" ] || ! ls "${DEB_CACHE_DIR}"/pulseaudio_*.deb >/dev/null 2>&1 || ! ls "${DEB_CACHE_DIR}"/locales_*.deb >/dev/null 2>&1; then
    echo "      Fetching Bookworm arm64 PulseAudio, UPower & locales packages..."
    fetch_chroot_debs "${DEB_CACHE_DIR}" "bookworm" pulseaudio pulseaudio-utils pulseaudio-module-bluetooth upower locales
fi

if [ -d "${DEB_CACHE_DIR}" ] && ls "${DEB_CACHE_DIR}"/*.deb >/dev/null 2>&1; then
    HAVE_DEPS="$("${ADB}" shell 'command -v pulseaudio >/dev/null 2>&1 && [ -x /usr/libexec/upowerd ] && [ -x /usr/sbin/locale-gen ] && echo YES || echo NO' </dev/null | tr -d '\r')"
    if [ "${HAVE_DEPS}" != "YES" ]; then
        echo "      Installing PulseAudio, UPower & locales Bookworm arm64 packages..."
        "${ADB}" shell 'mkdir -p /tmp/openpenos-denial-debs' </dev/null
        "${ADB}" push "${DEB_CACHE_DIR}"/*.deb /tmp/openpenos-denial-debs/ >/dev/null
        "${ADB}" shell 'DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/openpenos-denial-debs/*.deb >/tmp/denial-dpkg.log 2>&1 && rm -rf /tmp/openpenos-denial-debs && echo "      [dpkg] OK" || { cat /tmp/denial-dpkg.log; exit 1; }' </dev/null
    fi
fi

"${ADB}" shell '
if [ -x /usr/sbin/locale-gen ] && ! locale -a 2>/dev/null | grep -qi "^zh_CN\.utf8$"; then
    cat > /etc/locale.gen << "EOF"
en_US.UTF-8 UTF-8
zh_CN.UTF-8 UTF-8
EOF
    cat > /etc/default/locale << "EOF"
LANG=zh_CN.UTF-8
LANGUAGE=zh_CN:zh
EOF
    /usr/sbin/locale-gen >/dev/null
fi
' </dev/null

if [ ! -d "${PANFROST_DEB_DIR}" ] || ! ls "${PANFROST_DEB_DIR}"/mesa-libgallium_*.deb >/dev/null 2>&1 || ! ls "${PANFROST_DEB_DIR}"/mesa-vulkan-drivers_*.deb >/dev/null 2>&1 || ! ls "${PANFROST_DEB_DIR}"/libwayland-egl1_*.deb >/dev/null 2>&1; then
    echo "      Fetching bookworm-backports Mesa 25.x Panfrost + PanVK + Wayland EGL arm64 runtime..."
    fetch_chroot_debs "${PANFROST_DEB_DIR}" "bookworm-backports" libgl1-mesa-dri libegl-mesa0 libgbm1 libglx-mesa0 libwayland-egl1 libegl1 libgles2 mesa-vulkan-drivers libvulkan1
fi

cat > "${WORK_DIR}/openpenos-denial.service" << 'EOF'
[Unit]
Description=OpenPenOS Second Desktop: Denial Compositor & Flutter Shell (Panfrost GLES)
After=systemd-user-sessions.service dbus.service openpenos-hw-init.service openpenos-wifi.service
Wants=dbus.service upower.service
Conflicts=openpenos-weston.service openpenos-miniapp.service
OnFailure=openpenos-desktop-fallback.service
StartLimitIntervalSec=25
StartLimitBurst=2

[Service]
Type=simple
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=TZ=Asia/Shanghai
Environment=LANG=zh_CN.UTF-8
Environment=LANGUAGE=zh_CN:zh
ExecStartPre=/usr/local/sbin/openpenos-desktop touch-calibration enable
ExecStart=/bin/sh -c 'cur="$(readlink -f /mnt/userdisk/denial/current)"; exec /bin/bash "$cur/run-denial-openpenos.sh" "$cur" /mnt/userdisk/denial desktop'
ExecStopPost=-/usr/local/sbin/openpenos-desktop touch-calibration disable
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

cat > "${WORK_DIR}/openpenos-desktop-fallback.service" << 'EOF'
[Unit]
Description=OpenPenOS Automatic Fallback to OpenFalcon Desktop on Denial Failure

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/openpenos-desktop switch openfalcon
EOF

cat > "${WORK_DIR}/openpenos-desktop-autostart.service" << 'EOF'
[Unit]
Description=OpenPenOS Default Desktop Environment Autostart Selector
After=systemd-user-sessions.service dbus.service openpenos-hw-init.service openpenos-wifi.service
Wants=dbus.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/openpenos-desktop autostart

[Install]
WantedBy=multi-user.target
EOF

cat > "${WORK_DIR}/openpenos-weston.service" << 'EOF'
[Unit]
Description=OpenPenOS Pure-Black Rotated Weston Compositor (Mali-G52 GLES2)
After=systemd-user-sessions.service dbus.service
Conflicts=openpenos-denial.service

[Service]
Type=simple
Environment=XDG_RUNTIME_DIR=/run/weston
ExecStartPre=/bin/sh -c "mkdir -p -m 0700 /run/weston && rm -f /tmp/weston.log && echo 65 > /sys/class/backlight/backlight/brightness"
ExecStart=/bin/sh -c "exec /usr/bin/weston --backend=drm-backend.so --seat=seat0 --continue-without-input --socket=wayland-0 --tty=1 --config=/etc/xdg/weston/weston.ini --log=/tmp/weston.log </dev/tty1"
Restart=always
RestartSec=1
EOF

"${ADB}" push "${SESSION_BIN}" /usr/local/sbin/openpenos-denial-session >/dev/null
"${ADB}" push "${DESKTOP_CLI}" /usr/local/sbin/openpenos-desktop >/dev/null
"${ADB}" push \
    "${WORK_DIR}/openpenos-denial.service" \
    "${WORK_DIR}/openpenos-desktop-fallback.service" \
    "${WORK_DIR}/openpenos-desktop-autostart.service" \
    "${WORK_DIR}/openpenos-weston.service" \
    /etc/systemd/system/ >/dev/null

"${ADB}" shell '
set -eu
chmod 0755 /usr/local/sbin/openpenos-denial-session /usr/local/sbin/openpenos-desktop
rm -f /etc/systemd/system/multi-user.target.wants/openpenos-weston.service \
      /etc/systemd/system/multi-user.target.wants/openpenos-miniapp.service \
      /etc/systemd/system/multi-user.target.wants/openpenos-denial.service
ln -sf /etc/systemd/system/openpenos-desktop-autostart.service \
       /etc/systemd/system/multi-user.target.wants/openpenos-desktop-autostart.service
systemctl daemon-reload
mkdir -p -m 0700 /mnt/userdisk/denial
mkdir -p /mnt/userdisk/denial/packages /mnt/userdisk/denial/releases /mnt/userdisk/denial/downloads
'

if [ -d "${PANFROST_DEB_DIR}" ] && ls "${PANFROST_DEB_DIR}"/mesa-libgallium_*.deb >/dev/null 2>&1; then
    HAVE_PAN25="$("${ADB}" shell 'test -f /mnt/userdisk/denial/gpu-panfrost/50_mesa.json && test -f /mnt/userdisk/denial/gpu-panfrost/panfrost_icd.json && test -f /mnt/userdisk/denial/gpu-panfrost/usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so && test -f /mnt/userdisk/denial/gpu-panfrost/usr/lib/aarch64-linux-gnu/libwayland-egl.so.1 && ls /mnt/userdisk/denial/gpu-panfrost/usr/lib/aarch64-linux-gnu/libgallium-*.so >/dev/null 2>&1 && echo YES || echo NO' </dev/null | tr -d '\r')"
    if [ "${HAVE_PAN25}" != "YES" ]; then
        echo "      Staging isolated Mesa 25 Panfrost + PanVK runtime into /mnt/userdisk/denial/gpu-panfrost..."
        python3 - "${PANFROST_DEB_DIR}" "${WORK_DIR}/gpu-panfrost.tar.gz" << 'PY'
import io, subprocess, tarfile
from pathlib import Path
import sys
deb_dir, out_tar = Path(sys.argv[1]), Path(sys.argv[2])
stage = out_tar.parent / "mesa-stage"
stage.mkdir(parents=True, exist_ok=True)
for deb in sorted(deb_dir.glob("*.deb")):
    members = subprocess.check_output(["ar", "t", str(deb)]).decode().splitlines()
    data_member = [m for m in members if m.startswith("data.tar")][0]
    raw = subprocess.check_output(["ar", "p", str(deb), data_member])
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:*") as tf:
        tf.extractall(stage)
with tarfile.open(out_tar, "w:gz") as tf:
    tf.add(stage / "usr", arcname="usr")
PY
        "${ADB}" push "${WORK_DIR}/gpu-panfrost.tar.gz" /mnt/userdisk/denial/downloads/gpu-panfrost.tar.gz >/dev/null
        "${ADB}" shell '
            set -eu
            rm -rf /mnt/userdisk/denial/gpu-panfrost
            mkdir -p /mnt/userdisk/denial/gpu-panfrost
            gzip -dc /mnt/userdisk/denial/downloads/gpu-panfrost.tar.gz | tar -xf - -C /mnt/userdisk/denial/gpu-panfrost
            rm -f /mnt/userdisk/denial/downloads/gpu-panfrost.tar.gz
            printf "{\"file_format_version\":\"1.0.0\",\"ICD\":{\"library_path\":\"/mnt/userdisk/denial/gpu-panfrost/usr/lib/aarch64-linux-gnu/libEGL_mesa.so.0\"}}\n" > /mnt/userdisk/denial/gpu-panfrost/50_mesa.json
            printf "{\"file_format_version\":\"1.0.0\",\"ICD\":{\"library_path\":\"/mnt/userdisk/denial/gpu-panfrost/usr/lib/aarch64-linux-gnu/libvulkan_panfrost.so\",\"api_version\":\"1.1.0\"}}\n" > /mnt/userdisk/denial/gpu-panfrost/panfrost_icd.json
        ' </dev/null
    fi
fi

echo "[5/6] Pushing & unpacking content-addressed Denial packages into /mnt/userdisk/denial..."
while IFS=$'\t' read -r NAME HASH SIZE; do
    [ -n "${NAME}" ] || continue
    READY_STATE="$("${ADB}" shell "test -f '/mnt/userdisk/denial/packages/${NAME}-${HASH}/ready' && echo READY || echo MISSING" </dev/null | tr -d '\r')"
    if [ "${READY_STATE}" = "READY" ]; then
        echo "      [on-device] ${NAME}-${HASH:0:12} already unpacked"
        continue
    fi
    echo "      [push+unpack] ${NAME} ($(( SIZE / 1048576 )) MB)..."
    "${ADB}" push "${CACHE_DIR}/${HASH}.tar.gz" "/mnt/userdisk/denial/downloads/${HASH}.part" >/dev/null
    UNPACK_RES="$("${ADB}" shell "
set -eu
ROOT=/mnt/userdisk/denial
PART=\"\${ROOT}/packages/.unpack-${NAME}-\$\$\"
CACHE=\"\${ROOT}/packages/${NAME}-${HASH}\"
rm -rf \"\${PART}\" \"\${CACHE}\"
mkdir -p \"\${PART}\"
gzip -dc \"\${ROOT}/downloads/${HASH}.part\" | tar -xf - -C \"\${PART}\"
if [ -f \"\${PART}/shared-links\" ]; then
    COMMON=\$(ls -d \"\${ROOT}/packages/shared-\"*/tree 2>/dev/null | head -n 1)
    while IFS=\"\$(printf '\t')\" read -r KEY REL; do
        ln \"\${COMMON}/\${KEY}\" \"\${PART}/tree/\${REL}\"
    done < \"\${PART}/shared-links\"
fi
(cd \"\${PART}\" && sha256sum -c checksums >/dev/null)
touch \"\${PART}/ready\"
mv \"\${PART}\" \"\${CACHE}\"
rm -f \"\${ROOT}/downloads/${HASH}.part\"
echo __UNPACK_OK__
" </dev/null | tr -d '\r')"
    case "${UNPACK_RES}" in
        *__UNPACK_OK__*) ;;
        *)
            echo "ERROR unpacking ${NAME}:" >&2
            printf '%s\n' "${UNPACK_RES}" >&2
            exit 1
            ;;
    esac
done < "${WORK_DIR}/push.tsv"

echo "[6/6] Assembling release tree & verifying Flutter AOT isolate on device..."
RELEASE_ID="$(cat "${WORK_DIR}/release.id")"
"${ADB}" push "${WORK_DIR}/catalog.json" "/mnt/userdisk/denial/downloads/catalog.json.stage" >/dev/null
"${ADB}" push "${WORK_DIR}/installed.parts" "/mnt/userdisk/denial/downloads/installed.parts.stage" >/dev/null

cat > "${WORK_DIR}/assemble-denial.sh" << ASSEMBLE_EOF
#!/bin/sh
set -eu
ROOT=/mnt/userdisk/denial
ID='${RELEASE_ID}'
PLAN_HASH=\$(sha256sum "\${ROOT}/downloads/installed.parts.stage" | cut -d' ' -f1)
REL="\${ROOT}/releases/online-\${ID}-\${PLAN_HASH}"
STAGE="\${ROOT}/releases/.stage-\$\$"
rm -rf "\${STAGE}" "\${REL}"
mkdir -p "\${STAGE}"
: > "\${STAGE}/installation.sha256"
while read -r NAME HASH SIZE; do
    [ "\${NAME}" = shared ] && continue
    CACHE="\${ROOT}/packages/\${NAME}-\${HASH}"
    cp -al "\${CACHE}/tree/." "\${STAGE}/"
    sed 's/  tree\//  /' "\${CACHE}/checksums" >> "\${STAGE}/installation.sha256"
done < "\${ROOT}/downloads/installed.parts.stage"
(cd "\${STAGE}" && find . -type l | while IFS= read -r P; do printf '%s\t%s\n' "\${P}" "\$(readlink "\${P}")"; done) > "\${STAGE}/installation.links"
mv -f "\${ROOT}/downloads/catalog.json.stage" "\${STAGE}/catalog.json"
mv -f "\${ROOT}/downloads/installed.parts.stage" "\${STAGE}/installed.parts"
sh "\${STAGE}/prepare-device.sh" "\${STAGE}" "\${ROOT}" "\${ROOT}"
mv "\${STAGE}" "\${REL}"
ln -s "\${REL}" "\${ROOT}/.next_current"
mv -Tf "\${ROOT}/.next_current" "\${ROOT}/current"
touch "\${ROOT}/.migration-complete"
mkdir -p /etc/pam.d /etc/fonts /usr/share/fonts/opentype/noto
cat > /etc/pam.d/denial-nopass << 'PAM_EOF'
#%PAM-1.0
auth    sufficient pam_permit.so
account sufficient pam_permit.so
PAM_EOF
chmod 0644 /etc/pam.d/denial-nopass

cat > /etc/fonts/local.conf << 'FC_EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer>
      <family>Noto Sans SC</family>
      <family>Noto Sans CJK SC</family>
      <family>Noto Sans</family>
      <family>Noto Sans JP</family>
      <family>Noto Sans CJK JP</family>
      <family>Noto Sans KR</family>
      <family>Noto Sans CJK KR</family>
      <family>WenQuanYi Micro Hei</family>
      <family>Noto Sans Symbols</family>
      <family>Noto Sans Symbols 2</family>
      <family>Noto Sans Math</family>
      <family>Noto Color Emoji</family>
    </prefer>
  </alias>
  <alias>
    <family>system-ui</family>
    <prefer>
      <family>Noto Sans SC</family>
      <family>Noto Sans CJK SC</family>
      <family>Noto Sans</family>
      <family>WenQuanYi Micro Hei</family>
      <family>Noto Sans Symbols</family>
      <family>Noto Sans Symbols 2</family>
      <family>Noto Color Emoji</family>
    </prefer>
  </alias>
  <alias>
    <family>serif</family>
    <prefer>
      <family>Noto Sans SC</family>
      <family>Noto Sans CJK SC</family>
      <family>DejaVu Serif</family>
      <family>WenQuanYi Micro Hei</family>
      <family>Noto Color Emoji</family>
    </prefer>
  </alias>
  <alias>
    <family>monospace</family>
    <prefer>
      <family>DejaVu Sans Mono</family>
      <family>Noto Sans SC</family>
      <family>Noto Sans CJK SC</family>
      <family>WenQuanYi Micro Hei</family>
      <family>Noto Color Emoji</family>
    </prefer>
  </alias>
  <alias>
    <family>emoji</family>
    <prefer>
      <family>Noto Color Emoji</family>
    </prefer>
  </alias>
</fontconfig>
FC_EOF
chmod 0644 /etc/fonts/local.conf

# Expose Denial's CJK/Emoji fonts under /usr/share/fonts so Flutter scans them directly
ln -sfn "\${ROOT}/current/runtime/share/fonts/NotoSansCJKsc-Regular.otf" /usr/share/fonts/opentype/noto/NotoSansCJKsc-Regular.otf
ln -sfn "\${ROOT}/current/runtime/share/fonts/NotoColorEmoji.ttf" /usr/share/fonts/opentype/noto/NotoColorEmoji.ttf
if [ -d /mnt/userdisk/.cache_sys/fonts ]; then
    for sf in NotoSansSymbols-Regular.ttf NotoSansSymbols2-Regular.ttf NotoSansMath-Regular.ttf; do
        if [ -r "/mnt/userdisk/.cache_sys/fonts/\${sf}" ]; then
            cp -f "/mnt/userdisk/.cache_sys/fonts/\${sf}" /usr/share/fonts/opentype/noto/
        fi
    done
fi
if [ ! -r /usr/share/fonts/opentype/noto/NotoSansSC-Bold.otf ] && [ -b /dev/mmcblk1p9 ]; then
    RO_MNT=/tmp/openpenos_ro_fonts
    mkdir -p "\${RO_MNT}"
    if mount -o ro /dev/mmcblk1p9 "\${RO_MNT}" 2>/dev/null; then
        for yf in OFL.txt NotoSansSC-Light.otf NotoSansSC-Regular.otf NotoSansSC-Medium.otf NotoSansSC-Bold.otf \
                  NotoSansJP-Regular.otf NotoSansJP-Medium.otf NotoSansKR-Regular.otf NotoSansKR-Medium.otf \
                  NotoSans-Regular.ttf NotoSans-Bold.ttf NotoSans-Italic.ttf NotoSans-BoldItalic.ttf; do
            if [ -r "\${RO_MNT}/usr/share/fonts/youdao/\${yf}" ]; then
                cp -f "\${RO_MNT}/usr/share/fonts/youdao/\${yf}" /usr/share/fonts/opentype/noto/ || true
            fi
        done
        umount "\${RO_MNT}" 2>/dev/null || true
    fi
    rmdir "\${RO_MNT}" 2>/dev/null || true
fi
rm -rf "\${ROOT}/cache/fontconfig"
if command -v fc-cache >/dev/null 2>&1; then
    fc-cache -f /usr/share/fonts || true
elif [ -x "\${ROOT}/current/runtime/system/usr/bin/fc-cache" ]; then
    "\${ROOT}/current/runtime/system/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1" --inhibit-cache \
        --library-path "\${ROOT}/current/runtime/system/usr/lib/aarch64-linux-gnu:\${ROOT}/current/runtime/system/lib/aarch64-linux-gnu" \
        "\${ROOT}/current/runtime/system/usr/bin/fc-cache" -f /usr/share/fonts || true
fi

# Configure 512 MiB ZRAM swap now and persist in openpenos-hw-init.sh for every boot
if [ -b /dev/zram0 ] && ! grep -q '^/dev/zram0 ' /proc/swaps 2>/dev/null; then
    modprobe zram 2>/dev/null || true
    for alg in zstd lzo-rle lzo; do
        if grep -qw "\${alg}" /sys/block/zram0/comp_algorithm 2>/dev/null; then
            echo "\${alg}" > /sys/block/zram0/comp_algorithm 2>/dev/null || true
            break
        fi
    done
    echo 536870912 > /sys/block/zram0/disksize 2>/dev/null || true
    mkswap /dev/zram0 >/dev/null 2>&1 && swapon -p 100 /dev/zram0 2>/dev/null || true
    echo 80 > /proc/sys/vm/swappiness 2>/dev/null || true
    echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true
fi
if [ -f /usr/local/sbin/openpenos-hw-init.sh ] && ! grep -q '/dev/zram0' /usr/local/sbin/openpenos-hw-init.sh; then
    cat >> /usr/local/sbin/openpenos-hw-init.sh << 'ZRAM_EOF'

# Configure 512 MiB ZRAM swap for 1 GB RAM stability
if [ -b /dev/zram0 ] && ! grep -q '^/dev/zram0 ' /proc/swaps 2>/dev/null; then
    modprobe zram 2>/dev/null || true
    for alg in zstd lzo-rle lzo; do
        if grep -qw "\$alg" /sys/block/zram0/comp_algorithm 2>/dev/null; then
            echo "\$alg" > /sys/block/zram0/comp_algorithm 2>/dev/null || true
            break
        fi
    done
    echo 536870912 > /sys/block/zram0/disksize 2>/dev/null || true
    mkswap /dev/zram0 >/dev/null 2>&1 && swapon -p 100 /dev/zram0 2>/dev/null || true
    echo 80 > /proc/sys/vm/swappiness 2>/dev/null || true
    echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true
fi
ZRAM_EOF
fi

# Clear any accidental localsend software-rendering fallback sentinel so Panfrost GLES is used
rm -f "\${ROOT}/config/localsend_app/"*software* "\${ROOT}/data/localsend_app/"*software* 2>/dev/null || true

/bin/bash "\${ROOT}/current/run-denial-openpenos.sh" "\${ROOT}/current" "\${ROOT}" probe
/usr/local/sbin/openpenos-desktop status
echo __ASSEMBLE_OK__
ASSEMBLE_EOF
"${ADB}" push "${WORK_DIR}/assemble-denial.sh" /tmp/openpenos-denial-assemble.sh >/dev/null
ASSEMBLE_RES="$("${ADB}" shell 'sh /tmp/openpenos-denial-assemble.sh; rc=$?; rm -f /tmp/openpenos-denial-assemble.sh; exit $rc' </dev/null | tr -d '\r')"
printf '%s\n' "${ASSEMBLE_RES}"
case "${ASSEMBLE_RES}" in
    *__ASSEMBLE_OK__*) ;;
    *)
        echo "ERROR: Denial release assembly or AOT probe failed on device!" >&2
        exit 1
        ;;
esac

echo "[deploy-denial] Done! Switch desktops anytime via: adb shell openpenos-desktop switch denial"
