#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unified local CI gate: contract checks + OpenFalcon Host C++ tests + openfalcon-hub Rust tests.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== [1/4] Contract checks (scripts/check-contracts.sh) ==="
./scripts/check-contracts.sh

echo "=== [2/4] Build OpenFalcon Host targets & unit tests ==="
cmake -S openfalcon -B openfalcon/build/host
cmake --build openfalcon/build/host --parallel

echo "=== [3/4] Run 13 OpenFalcon Host C++ test suites ==="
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
    ui_engine_v2_test; do
    echo "--- Running $t ---"
    "./openfalcon/build/host/$t"
done

echo "=== [4/4] Run OpenFalcon Hub Rust unit tests ==="
cargo test --manifest-path openfalcon-hub/Cargo.toml

echo "[PASS] All contract checks, 13 OpenFalcon C++ test suites, and OpenFalcon Hub Rust tests passed."
