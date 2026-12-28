#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Zero-dependency fast symbol & line-number code map generator for OpenFalcon.

Scans openfalcon/src/ and openfalcon/include/openfalcon/ (<0.3s) and writes
openfalcon/docs/CODE_MAP.md so agents can jump directly to exact line ranges
without multi-minute grep/read loops.

Usage:
  python3 scripts/gen-code-map.py          # regenerate openfalcon/docs/CODE_MAP.md
  python3 scripts/gen-code-map.py --check  # exit non-zero if CODE_MAP.md is stale
"""

import argparse
import os
import re
import sys

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OF_DIR = os.path.join(ROOT_DIR, "openfalcon")
OUT_PATH = os.path.join(OF_DIR, "docs", "CODE_MAP.md")


def read_lines(rel_path):
    full = os.path.join(OF_DIR, rel_path)
    if not os.path.isfile(full):
        return []
    with open(full, "r", encoding="utf-8", errors="replace") as f:
        return f.readlines()


def extract_runtime_host():
    files = [
        "src/runtime/main.cpp",
        "src/runtime/session_manager.cpp",
        "src/runtime/panel_slide_controller.cpp",
        "src/runtime/subengine_rpc_router.cpp",
        "src/runtime/debug_http_server.cpp",
    ]
    methods = []
    rpcs = []
    http_routes = []
    rpc_seen = set()
    http_seen = set()

    ool_rx = re.compile(r"\bRuntimeHost::([A-Za-z_]\w*)\s*\(")
    rpc_rx = re.compile(r'\bm\s*==\s*"([a-zA-Z0-9_.-]+)"')
    http_rx = re.compile(r'(?:path|uri)\s*==\s*"(/[^"]+)"|(?:path|uri)\.rfind\("(/[^"]+)"')

    for rel in files:
        lines = read_lines(rel)
        in_rpc = False
        in_http = False
        for idx, line in enumerate(lines, 1):
            if line.startswith("extern \"C\"") and "falcon_entry(" in line:
                methods.append((rel, idx, "falcon_entry"))
                in_rpc = in_http = False
            elif line.startswith("int main("):
                methods.append((rel, idx, "main"))
                in_rpc = in_http = False
            elif not line.startswith((" ", "\t", "//")):
                m = ool_rx.search(line)
                if m and line.rstrip().endswith(("{", ")", ",")):
                    name = m.group(1)
                    methods.append((rel, idx, name))
                    in_rpc = (name == "handleSubEngineRpc")
                    in_http = (name == "handleControlCommand")
            elif in_rpc:
                rm = rpc_rx.search(line)
                if rm and rm.group(1) not in rpc_seen:
                    rpc_seen.add(rm.group(1))
                    rpcs.append((rel, idx, rm.group(1)))
            elif in_http:
                hm = http_rx.search(line)
                if hm:
                    route = hm.group(1) or hm.group(2)
                    key = (route, idx // 500)
                    if key not in http_seen:
                        http_seen.add(key)
                        http_routes.append((rel, idx, route))

    return methods, rpcs, http_routes


def extract_section_headers(rel_path):
    lines = read_lines(rel_path)
    hits = []
    sec_rx = re.compile(r"^//\s*(?:={3,}|-{3,})\s*(.+?)\s*(?:={3,}|-{3,})?\s*$")
    for idx, line in enumerate(lines, 1):
        m = sec_rx.match(line)
        if m:
            title = m.group(1).strip()
            if title:
                hits.append((idx, title))
    return len(lines), hits


def extract_cpp_anchors(rel_path, patterns):
    lines = read_lines(rel_path)
    hits = []
    compiled = [(label, re.compile(rx)) for label, rx in patterns]
    seen = set()
    for idx, line in enumerate(lines, 1):
        for label, rx in compiled:
            if rx.search(line):
                key = label or line.strip()
                if key not in seen:
                    seen.add(key)
                    text = label if label else line.strip().rstrip("{").strip()
                    hits.append((idx, text))
                break
    return len(lines), hits


def collect_file_inventory(subdir, exts):
    base = os.path.join(OF_DIR, subdir)
    groups = {}
    if not os.path.isdir(base):
        return groups
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames.sort()
        rel_dir = os.path.relpath(dirpath, OF_DIR)
        entries = []
        for fn in sorted(filenames):
            if not any(fn.endswith(e) for e in exts):
                continue
            fp = os.path.join(dirpath, fn)
            with open(fp, "r", encoding="utf-8", errors="replace") as f:
                loc = sum(1 for _ in f)
            entries.append((loc, fn))
        if entries:
            entries.sort(key=lambda x: (-x[0], x[1]))
            groups[rel_dir] = entries
    return groups


def render_map():
    out = []
    out.append("# OpenFalcon 自动生成符号与行号速查表（CODE_MAP）")
    out.append("")
    out.append("> **本文件由 [scripts/gen-code-map.py](../../scripts/gen-code-map.py) 自动生成，请勿手工编辑。**  ")
    out.append("> 修改大文件后运行 `python3 scripts/gen-code-map.py` 刷新；使用 `--check` 可校验是否过期。")
    out.append("")

    # 1. RuntimeHost (split across main.cpp + 4 runtime modules in Phase 9)
    main_lines = read_lines("src/runtime/main.cpp")
    hdr_lines = read_lines("src/runtime/runtime_host.h")
    methods, rpcs, http_routes = extract_runtime_host()
    out.append(f"## 1. `RuntimeHost`（`runtime_host.h` {len(hdr_lines):,} LOC · `main.cpp` {len(main_lines):,} LOC）")
    out.append("")
    out.append("### 1.1 `RuntimeHost` 关键方法")
    out.append("| 文件 | 行号 | 方法 |")
    out.append("| :--- | ---: | :--- |")
    key_methods = {
        "init", "launchApp", "runLoop", "makeSessionHooks",
        "startAppServiceByKey", "handleSubEngineRpc", "pruneBackgroundSessions",
        "handleControlCommand", "handlePanelPullMove", "tickPanelSlide",
        "renderOrCaptureScene", "hibernateStockSidecar", "ensureStockSidecarAlive",
        "dispatchPackageBridgeEventToSessions", "setShellModeOnMain",
        "syncPackagesAndNotifyHome", "falcon_entry", "main",
    }
    for rel, ln, nm in methods:
        if nm in key_methods:
            out.append(f"| `{rel}` | `L{ln}` | `{nm}` |")
    out.append("")

    out.append(f"### 1.2 调试 HTTP 端点（`src/runtime/debug_http_server.cpp`，共 {len(http_routes)} 处匹配）")
    out.append("| 行号 | 端点 |")
    out.append("| ---: | :--- |")
    for _, ln, rt in http_routes:
        out.append(f"| `L{ln}` | `{rt}` |")
    out.append("")

    out.append(f"### 1.3 SubEngine RPC 方法（`src/runtime/subengine_rpc_router.cpp`，共 {len(rpcs)} 项）")
    out.append("| 行号 | RPC 方法 |")
    out.append("| ---: | :--- |")
    for _, ln, rpc in rpcs:
        out.append(f"| `L{ln}` | `{rpc}` |")
    out.append("")

    # 2. JSAPI modules
    out.append("## 2. `src/jsapi/` 模块分段行号")
    out.append("")
    for rel in [
        "src/jsapi/system_jsapis.cpp",
        "src/jsapi/jsapi_audio_conn.cpp",
        "src/jsapi/jsapi_pm_am.cpp",
        "src/jsapi/jsapi_ai_ocr_asr.cpp",
        "src/jsapi/jsapi_fs_storage.cpp",
        "src/jsapi/jsapi_crypto_zip_sqlite.cpp",
        "src/jsapi/jsapi_http_ws.cpp",
    ]:
        loc, secs = extract_section_headers(rel)
        out.append(f"### `{rel}`（{loc:,} LOC）")
        if secs:
            out.append("| 行号 | 分段 / 模块 |")
            out.append("| ---: | :--- |")
            for ln, title in secs:
                out.append(f"| `L{ln}` | {title} |")
        out.append("")

    # 3. Rendering, Layout, DOM, SubEngine, VHAL, PMS
    out.append("## 3. 渲染 / 布局 / DOM / SubEngine / VHAL / PMS 关键锚点")
    out.append("")
    anchor_specs = [
        ("src/renderer/display_list.cpp", [
            (None, r"^(?:DisplayRadii4|bool|ImageFitMode|void)\s+(?:normalizeDisplayRadii4|resolveNodeRadii4|roundedContainerNeedsChildClip|resolveNodeImageFitMode|computeImageFitRect|recordDomDisplayList)\("),
        ]),
        ("src/renderer/wl_cairo_window.cpp", [
            (None, r"^(?:bool|void|std::string)\s+WlCairoWindow::(?:init|shutdown|initWaylandEvdevFallback|drainWaylandEvdevEvents|initHostVfb|replayDisplayList|paintNode|paintScene|renderAndPresent|captureViewportPng|exportDisplayDiagJson|exportTouchDiagJson)\("),
        ]),
        ("src/renderer/window_image_cache.cpp", [
            (None, r"^(?:void|cairo_surface_t\s*\*|std::vector<\S+>)\s*WlCairoWindow::(?:clearScaledSprites|invalidateCachedImage|trimImageCache|insertImageCacheEntry|drainCompletedImageDecodes|resolveImageSurface|resolveScaledSprite)\("),
        ]),
        ("src/renderer/window_overlays.cpp", [
            (None, r"^(?:void|bool|std::string)\s+WlCairoWindow::(?:showToast|showHeadsUpBanner|openIme|paintPowerMenuOverlay|paintIntentChooserOverlay|paintToastOverlay|paintHeadsUpOverlay|hudOverlaySignature)\("),
        ]),
        ("src/renderer/wl_gles_renderer.cpp", [
            (None, r"^(?:bool|void|uint32_t|const\s+\S+\s*\*)\s*Gles2Renderer::(?:init|shutdown|uploadCairoSurface|resolveImageTex|resolveTextTex|resolveRichTextTex|resolveGradientTex|resolveCanvasTex|flushBatch|pushClip|popClip|emitSolidRoundedRect|emitRoundedBorder|emitTexturedQuad|replayDisplayList|paintNodeGl|renderTargetPass|renderAndPresent|captureViewportPng)\("),
        ]),
        ("src/renderer/kms_display.cpp", [
            (None, r"^(?:bool|void|int64_t)\s+KmsDisplayBackend::(?:init|initDrm|initFbdev|initTouch|setScreenPower|blitCanvasToTarget|renderAndPresent|drainTslibEvents|drainEvdevEvents|captureRawFramebufferPng|exportDisplayDiagJson)\("),
        ]),
        ("src/layout/flexbox.cpp", [
            (None, r"^(?:void|const\s+char\s*\*)\s+(?:measureIntrinsic|layoutSubtree|defaultUiFontFamily|computeFlexLayout)\("),
        ]),
        ("src/layout/css_parser.cpp", [
            (None, r"^(?:CssLength|ColorRGBA|void)\s+(?:parseCssLength|parseCssColor|applyStyleProp)\("),
        ]),
        ("src/layout/text_breaker.cpp", [
            (None, r"^(?:double|std::vector<size_t>|WrappedTextResult)\s+(?:measureCachedTextAdvance|computeUax14BreakOffsets|wrapPlainText)\("),
        ]),
        ("src/dom/dom_bindings.cpp", [
            (None, r"^(?:JSValue|static\s+JSValue|static\s+bool|void)\s+(?:js_of_set_text|js_of_apply_cached_style|sameLayoutStyle|js_of_apply_style_batch|js_of_video_cmd|DomBridge::attachContext|DomBridge::attachModernV2Context|DomBridge::storeCachedStyle|DomBridge::applyCachedStyle)\("),
        ]),
        ("src/ui_v2/ui_engine_v2.cpp", [
            (None, r"^(?:ModernUiEngineV2\s*\*|void|bool|int|uint32_t|int64_t|std::string)\s+ModernUiEngineV2::(?:fromContext|attachContext|shutdown|ensureLayout|recordDisplayList|computeDirtyDamage|tickAnimations|onTouch|dispatchRoute|mountGuardPage|serializeTreeJson|replayDisplayListPureCairo)\("),
        ]),
        ("src/ui_v2/ui_v2_cmodule.cpp", [
            (None, r"^JSModuleDef\s*\*js_init_module_of_ui\("),
        ]),
        ("src/dom/dom_canvas2d.cpp", [
            (None, r"^(?:JSValue|void)\s+(?:execCanvasOp|js_of_canvas_cmd|js_of_canvas_batch|js_of_image_probe|js_of_canvas_get_image_data|js_of_canvas_put_image_data)\("),
        ]),
        ("src/dom/dom_input_events.cpp", [
            (None, r"^(?:bool|int64_t|void|DomNode\s*\*)\s+(?:computeNodeScreenRect|DomBridge::(?:hitTest|hitTestTouchAdjusted|tickAnimations|onTouch|dispatchNavigateBack))\("),
        ]),
        ("src/flutter_subengine/main.cpp", [
            (None, r"^    (?:bool|void|int|uint32_t)\s+(?:run|initHeadlessEgl|onGlRequestFbo|onGlPresent|onSoftwarePresent|onPlatformMessage|handleTouch|drainIpc|eventLoop|cleanup)\("),
        ]),
        ("src/runtime/subengine_host.cpp", [
            (None, r"^(?:SubEngineCandidate|bool|cairo_surface_t\s*\*|void)\s+(?:detectSubEngineForApp|SubEngineHostController::(?:start|startStockSidecar|waitFirstFrameReady|pollEvents|shutdown))\("),
        ]),
        ("src/runtime/vhal.cpp", [
            (None, r"^(?:bool|void|int)\s+(?:vhalInit|vhalInstallHooks|vhalResolveCallerAppId|installVhal)\("),
        ]),
        ("src/ipc/pkg_manager.cpp", [
            (None, r"^(?:bool|int|void|std::string)\s+PackageManager::(?:init|load|install|uninstall|refresh|reload|exportDiagJson)\("),
        ]),
    ]

    for rel, pats in anchor_specs:
        loc, hits = extract_cpp_anchors(rel, pats)
        out.append(f"### `{rel}`（{loc:,} LOC）")
        out.append("| 行号 | 符号签名 |")
        out.append("| ---: | :--- |")
        for ln, txt in hits:
            out.append(f"| `L{ln}` | `{txt}` |")
        out.append("")

    # 4. Directory file inventory
    out.append("## 4. `openfalcon/src/` 模块文件行数清单")
    out.append("")
    out.append("| 目录 | 文件（按 LOC 降序） |")
    out.append("| :--- | :--- |")
    src_inv = collect_file_inventory("src", (".cpp", ".c", ".h", ".js"))
    for d in sorted(src_inv.keys()):
        items = ", ".join(f"`{fn}` ({loc})" for loc, fn in src_inv[d])
        out.append(f"| `{d}` | {items} |")
    out.append("")

    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description="Generate openfalcon/docs/CODE_MAP.md")
    parser.add_argument("--check", action="store_true", help="Verify CODE_MAP.md is up to date")
    args = parser.parse_args()

    rendered = render_map()
    if args.check:
        if not os.path.isfile(OUT_PATH):
            print(f"[FAIL] Missing {OUT_PATH}", file=sys.stderr)
            return 1
        with open(OUT_PATH, "r", encoding="utf-8") as f:
            existing = f.read()
        if existing != rendered:
            print(f"[FAIL] {OUT_PATH} is stale; run: python3 scripts/gen-code-map.py", file=sys.stderr)
            return 1
        print(f"[PASS] {os.path.relpath(OUT_PATH, ROOT_DIR)} is up to date")
        return 0

    os.makedirs(os.path.dirname(OUT_PATH), exist_ok=True)
    with open(OUT_PATH, "w", encoding="utf-8") as f:
        f.write(rendered)
    print(f"[OK] Generated {os.path.relpath(OUT_PATH, ROOT_DIR)} ({len(rendered.splitlines())} lines)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
