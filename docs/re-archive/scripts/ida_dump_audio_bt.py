#!/usr/bin/env python3
"""Headless IDA Pro 9.3 IDAPython script to dump decompiled audio & Bluetooth
functions, strings, and cross-references from Youdao stock firmware binaries.

Usage:
  idat -A -o/path/to/build/ida-cache/bin.i64 -S"/path/to/ida_dump_audio_bt.py /path/to/out.txt" /path/to/bin
"""

import os
import re
import sys

import ida_auto
import ida_funcs
import ida_hexrays
import ida_nalt
import ida_name
import ida_pro
import ida_segment
import ida_xref
import idautils
import idc


KEYWORDS = re.compile(
    r"(bluealsa|headSet|headset|speaker|amixer|volume|softvol|playback|a2dp|"
    r"ubus|soundplayer|ysoundplayer|yaudiooutput|aw883|rk817|codec|mute|pcm|"
    r"alsa|mediatransport|avrcp|route|card|numid|head_set|digital_headset|"
    r"analog_.*headset)",
    re.IGNORECASE,
)


def main():
    ida_auto.auto_wait()

    out_path = None
    if len(idc.ARGV) >= 2 and idc.ARGV[1]:
        out_path = idc.ARGV[1]
    else:
        in_path = ida_nalt.get_input_file_path() or "unknown"
        out_path = in_path + ".re_dump.txt"

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    has_hexrays = ida_hexrays.init_hexrays_plugin()

    lines = []
    lines.append(f"INPUT: {ida_nalt.get_input_file_path()}")
    lines.append(f"HEXRAYS: {has_hexrays}")
    lines.append("")

    # 1. Matching strings and their referencing functions
    str_funcs = set()
    lines.append("=== MATCHING STRINGS ===")
    for s in idautils.Strings():
        val = str(s)
        if KEYWORDS.search(val):
            refs = []
            for xref in idautils.XrefsTo(s.ea):
                fn = ida_funcs.get_func(xref.frm)
                if fn:
                    str_funcs.add(fn.start_ea)
                    refs.append(ida_funcs.get_func_name(fn.start_ea))
            lines.append(f"0x{s.ea:x}: {val!r}  refs={sorted(set(refs))}")
    lines.append("")

    # 2. Matching function names (including imported/plt or defined)
    target_funcs = set(str_funcs)
    lines.append("=== MATCHING FUNCTIONS ===")
    for fea in idautils.Functions():
        name = ida_funcs.get_func_name(fea) or ""
        if KEYWORDS.search(name):
            seg = ida_segment.getseg(fea)
            seg_name = ida_segment.get_segm_name(seg) if seg else "?"
            lines.append(f"0x{fea:x} [{seg_name}]: {name}")
            if seg_name in (".text", "LOAD"):
                target_funcs.add(fea)
            else:
                # Also pull callers of matching imports/PLT stubs
                for xref in idautils.XrefsTo(fea):
                    caller = ida_funcs.get_func(xref.frm)
                    if caller:
                        cseg = ida_segment.getseg(caller.start_ea)
                        if cseg and ida_segment.get_segm_name(cseg) == ".text":
                            target_funcs.add(caller.start_ea)
    lines.append("")

    # Filter to .text functions and cap huge decompilations safely
    text_funcs = []
    for fea in sorted(target_funcs):
        seg = ida_segment.getseg(fea)
        seg_name = ida_segment.get_segm_name(seg) if seg else ""
        if seg_name != ".text":
            continue
        text_funcs.append(fea)

    lines.append(f"=== DECOMPILED FUNCTIONS ({len(text_funcs)}) ===")
    for fea in text_funcs:
        name = ida_funcs.get_func_name(fea) or f"sub_{fea:x}"
        lines.append(f"\n--- {name} @ 0x{fea:x} ---")
        if has_hexrays:
            try:
                cfunc = ida_hexrays.decompile(fea)
                if cfunc:
                    lines.append(str(cfunc))
                    continue
            except Exception as exc:
                lines.append(f"[decompile failed: {exc}]")
        # Fallback: disassembly
        fn = ida_funcs.get_func(fea)
        if fn:
            for head in idautils.Heads(fn.start_ea, fn.end_ea):
                lines.append(f"  0x{head:x}: {idc.GetDisasm(head)}")

    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))

    ida_pro.qexit(0)


if __name__ == "__main__":
    main()
