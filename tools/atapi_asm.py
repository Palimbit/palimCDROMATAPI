#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
"""Assembler of the palim_cdrom_atapi_small controller.

Reads rtl/palim_cdrom_atapi_small.asm and writes the program ROM and the
data memory, with their contents, as rtl/palim_cdrom_atapi_small_mem.sv. The output
depends on the source only. --check compares instead of writing.

Instruction word, 20 bits:
  branch  [19]=1 [18:15] condition [14] inverted [13] to the accumulator [10:0] target
  data    [19]=0 [18] store [17] output [16:15] function (LD ADD SUB AND)
          [14:13] result (0 function, 1 SWAP, 2 SHR4) [12] input port
          [11] address from X, then X+1 [10:0] address

Source lines ("; comment"):
  label:
  .equ NAME expr          .org addr            .var NAME [value]
  .word NAME expr,...     words at a label (NAME may be -)
  .sv NAME count "expr"   words set by a SystemVerilog constant expression of
                          the module parameters, @ being the word index
  LD|ADD|SUB|AND operand  operand: address expression, #constant, #"SV expr", X+
  IN port      ST address|X+     SWAP     SHR4     DBL (twice the accumulator, through DT)
  BR cond,label   BRN cond,label   JMP label   CALL label   JACC   NOP
  OUT port[,bits]
  DIV c b q               one step of a division of the accumulator by c, bit
                          b of the quotient q; the remainder goes through V
"""
import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "rtl" / "palim_cdrom_atapi_small.asm"
OUT = ROOT / "rtl" / "palim_cdrom_atapi_small_mem.sv"

COND = {n: i for i, n in enumerate(
    ["AL", "Z", "C", "TURN", "CMD", "ENG", "SERR", "AEND", "WANT", "MCHG", "DISC", "RAW", "AUDIO"])}
PORTS_IN = {n: i for i, n in enumerate(["FIRST", "SILENCE", "INDEX1", "OFFSET", "LEADOUT", "MISC"])}
PORTS_OUT = {n: i for i, n in enumerate(["PTR", "PHASE", "SECTOR", "AUDIO", "PORT0", "PORT1", "CLEAR", "DEV0"])}
FN = {"LD": 0, "ADD": 1, "SUB": 2, "AND": 3}
MEM_WORDS = 2048


class Asm:
    def __init__(self, text):
        self.sym = {}
        self.data = {}
        self.code = []          # (line number, op, argument)
        self.lits = {}          # literal -> address
        self.loc = 0
        self.nret = 0
        for n, raw in enumerate(text.splitlines(), 1):
            line = raw.split(";")[0].strip()
            if line:
                try:
                    self.line(n, line)
                except Exception as e:
                    sys.exit(f"line {n}: {raw.strip()}: {e}")
        self.finish()

    def value(self, expr):
        return int(eval(expr, {"__builtins__": {}}, self.sym))

    def define(self, name, value):
        if name in self.sym:
            raise ValueError(f"{name} defined twice")
        self.sym[name] = value

    def put(self, value):
        if self.loc in self.data or self.loc >= self.sym.get("SECTOR_RAW", MEM_WORDS):
            raise ValueError(f"data address {self.loc} not free")
        self.data[self.loc] = value
        self.loc += 1

    def line(self, n, line):
        m = re.match(r"(\w+):\s*(.*)$", line)
        if m:
            self.define(m.group(1), len(self.code))
            line = m.group(2)
            if not line:
                return
        op, _, arg = line.partition(" ")
        arg = arg.strip()
        if op == ".equ":
            name, expr = arg.split(None, 1)
            self.define(name, self.value(expr))
        elif op == ".org":
            self.loc = self.value(arg)
        elif op == ".var":
            name, _, expr = arg.partition(" ")
            self.define(name, self.loc)
            self.put(self.value(expr) if expr else 0)
        elif op == ".word":
            name, expr = arg.split(None, 1)
            if name != "-":
                self.define(name, self.loc)
            for e in expr.split(","):
                self.put(self.value(e))
        elif op == ".sv":
            m = re.match(r'(\S+)\s+(\d+)\s+"(.*)"$', arg)
            if m.group(1) != "-":
                self.define(m.group(1), self.loc)
            for i in range(int(m.group(2))):
                self.put(m.group(3).replace("@", str(i)))
        elif op == "CALL":
            self.nret += 1
            label = f"ret_{self.nret}"
            self.code.append((n, "LD", "#" + label))
            self.code.append((n, "BR", "AL," + arg))
            self.define(label, len(self.code))
        elif op == "JMP":
            self.code.append((n, "BR", "AL," + arg))
        elif op == "NOP":
            self.code.append((n, "BRN", "AL,0"))
        elif op == "DIV":
            c, b, q = arg.split()
            self.nret += 1
            less, end = f"less_{self.nret}", f"end_{self.nret}"
            k = f"#{c}*{b}"
            for i in (("SUB", k), ("BRN", "C," + less), ("ST", "V"), ("LD", q), ("ADD", "#" + b),
                      ("ST", q), ("LD", "V"), ("BR", "AL," + end)):
                self.code.append((n, *i))
            self.define(less, len(self.code))
            self.code.append((n, "ADD", k))
            self.define(end, len(self.code))
        elif op == "DBL":
            self.code.append((n, "ST", "DT"))
            self.code.append((n, "ADD", "DT"))
        else:
            self.code.append((n, op, arg))

    def literal(self, key):
        if key not in self.lits:
            self.lits[key] = self.loc
            self.put(key)
        return self.lits[key]

    def operand(self, arg):
        if arg == "X+":
            return 1 << 11
        if arg.startswith('#"'):
            return self.literal(arg[2:].rstrip('"'))
        if arg.startswith("#"):
            v = self.value(arg[1:])
            if not 0 <= v < 1 << 20:
                raise ValueError("constant out of range")
            return self.literal(v)
        a = self.value(arg)
        if not 0 <= a < MEM_WORDS:
            raise ValueError("address out of range")
        return a

    def encode(self, op, arg):
        if op in FN:
            return FN[op] << 15 | self.operand(arg)
        if op == "ST":
            if arg.startswith("#"):
                raise ValueError("store to a constant")
            return 1 << 18 | self.operand(arg)
        if op == "IN":
            return 1 << 12 | PORTS_IN[arg]
        if op == "SWAP":
            return 1 << 13
        if op == "SHR4":
            return 2 << 13
        if op == "OUT":
            port, _, bits = arg.partition(",")
            return 1 << 17 | PORTS_OUT[port] << 8 | (self.value(bits) if bits else 0)
        if op in ("BR", "BRN"):
            cond, target = arg.split(",")
            return 1 << 19 | COND[cond] << 15 | (op == "BRN") << 14 | self.value(target)
        if op == "JACC":
            return 1 << 19 | 1 << 13
        raise ValueError("unknown instruction")

    def finish(self):
        # The constants follow the last variable.
        self.program = []
        for n, op, arg in self.code:
            try:
                self.program.append(self.encode(op, arg))
            except Exception as e:
                sys.exit(f"line {n}: {op} {arg}: {e}")

    def sv(self):
        if len(self.program) > 1536:
            sys.exit(f"program too long: {len(self.program)} words")
        o = []
        o.append("""\
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
// Program and data memories of the palim_cdrom_atapi_small controller.
// Generated by tools/atapi_asm.py from rtl/palim_cdrom_atapi_small.asm: do not edit.

// Program: 1024 and 512 words of block RAM and the instruction register,
// loaded two clocks after the address when enable is 1.""")
        o.append(f"""\
module palim_cdrom_atapi_small_rom(
    input wire clk,input wire enable,
    input wire [10:0] address,output reg [19:0] q
);
    // {len(self.program)} instructions.
    (* ramstyle="M10K" *) reg [19:0] rom0[0:1023];
    (* ramstyle="M10K" *) reg [19:0] rom1[0:511];
    reg [19:0] word0,word1;
    reg high;
    integer i;
    always @(posedge clk)begin
        word0<=rom0[address[9:0]];word1<=rom1[address[8:0]];high<=address[10];
        if(enable)q<=high ? word1:word0;
    end
    initial begin
        for(i=0;i<1024;i=i+1)rom0[i]=20'h00000;
        for(i=0;i<512;i=i+1)rom1[i]=20'h00000;""")
        words = [(f"rom{a >> 10}[{a & 1023}]", w) for a, w in enumerate(self.program)]
        for a in range(0, len(words), 4):
            o.append("        " + "".join(f"{n}=20'h{w:05x};" for n, w in words[a:a + 4]))
        o.append("""\
    end
endmodule

// Data: two ports. Port a (controller) has registered outputs; port b is the
// host and disc side. Bit 16 of a word marks the last word of a DRQ block.
module palim_cdrom_atapi_small_ram #(
    parameter integer CLOCK_HZ=48000000,
    parameter integer DEVICE=1,
    parameter integer POWER_ON_US=1000,
    parameter integer RESET_US=100,
    parameter integer BUSY_CLOCKS=16,
    parameter [319:0] MODEL="",
    parameter [63:0] FIRMWARE="",
    parameter [63:0] VENDOR="",
    parameter [127:0] PRODUCT="",
    parameter [31:0] REVISION=""
)(
    input wire clk,
    input wire a_we,input wire [10:0] a_address,input wire [19:0] a_data,output reg [19:0] a_q,
    input wire b_we,input wire [10:0] b_address,input wire [19:0] b_data,output reg [19:0] b_q
);
    // Loops of 6 clocks for a time in clocks, at least one.
    function automatic [19:0] loops(input integer clocks);
        loops=clocks<6 ? 20'd1:clocks/6>1048575 ? 20'hfffff:20'(clocks/6);
    endfunction
    localparam integer CLOCKS_PER_US=(CLOCK_HZ+999999)/1000000;
    (* ramstyle="M10K, no_rw_check" *) reg [19:0] mem[0:2047];
    reg [19:0] a_word;
    integer i;
    always @(posedge clk)begin
        if(a_we)begin mem[a_address]<=a_data;a_word<=a_data;end
        else a_word<=mem[a_address];
        a_q<=a_word;
    end
    always @(posedge clk)begin
        if(b_we)begin mem[b_address]<=b_data;b_q<=b_data;end
        else b_q<=mem[b_address];
    end
    initial begin
        for(i=0;i<2048;i=i+1)mem[i]=20'h00000;""")
        for a in sorted(self.data):
            v = self.data[a]
            if isinstance(v, str):
                o.append(f"        mem[{a}]=20'({v});")
            elif v:
                o.append(f"        mem[{a}]=20'h{v:05x};")
        o.append("    end\nendmodule\n")
        return "\n".join(o)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", default=str(SRC))
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--check", action="store_true", help="compare the output file with the source")
    ap.add_argument("--list", action="store_true", help="print the labels and variables")
    args = ap.parse_args()
    asm = Asm(Path(args.source).read_text(encoding="utf-8"))
    text = asm.sv()
    if args.list:
        for k, v in sorted(asm.sym.items(), key=lambda t: t[1]):
            print(f"{v:5d} {k}")
    if args.check:
        if Path(args.out).read_text(encoding="utf-8") != text:
            print("FAIL|ATAPI-ASM|the generated memory file does not match the source")
            return 1
        print("PASS|ATAPI-ASM|the generated memory file matches the source")
        return 0
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    print(f"{len(asm.program)} instructions, data memory used to word {asm.loc - 1}, sector area from {asm.sym['SECTOR_RAW']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
