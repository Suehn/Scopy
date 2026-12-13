#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p scripts/e2e/build

compile_if_needed() {
    local src="$1"
    local dst="$2"
    if [[ ! -x "$dst" || "$src" -nt "$dst" ]]; then
        swiftc -O "$src" -o "$dst"
    fi
}

compile_if_needed scripts/e2e/bridge.swift scripts/e2e/build/bridge
for tool in typekeys warp winpos statusclick wheel; do
    compile_if_needed "scripts/perf-scroll/$tool.swift" "scripts/e2e/build/$tool"
done
