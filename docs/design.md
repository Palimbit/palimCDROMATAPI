<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# palim_cdrom_atapi: design and sources

An ATAPI CD-ROM drive for one position on an IDE cable, with data and CD
audio tracks. DMA and overlap are out of scope for this revision.

## Sources

Only these public documents were used. No other core, emulator or driver was
read.

| Short name | Document |
|---|---|
| SFF | SFF-8020i rev 2.6, *ATA Packet Interface for CD-ROMs*, 22 January 1996 |
| ATA5 | T13 1321D rev 3, *AT Attachment with Packet Interface - 5* (ATA/ATAPI-5), working draft, 29 February 2000 |
| ATA4 | T13 1153D rev 18, ATA/ATAPI-4, working draft, 19 August 1998 (cross-check only) |
| MMC2 | X3T10 1228D rev 2.0, *Multimedia Commands - 2*, working draft, 17 July 1997 |

SFF page numbers are the printed page numbers. ATA5 references give the clause
and the printed page. MMC2 is used where SFF is silent (PAUSE/RESUME without a
play) and for the sense code table.

## Interfaces

**Host side: one end of the IDE cable.**

- Register accesses use a valid/ready request and a held response.
- `cs0` is CS1FX- and `cs1` is CS3FX-; `address` is DA2-DA0 (SFF 6.7 table 10, p.54).
- `rsp_float` marks a read the drive does not drive. 3F7h is never driven: SFF table 10 note 1, p.54.
- `intrq_enable` is "selected and nIEN=0" (SFF table 17, p.57).
- The data register is 16 bits. The other registers are bits 7-0.

**Disc side: a track table and an image of sectors.**

- `media_present`, a one-clock `media_change` pulse, `media_raw` (2352-byte
  sectors), `media_last_track` (the first track is 1) and `media_leadout`
  (the LBA of the lead-out). All are static while `media_present` is 1.
- **Track table.** `toc_addr` is a track number; `toc_data` is the entry of
  the `toc_addr` of the clock before (a registered read, so a block RAM fits):

  | Bits | Field |
  |---|---|
  | 80 | 1: audio track, 0: data track |
  | 79:60 | first LBA of the track (its pre-gap, index 0, when it has one) |
  | 59:40 | first LBA held in the image; the LBAs before it are silence |
  | 39:20 | LBA of index 1: the track's start in the TOC |
  | 19:0 | offset: image sector = LBA - offset |

  The table is the seam between the drive and the host core. The drive does
  not know where the table comes from: a CUE sheet parsed by the host core,
  a small table at the head of a single-file image written by a PC tool, or
  a fixed table for a plain ISO (one data track, all fields 0) all fit it.
  Replacing one source by another does not touch the drive.
- **Sectors.** The drive asks for one image sector, takes 1176 words when
  `media_raw` is 1 (a 2352-byte sector) or 1024 words (a 2048-byte block),
  low byte first, then one done beat with an error flag. A sector asked
  for is taken to its done beat even when SRST, a hard reset or DEVICE
  RESET ends the read: its words are then dropped, and the next request
  waits. Only `reset` (power-on) abandons it. Its size is that of
  `media_raw` when the request is taken, even if the disc is changed
  before its last word. In a raw data
  sector (MODE1) the 2048 user bytes start at byte 16.
- **Audio.** `audio_valid` is a one-clock pulse at 44.1 kHz with an exact
  mean rate (a phase accumulator on `CLOCK_HZ`). `audio_left` and
  `audio_right` are output ports 0 and 1, 16-bit two's complement, held
  between pulses and zero while nothing is played. Audio is played from raw
  images only.

## Model choices

Timing:

- `POWER_ON_US` and `RESET_US` are the BSY times.
- A command is busy for `BUSY_CLOCKS` plus the image latency.
- No seek, spin-up or rotation time is modelled. The specs set limits, not values.
- A play's first sample comes as soon as its first sector is in the ring.

Storage:

- The sector buffer is one 2048-byte block in block RAM (16 kbit); a raw
  data sector is reduced to its user data on the way in.
- The fixed response data is a 256 x 16 ROM (4 kbit), with the disc- and
  request-dependent fields patched in as the response is copied into the
  buffer. TOC and sub-channel data are written word by word into the same
  buffer.
- The audio ring is 2048 words (32 kbit) by default; `AUDIO_RING_BITS` makes it larger for an image source that is slow at times. A sector (1176 words) is fetched
  whenever that much room is free, so one sector plays from the ring while
  the next is read.

Track lookup:

- One lookup engine walks the track table from track 1 until the next track
  starts past the LBA (two clocks per track). The command state machine and
  the play's sector fetch share it; a command that reads the table holds it
  and the fetch waits. The user of a lookup reads the track's entry on
  `toc_data` in the clock the lookup ends.

Command arithmetic:

- The command steps run one after the other, so they share one 21-bit
  adder: the range checks of READ, SEEK and PLAY AUDIO, the MSF addresses
  of PLAY AUDIO MSF (one multiplier, start then end), the MSF conversion
  of the TOC and sub-channel addresses (one subtraction per clock) and the
  relative sub-channel address. A range check compares the adder's result
  one clock after the step that formed it. The checks take 5 clocks after
  the last packet word, 17 for PLAY AUDIO MSF.

## Behaviour and references

### Reset and signature

- **Power-on, hard reset and SRST** end with the signature:
  - SC=01h, SN=01h, CL=14h, CH=EBh, DH=00h;
  - Error=01h.

  References: SFF 6.1.1 p.49; ATA5 9.12 p.292-293.
- **After SRST:**
  - DRDY stays 0 until the first ATAPI command;
  - DSC is kept;
  - ATA commands other than PACKET, IDENTIFY PACKET DEVICE and DEVICE RESET are aborted while DRDY=0.

  References: SFF 5.18.2.3 p.47; SFF 6.3 p.50-51.
- **DEVICE RESET (08h)** is taken while busy. It keeps DEV, writes the signature, sets Error 01h and Status 00h, and does not interrupt (ATA5 8.7 and 9.11 p.291-292).
- **EXECUTE DEVICE DIAGNOSTIC (90h)** is run by both devices (ATA5 8.9 and 9.10 p.286-290).
  - The drive writes the signature with DEV=0, so Device 1 is no longer selected.
  - It sets Error 01h and clears status bits 6-0.
  - Only Device 0 interrupts.
  - There is no PDIAG-/DASP- handshake with a partner device: this is one device; the cable model of the host core owns those signals.
- **Hard reset and power-on** raise a unit attention with ASC 29h (SFF 10.6 p.90) and return the audio control page to its defaults.

### ATA commands (SFF 7.1, p.59-63)

| Code | Command | Behaviour |
|---|---|---|
| A0h | PACKET | PIO only; Features bit 0 (DMA) set gives CHECK CONDITION 05/24 |
| A1h | IDENTIFY PACKET DEVICE | 256 words (ATA5 8.13, table 22 p.112-117; SFF tables 19-20 p.62-63) |
| ECh, 20h, 21h | IDENTIFY DEVICE, READ SECTOR(S) | Aborted, with the signature in SC, SN, CL, CH (ATA5 6.8.1, 8.12.5.2; SFF 5.18.3 p.47) |
| EFh | SET FEATURES | 03h (transfer mode PIO default, PIO 0-2), 66h and CCh are accepted; other subcommands are aborted (SFF 7.1.9 p.82-84) |
| E0h-E3h, E5h | Power commands | Accepted. E5h returns SC=FFh, or 00h after a STANDBY command, which a packet command undoes (SFF 7.1.2, 7.1.4 p.60-61) |
| 00h (NOP) and others | — | Aborted: ABRT in Error, CHK in Status, interrupt |

Every ATA command other than PACKET and IDENTIFY PACKET DEVICE ends a play
(SFF 10.8.8, p.127), as do SRST, a hard reset and a disc change.

IDENTIFY PACKET DEVICE words:

| Word | Value | Meaning |
|---|---|---|
| 0 | 85C0h | ATAPI, CD-ROM, removable, DRQ within 50 us, 12-byte packet |
| 23-26 | FIRMWARE | firmware revision (parameter, "0.2") |
| 27-46 | MODEL | model number (parameter) |
| 49 | 0200h | LBA; no DMA, IORDY or overlap |
| 51 | 0200h | PIO mode 2 timing |
| 53 | 0 | words 64-70 not valid |
| 64-255 | 0 | — |
| 126 | 0 | a byte count limit of zero is an error (ATA5 8.13.46 p.120) |

### PACKET protocol (SFF 5.8 p.24-25; ATA5 9.8)

- **Command packet:** after a short BSY the drive sets DRQ with CoD=1 and IO=0. There is no interrupt; DRQ type 10b is "within 50 us" (word 0).
- **Data to the host:** each DRQ sets CoD=0, IO=1 and the byte count in CL/CH, and interrupts. Reading Status negates INTRQ (SFF 5.8 step 8).
- **Data from the host** (MODE SELECT): one DRQ with CoD=0, IO=0 and the byte count in CL/CH, and an interrupt.
- **Completion:** CoD=1, IO=1, DRDY and DSC set, CHK for a CHECK CONDITION, and an interrupt.
- **Byte count limit** (SFF 5.4 p.22; ATA5 8.21.4 rules 1-5 p.135-137):
  - FFFFh is taken as FFFEh.
  - If the limit covers the rest of the data, the count is the rest, odd or not; a final odd byte leaves DD15-8 undefined (here they carry the next byte of the buffer).
  - Otherwise the count is the limit rounded down to even.
  - A limit of zero (or 1 with more than one byte left) is an error; see "Unknowns".
- **No data to transfer:** the drive goes straight to completion.
- **Read commands:** read one block at a time. Each block gives one or more DRQ blocks.

### Unit attention and sense (SFF 10.6 p.90-91; 10.8.20 p.179-185)

- **Raised:** a disc insertion or removal raises unit attention ASC 28h. A pending 29h keeps its code.
- **While pending:**
  - INQUIRY runs normally and does not clear it;
  - REQUEST SENSE returns it and clears it ("option 2" of 10.6);
  - every other command gets CHECK CONDITION with sense key 6, once: the report clears the condition. The sense data stay until the next command, so a REQUEST SENSE after the report still returns them.
  - *Departure from the text.* SFF 10.6 (p.91) says that the condition persists until the host clears it and names REQUEST SENSE only. A DOS driver of the time (VIDE-CDD.SYS 2.14) repeats TEST UNIT READY for as long as the sense key is 6 and never sends REQUEST SENSE while it loads; with the literal reading it never ends. What a real drive does has not been measured.
- **Sense data** is the 18-byte fixed format, error code 70h, with the information field valid for LBA errors (SFF table 137 p.180).
  - The qualifier (ASCQ) is always 0.
  - Any command other than REQUEST SENSE clears the sense data, and so does reading it. A REQUEST SENSE that ends with CHECK CONDITION (byte count limit 0) keeps its own 05/24, with nothing of the error before it.
- **Error register** after CHECK CONDITION: sense key in bits 7-4, and ABRT for key 5 (ATA5 8.21.6 p.139; SFF table 12 p.55).
- **Sense codes used** (SFF tables 140-141 p.183-185; MMC2 table A.1 p.201):
  02/3A no disc; 03/11 unrecovered read error; 05/1A parameter list length
  error; 05/20 invalid operation code; 05/21 LBA out of range; 05/24 invalid
  field in the packet; 05/26 invalid field in the parameter list; 05/2C
  command sequence error; 05/39 saving parameters not supported; 05/63 end
  of user area; 05/64 illegal mode for this track; 06/28 and 06/29.

### Packet commands

| Op | Command | Reference | Behaviour |
|---|---|---|---|
| 00h | TEST UNIT READY | SFF 10.8.26 p.199-200 | 02/3A without a disc |
| 03h | REQUEST SENSE | SFF 10.8.20 | allocation length byte 4 |
| 12h | INQUIRY | SFF 10.8.1 table 39 p.93-95 | 36 bytes: device 05h, RMB, ATAPI version 2, response format 1, VENDOR, PRODUCT, REVISION ("0.2") |
| 1Bh | START/STOP UNIT | SFF 10.8.25 p.197-198 | Start and stop are accepted and end a play; LoEj gives 05/24 (no motorised tray); without a disc 02/3A |
| 1Eh | PREVENT/ALLOW MEDIUM REMOVAL | SFF 10.8.11 p.135-136 | the drive has no lock (table 84): Prevent=1 gives 05/24 |
| 25h | READ CD-ROM CAPACITY | SFF 10.8.14 p.141 | the LBA before the lead-out, and 2048 |
| 28h, A8h | READ (10), READ (12) | SFF 10.8.12-13 p.137-140 | see below; ends a play |
| 2Bh | SEEK | SFF 10.8.22 p.191 | range check; completes at once, ends a play and sets the current position |
| 42h | READ SUB-CHANNEL | SFF 10.8.18 p.161-166 | see below |
| 43h | READ TOC | SFF 10.8.19 p.169-178 | see below |
| 45h | PLAY AUDIO (10) | SFF 10.8.8 p.125-127 | see below |
| 47h | PLAY AUDIO MSF | SFF 10.8.9 p.128-130 | see below |
| 4Bh | PAUSE/RESUME | SFF 10.8.7 p.123; MMC2 6.1.7 p.69 | see below |
| 4Eh | STOP PLAY/SCAN | SFF 10.8.24 p.195 | ends a play |
| 55h | MODE SELECT (10) | SFF 10.8.4 p.103-104 | page 0Eh; see below |
| 5Ah | MODE SENSE (10) | SFF 10.8.5 p.105-107 | see below |
| others | — | SFF table 141 | 05/20 (invalid command operation code) |

Every command that needs the disc gives 02/3A without one (SFF table 26 p.78).
There is no PLAY AUDIO TRACK/INDEX (48h): neither SFF nor MMC2 defines it
(SFF lists PLAY AUDIO TRACK RELATIVE as deleted), so 48h gives 05/20.

**READ (10) and READ (12):**

- A transfer length of 0 completes with no data.
- If the start or the end lies past the lead-out, the command gives 05/21 and no block is read. The information field holds the first invalid LBA.
- A block of an audio track gives 05/64, and a block of a data track's pre-gap (before its index 1) gives 05/63, with the LBA in the information field (SFF 8.7 p.79).
- An unreadable block from the image gives 03/11, with the information field set to that LBA.
- With raw sectors, the 2048 bytes from byte 16 of the sector are returned (MODE1 user data).

**READ TOC:**

- **Formats:**
  - Format 00b gives the TOC: the header (length 2 + 8n, first track 1, last track), one descriptor per track from the starting track (ADR 1; control 4 for a data track, 0 for an audio track), then the lead-out AAh with the control of the last track (SFF tables 126-127 p.170-171).
  - Format 01b gives the session information: first and last session 1, and track 1.
- **Format field:** taken from byte 2 bits 3-0 when non-zero, else from byte 9 bits 7-6 (MMC2 placement, then the SFF placement).
- **Starting track:** 0 gives the full TOC, a track up to the last gives the TOC from it, AAh gives the lead-out only, and any other value gives 05/24.
- **Addresses:** a track's address is its index 1. MSF addresses add the 150-frame (2-second) offset (SFF 8.6 p.78).
- **Other formats** give 05/24.

**PLAY AUDIO (10) and PLAY AUDIO MSF** (SFF 10.8.8-9 p.125-130):

- Both are immediate: the command completes when the play has started (SFF 10.4 p.90).
- PLAY AUDIO: start LBA and length; FFFFFFFFh plays from the current position; a length of 0 does nothing.
- PLAY AUDIO MSF: start and end MSF, the end exclusive; a start of FF:FF:FF plays from the current position; a start equal to the end does nothing; a start after the end gives 05/24.
- A start or end past the lead-out gives 05/21.
- The start must be in an audio track of an image of 2352-byte sectors (else 05/64; for an image of 2048-byte blocks this code is our reading), and the range may not reach a data track (else 05/63): SFF 10.8.8 p.125 and 8.7 p.79.
- With SOTC set in page 0Eh, the play stops at the end of the starting track (SFF table 60 p.111).
- A play replaces the one in progress. READ, SEEK, START/STOP UNIT and STOP PLAY/SCAN end a play (SFF table 74 p.127), as do the ATA events above.
- Pre-gap LBAs that are not in the image (before the entry's "first LBA held in the image") play as silence.
- A sector is 588 stereo frames, left then right, 16-bit little-endian.
- An unreadable sector ends the play with audio status 14h.

**PAUSE/RESUME** (SFF 10.8.7 p.123): Resume=0 pauses (the output is
silent, the position is kept); Resume=1 resumes. Without a play or a pause
in progress the command gives 05/2C (MMC2 6.1.7 p.69).

**READ SUB-CHANNEL** (SFF 10.8.18 p.161-166):

- Header: audio status (table 116 p.163): 11h playing, 12h paused, 13h completed, 14h stopped by an error, 15h no current status. 13h and 14h are returned once (p.162).
- SubQ=0 returns the 4-byte header only.
- Format 01h (current position, table 115 p.162): ADR 1 and the track's control, track number, index (0 in a pre-gap, 1 from index 1), the absolute address and the address relative to index 1 (negative in the pre-gap), in LBA or MSF. The position is that of the sector playing, or of the last block read or sought.
- Formats 02h (media catalogue number) and 03h (ISRC): the valid bits are 0 (p.165-166).
- Format 00h, a format above 03h, or a track number with a format other than 03h gives 05/24.

**MODE SENSE (10):**

- Pages 01h, 0Dh, 0Eh and 2Ah, and 3Fh (all of them), with the 8-byte header.
- Medium type: 01h (120 mm data disc) with a disc, 70h (no disc) without one (SFF table 59); see "Unknowns".
- **Page contents:**
  - **01h:** all zero.
  - **0Dh:** 60 S/M, 75 F/S.
  - **0Eh** (tables 60-61 p.111-112): Immed 1, SOTC, 75 blocks per second, and two output ports with their channel selection and volume.
  - **2Ah** (table 68 p.118):
    - audio play; separate channel volume and mute;
    - 176 kbyte/s maximum and current speed;
    - 256 volume levels; 2 kbyte buffer;
    - tray loading, no lock, no eject.
- **Page control:**
  - Changeable values (PC=01b): SOTC (byte 2 bit 1) and the channel selection (bits 3-0) and volume of ports 0 and 1 in page 0Eh; everything else 0.
  - Default values (PC=10b): SOTC 0, port 0 channel 0, port 1 channel 1, volume FFh, whatever MODE SELECT set.
  - Saved values (PC=11b) give 05/39.
  - Other pages give 05/24.

**MODE SELECT (10)** (SFF 10.8.4 p.103-104):

- SP=1 gives 05/24.
- A parameter list of 0 bytes does nothing. One of 1-7 bytes gives 05/1A; more than 64 bytes gives 05/24.
- The list is the 8-byte header with no block descriptor (a non-zero block descriptor length gives 05/26), optionally followed by page 0Eh in full (header and 16-byte page; a shorter list gives 05/1A).
- A page code or page length other than 0Eh, reserved bits set, or a non-zero channel selection or volume for ports 2 and 3 gives 05/26.
- Taken: SOTC, and the channel selection and volume of ports 0 and 1. Immed stays 1.
- Channel selection (table 61 p.112): 0 muted, 1 channel 0 (left), 2 channel 1 (right), 3 both channels.
- Volume (table 62 p.112): gain level/256; FFh is full scale (0 dB); 0 is silent.
- Defaults: SOTC 0; port 0 channel 0, port 1 channel 1, volume FFh.

## The small drive: palim_cdrom_atapi_small

`palim_cdrom_atapi_small` has the same ports, parameters and behaviour as
`palim_cdrom_atapi`. Everything above applies to it. It uses less logic and
more block RAM, and a command takes longer.

**In logic:** the register interface, BSY/DRQ/INTRQ, the DRQ transfers, the
sector transfers, the audio ring and the 44.1 kHz output with volume.

**In a program:** the commands, sense data, responses, track searches, MSF
conversion and the sequence of a play. The program runs on a 20-bit
accumulator machine with three clocks per instruction and no registers other
than the accumulator, the carry, the program counter and a pointer (which is
also the address of the DRQ and sector transfers).

| File | Contents |
|---|---|
| `rtl/palim_cdrom_atapi_small.sv` | the drive |
| `rtl/palim_cdrom_atapi_small.asm` | the program and the data memory layout |
| `tools/atapi_asm.py` | the assembler; the instruction set is described there |
| `rtl/palim_cdrom_atapi_small_mem.sv` | the two memories, generated: run the assembler after a change of the program |

**Memories:**

| Memory | Size | M10K blocks |
|---|---|---|
| Program | 1024 x 20 and 512 x 20 | 3 |
| Data, two ports: sector buffer, packet, task file, sense data, responses, variables, constants | 2048 x 20 | 4 |
| Audio ring, with 3 marks per word | 2048 x 19 | 4 |

The audio ring grows with `AUDIO_RING_BITS`. Blocks counted from the shapes of
an M10K (8K x 1, 4K x 2, 2K x 5), not from a synthesis:

| `AUDIO_RING_BITS` | Ring of `palim_cdrom_atapi` (16 bits) | Ring of the small drive (19 bits) |
|---|---|---|
| 11 | 4 | 4 |
| 12 | 8 | 10 |
| 13 | 16 | 19 |

**Differences that can be seen from outside:**

- The time of a command. Clocks from the last packet word to the end of BSY,
  in simulation: about 260 for TEST UNIT READY, up to 630 for MODE SENSE. A
  track search takes about 60 clocks per track between the last track found
  and the new one. READ TOC in MSF takes about 340 clocks per track. The next
  block of a READ takes about 500 clocks more than the image.
- DRQ for the command packet comes about 200 clocks after the command (5 us
  at 40 MHz), within the 50 us of IDENTIFY word 0. A search of the whole table
  for the next sector of a play can take longer than that (a refused PLAY AUDIO
  leaves the search at the other end of a disc of 99 tracks), so a command
  stops the search; it goes on from where it was while the drive waits for the
  host.
- A disc change, or a command that ends a play, takes effect when the program
  sees it. The sound can go on until then.
- `sec_rd_ready` falls for a clock or more while the host uses the registers,
  also in the middle of a sector. The image source keeps `sec_rd_valid` and the
  word until both are high, as with any ready/valid pair.
- `toc_addr` changes all the time.

`tests/palim_cdrom_atapi_compare_tb.sv` (`tools/run_compare.py`) runs both
drives with the same host accesses and the same discs and compares registers,
data, interrupts, sense data and every audio frame.
`tests/palim_cdrom_atapi_cases_tb.sv` holds single cases, also for Icarus
Verilog: a reset in the middle of a sector transfer, a disc change while the
request of a play waits, and some answers to check against the documents.

**Requests, in both drives.** The request of a read that has not been accepted
is withdrawn by SRST, a hard reset or DEVICE RESET. The request of a play stays,
with the same LBA, after a stop, a reset or a disc change; its sector is taken
and dropped, and the next request comes after it. Only `reset` withdraws it.

**Size of a sector, in both drives.** A request that waits does not depend on
`media_raw`: the size of the sector is taken from it in the clock in which the
request is accepted, and a disc change does not alter it.

## Unknowns: minimal readings

1. **IDENTIFY DEVICE signature and DH.** ATA5 8.12.5.2 says the drive "shall place the PACKET command feature set signature in the Command Block registers". The signature in 9.12 includes DH=00h. Here SC, SN, CL and CH are written and DH is kept, so the drive stays selected. *Unknown.*
2. **Byte count limit of 0, or 1 with more data.** ATA5 8.13.46 (word 126 = 0) calls a limit of 0 an error but does not say which error. The command ends with CHECK CONDITION 05/24 and ABRT. *Unknown.*
3. **Timing values.** There is no spin-up delay and no seek time. A disc is ready as soon as it is present, apart from the unit attention. *Model choice.*
4. **Media change without a disc in the drive** (removal) also raises 28h. SFF 10.6 item 1 speaks of "removable medium may have been changed". *Minimal reading.*
5. **STANDBY:** the drive only records the mode for CHECK POWER MODE. The next packet command returns it to active. *Minimal reading.*
6. **Odd final byte:** DD15-8 carries the next byte of the buffer. The specs leave it undefined.
7. **Medium type** stays 01h (120 mm data disc) for every disc, audio and mixed discs included. SFF table 59 has codes for them; the drive does not classify the disc. *Minimal reading.*
8. **Audio status in REQUEST SENSE.** The play state is reported by READ SUB-CHANNEL only; the sense qualifier stays 0. *Minimal reading.*
9. **MODE SELECT length.** The parameter list is taken in one DRQ of at most 64 bytes, enough for the header and page 0Eh. *Model choice.*
10. **Both channels on one port** (selection 3) is the mean of the two channels, so it cannot overflow; table 61 does not give the mixing rule. *Unknown.*
11. **Position after a stop.** After STOP PLAY/SCAN or the end of a play, the current position (for a play from FFFFFFFFh or FF:FF:FF, and for the sub-channel) is the last sector played. *Minimal reading.*
12. **MECHANISM STATUS (BDh) and READ CD (BEh)** are not implemented and give 05/20. *Not in this revision.*
