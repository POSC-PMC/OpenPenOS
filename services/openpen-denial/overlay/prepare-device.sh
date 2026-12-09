#!/bin/sh
# SPDX-License-Identifier: MIT
# OpenPenOS device preparation & AOT isolate verification hook for Denial releases
set -eu

release=$1
test "$(uname -m)" = aarch64 || exit 92

libs=$release/runtime/system/usr/lib/aarch64-linux-gnu
bundle=$release/runtime/denial/usr/lib/denial/flutter
timeout -k 2 45 "$libs/ld-linux-aarch64.so.1" --inhibit-cache \
    --library-path "$libs:$release/runtime/system/lib/aarch64-linux-gnu" \
    "$release/aot-check" "$bundle/lib/libflutter_engine.so" "$release/denial-shell-aot.so" \
    "$bundle/data/flutter_assets" "$bundle/data/icudtl.dat"
