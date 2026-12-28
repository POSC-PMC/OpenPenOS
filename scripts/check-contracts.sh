#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Fast cross-repo contract & profile invariant checker (<0.5s).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

FAIL=0

check_parity() {
    local a="$1"
    local b="$2"
    if [[ ! -f "$a" ]]; then
        echo "[FAIL] Missing file: $a" >&2
        FAIL=1
        return
    fi
    if [[ ! -f "$b" ]]; then
        echo "[FAIL] Missing file: $b" >&2
        FAIL=1
        return
    fi
    if ! cmp -s "$a" "$b"; then
        echo "[FAIL] Parity drift detected: $a != $b" >&2
        diff -u "$a" "$b" | head -n 40 >&2 || true
        FAIL=1
    else
        echo "[PASS] parity: $a == $b"
    fi
}

check_parity \
    "openfalcon/include/openfalcon/openfalcon_game.h" \
    "openfalcon-sdk/native/include/openfalcon_game.h"

check_parity \
    "openfalcon/src/platform/glibc_229_compat.cpp" \
    "openfalcon-sdk/native/compat/glibc_229_compat.cpp"

check_parity \
    "boards/youdao-p5/openfalcon_profile.json" \
    "openfalcon/profiles/youdao-p5-openpenos.json"

check_parity \
    "boards/youdao-x3s/openfalcon_profile.json" \
    "openfalcon/profiles/youdao-x3s.json"

python3 - << 'PY' || FAIL=1
import glob
import json
import os
import sys

errors = 0
profiles_dir = "openfalcon/profiles"
files = sorted(glob.glob(os.path.join(profiles_dir, "*.json")))
if not files:
    print("[FAIL] No profile JSON files found in openfalcon/profiles/", file=sys.stderr)
    sys.exit(1)

ota_script_path = "openfalcon-hub/scripts/publish-ota.sh"
ota_text = ""
if os.path.isfile(ota_script_path):
    with open(ota_script_path, "r", encoding="utf-8") as f:
        ota_text = f.read()

required_keys = ["boardId", "platformId", "screen", "quirks", "hal"]

for fp in files:
    bn = os.path.basename(fp)
    try:
        with open(fp, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        print(f"[FAIL] Invalid JSON in {fp}: {e}", file=sys.stderr)
        errors += 1
        continue

    if not isinstance(data, dict):
        print(f"[FAIL] {fp}: root must be an object", file=sys.stderr)
        errors += 1
        continue

    for k in required_keys:
        if k not in data:
            print(f"[FAIL] {fp}: missing required key '{k}'", file=sys.stderr)
            errors += 1

    for sk in ("boardId", "platformId"):
        if not isinstance(data.get(sk), str) or not data[sk].strip():
            print(f"[FAIL] {fp}: '{sk}' must be a non-empty string", file=sys.stderr)
            errors += 1

    scr = data.get("screen") or {}
    if not isinstance(scr, dict) or not (scr.get("width", 0) > 0 and scr.get("height", 0) > 0):
        print(f"[FAIL] {fp}: screen.width and screen.height must be > 0", file=sys.stderr)
        errors += 1

    mem = data.get("memory")
    if mem is not None and not isinstance(mem, dict):
        print(f"[FAIL] {fp}: 'memory' must be an object when present", file=sys.stderr)
        errors += 1
    if isinstance(mem, dict) and mem.get("maxIdleBackgroundApps") == 0:
        prot = data.get("protectedResidentAppIds", [])
        if prot:
            print(f"[WARN] {fp}: maxIdleBackgroundApps==0 with non-empty protectedResidentAppIds {prot} (runtime auto-clears)")

    disp = data.get("display")
    if disp is not None and not isinstance(disp, dict):
        print(f"[FAIL] {fp}: 'display' must be an object when present", file=sys.stderr)
        errors += 1

    if ota_text and bn.startswith("youdao-") and bn.endswith("-stock.json"):
        if bn not in ota_text:
            print(f"[FAIL] {fp}: stock profile '{bn}' not referenced in {ota_script_path}", file=sys.stderr)
            errors += 1

if errors:
    sys.exit(1)
print(f"[PASS] [4/5] validated {len(files)} profile JSON files and OTA route coverage")
PY

python3 - << 'PY' || FAIL=1
import glob
import json
import os
import re
import sys

presets_path = "openfalcon-sdk/packages/cli/src/presets.ts"
profiles_dir = "openfalcon/profiles"
if not os.path.isfile(presets_path):
    print(f"[FAIL] [5/5] Missing {presets_path}", file=sys.stderr)
    sys.exit(1)

with open(presets_path, "r", encoding="utf-8") as f:
    src = f.read()

m = re.search(r"export const DEVICE_PRESETS[^=]*=\s*\{(.*?)\n\};", src, re.S)
if not m:
    print(f"[FAIL] [5/5] Could not locate DEVICE_PRESETS object in {presets_path}", file=sys.stderr)
    sys.exit(1)

body = m.group(1)
entry_rx = re.compile(r"^\s{2}([a-zA-Z0-9_]+):\s*\{(.*?)^\s{2}\},", re.S | re.M)
presets = {}
for em in entry_rx.finditer(body):
    key = em.group(1)
    blk = em.group(2)
    def get_str(k):
        sm = re.search(rf'\b{k}:\s*"([^"]*)"', blk)
        return sm.group(1) if sm else None
    def get_int(k):
        im = re.search(rf'\b{k}:\s*(\d+)', blk)
        return int(im.group(1)) if im else None
    def get_bool(k):
        bm = re.search(rf'\b{k}:\s*(true|false)', blk)
        return (bm.group(1) == "true") if bm else None
    presets[key] = {
        "id": get_str("id"),
        "boardId": get_str("boardId"),
        "platformId": get_str("platformId"),
        "width": get_int("width"),
        "height": get_int("height"),
        "tier": get_str("tier"),
        "supportsLeftHandMode": get_bool("supportsLeftHandMode"),
    }

def preset_to_profile(pid: str) -> str:
    if pid == "x6pro":
        return "youdao-x6pro-rk3562-stock.json"
    if pid == "x6pro_cv1826":
        return "youdao-x6pro-stock.json"
    return f"youdao-{pid}-stock.json"

errors = 0
covered_profiles = set()
for pid, pr in sorted(presets.items()):
    prof_name = preset_to_profile(pid)
    prof_path = os.path.join(profiles_dir, prof_name)
    if not os.path.isfile(prof_path):
        print(f"[FAIL] [5/5] Preset '{pid}' maps to missing profile {prof_path}", file=sys.stderr)
        errors += 1
        continue
    covered_profiles.add(prof_name)
    with open(prof_path, "r", encoding="utf-8") as f:
        prof = json.load(f)
    scr = prof.get("screen") or {}
    mem = prof.get("memory") or {}
    expected_tier = "lite" if (mem.get("jsHeapLimitMB") is not None and mem.get("jsHeapLimitMB") <= 24) else "pro"
    checks = [
        ("id", pr["id"], pid),
        ("boardId", pr["boardId"], prof.get("boardId")),
        ("platformId", pr["platformId"], prof.get("platformId")),
        ("width", pr["width"], scr.get("width")),
        ("height", pr["height"], scr.get("height")),
        ("supportsLeftHandMode", pr["supportsLeftHandMode"], scr.get("supportsLeftHandMode")),
        ("tier", pr["tier"], expected_tier),
    ]
    for field, got, want in checks:
        if got != want:
            print(f"[FAIL] [5/5] Preset '{pid}' vs {prof_name}: {field}={got!r} != {want!r}", file=sys.stderr)
            errors += 1

for fp in sorted(glob.glob(os.path.join(profiles_dir, "youdao-*-stock.json"))):
    bn = os.path.basename(fp)
    if bn not in covered_profiles:
        print(f"[FAIL] [5/5] Stock profile {bn} has no matching SDK preset in {presets_path}", file=sys.stderr)
        errors += 1

if errors:
    sys.exit(1)
print(f"[PASS] [5/5] SDK presets ({len(presets)}) match all hardware stock profiles")
PY

if [[ "${FAIL}" -ne 0 ]]; then
    echo "[ERROR] check-contracts.sh failed" >&2
    exit 1
fi
python3 - << 'PY' || FAIL=1
import glob
import json
import os
import re
import sys

errors = 0

# [6/9] Hub version single-source + src-stock/app.js pure ES5 check
cargo_txt = open("openfalcon-hub/Cargo.toml", encoding="utf-8").read()
m_cargo = re.search(r'(?m)^\s*version\s*=\s*"([^"]+)"', cargo_txt)
cargo_ver = m_cargo.group(1) if m_cargo else ""
mf_ver = json.load(open("openfalcon-hub/miniapp/manifest.json", encoding="utf-8")).get("version", "")
pkg_ver = json.load(open("openfalcon-hub/miniapp/package.json", encoding="utf-8")).get("version", "")
if not cargo_ver or mf_ver != cargo_ver or pkg_ver != cargo_ver:
    print(
        f"[FAIL] [6/9] Hub version drift: Cargo.toml={cargo_ver!r}, manifest.json={mf_ver!r}, package.json={pkg_ver!r}",
        file=sys.stderr,
    )
    errors += 1
else:
    print(f"[PASS] [6/9] Hub version single-source locked at {cargo_ver}")

stock_js = open("openfalcon-hub/miniapp/src-stock/app.js", encoding="utf-8").read()
if "__HUB_VERSION__" not in stock_js:
    print("[FAIL] [6/9] src-stock/app.js must reference __HUB_VERSION__ placeholder", file=sys.stderr)
    errors += 1
if re.search(r'"0\.2\.\d+"', stock_js):
    print("[FAIL] [6/9] src-stock/app.js contains hardcoded 0.2.x version string", file=sys.stderr)
    errors += 1

# Strip /* ... */ and // ... comments before ES5 syntax scan
stock_nc = re.sub(r"/\*[\s\S]*?\*/", "", stock_js)
stock_nc = re.sub(r"(?m)//.*$", "", stock_nc)
es5_bad = {
    "let/const": r"(?:^|[;\s{(])(?:let|const)\s+[A-Za-z_$]",
    "arrow": r"=>",
    "opt_chain": r"\?\.",
    "nullish": r"\?\?",
    "template_lit": r"`",
}
for label, rx in es5_bad.items():
    if re.search(rx, stock_nc):
        print(f"[FAIL] [6/9] src-stock/app.js contains forbidden ES6+ syntax ({label}) after comment stripping", file=sys.stderr)
        errors += 1

# [7/9] Addon canonical dir parity between of-proto/src/addons.rs and scripts/publish-ota.sh
addons_rs = open("openfalcon-hub/crates/of-proto/src/addons.rs", encoding="utf-8").read()
rs_rel_dirs = re.findall(r'canonical_rel_dir:\s*"([^"]+)"', addons_rs)
rs_addons = {}
for rd in rs_rel_dirs:
    if "/" not in rd or not rd.startswith("addons/"):
        print(f"[FAIL] [7/9] Invalid canonical_rel_dir in addons.rs: {rd!r}", file=sys.stderr)
        errors += 1
    else:
        rs_addons[rd.split("/", 1)[1]] = rd

ota_sh = open("openfalcon-hub/scripts/publish-ota.sh", encoding="utf-8").read()
m_ad = re.search(r"addon_defs\s*=\s*\{([\s\S]*?)\n\}", ota_sh)
ota_addons = {}
if not m_ad:
    print("[FAIL] [7/9] Could not locate addon_defs in publish-ota.sh", file=sys.stderr)
    errors += 1
else:
    for am in re.finditer(r'"([^"]+)":\s*\("[^"]*",\s*"[^"]*",\s*"([^"]+)"', m_ad.group(1)):
        ota_addons[am.group(1)] = am.group(2)

if rs_addons != ota_addons:
    print(f"[FAIL] [7/9] Addon dir mismatch: addons.rs={rs_addons} != publish-ota.sh={ota_addons}", file=sys.stderr)
    errors += 1
else:
    print(f"[PASS] [7/9] Addon specs ({len(rs_addons)}) match publish-ota.sh canonical addons/<id> layout")

# [8/9] Bridge .so platform stem coverage in miniapp/vite.config.ts (forbid bare `melon`)
vite_src = open("openfalcon-hub/miniapp/vite.config.ts", encoding="utf-8").read()
m64 = re.search(r"for\s*\(\s*const\s+sub64\s+of\s*\[([\s\S]*?)\]\s*\)", vite_src)
m32 = re.search(r"for\s*\(\s*const\s+sub32\s+of\s*\[([\s\S]*?)\]\s*\)", vite_src)
if not m64 or not m32:
    print("[FAIL] [8/9] Could not locate sub64/sub32 lists in miniapp/vite.config.ts", file=sys.stderr)
    errors += 1
else:
    sub64 = set(re.findall(r'"([^"]*)"', m64.group(1)))
    sub32 = set(re.findall(r'"([^"]*)"', m32.group(1)))
    all_subs = sub64 | sub32
    if "melon" in all_subs:
        print("[FAIL] [8/9] Bare 'melon' must NOT be emitted in vite.config.ts (use arm64-melon and arm-melon)", file=sys.stderr)
        errors += 1
    if "arm64-melon" not in sub64 or "arm-melon" not in sub32:
        print("[FAIL] [8/9] vite.config.ts must emit both arm64-melon (sub64) and arm-melon (sub32)", file=sys.stderr)
        errors += 1
    stock_profiles = sorted(glob.glob("openfalcon/profiles/youdao-*-stock.json"))
    for fp in stock_profiles:
        prof = json.load(open(fp, encoding="utf-8"))
        plat = prof.get("platformId", "")
        stem = plat[:-9] if plat.endswith("_platform") else plat
        if stem == "melon":
            continue
        if stem not in all_subs:
            print(f"[FAIL] [8/9] Profile {os.path.basename(fp)} platform stem '{stem}' missing from vite.config.ts bridge dirs", file=sys.stderr)
            errors += 1
    if errors == 0:
        print(f"[PASS] [8/9] Bridge .so platform dirs cover all {len(stock_profiles)} stock profiles (arm64-melon/arm-melon split)")

if errors:
    sys.exit(1)
PY

echo "=== [9/9] CODE_MAP.md freshness (openfalcon & openfalcon-hub) ==="
if ! python3 scripts/gen-code-map.py --check; then
    FAIL=1
fi

if [[ "${FAIL}" -ne 0 ]]; then
    echo "[ERROR] check-contracts.sh failed" >&2
    exit 1
fi
echo "[PASS] ALL CONTRACT CHECKS PASSED"
