#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
"""Quartus Analysis & Synthesis of palim_cdrom_atapi alone, for an area figure.

Usage: area.py --quartus <quartus/bin64> --out <build folder> [--device 5CSEBA6U23I7]
       [--ring BITS] [--small]
Writes a project into the build folder, runs quartus_map and prints the
logic utilization (ALMs needed) and block memory bits from the report. For a
comparison run it twice with the same options, with and without --small, and
a build folder for each. The M10K blocks are only known after a fit.
Synthesis estimate only: no fit, no timing.
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--quartus", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--small", action="store_true", help="palim_cdrom_atapi_small instead")
    ap.add_argument("--device", default="5CSEBA6U23I7")
    ap.add_argument("--ring", type=int, default=11, help="AUDIO_RING_BITS")
    args = ap.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    top = "palim_cdrom_atapi_small" if args.small else "palim_cdrom_atapi"
    names = [top, top + "_mem"] if args.small else [top]
    (out / "atapi.qpf").write_text('PROJECT_REVISION = "atapi"\n')
    (out / "atapi.qsf").write_text("\n".join([
        "set_global_assignment -name FAMILY \"Cyclone V\"",
        f"set_global_assignment -name DEVICE {args.device}",
        f"set_global_assignment -name TOP_LEVEL_ENTITY {top}",
        f"set_parameter -name AUDIO_RING_BITS {args.ring}",
        *(f"set_global_assignment -name SYSTEMVERILOG_FILE \"{(ROOT / 'rtl' / (n + '.sv')).as_posix()}\"" for n in names),
        # Keep the ports so the logic is not removed; no pins are placed.
        "set_instance_assignment -name VIRTUAL_PIN ON -to *",
        "set_global_assignment -name OPTIMIZATION_MODE BALANCED",
        "",
    ]))
    q = Path(args.quartus) / "quartus_map"
    r = subprocess.run([str(q), "atapi", "-c", "atapi"], cwd=out, capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stdout[-3000:], r.stderr[-2000:])
        return 1
    text = (out / "atapi.map.rpt").read_text(errors="replace")
    fields = {}
    for key in ("Estimate of Logic utilization (ALMs needed)", "Combinational ALUT usage for logic",
                "Dedicated logic registers", "Total block memory bits"):
        m = re.search(r";\s*" + re.escape(key) + r"\s*;\s*([\d,]+)", text)
        fields[key] = m.group(1) if m else "?"
        print(f"{key}: {fields[key]}")
    print("PASS|ATAPI-AREA|ALM {} (estimate), registers {}, block memory bits {}".format(
        fields["Estimate of Logic utilization (ALMs needed)"], fields["Dedicated logic registers"],
        fields["Total block memory bits"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
