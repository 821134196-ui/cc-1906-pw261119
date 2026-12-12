#!/usr/bin/env bash
# Build and run the self-checking simulation.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"

if ! command -v iverilog >/dev/null 2>&1; then
    if [ -x /tmp/ossdl/oss-cad-suite/bin/iverilog ]; then
        export PATH=/tmp/ossdl/oss-cad-suite/bin:$PATH
    else
        echo "error: iverilog not found (install oss-cad-suite or iverilog)" >&2
        exit 1
    fi
fi

mkdir -p build
iverilog -g2012 -Wall -D WAVE_INTERNAL -o build/tb_median_stream.vvp \
    -s tb_median_stream rtl/median_stream.v tb/tb_median_stream.sv
vvp build/tb_median_stream.vvp
