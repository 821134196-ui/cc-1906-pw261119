# median_stream

Streaming 1-D median filter for 8-bit greyscale pixel rows, delivered with a
self-checking testbench, a Yosys synthesis flow and an independent waveform
audit.

## Interface

| Signal | Dir | Description |
|---|---|---|
| `clk`, `rst_n` | in | Clock, active-low synchronous reset |
| `cfg_win5` | in | 1 = 5-tap window, 0 = 3-tap window |
| `cfg_pad_zero` | in | 1 = zero padding, 0 = edge replication |
| `s_data[7:0]` | in | Input pixel |
| `s_valid`, `s_ready` | in/out | Input handshake |
| `s_sof` | in | First pixel of a row (accepted with its beat) |
| `s_eol` | in | Last pixel of a row (accepted with its beat) |
| `m_data[7:0]` | out | Filtered pixel |
| `m_valid`, `m_ready` | out/in | Output handshake |
| `m_sof` | out | First result of a row |
| `m_eol` | out | Last result of a row |

* Exactly one result is produced for every accepted input pixel, so a row of
  `N` input pixels always yields `N` output pixels.
* `s_sof & s_eol` on the same beat is legal (one-pixel row).
* A beat moves when `valid && ready` on a rising edge.

## Behaviour

**Window and edges.** For output pixel `k` of a row of length `L` the window
covers `k-2..k+2` (5-tap) or `k-1..k+1` (3-tap).  Taps outside the row use the
active padding mode: edge replication repeats `x[0]` / `x[L-1]`, zero padding
uses `0`.  Rows shorter than the window (including 1- and 2-pixel rows) are
padded the same way and still produce `L` results.

**Run-time configuration.** `cfg_win5` and `cfg_pad_zero` are sampled on the
`s_sof` beat and held for that whole row.  A change in the middle of a row is
ignored; it takes effect on the next `s_sof`.  This holds even while the row is
stalled by backpressure, because the latched configuration travels with the row
state rather than with the live pins.

**Backpressure.** Results are pushed through a 4-entry fall-through FIFO; the
input handshake is throttled when it fills.  `m_ready` may be low for any number
of cycles — mid-row, at a row boundary, or while a short row is followed by a
long one.  The tap pipeline only advances on accepted beats, so the window
cannot slip, no pixel is lost or duplicated, and no tail pixel of one row can
appear after the next row's `m_sof`.

**Reset.** Synchronous, active-low.  `rst_n` clears the tap chain, FIFO and row
state.

## Implementation notes

* Widths and counters are register-only; there is no line buffer, so latency is
  a handful of cycles and independent of row length.
* A five-deep tap shift register feeds both median cells in parallel:
  * 5-input median: 9-comparator sorting network, lane 2 (zero-one principle
    checked over all 32 binary inputs);
  * 3-input median: 3-comparator network.
  The row's latched `cfg_win5` selects the result.
* The first two results of a row are produced from a tail flush after `s_eol`;
  both the entry and the flush state use the same padding values, which is what
  makes short rows and normal edge padding share one datapath.

## Files

```
rtl/median_stream.v        design (synthesisable, `default_nettype none`)
tb/tb_median_stream.sv     self-checking testbench
sim/run.sh                 compile and run the RTL simulation
sim/run_gate.sh            run the same testbench on the Yosys gate netlist
synth/synth.ys             Yosys script (elaboration, latch check, stats)
synth/run.sh               run the Yosys script
tools/wave_audit.py        independent VCD audit (rows, lengths, medians)
tools/median_stream.gtkw   GTKWave view (pins + row state)
Makefile                   `make sim`, `make synth`, `make gate`, `make audit`
```

## Running

Requires Icarus Verilog (`iverilog`/`vvp`) and Yosys.  If they are not on
`PATH`, the scripts fall back to `/tmp/ossdl/oss-cad-suite/bin`.

```sh
make all          # RTL sim, synthesis, gate sim, waveform audit
make sim          # testbench only
make synth        # Yosys only
make gate         # gate-level simulation (after make synth)
make audit        # waveform audit only (needs the VCD from make sim)
```

The testbench prints `PASS: <n> output checks, <n> rows`.  The audit prints
`PASS: waveform rows, lengths and medians all match` and a table of the long
rows used for visual inspection.

To inspect the waveform:

```sh
gtkwave build/tb_median_stream.vcd tools/median_stream.gtkw
```

## Test coverage

1. Every row length 1..10 in all four window/padding configurations.
2. Line-by-line configuration switches.
3. Short rows (1, 2, 3, 4, 5, 1) immediately followed by long rows.
4. Random multi-cycle backpressure over 60 mixed rows.
5. Configuration changed in the middle of a row; the row must keep its own
   configuration.
6. Moving-impulse patterns.
7. Long rows (48 pixels) in each configuration, for waveform inspection.
8. Deterministic long ready stalls at row boundaries and mid-row.
9. Configuration changed immediately after `eol` (before the previous row has
   drained); the new value must apply to the next row only.
10. Five extra random seeds over 40 rows each.

The waveform audit re-derives input and output row lengths and every median
straight from the pins, independently of the testbench reference model.

## Synthesis

`make synth` runs `read_verilog -sv`, `hierarchy -check`, `proc`/`opt`/`fsm`/
`memory`/`techmap`, then asserts that no `$latch`/`$dlatch` cells exist and runs
`check -assert`.  The current result is roughly 2.4k cells (generic gates and
flip-flops) with no latches and no unmapped memories.

`make gate` re-runs the full self-checking testbench against that gate netlist
using the Yosys cell models; it produces the same `PASS: 2837 output checks,
193 rows` as the RTL run.
