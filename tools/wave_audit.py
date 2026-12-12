#!/usr/bin/env python3
"""Independent audit of the median_stream waveform.

Parses build/tb_median_stream.vcd (no third-party VCD library) and, using only
the pin-level handshakes dumped by the testbench:

  * reconstructs every input row (length, pixels, configuration in force at its
    sof beat) and every output row (length, pixels);
  * checks input/output row counts and lengths match one-for-one;
  * recomputes each median from the input pixels with the row's configuration
    and compares it with the output pixels;
  * checks output framing: exactly one m_sof at the first beat and one m_eol at
    the last beat of every row, no interleaving.

The audit is deliberately independent of the SystemVerilog reference model, so
the two agree only if the design is right.  Run after sim/run.sh.
"""

import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
VCD = HERE / "build" / "tb_median_stream.vcd"
PIX_W = 8


# --------------------------------------------------------------------------
# Minimal VCD reader
# --------------------------------------------------------------------------
def parse_vcd(path):
    ids = {}                 # id -> (name, width)
    values = {}              # id -> list[(time, int)]
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        tokens = fh.read().split()

    i = 0
    t = 0
    scope = []
    in_dumpvars = False
    cur = {}                 # id -> current value
    while i < len(tokens):
        tok = tokens[i]
        if tok == "$scope":
            scope.append(tokens[i + 2])
            i += 3
        elif tok == "$upscope":
            scope.pop()
            i += 1
        elif tok == "$var":
            # $var wire 8 ! data [7:0] $end
            width = int(tokens[i + 2])
            vid = tokens[i + 3]
            name = tokens[i + 4]
            i += 5
            while tokens[i] != "$end":
                i += 1
            i += 1
            full = ".".join(scope + [name])
            ids[vid] = (full, width)
            cur[vid] = 0
        elif tok == "$enddefinitions":
            i += 2                       # skip $end
            in_dumpvars = False
        elif tok.startswith("$dumpvars") or tok == "$dumpvars":
            in_dumpvars = True
            i += 1
        elif tok.startswith("$end"):
            in_dumpvars = False
            i += 1
        elif tok.startswith("#"):
            t = int(tok[1:])
            i += 1
        elif tok and tok[0] in "01xz":
            vid = tok[1:]
            if vid in ids:
                bit = 1 if tok[0] == "1" else 0
                values.setdefault(vid, [])
                if not values[vid] or values[vid][-1][0] != t:
                    values[vid].append((t, bit))
                else:
                    values[vid][-1] = (t, bit)
            i += 1
        elif tok == "b":
            bits = tokens[i + 1]
            vid = tokens[i + 2]
            i += 3
            if vid in ids:
                if "x" in bits or "z" in bits:
                    val = 0
                else:
                    val = int(bits, 2)
                values.setdefault(vid, [])
                if not values[vid] or values[vid][-1][0] != t:
                    values[vid].append((t, val))
                else:
                    values[vid][-1] = (t, val)
        else:
            i += 1

    name_to_id = {name: vid for vid, (name, _) in ids.items()}
    return name_to_id, values


def at(sig, t):
    """Value of a signal strictly before time t (i.e. sampled just before the
    edge recorded at t).  VCD records a change *at* t, so the value seen by
    the DUT on that edge is the last change with time < t."""
    rows = sig
    if not rows or t <= rows[0][0]:
        return 0
    lo, hi = 0, len(rows) - 1
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if rows[mid][0] < t:
            lo = mid
        else:
            hi = mid - 1
    if rows[lo][0] >= t:
        return 0
    return rows[lo][1]


def main():
    if not VCD.exists():
        print(f"error: {VCD} not found; run sim/run.sh first")
        return 2

    name_to_id, values = parse_vcd(VCD)

    def get(name):
        vid = name_to_id.get(name)
        return values.get(vid, []) if vid is not None else []

    s_valid = get("tb_median_stream.s_valid")
    s_ready = get("tb_median_stream.s_ready")
    s_sof   = get("tb_median_stream.s_sof")
    s_eol   = get("tb_median_stream.s_eol")
    s_data  = get("tb_median_stream.s_data")
    m_valid = get("tb_median_stream.m_valid")
    m_ready = get("tb_median_stream.m_ready")
    m_sof   = get("tb_median_stream.m_sof")
    m_eol   = get("tb_median_stream.m_eol")
    m_data  = get("tb_median_stream.m_data")
    cfg_w5  = get("tb_median_stream.cfg_win5")
    cfg_pz  = get("tb_median_stream.cfg_pad_zero")

    clk = get("tb_median_stream.clk")

    # Sample strictly at rising clock edges: VCD records a change *at* the same
    # time as the edge, so the value the DUT sampled is the one in force just
    # before it.  Sampling at every signal transition would double-count beats
    # whenever ready also toggles on a falling edge.
    times = []
    prev = 0
    for t, v in clk:
        if v == 1 and prev == 0 and t > 0:
            times.append(t)
        prev = v

    in_rows = []      # list of dict(len, px, win5, padz, ...)
    out_rows = []
    cur_in = None
    cur_out = None
    errors = []

    for t in times:
        sv = at(s_valid, t) and at(s_ready, t)
        mv = at(m_valid, t) and at(m_ready, t)
        if sv:
            sof = at(s_sof, t)
            eol = at(s_eol, t)
            d = at(s_data, t)
            if sof:
                if cur_in is not None:
                    errors.append(f"t={t}: sof while input row open")
                cur_in = {"len": 0, "px": [], "win5": at(cfg_w5, t),
                          "padz": at(cfg_pz, t), "start": t}
            if cur_in is None:
                errors.append(f"t={t}: input beat before first sof")
                cur_in = {"len": 0, "px": [], "win5": 0, "padz": 0, "start": t}
            cur_in["px"].append(d)
            cur_in["len"] += 1
            if eol:
                in_rows.append(cur_in)
                cur_in = None
        if mv:
            sof = at(m_sof, t)
            eol = at(m_eol, t)
            d = at(m_data, t)
            if sof:
                if cur_out is not None:
                    errors.append(f"t={t}: m_sof while output row open")
                cur_out = {"len": 0, "px": [], "start": t}
            if cur_out is None:
                errors.append(f"t={t}: output beat outside a row")
                cur_out = {"len": 0, "px": [], "start": t}
            cur_out["px"].append(d)
            cur_out["len"] += 1
            if eol:
                out_rows.append(cur_out)
                cur_out = None

    if cur_in is not None:
        errors.append("waveform ends with an open input row")
    if cur_out is not None:
        errors.append("waveform ends with an open output row")

    # ---- length and value audit -------------------------------------------
    def model_row(px, win5, padz):
        n = 5 if win5 else 3
        out = []
        L = len(px)
        for k in range(L):
            taps = []
            for t in range(n):
                idx = k - 2 + t if win5 else k - 1 + t
                if idx < 0 or idx > L - 1:
                    taps.append(0 if padz else px[max(0, min(L - 1, idx))])
                else:
                    taps.append(px[idx])
            taps.sort()
            out.append(taps[n // 2])
        return out

    if len(in_rows) != len(out_rows):
        errors.append(f"row count: {len(in_rows)} input rows, "
                      f"{len(out_rows)} output rows")

    checked_pix = 0
    for r, (ir, orow) in enumerate(zip(in_rows, out_rows)):
        if ir["len"] != orow["len"]:
            errors.append(f"row {r}: input len {ir['len']}, output len "
                          f"{orow['len']}")
            continue
        exp = model_row(ir["px"], ir["win5"], ir["padz"])
        if exp != orow["px"]:
            for k, (a, b) in enumerate(zip(exp, orow["px"])):
                if a != b:
                    errors.append(f"row {r} (len {ir['len']}, win5={ir['win5']}"
                                  f", padz={ir['padz']}): pixel {k} = {b}, "
                                  f"expected {a}")
                    break
        checked_pix += ir["len"]

    # ---- report ------------------------------------------------------------
    print(f"waveform audit: {VCD.relative_to(HERE)}")
    print(f"  input rows : {len(in_rows)}  "
          f"({sum(r['len'] for r in in_rows)} pixels)")
    print(f"  output rows: {len(out_rows)} "
          f"({sum(r['len'] for r in out_rows)} pixels)")
    print(f"  values compared: {checked_pix}")

    # Compact per-row table for the long rows used for waveform inspection.
    long_rows = [r for r in range(len(in_rows)) if in_rows[r]["len"] >= 32]
    if long_rows:
        print("  long rows:")
        print("    row  len  win5 padz  in_len out_len  medians-ok")
        for r in long_rows:
            ir, orow = in_rows[r], out_rows[r]
            ok = (ir["len"] == orow["len"] and
                  model_row(ir["px"], ir["win5"], ir["padz"]) == orow["px"])
            print(f"    {r:3d}  {ir['len']:3d}   {ir['win5']:d}    "
                  f"{ir['padz']:d}    {ir['len']:3d}     {orow['len']:3d}"
                  f"      {'yes' if ok else 'NO'}")

    if errors:
        print(f"FAIL: {len(errors)} waveform audit errors")
        for e in errors[:20]:
            print("  " + e)
        return 1
    print("PASS: waveform rows, lengths and medians all match")
    return 0


if __name__ == "__main__":
    sys.exit(main())
