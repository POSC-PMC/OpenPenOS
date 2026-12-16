#!/usr/bin/env python3
"""Headless IDA Pro 9.3 IDAPython script to inspect X7P GPU runtime modules,
wrappers, Weston shell modules, or stock display/guard binaries.

Usage:
  idat -A -o/path/to/build/ida-cache/mod.i64 \
    -S"/path/to/ida_dump_x7p_gpu.py /path/to/out.txt [extra_regex]" /path/to/bin
"""

import os
import re
import sys

import ida_auto
import ida_funcs
import ida_hexrays
import ida_nalt
import ida_pro
import ida_segment
import idautils
import idc


DEFAULT_KEYWORDS = re.compile(
    r"(pen_gpu|pen_platform|bifrost|kbase|mali|devfreq|opp|regulator|clk_|"
    r"pm_runtime|genpd|reset|fault|fence|dma_buf|dma_heap|gbm|egl|drm|"
    r"weston|shell|surface|output|mode|rotate|miniapp-dbg|pm-guard|guard|"
    r"init_module|cleanup_module|probe|remove|suspend|resume)",
    re.IGNORECASE,
)


def main():
    ida_auto.auto_wait()

    out_path = None
    extra_pat = None
    if len(idc.ARGV) >= 2 and idc.ARGV[1]:
        out_path = idc.ARGV[1]
    else:
        in_path = ida_nalt.get_input_file_path() or "unknown"
        out_path = in_path + ".re_dump.txt"
    if len(idc.ARGV) >= 3 and idc.ARGV[2]:
        extra_pat = re.compile(idc.ARGV[2], re.IGNORECASE)

    kw = extra_pat or DEFAULT_KEYWORDS

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    has_hexrays = ida_hexrays.init_hexrays_plugin()

    lines = []
    lines.append(f"INPUT: {ida_nalt.get_input_file_path()}")
    lines.append(f"HEXRAYS: {has_hexrays}")
    lines.append("")

    str_funcs = set()
    lines.append("=== MATCHING STRINGS ===")
    for s in idautils.Strings():
        val = str(s)
        if kw.search(val):
            refs = []
            for xref in idautils.XrefsTo(s.ea):
                fn = ida_funcs.get_func(xref.frm)
                if fn:
                    str_funcs.add(fn.start_ea)
                    refs.append(ida_funcs.get_func_name(fn.start_ea))
            lines.append(f"0x{s.ea:x}: {val!r}  refs={sorted(set(refs))}")
    lines.append("")

    # For small modules (< 120 functions), dump all code functions; otherwise filter by keyword.
    all_code_funcs = []
    target_funcs = set(str_funcs)
    lines.append("=== MATCHING FUNCTIONS ===")
    for fea in idautils.Functions():
        name = ida_funcs.get_func_name(fea) or ""
        seg = ida_segment.getseg(fea)
        seg_name = ida_segment.get_segm_name(seg) if seg else "?"
        is_code = seg_name in (".text", ".init.text", ".exit.text", "LOAD")
        if is_code:
            all_code_funcs.append(fea)
        if kw.search(name):
            lines.append(f"0x{fea:x} [{seg_name}]: {name}")
            if is_code:
                target_funcs.add(fea)
            else:
                for xref in idautils.XrefsTo(fea):
                    caller = ida_funcs.get_func(xref.frm)
                    if caller:
                        cseg = ida_segment.getseg(caller.start_ea)
                        cname = ida_segment.get_segm_name(cseg) if cseg else ""
                        if cname in (".text", ".init.text", ".exit.text"):
                            target_funcs.add(caller.start_ea)
    lines.append("")

    if len(all_code_funcs) <= 120:
        dump_funcs = sorted(all_code_funcs)
    else:
        dump_funcs = sorted(
            fea for fea in target_funcs
            if (ida_segment.get_segm_name(ida_segment.getseg(fea)) or "")
            in (".text", ".init.text", ".exit.text")
        )

    lines.append(f"=== DECOMPILED FUNCTIONS ({len(dump_funcs)} / total_code={len(all_code_funcs)}) ===")
    for fea in dump_funcs[:250]:
        name = ida_funcs.get_func_name(fea) or f"sub_{fea:x}"
        seg_name = ida_segment.get_segm_name(ida_segment.getseg(fea)) or "?"
        lines.append(f"\n--- {name} [{seg_name}] @ 0x{fea:x} ---")
        if has_hexrays:
            try:
                cfunc = ida_hexrays.decompile(fea)
                if cfunc:
                    lines.append(str(cfunc))
                    continue
            except Exception as exc:
                lines.append(f"[decompile failed: {exc}]")
        fn = ida_funcs.get_func(fea)
        if fn:
            for head in idautils.Heads(fn.start_ea, fn.end_ea):
                lines.append(f"  0x{head:x}: {idc.GetDisasm(head)}")

    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))

    ida_pro.qexit(0)


if __name__ == "__main__":
    main()
