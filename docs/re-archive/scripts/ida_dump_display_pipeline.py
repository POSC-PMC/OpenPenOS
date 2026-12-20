#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Read-only IDA Pro 9.3 headless extractor for Youdao stock display pipelines.

Works against cached .i64 databases (libfalcon.so, libweston-10.so, drm-backend.so)
to inspect Yoga layout, Skia/DisplayList rendering, dirty-rect handling, Wayland
DMABUF/subsurface protocols, DRM overlay planes, and optional Hex-Rays decompilations.

Usage:
  TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
    -S"docs/re-archive/scripts/ida_dump_display_pipeline.py <out.txt> [decompile]" \
    build/ida-cache/<target>.i64

Always sets DBFL_KILL before exiting so cached .i64 databases stay read-only.
"""

import ida_hexrays
import ida_nalt
import idaapi
import idautils
import idc

DISPLAY_KEYWORDS = [
    "skia", "skcanvas", "sksurface", "skpaint", "skpicture", "skglyphcache",
    "skscalercontext", "skargb32_blitter", "skrgb16_blitter",
    "cairo", "pixman", "harfbuzz", "hb_shape", "freetype", "ft_load",
    "yoga", "ygnode", "rendernode", "displaylist", "dirtyrect", "dirtyregion",
    "damage", "choreographer", "dmabuf", "linux_dmabuf", "zwp_linux_dmabuf",
    "wl_subcompositor", "wl_subsurface", "wp_viewporter",
    "eglswapbufferswithdamage", "egl_ext_image_dma_buf_import",
    "egl_khr_partial_update", "rga", "rgablit", "drmmodesetplane", "overlay",
    "wlnativewindow", "drmnativewindow", "fbnativewindow",
    "swapbuffers", "software_rotate", "performdraw", "performtraversal2",
    "syncdraw", "lottie", "qrcode_encodestring", "xml_parser", "gst_video_overlay",
]

DECOMPILE_TARGETS = [
    "performDraw",
    "performTraversal2",
    "processDirtyRect",
    "software_rotate",
    "WLNativeWindow::draw",
    "WLNativeWindow::syncDraw",
    "WLNativeWindow::nextBuffer",
    "RenderNode::replay",
    "Choreographer::doFrame",
    "pixman_renderer_repaint_output",
    "drm_fb_get_from_dmabuf",
]


def main():
    idaapi.auto_wait()
    args = list(idc.ARGV) if hasattr(idc, "ARGV") else []
    out_path = args[1] if len(args) > 1 else "/tmp/ida_display_pipeline.txt"
    want_decompile = (len(args) > 2 and args[2].lower() in ("1", "true", "decompile", "hr"))

    matched_funcs = []
    decompile_eas = []
    for ea in idautils.Functions():
        name = idc.get_func_name(ea) or ""
        dname = idc.demangle_name(name, idc.get_inf_attr(idc.INF_LONG_DN)) or name
        short_name = idc.demangle_name(name, idc.get_inf_attr(idc.INF_SHORT_DN)) or name
        low = short_name.lower()
        if any(k in low for k in DISPLAY_KEYWORDS):
            matched_funcs.append((ea, short_name))
        if want_decompile and any(t in dname for t in DECOMPILE_TARGETS):
            if "BoundFunctionImpl" in dname or "FunctionWrapper" in dname or "~" in dname:
                continue
            decompile_eas.append((ea, dname))

    matched_strs = []
    for s in idautils.Strings():
        txt = str(s)
        low = txt.lower()
        if len(txt) <= 180 and any(k in low for k in DISPLAY_KEYWORDS):
            matched_strs.append((s.ea, txt.replace("\n", "\\n")))

    imports = []
    nimps = ida_nalt.get_import_module_qty()
    for i in range(nimps):
        mname = ida_nalt.get_import_module_name(i) or f"mod_{i}"

        def _imp_cb(ea, name, ordinal):
            if name:
                low = name.lower()
                if any(k in low for k in DISPLAY_KEYWORDS) or len(imports) < 120:
                    imports.append((mname, name))
            return True

        ida_nalt.enum_import_names(i, _imp_cb)

    has_hr = ida_hexrays.init_hexrays_plugin() if want_decompile else False

    with open(out_path, "w", encoding="utf-8") as f:
        f.write(f"=== INPUT: {ida_nalt.get_root_filename()} ===\n")
        f.write(f"Matched functions: {len(matched_funcs)}\n")
        for ea, dn in matched_funcs[:250]:
            f.write(f"  FUNC 0x{ea:x}: {dn}\n")
        if len(matched_funcs) > 250:
            f.write(f"  ... ({len(matched_funcs) - 250} more omitted)\n")

        f.write(f"\nMatched strings: {len(matched_strs)}\n")
        for ea, st in matched_strs[:200]:
            f.write(f"  STR  0x{ea:x}: {st}\n")
        if len(matched_strs) > 200:
            f.write(f"  ... ({len(matched_strs) - 200} more omitted)\n")

        f.write(f"\nSampled imports ({len(imports)}):\n")
        for mn, nm in imports[:160]:
            f.write(f"  IMP  {mn}: {nm}\n")

        if want_decompile:
            f.write(f"\n=== HEX-RAYS DECOMPILATIONS (available={has_hr}, targets={len(decompile_eas)}) ===\n")
            if has_hr:
                for ea, dname in decompile_eas:
                    f.write(f"\n--- 0x{ea:x}: {dname} ---\n")
                    try:
                        cfunc = ida_hexrays.decompile(ea)
                        if cfunc:
                            lines = str(cfunc).splitlines()
                            f.write("\n".join(lines[:140]))
                            if len(lines) > 140:
                                f.write(f"\n... [{len(lines) - 140} lines truncated]")
                            f.write("\n")
                    except Exception as exc:
                        f.write(f"[decompile error: {exc}]\n")

    # Discard any in-memory database changes so cached .i64 stays pristine.
    idaapi.set_database_flag(idaapi.DBFL_KILL)
    idc.qexit(0)


if __name__ == "__main__":
    main()
