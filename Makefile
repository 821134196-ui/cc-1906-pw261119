# median_stream build targets
#
#   make sim     - compile and run the self-checking testbench
#   make synth   - run Yosys and the no-latch / elaboration assertions
#   make gate    - run the testbench on the gate netlist (after synth)
#   make audit   - parse the VCD and re-check rows, lengths and medians
#   make all     - sim, synth, gate, audit
#   make clean   - remove build products

.PHONY: all sim synth gate audit clean

all: sim synth gate audit

sim:
	bash sim/run.sh

synth:
	bash synth/run.sh

gate:
	bash sim/run_gate.sh

audit:
	python3 -I tools/wave_audit.py

clean:
	rm -rf build
