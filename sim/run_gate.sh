#!/usr/bin/env bash
# Gate-level simulation: run the same self-checking testbench against the
# Yosys gate netlist using the Yosys cell simulation models.
#
# Requires synth/run.sh to have produced build/median_stream_netlist.v.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"

if ! command -v iverilog >/dev/null 2>&1; then
    if [ -x /tmp/ossdl/oss-cad-suite/bin/iverilog ]; then
        export PATH=/tmp/ossdl/oss-cad-suite/bin:$PATH
    else
        echo "error: iverilog not found" >&2
        exit 1
    fi
fi

NETLIST=build/median_stream_netlist.v
if [ ! -f "$NETLIST" ]; then
    echo "error: $NETLIST missing; run synth/run.sh first" >&2
    exit 1
fi

# Locate Yosys' behavioural models for its internal cells.
SIMCELLS=""
for cand in "$(dirname "$(command -v yosys)")/../share/yosys/simcells.v" \
            /tmp/ossdl/oss-cad-suite/share/yosys/simcells.v \
            /usr/share/yosys/simcells.v; do
    if [ -f "$cand" ]; then SIMCELLS="$cand"; break; fi
done
if [ -z "$SIMCELLS" ]; then
    echo "error: simcells.v not found" >&2
    exit 1
fi

mkdir -p build
iverilog -g2012 -D GATE_SIM -o build/tb_gate.vvp -s tb_median_stream \
    "$SIMCELLS" "$NETLIST" tb/tb_median_stream.sv
vvp build/tb_gate.vvp | tee build/gate_sim.log
