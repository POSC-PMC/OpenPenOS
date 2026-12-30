#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unified local CI gate: contract checks + OpenFalcon Host C++ tests + openfalcon-hub Rust tests.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== [1/5] Contract checks (scripts/check-contracts.sh) ==="
./scripts/check-contracts.sh

echo "=== [2/5] Build OpenFalcon Host targets & unit tests ==="
cmake -S openfalcon -B openfalcon/build/host
cmake --build openfalcon/build/host --parallel

echo "=== [3/5] Run 15 OpenFalcon Host C++ test suites ==="
for t in \
    ime_engine_test \
    touch_filter_test \
    pkg_security_test \
    profile_matrix_test \
    jsfm_bootstrap_test \
    lifecycle_policy_test \
    display_power_test \
    guardrail_rules_test \
    hal_input_audio_test \
    stock_integration_test \
    sidecar_lifecycle_test \
    render_pipeline_test \
    ui_engine_v2_test \
    native_game_sdk_test \
    vpn_proxy_test; do
    echo "--- Running $t ---"
    "./openfalcon/build/host/$t"
done

echo "=== [4/5] Typecheck OpenFalcon Hub MiniApp ==="
if [[ -x "openfalcon-hub/miniapp/node_modules/.bin/tsc" ]]; then
    ./openfalcon-hub/miniapp/node_modules/.bin/tsc -p openfalcon-hub/miniapp/tsconfig.json --noEmit
else
    pnpm -C openfalcon-hub/miniapp run typecheck
fi

echo "=== [5/5] Run OpenFalcon Hub Rust unit tests ==="
cargo test --manifest-path openfalcon-hub/Cargo.toml

echo "[PASS] All contract checks, 15 OpenFalcon C++ test suites, Hub MiniApp typecheck, and OpenFalcon Hub Rust tests passed."
