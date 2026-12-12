#!/usr/bin/env bash
# Synthesise with Yosys and check the "no latch" / elaboration assertions.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"

if ! command -v yosys >/dev/null 2>&1; then
    if [ -x /tmp/ossdl/oss-cad-suite/bin/yosys ]; then
        export PATH=/tmp/ossdl/oss-cad-suite/bin:$PATH
    elif [ -x /tmp/edavenv/bin/yowasp-yosys ]; then
        YOSYS=/tmp/edavenv/bin/yowasp-yosys
    else
        echo "error: yosys not found" >&2
        exit 1
    fi
fi

mkdir -p build
${YOSYS:-yosys} -l build/synth.log -s synth/synth.ys
# Show the final statistics and prove that no latch cells were inferred.
sed -n '/Printing statistics/,$p' build/synth.log | sed -n '1,40p'
if grep -q '\$latch\|\$dlatch' build/synth.log; then
    echo "FAIL: latch inferred" >&2
    exit 1
fi
echo "synthesis: no latches inferred"
