#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
"""Run the palim_cdrom_atapi Verilator bench, then negative controls.

Each control copies the RTL into a work folder, changes one behaviour and
checks that the bench fails with the expected FAIL|<check>| marker. This
shows the bench catches that behaviour. Functional simulation only: no
timing or hardware claim.

Usage: run_tests.py [--verilator PATH] [--work DIR] [--no-controls] [--small]
--small runs the same bench on palim_cdrom_atapi_small, with controls of its own;
run_compare.py has more of them.
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import atapi_asm  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl" / "palim_cdrom_atapi.sv"
SMALL = [ROOT / "rtl" / "palim_cdrom_atapi_small.sv", ROOT / "rtl" / "palim_cdrom_atapi_small_mem.sv"]
BENCH = ROOT / "tests" / "palim_cdrom_atapi_tb.sv"

EXPECTED = [
    "ATAPI-SIGNATURE", "ATAPI-IDENTIFY", "ATAPI-INQUIRY", "ATAPI-TUR", "ATAPI-SENSE",
    "ATAPI-CAPACITY", "ATAPI-TOC", "ATAPI-MODE", "ATAPI-READ", "ATAPI-COMMANDS",
    "ATAPI-MEDIA-CHANGE", "ATAPI-ATA", "ATAPI-RESET", "ATAPI-PLAY-NOT-RAW", "ATAPI-SENSE-KEPT", "ATAPI-MIXED-TOC", "ATAPI-RESET-SECTOR", "ATAPI-RAW-READ",
    "ATAPI-PLAY-CHECKS", "ATAPI-PLAY", "ATAPI-PLAY-MSF", "ATAPI-SUBCHANNEL", "ATAPI-PAUSE",
    "ATAPI-AUDIO-PAGE", "ATAPI-MODE-DEFAULTS", "ATAPI-PLAY-LATE", "ATAPI-PLAY-STOP",
    "ATAPI-DISC-CHANGE-SECTOR", "ATAPI-REQUEST-WAITS", "ATAPI-PACKET-DRQ", "ATAPI-PLAY-CHANGE", "ATAPI",
]

# The bench runs with the default audio ring and with a large one.
RINGS = {"bench": [], "bench-ring13": ["-GRING_BITS=13"]}

# name: (anchor in the RTL, replacement, expected FAIL check prefix[, bench parameters])
CONTROLS = {
    "signature": (
        "sc<=8'h01;sn<=8'h01;cl<=8'h14;ch<=8'heb;\n        dh<=",
        "sc<=8'h01;sn<=8'h01;cl<=8'h00;ch<=8'h00;\n        dh<=",
        "SIGNATURE"),
    "no-unit-attention-on-change": (
        "if(media_change)begin\n            ua<=1;",
        "if(1'b0)begin\n            ua<=1;",
        "TUR-CHANGED"),
    "inquiry-clears-attention": (
        "else if(ua && opcode!=8'h12 && opcode!=8'h03)",
        "else if(ua && opcode!=8'h03)",
        "INQUIRY"),
    "attention-until-request-sense": (
        "if(!media_change)ua<=0;",
        "",
        "TUR-REPEATED"),
    "limit-ignored": (
        "end else if(limit_covers)begin",
        "end else if(1'b1)begin",
        "READ10-LIMIT"),
    "odd-limit-not-rounded": (
        "wire [11:0] lim_even={lim_eff[11:1],1'b0};",
        "wire [11:0] lim_even=lim_eff[11:0];",
        "READ10-ODD-LIMIT"),
    "range-unchecked": (
        "else if(lba_beyond || end_beyond)",
        "else if(1'b0)",
        "READ10-RANGE"),
    "msf-wrong": (
        "acc_b=cv_phase ? 21'd75:21'd4500;",
        "acc_b=cv_phase ? 21'd74:21'd4500;",
        "TOC-MSF"),
    "no-media-ready": (
        "8'h00:begin   // TEST UNIT READY (SFF 10.8.26, p.199)\n                        if(!media_present)",
        "8'h00:begin   // TEST UNIT READY (SFF 10.8.26, p.199)\n                        if(1'b0)",
        "TUR-NO-DISC"),
    "sense-not-cleared": (
        "if(kind==K_SENSE && !chk)begin sense_key<=4'h0;",
        "if(1'b0)begin sense_key<=4'h0;",
        "SENSE-CLEARED"),
    "failed-sense-cleared": (
        "if(kind==K_SENSE && !chk)begin sense_key<=4'h0;",
        "if(kind==K_SENSE)begin sense_key<=4'h0;",
        "SENSE-LIMIT-0"),
    "interrupt-on-packet-drq": (
        "sc<={sc[7:3],3'b001};limit<={ch,cl};pkt_word<=0;state<=S_PKT;",
        "sc<={sc[7:3],3'b001};limit<={ch,cl};pkt_word<=0;state<=S_PKT;pending<=1;",
        ""),
    "device-reset-loses-dev": (
        "signature(1'b1);err_r<=8'h01;drdy_en<=0;dsc<=0;",
        "signature(1'b0);err_r<=8'h01;drdy_en<=0;dsc<=0;",
        "DEVICE-RESET"),
    # A sector that was asked for is taken to its done beat.
    "reset-leaves-words": (
        "assign sec_rd_ready=md==MD_DATA || af==AF_DATA;",
        "assign sec_rd_ready=state==S_MDATA || af==AF_DATA;",
        "RESET-SECTOR"),
    "reset-leaves-done": (
        "assign sec_done_ready=md==MD_DONE || af==AF_DONE;",
        "assign sec_done_ready=state==S_MDONE || af==AF_DONE;",
        "REQUEST"),
    # The next request waits for the old sector.
    "request-during-old-sector": (
        "wire md_accept=state==S_MREQ && md==MD_IDLE &&",
        "wire md_accept=state==S_MREQ &&",
        "RESET-SECTOR"),
    "diagnostic-interrupts": (
        "if(DEVICE==0)pending<=1;",
        "pending<=1;",
        "DIAGNOSTIC"),
    # MODE1 user data starts at byte 16 of a 2352-byte sector.
    "raw-offset": (
        "wire [9:0] fill_addr=md_raw ? 10'(md_word-11'd8):md_word[9:0];",
        "wire [9:0] fill_addr=md_raw ? 10'(md_word-11'd6):md_word[9:0];",
        "MIXED-READ"),
    # Each track's descriptor carries its own control nibble.
    "toc-control-fixed": (
        "2'd0:dw_data<={4'h1,1'b0,!e_audio,2'b00,8'h00};",
        "2'd0:dw_data<={4'h1,1'b0,1'b1,2'b00,8'h00};",
        "MIXED-TOC"),
    # The pre-gap that is not in the image moves the later tracks.
    "pregap-offset-ignored": (
        "else begin af_file<=lk_file;af<=AF_REQ;end",
        "else begin af_file<=fetch_lba;af<=AF_REQ;end",
        "PLAY-MSF"),
    "pregap-not-silent": (
        "else if(lk_lba<e_silence)af<=AF_ZERO;",
        "else if(1'b0)af<=AF_ZERO;",
        "PLAY-MSF"),
    # PLAY AUDIO MSF counts the 150-frame offset.
    "play-msf-offset": (
        "play_s<=msf_ff ? head_lba:acc_y[19:0];",
        "play_s<=msf_ff ? head_lba:acc_y[19:0]+20'd1;",
        "PLAY-MSF"),
    # A frame is two words, left then right.
    "channels-swapped": (
        "3'd2:begin o_l<=o_have ? ring_q:16'sd0;o_st<=3'd3;end\n            3'd3:begin o_r<=o_have ? ring_q:16'sd0;o_st<=3'd4;end",
        "3'd2:begin o_r<=o_have ? ring_q:16'sd0;o_st<=3'd3;end\n            3'd3:begin o_l<=o_have ? ring_q:16'sd0;o_st<=3'd4;end",
        "PLAY"),
    # Status 13h is returned once.
    "completed-status-kept": (
        "if(kind==K_SUBQ && !chk && pstate==P_IDLE)presult<=R_NONE;",
        "if(1'b0)presult<=R_NONE;",
        "PLAY-DONE-ONCE"),
    # Audio blocks are not data.
    "audio-read-as-data": (
        "if(e_audio)check(SK_ILLEGAL,ASC_MODE,1'b1,{12'd0,lba});",
        "if(1'b0)check(SK_ILLEGAL,ASC_MODE,1'b1,{12'd0,lba});",
        "MIXED-READ-AUDIO"),
    # Audio needs an image of 2352-byte sectors.
    "play-without-raw": (
        "if(!e_audio || !media_raw)check(",
        "if(!e_audio)check(",
        "PLAY-NOT-RAW"),
    # A play may not run into a data track.
    "play-into-data": (
        "else if(!e_audio)check(SK_ILLEGAL,ASC_END_OF_AREA,1'b0,32'd0);",
        "else if(1'b0)check(SK_ILLEGAL,ASC_END_OF_AREA,1'b0,32'd0);",
        "PLAY-INTO-DATA"),
    # PAUSE holds the output.
    "pause-ignored": (
        "else begin pstate<=pkt[8][0] ? P_PLAY:P_PAUSE;state<=S_DONE;end",
        "else begin pstate<=P_PLAY;state<=S_DONE;end",
        "PAUSE"),
    # SOTC ends the play at the next track.
    "sotc-ignored": (
        "if(sotc && lk_next<play_e)play_e<=lk_next;",
        "if(1'b0)play_e<=lk_next;",
        "SOTC"),
    # The port volume scales the output.
    "volume-ignored": (
        "g=v==8'hff ? 10'd256:{2'b00,v};",
        "g=10'd256;",
        "VOLUME"),
    # MODE SENSE tells the default values from the current ones.
    "defaults-are-current": (
        "pc_default<=page_control==2'd2;",
        "pc_default<=0;",
        "MODE-0E-DEFAULT-SOTC"),
    "default-volume-current": (
        "patched=pc_default ? 16'hff01:{vol0,4'd0,sel0};",
        "patched={vol0,4'd0,sel0};",
        "MODE-0E-DEFAULT-VOLUME"),
    # Relative position in a pre-gap is negative.
    "relative-unsigned": (
        "sq_rel<=lk_rel;",
        "sq_rel<={1'b0,lk_lba-e_first};",
        "PLAY-SUBQ"),
    # A larger ring gives a late sector more time.
    "ring-size-ignored": (
        "localparam integer RB=AUDIO_RING_BITS;",
        "localparam integer RB=11;",
        "PLAY-LATE", ["-GRING_BITS=13"]),
    # A sector is asked for only when all of it fits.
    "ring-overfilled": (
        "ring_count<=(RB+1)'((1<<RB)-1176)",
        "ring_count<=(RB+1)'((1<<RB)-588)",
        "PLAY"),
    # The sector of a read keeps the size it was asked for in.
    "sector-size-live": (
        "md_word==(md_raw ? 11'd1175:11'd1023)",
        "md_word==(media_raw ? 11'd1175:11'd1023)",
        "DISC-CHANGE"),
    # An audio sector has the size of the disc that took its request.
    "audio-sector-size-fixed": (
        "begin af_raw<=media_raw;af<=AF_DATA;end",
        "begin af_raw<=1'b1;af<=AF_DATA;end",
        "PLAY-CHANGE"),
    "audio-sector-size-not-kept": (
        "if(af_idx==(af_raw ? 11'd1175:11'd1023))",
        "if(af_idx==(media_raw ? 11'd1175:11'd1023))",
        "PLAY-CHANGE"),
    # A read ends a play.
    "read-keeps-play": (
        "stop_play(R_NONE);   // SFF table 74, p.127",
        "// SFF table 74, p.127",
        "READ-STOPS-PLAY"),
}


# The same for palim_cdrom_atapi_small: (file, anchor, replacement, prefix[, parameters])
ASM, SV = atapi_asm.SRC, SMALL[0]
SMALL_CONTROLS = {
    "attention-until-request-sense": (
        ASM, "        ST UA                       ; reported once", "        NOP", "TUR-REPEATED"),
    "limit-ignored": (
        ASM, "chunk:  LD LIMIT", "chunk:  LD #0xfffe", "READ10-LIMIT"),
    # A sector that was asked for is taken to its done beat.
    "reset-leaves-words": (
        SV, "E_DATA:if(word_in)begin", "E_DATA:if(restart)es<=E_DONE;else if(word_in)begin", "RESET-SECTOR"),
    "reset-leaves-done": (
        SV, "if(word_last)es<=E_DONE;", "if(word_last)es<=to_buffer || to_ring ? E_DONE:E_IDLE;", "REQUEST"),
    # The next request waits for the old sector.
    "request-during-old-sector": (
        ASM, "rd_drain: BR ENG,rd_drain", "rd_drain: NOP", "RE"),
    # A larger ring gives a late sector more time.
    "ring-size-ignored": (
        SV, "localparam integer RB=AUDIO_RING_BITS;", "localparam integer RB=11;", "PLAY-LATE", ["-GRING_BITS=13"]),
    # A sector is asked for only when all of it fits.
    "ring-overfilled": (
        SV, "10'(RING_NEED/2-1)", "10'(RING_NEED/2-130)", "PLAY"),
    "ring-overfilled-13": (
        SV, "localparam integer RING_FULL=RING_WORDS/1176;", "localparam integer RING_FULL=RING_WORDS/1176+1;",
        "PLAY", ["-GRING_BITS=13"]),
    # Sense data that the host did not get stay.
    "failed-sense-cleared": (
        ASM, "        SUB #K_SENSE\n        ADD CHK\n", "        SUB #K_SENSE\n", "SENSE-LIMIT-0"),
    # A failed REQUEST SENSE replaces the sense data of the error before it.
    "failed-sense-added": (
        ASM, "ck_limit: CALL nosense ", "ck_limit: NOP ", "SENSE-REPLACED"),
    # MODE SENSE tells the default values from the current ones.
    "defaults-are-current": (
        ASM, "ms_page: LD T ", "ms_page: LD T\n        AND #0x40 ", "MODE-0E-DEFAULT-SOTC"),
    # Audio needs an image of 2352-byte sectors.
    "play-without-raw": (
        ASM, "        BRN RAW,ck_lba ", "        NOP ", "PLAY-NOT-RAW"),
    # The sector keeps the size it was asked for in.
    "sector-size-live": (
        SV, "(!sec_raw && idx==11'd1023)", "(!media_raw && idx==11'd1023)", "DISC-CHANGE"),
    # A reset does not lose a disc change.
    "disc-change-lost-in-reset": (
        ASM, "media:  LD UA\n", "media:  OUT CLEAR,CL_MCHG\n        LD UA\n", "DISC-CHANGE-THEN-RESET"),
    # Commands go on while the request of a play waits.
    "request-blocks-commands": (
        ASM, "        OUT SECTOR,SEC_RING\n", "        OUT SECTOR,SEC_RING\nplay_req: BR ENG,play_req\n", "busy-timeout|REQUEST-WAITS"),
    "reset-withdraws-play-request": (
        SV, "else if(restart && to_buffer)es<=E_IDLE;", "else if(restart)es<=E_IDLE;", "REQUEST-WAITS"),
    "reset-keeps-read-request": (
        SV, "else if(restart && to_buffer)es<=E_IDLE;", "", "REQUEST-WITHDRAWN"),
    # A command stops the track search of a play.
    "search-not-stopped": (
        ASM, "lk_up:  BR CMD,ret1", "lk_up:  NOP", "PACKET-DRQ"),
    "search-down-not-stopped": (
        ASM, "        BR CMD,ret1\n        LD V\n        SUB CFIRST", "        LD V\n        SUB CFIRST", "PACKET-DRQ"),
}


def find_verilator(arg):
    if arg:
        return Path(arg)
    env = os.environ.get("VERILATOR")
    if env:
        return Path(env)
    found = shutil.which("verilator_bin") or shutil.which("verilator")
    if not found:
        sys.exit("verilator not found: pass --verilator or set VERILATOR")
    return Path(found)


def drop_headers(obj):
    """Delete the precompiled headers of a build (about 290 MB): the executable does not use them."""
    for f in obj.rglob("*.gch"):
        f.unlink(missing_ok=True)


def run(verilator, files, work, params=()):
    work.mkdir(parents=True, exist_ok=True)
    obj = work / "obj"
    if obj.exists():
        shutil.rmtree(obj)
    cmd = [str(verilator), "--binary", "-fno-inline-cfuncs", "--timing", "--assert", "-Wno-fatal", "-Wno-lint", "-Wno-style",
           "--top-module", "palim_cdrom_atapi_tb", "-Mdir", str(obj), "-j", "2", "-CFLAGS", "-std=gnu++23",
           *params, *(str(f) for f in files), str(BENCH)]
    build = subprocess.run(cmd, cwd=work, capture_output=True, text=True)
    if build.returncode != 0:
        shutil.rmtree(obj, ignore_errors=True)
        return None, build.stdout + build.stderr
    drop_headers(obj)
    exe = obj / ("Vpalim_cdrom_atapi_tb.exe" if os.name == "nt" else "Vpalim_cdrom_atapi_tb")
    try:
        sim = subprocess.run([str(exe)], cwd=work, capture_output=True, text=True, timeout=1800)
    finally:
        shutil.rmtree(obj, ignore_errors=True)   # several hundred MB per build
    return sim.returncode, sim.stdout + sim.stderr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--verilator")
    ap.add_argument("--work", default=str(ROOT / "work"))
    ap.add_argument("--no-controls", action="store_true")
    ap.add_argument("--small", action="store_true", help="run the bench on palim_cdrom_atapi_small")
    ap.add_argument("--only", help="run only these controls, separated by commas")
    args = ap.parse_args()
    verilator = find_verilator(args.verilator)
    work = Path(args.work)

    ok = True
    files = SMALL if args.small else [RTL]
    define = ["+define+ATAPI_DUT=palim_cdrom_atapi_small"] if args.small else []
    prefix = "small-" if args.small else ""
    for name, params in ({} if args.only else RINGS).items():
        code, out = run(verilator, files, work / (prefix + name), [*define, *params])
        passes = [line for line in out.splitlines() if line.startswith("PASS|")]
        names = [p.split("|")[1] for p in passes]
        print(f"{prefix}{name}:")
        for line in passes:
            print(line)
        missing = [n for n in EXPECTED if n not in names]
        if code != 0 or missing or any(line.startswith("FAIL|") for line in out.splitlines()):
            print(out[-4000:])
            print(f"FAIL|BENCH|{name}: exit {code}, missing {missing}")
            return 1
    if args.no_controls:
        return 0

    for name, control in (SMALL_CONTROLS if args.small else CONTROLS).items():
        if args.only and name not in args.only.split(","):
            continue
        source, (anchor, mutant, check, *params) = (control[0], control[1:]) if args.small else (RTL, control)
        text = source.read_text(encoding="utf-8")
        if text.count(anchor) != 1:
            print(f"FAIL|CONTROL-{name}|anchor found {text.count(anchor)} times")
            ok = False
            continue
        cwork = work / f"{prefix}control-{name}"
        cwork.mkdir(parents=True, exist_ok=True)
        text = text.replace(anchor, mutant)
        target = source
        if source == atapi_asm.SRC:            # the program: assembled again
            target, text = atapi_asm.OUT, atapi_asm.Asm(text).sv()
        mutated = cwork / target.name
        mutated.write_text(text, encoding="utf-8")
        code, out = run(verilator, [mutated if f == target else f for f in files], cwork, [*define, *(params[0] if params else [])])
        fails = [line for line in out.splitlines() if line.startswith("FAIL|")]
        hit = code not in (0, None) and fails and fails[0].split("|")[1].startswith(tuple(check.split("|")))
        if hit:
            print(f"PASS|CONTROL-{name}|bench fails at {fails[0].split('|')[1]}")
        else:
            print(f"FAIL|CONTROL-{name}|exit {code}, first failure {fails[:1]}, expected {check or 'any'}")
            ok = False
    if ok:
        print("PASS|ATAPI-CONTROLS|every control is caught")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
