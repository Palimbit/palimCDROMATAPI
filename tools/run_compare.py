#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
"""Compare palim_cdrom_atapi_small with palim_cdrom_atapi under Verilator.

Checks that the generated memory file matches the program source, runs the
comparison bench for each seed and, with --controls, runs it on copies of the
small drive with one deliberate error each, which it has to notice.
Functional simulation only: no timing or hardware claim.

Usage: run_compare.py [--verilator PATH] [--work DIR] [--seeds 1-4]
       [--steps N] [--clock HZ] [--device 0|1] [--shadow 0|1]
       [--ring BITS] [--controls]
"""
import argparse
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import atapi_asm  # noqa: E402
from run_tests import drop_headers, find_verilator  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
OLD = ROOT / "rtl" / "palim_cdrom_atapi.sv"
NEW = ROOT / "rtl" / "palim_cdrom_atapi_small.sv"
BENCH = ROOT / "tests" / "palim_cdrom_atapi_compare_tb.sv"
TOP = "palim_cdrom_atapi_compare_tb"

# name: (file, anchor, replacement)
CONTROLS = {
    "msf-offset": ("asm", "        LD V\n        ADD #150\n        ST V\n        JMP pl_msf",
                   "        LD V\n        ADD #149\n        ST V\n        JMP pl_msf"),
    "read-past-the-end": ("asm", "        LD V\n        SUB T\n        BRN C,ck_rangelba", "        LD V\n        SUB T\n        NOP"),
    "attention-kept": ("asm", "        ST S_KEY\n        LD #0\n        ST UA", "        ST S_KEY\n        LD #0\n        NOP"),
    "sotc-ignored": ("asm", "        LD SOTC\n        BR Z,pc1", "        LD SOTC\n        JMP pc1"),
    "stale-track": ("asm", "        ST POS\n        ST CTRK\n        OUT CLEAR,CL_MCHG", "        ST POS\n        NOP\n        OUT CLEAR,CL_MCHG"),
    "full-volume": ("asm", "        SUB #0xff00\n        BRN Z,gain1", "        SUB #0xff00\n        JMP gain1"),
    "both-channels-rounding": ("sv", "t[0] && !(&s)", "t[0]"),
    "ring-overflow": ("sv", "(ring_sectors==SW'(RING_FULL) && past_mark)", "ring_sectors==SW'(RING_FULL)"),
    "interrupt-kept": ("sv", "if(host_rd && at_cmd && sel)pending<=0;", "if(host_rd && at_cmd && sel && !drq)pending<=0;"),
    "sector-word-lost": ("sv", "assign sec_rd_ready=es==E_DATA && !silent && !accept;", "assign sec_rd_ready=es==E_DATA && !silent;"),
}


def build(verilator, new, mem, work, args):
    work.mkdir(parents=True, exist_ok=True)
    cmd = [str(verilator), "--binary", "--timing", "--assert", "-O3", "-Wno-fatal", "-Wno-lint", "-Wno-style",
           "--top-module", TOP, "-Mdir", str(work / "obj"), "-j", "2", "-CFLAGS", "-std=gnu++23",
           f"-GCLOCK_HZ={args.clock}", f"-GDEVICE={args.device}", f"-GSHADOW={args.shadow}", f"-GRING_BITS={args.ring}",
           str(OLD), str(new), str(mem), str(BENCH)]
    r = subprocess.run(cmd, cwd=work, capture_output=True, text=True)
    exe = work / "obj" / ("V" + TOP + (".exe" if sys.platform == "win32" else ""))
    if r.returncode != 0 or not exe.exists():
        shutil.rmtree(work / "obj", ignore_errors=True)
        sys.exit((r.stdout + r.stderr)[-3000:])
    drop_headers(work / "obj")
    return exe


def simulate(exe, seed, steps):
    r = subprocess.run([str(exe), f"+seed={seed}", f"+steps={steps}"], capture_output=True, text=True, timeout=3600)
    lines = [x for x in (r.stdout + r.stderr).splitlines() if x.split("|")[0] in ("PASS", "FAIL", "LATENCY", "SENSE")]
    return r.returncode == 0 and any(x.startswith("PASS|COMPARE|") for x in lines), lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--verilator")
    ap.add_argument("--work", default=str(ROOT / "work" / "compare"))
    ap.add_argument("--seeds", default="1-4")
    ap.add_argument("--steps", type=int, default=1000)
    ap.add_argument("--clock", type=int, default=10000000)
    ap.add_argument("--device", type=int, default=1)
    ap.add_argument("--shadow", type=int, default=0)
    ap.add_argument("--ring", type=int, default=11)
    ap.add_argument("--controls", action="store_true", help="run the deliberate errors only")
    ap.add_argument("--only", help="run only this control")
    args = ap.parse_args()
    verilator = find_verilator(args.verilator)
    work = Path(args.work).resolve()
    first, _, last = args.seeds.partition("-")
    seeds = range(int(first), int(last or first) + 1)

    source = atapi_asm.SRC.read_text(encoding="utf-8")
    if atapi_asm.Asm(source).sv() != atapi_asm.OUT.read_text(encoding="utf-8"):
        print("FAIL|ATAPI-ASM|the generated memory file does not match the source")
        return 1
    print("PASS|ATAPI-ASM|the generated memory file matches the source")
    ok = True
    if not args.controls:
        exe = build(verilator, NEW, atapi_asm.OUT, work / f"c{args.clock}-d{args.device}{args.shadow}-r{args.ring}", args)
        for seed in seeds:
            good, lines = simulate(exe, seed, args.steps)
            print("\n".join(lines), flush=True)
            ok = ok and good
        shutil.rmtree(exe.parent, ignore_errors=True)   # several hundred MB per build
        return 0 if ok else 1

    rtl = NEW.read_text(encoding="utf-8")
    for name, (which, anchor, mutant) in CONTROLS.items():
        if args.only and name != args.only:
            continue
        text = source if which == "asm" else rtl
        if text.count(anchor) != 1:
            print(f"FAIL|CONTROL-{name}|anchor found {text.count(anchor)} times")
            ok = False
            continue
        text = text.replace(anchor, mutant)
        cwork = work / f"control-{name}"
        cwork.mkdir(parents=True, exist_ok=True)
        new, mem = NEW, atapi_asm.OUT
        if which == "asm":
            mem = cwork / atapi_asm.OUT.name
            mem.write_text(atapi_asm.Asm(text).sv(), encoding="utf-8")
        else:
            new = cwork / NEW.name
            new.write_text(text, encoding="utf-8")
        exe = build(verilator, new, mem, cwork, args)
        for seed in seeds:
            good, lines = simulate(exe, seed, args.steps)
            if not good:
                break
        shutil.rmtree(exe.parent, ignore_errors=True)
        if good:
            print(f"FAIL|CONTROL-{name}|not noticed", flush=True)
            ok = False
        else:
            print(f"PASS|CONTROL-{name}|{(lines or ['stopped'])[0]}", flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
