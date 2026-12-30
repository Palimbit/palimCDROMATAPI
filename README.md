# palimCDROMATAPI

**License: GPL-3.0-or-later** (see [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md)).
Copyright (c) 2026 rtzor (Palimbit).

An ATAPI CD-ROM drive on the IDE bus, written in SystemVerilog for FPGA PC
cores. It is used by the Palimbit MiSTer core of the Olivetti PCS 286.

This is experimental software, provided without any warranty.

## Version

0.1.0

The tag `v0.1.0` of this repository marks the commit of this version. Its RTL is
the one of commit `7431699` of `palimCDROMATAPI-dev`, the development repository.

## Contents

- **`rtl/palim_cdrom_atapi.sv`:** the drive, for data and CD audio discs.
  - Register interface: the ATAPI task file of one device on an IDE cable, as Device 0 or Device 1.
  - ATA commands: the ATAPI signature, IDENTIFY PACKET DEVICE, DEVICE RESET, EXECUTE DEVICE DIAGNOSTIC, SET FEATURES and the power commands.
  - PACKET protocol: PIO only, with the byte count limit.
  - Packet commands: TEST UNIT READY, REQUEST SENSE, INQUIRY, READ CAPACITY, READ (10)/(12), READ TOC (formats 0 and 1, LBA and MSF, several tracks), MODE SENSE (10), MODE SELECT (10) (audio control page), START STOP UNIT, PREVENT ALLOW MEDIUM REMOVAL and SEEK.
  - CD audio: PLAY AUDIO (10), PLAY AUDIO MSF, PAUSE/RESUME, STOP PLAY/SCAN and READ SUB-CHANNEL; 16-bit stereo output at 44.1 kHz with channel selection and volume.
  - Unit attention after a reset and on a disc change.

  The host core provides the disc: a track table (one entry per track) and
  the image, read one sector at a time (2048-byte blocks, or raw 2352-byte
  sectors). The table can come from a CUE sheet, a header in a single-file
  image or a fixed one-track table for an ISO; the drive does not depend on
  where it comes from.
- **`rtl/palim_cdrom_atapi_small.sv`, `rtl/palim_cdrom_atapi_small_mem.sv`:** the same drive with the command work in a small controller: less logic, more block RAM. The program is `rtl/palim_cdrom_atapi_small.asm`, assembled by `tools/atapi_asm.py`. See `docs/design.md`.
- **`docs/design.md`:** every behaviour, with the specification section and page, plus the choices the documents leave open.
- **`tests/palim_cdrom_atapi_tb.sv` and `tools/run_tests.py`:** a Verilator bench, then negative controls. Each control changes one behaviour and must make the bench fail.
- **`syn/area.py`:** Quartus Analysis & Synthesis of the drive alone, for an area figure.

## Running

```
python tools/run_tests.py --verilator <verilator_bin> [--work <folder>]
python tools/run_tests.py --verilator <verilator_bin> --small
python tools/run_compare.py --verilator <verilator_bin> [--controls]
python syn/area.py --quartus <quartus/bin64> --out <folder>
```

## Results

All results below are for revision 0.2. They come from simulation and synthesis only.

- **Simulation:** the bench passes, and every negative control is caught.
- **Area:** about 2,060 ALM (Quartus 21.1 estimate for 5CSEBA6U23I7), 3 DSP blocks and 52 kbit of block memory (sector buffer, response ROM and the audio ring). This is a synthesis estimate, not a fit.
- **Small drive:** the same bench passes and the comparison bench finds no difference. In a fit of a whole core (Cyclone V 5CSEBA6U23I7, 40 MHz, before the last three corrections) it took 223 ALM, 11 M10K and 2 DSP blocks, audio ring included, and met timing.
- **Hardware:** the small drive, at that same revision, runs in a core on a DE10-Nano (2026-12-26): two DOS CD-ROM drivers find it, a game reads its data and video from it, and a READ (10) during a play returns the right data. CD audio plays, with a faint crackle heard by ear; a later change of the host core for it has not been confirmed by ear. The last three corrections and `palim_cdrom_atapi` have no recorded board result.

## Not included yet

- DMA.
- Overlap.
- READ CD, MECHANISM STATUS and audio scan.

## Sources and licence

- **Sources:** only the public ATA/ATAPI working drafts, SFF-8020i and MMC-2 (see `docs/design.md`).
- **Not included:** no firmware, disc images or proprietary drivers.
- **Licence:** GPL-3.0-or-later.

## How it was made

This component was made with generative AI through agentic development: AI
coding agents did the work under the author's direction.
