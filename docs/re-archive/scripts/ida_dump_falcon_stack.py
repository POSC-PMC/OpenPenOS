#!/usr/bin/env python3
"""Read-only IDA Pro 9.3 (idalib) extractor for Youdao stock FalconStack lifecycle.

Usage:
  IDADIR=/home/xiaoheng/ida-pro-9.3 \\
  LD_LIBRARY_PATH=/home/xiaoheng/ida-pro-9.3 \\
  PYTHONPATH=/home/xiaoheng/ida-pro-9.3/idalib/python \\
  python3 docs/re-archive/scripts/ida_dump_falcon_stack.py \\
      --db build/ida-cache/x6p_rk3562_libfalcon.i64 \\
      --out build/re-dumps/x6p_falcon_stack.txt

Notes:
  - Always sets idaapi.DBFL_KILL so cached .i64 databases are never mutated.
  - Exits via os._exit(0) after flushing output to avoid idalib teardown faults.
"""

import argparse
import os
import sys

DEFAULT_STRING_KEYS = (
    "HOME_MODE",
    "topAppId",
    "app.moveToBack",
    "FalconStack::",
    "stack empty, try startHome",
    "getPackagesByCategory",
    "closePageById",
)

DEFAULT_FUNC_KEYS = (
    "FalconStack::appCreated",
    "FalconStack::appAttached",
    "FalconStack::appResumed",
    "FalconStack::appPaused",
    "FalconStack::appDetached",
    "FalconStack::appDestroyed",
    "FalconStack::startApp(",
    "FalconStack::closeApp(",
    "FalconStack::getStack",
    "FalconStack::safeGetTopApp",
    "ListenFalconLifecycle::appDetached",
    "falcon::launchHome",
    "falcon::getAppByCategory",
    "JQuick::notifyAppLifecycle",
    "FalconApp::closePage(",
    "FalconApp::closePageById",
)


def resolve_name(ea: int) -> str:
    import ida_name

    raw = ida_name.get_ea_name(ea) or ""
    dem = ida_name.get_demangled_name(ea, 0, 0, ida_name.GN_SHORT) or raw
    return dem


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Dump FalconStack lifecycle, launchHome, and closePage decompilations (read-only)."
    )
    parser.add_argument("--db", required=True, help="Path to cached libfalcon .i64 database or ELF")
    parser.add_argument("--out", required=True, help="Output text dump path")
    parser.add_argument("--max-funcs", type=int, default=40, help="Max functions to decompile")
    args = parser.parse_args()

    db_path = os.path.abspath(args.db)
    out_path = os.path.abspath(args.out)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)

    import idapro  # noqa: E402
    import idaapi  # noqa: E402
    import ida_auto  # noqa: E402
    import ida_hexrays  # noqa: E402
    import ida_name  # noqa: E402
    import idautils  # noqa: E402

    is_i64 = db_path.endswith(".i64") or db_path.endswith(".idb")
    rc = idapro.open_database(db_path, not is_i64)
    if rc != 0:
        sys.stderr.write(f"[ida_dump_falcon_stack] open_database failed rc={rc}: {db_path}\n")
        return 1

    idaapi.set_database_flag(idaapi.DBFL_KILL)
    if not is_i64:
        ida_auto.auto_wait()
    has_hr = ida_hexrays.init_hexrays_plugin()

    lines = [
        f"# Target: {db_path}",
        f"# Hex-Rays available: {bool(has_hr)}",
        "",
        "## Matching Strings & Xrefs",
    ]

    target_eas = set()
    for s in idautils.Strings():
        val = str(s)
        if any(k in val for k in DEFAULT_STRING_KEYS):
            lines.append(f"  0x{s.ea:x}: {val!r}")
            for xr in idautils.XrefsTo(s.ea):
                fn = idaapi.get_func(xr.frm)
                if fn:
                    nm = resolve_name(fn.start_ea)
                    lines.append(f"    <- xref 0x{xr.frm:x} in {nm} @ 0x{fn.start_ea:x}")
                    if not nm.startswith("."):
                        target_eas.add(fn.start_ea)

    lines.append("")
    lines.append("## Matching Functions")
    for ea in idautils.Functions():
        raw = ida_name.get_ea_name(ea) or ""
        dem = resolve_name(ea)
        if dem.startswith(".") or raw.startswith("._"):
            continue
        hay = f"{raw} {dem}"
        if any(k in hay for k in DEFAULT_FUNC_KEYS):
            lines.append(f"  0x{ea:x}: {dem} ({raw})")
            target_eas.add(ea)

    # Also capture callers of falcon::launchHome if present
    for ea in list(target_eas):
        if "launchHome" in resolve_name(ea):
            for xr in idautils.XrefsTo(ea):
                fn = idaapi.get_func(xr.frm)
                if fn and not resolve_name(fn.start_ea).startswith("."):
                    target_eas.add(fn.start_ea)

    lines.append("")
    lines.append("## Decompilations")
    for ea in sorted(target_eas)[: args.max_funcs]:
        raw = ida_name.get_ea_name(ea) or ""
        dem = resolve_name(ea)
        lines.append(f"\n================ {dem} ({raw}) @ 0x{ea:x} ================")
        if not has_hr:
            lines.append("// [Hex-Rays unavailable]")
            continue
        try:
            cfunc = ida_hexrays.decompile(ea)
            lines.append(str(cfunc) if cfunc is not None else "// [decompile returned None]")
        except Exception as exc:
            lines.append(f"// [decompile failed: {exc}]")

    with open(out_path, "w", encoding="utf-8") as fp:
        fp.write("\n".join(lines) + "\n")

    sys.stdout.write(f"[ida_dump_falcon_stack] wrote {len(lines)} lines to {out_path}\n")
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    raise SystemExit(main())
