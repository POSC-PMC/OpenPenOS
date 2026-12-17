#!/usr/bin/env python3
"""Headless IDA Pro 9.3 (idalib) extractor for Youdao Stock PMS & miniapp_cli.

Required environment variables (adjust path if IDA 9.3 is installed elsewhere):
  IDADIR=/home/xiaoheng/ida-pro-9.3 \\
  LD_LIBRARY_PATH=/home/xiaoheng/ida-pro-9.3 \\
  PYTHONPATH=/home/xiaoheng/ida-pro-9.3/idalib/python \\
  python3 docs/re-archive/scripts/ida_dump_pms.py \\
      --binary build/re-bins/x3s/libfalcon.so \\
      --out build/re-dumps/pms_x3s.txt

Note: Inspect one binary per Python process and exit via os._exit(0) after
flushing output to avoid idalib C++ teardown double-free/segfaults when
closing multiple databases in a single interpreter.
"""

import argparse
import os
import sys

DEFAULT_FILTERS = (
    "IotPackageManager",
    "PkgUploadViews",
    "PrimaryStartup",
    "executeRemovePackage",
    "executeInstallPackage",
    "loadInstalledPackages",
    "getInstalledPackages",
    "miniapp-dbg",
    "uninstall",
    "addDesktop",
    "Invisible",
)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Dump Hex-Rays decompilations/strings for Youdao PMS targets via idalib."
    )
    parser.add_argument("--binary", required=True, help="Path to ELF binary (libfalcon.so or miniapp_cli)")
    parser.add_argument("--out", required=True, help="Path to output text dump")
    parser.add_argument(
        "--filter",
        action="append",
        default=[],
        help="Optional case-insensitive substring filter on demangled/raw symbol name (repeatable)",
    )
    parser.add_argument(
        "--max-funcs",
        type=int,
        default=120,
        help="Maximum matching functions to decompile (default: 120)",
    )
    args = parser.parse_args()

    bin_path = os.path.abspath(args.binary)
    out_path = os.path.abspath(args.out)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)

    filters = [f.lower() for f in (args.filter if args.filter else DEFAULT_FILTERS)]

    import idapro  # noqa: E402
    import ida_auto  # noqa: E402
    import ida_funcs  # noqa: E402
    import ida_hexrays  # noqa: E402
    import ida_name  # noqa: E402
    import idautils  # noqa: E402
    import idc  # noqa: E402

    rc = idapro.open_database(bin_path, True)
    if rc != 0:
        sys.stderr.write(f"[ida_dump_pms] open_database failed rc={rc}: {bin_path}\n")
        return 1

    ida_auto.auto_wait()
    has_hexrays = ida_hexrays.init_hexrays_plugin()

    lines = []
    lines.append(f"# Target: {bin_path}")
    lines.append(f"# Filters: {', '.join(filters)}")
    lines.append("")

    lines.append("## Matching Strings")
    str_hits = 0
    for s in idautils.Strings():
        val = str(s)
        low = val.lower()
        if any(k in low for k in ("miniapp", "pms", "packages.json", "local_packages", "uninstall", "adddesktop", "invisible", "system app")):
            lines.append(f"  0x{s.ea:x}: {val}")
            str_hits += 1
            if str_hits >= 200:
                break
    lines.append("")

    lines.append("## Functions")
    dumped = 0
    seen_ea = set()
    for ea in idautils.Functions():
        if dumped >= args.max_funcs:
            break
        raw_name = ida_name.get_ea_name(ea) or ""
        demangled = ida_name.get_demangled_name(ea, 0, 0, ida_name.GN_SHORT) or raw_name
        hay = (raw_name + " " + demangled).lower()
        is_small_bin = sum(1 for _ in idautils.Functions()) <= 64 and ("sub_" in hay or "main" in hay)
        if not is_small_bin and not any(k in hay for k in filters):
            continue
        if ea in seen_ea:
            continue
        seen_ea.add(ea)

        lines.append(f"--- {demangled} ({raw_name}) @ 0x{ea:x} ---")
        decompiled = False
        if has_hexrays:
            try:
                cfunc = ida_hexrays.decompile(ea)
                if cfunc is not None:
                    lines.append(str(cfunc))
                    decompiled = True
            except Exception as exc:
                lines.append(f"// [decompile skipped: {exc}]")
        if not decompiled:
            func = ida_funcs.get_func(ea)
            if func is not None:
                for insn_ea in idautils.FuncItems(ea):
                    lines.append(f"  0x{insn_ea:x}: {idc.generate_disasm_line(insn_ea, 0)}")
        lines.append("")
        dumped += 1

    with open(out_path, "w", encoding="utf-8") as fp:
        fp.write("\n".join(lines))
        fp.flush()
        os.fsync(fp.fileno())

    sys.stderr.write(f"[ida_dump_pms] wrote {dumped} functions and {str_hits} strings to {out_path}\n")
    sys.stderr.flush()
    os._exit(0)


if __name__ == "__main__":
    raise SystemExit(main())
