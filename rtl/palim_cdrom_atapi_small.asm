; SPDX-License-Identifier: GPL-3.0-or-later
; Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
; Program of the palim_cdrom_atapi_small controller. The instruction set is
; described in tools/atapi_asm.py, the ports in palim_cdrom_atapi_small.sv.
; SFF: SFF-8020i rev 2.6; ATA5: T13 1321D rev 3; MMC2: X3T10 1228D rev 2.0.
; Page references as in docs/design.md.

; =================================================== data memory
; Words that cross the data register: byte 2n in bits 7-0, 2n+1 in 15-8.
; Bit 16 marks the last word of a DRQ block.
.equ LAST 0x10000
; A 2352-byte sector fills words 872-2047, so its user data (byte 16 on)
; starts at SECTOR; a 2048-byte block is put there directly. The logic sets
; the pointer when a sector is taken. Other responses are built there too.
.equ SECTOR_RAW 872
.equ SECTOR 880

; IDENTIFY PACKET DEVICE (ATA5 8.13 table 22, p.112-117; SFF tables 19-20,
; p.62-63): strings with the first character in bits 15-8.
.org 0
.word IDENT 0x85c0                  ; ATAPI, CD-ROM, removable, DRQ within 50 us, 12-byte packets
.org 23
.sv - 4 "FIRMWARE[63-16*@ -:16]"
.sv - 20 "MODEL[319-16*@ -:16]"
.org 49
.word - 0x0200                      ; LBA; no DMA, IORDY or overlap
.org 51
.word - 0x0200                      ; PIO data transfer cycle timing mode 2
.org 255
.word - LAST

; MODE SENSE (10) data (SFF 10.8.5-6, p.105-120): 8-byte header and pages.
; One copy per page code with the current values, then the same with the
; changeable values and with the defaults, 72 words apart.
.org 256
.word M01 0x0e00,0,0,0, 0x0601,0,0,0                       ; 01h read error recovery, all zero
.word M0D 0x0e00,0,0,0, 0x060d,0,0x3c00,0x4b00             ; 0Dh: 60 S per M, 75 F per S
.word M0E 0x1600,0,0,0, 0x0e0e,0x0004,0,0x4b00             ; 0Eh audio control (table 60): Immed 1, 75 blocks/s
.word - 0xff01,0xff02,0,0
.word M2A 0x1a00,0,0,0, 0x122a,0,0x0001,0x0320             ; 2Ah (table 68): audio play; tray, separate volume and mute
.word - 0xb000,0x0001,0x0200,0xb000,0,0                    ; 176 kbyte/s, 256 volume levels, 2 kbyte buffer
.word M3F 0x3a00,0,0,0, 0x0601,0,0,0, 0x060d,0,0x3c00,0x4b00
.word - 0x0e0e,0x0004,0,0x4b00,0xff01,0xff02,0,0
.word - 0x122a,0,0x0001,0x0320,0xb000,0x0001,0x0200,0xb000,0,0
.word C01 0x0e00,0,0,0, 0x0601,0,0,0
.word - 0x0e00,0,0,0, 0x060d,0,0,0
.word - 0x1600,0,0,0, 0x0e0e,0x0002,0,0,0xff0f,0xff0f,0,0  ; SOTC, channel selection and volume of ports 0 and 1
.word - 0x1a00,0,0,0, 0x122a,0,0,0,0,0,0,0,0,0
.word - 0x3a00,0,0,0, 0x0601,0,0,0, 0x060d,0,0,0
.word - 0x0e0e,0x0002,0,0,0xff0f,0xff0f,0,0, 0x122a,0,0,0,0,0,0,0,0,0
.word D01 0x0e00,0,0,0, 0x0601,0,0,0
.word - 0x0e00,0,0,0, 0x060d,0,0x3c00,0x4b00
.word - 0x1600,0,0,0, 0x0e0e,0x0004,0,0x4b00,0xff01,0xff02,0,0
.word - 0x1a00,0,0,0, 0x122a,0,0x0001,0x0320,0xb000,0x0001,0x0200,0xb000,0,0
.word - 0x3a00,0,0,0, 0x0601,0,0,0, 0x060d,0,0x3c00,0x4b00
.word - 0x0e0e,0x0004,0,0x4b00,0xff01,0xff02,0,0
.word - 0x122a,0,0x0001,0x0320,0xb000,0x0001,0x0200,0xb000,0,0
.equ PAGE_0E 4                      ; page 0Eh in its own copy and in the 3Fh copy
.equ PAGE_3F 12

; Data from the host ends at word 31 of a 32-word block.
.equ LIST_END 799                   ; MODE SELECT parameter list, at most 32 words
.org 800
.word INQ 0x8005                ; INQUIRY (SFF 10.8.1 table 39, p.94-95): CD-ROM, removable
.word - 0x2100,0x001f,0             ; ATAPI version 2, response format 1; 31 more bytes
.sv - 4 "{VENDOR[55-16*@ -:8],VENDOR[63-16*@ -:8]}"
.sv - 8 "{PRODUCT[119-16*@ -:8],PRODUCT[127-16*@ -:8]}"
.sv - 2 "{REVISION[23-16*@ -:8],REVISION[31-16*@ -:8]}"
.org 474
.word W0 0,0,0,0,0,0                ; the command packet
.equ W1 W0+1
.equ W2 W0+2
.equ W3 W0+3
.equ W4 W0+4

; The task file, at the register addresses (bits 7-0). Address 1 is Error for
; a read; what the host writes there, Features, is kept in word 0.
.org 480
.word TF 0,0,0,0,0,0,0,0
.equ FEAT TF
.equ T_ERR TF+1
.equ T_REASON TF+2
.equ T_SN TF+3
.equ T_CL TF+4
.equ T_CH TF+5
.equ T_DH TF+6
.equ T_CMD TF+7

; REQUEST SENSE data (SFF table 137, p.180), kept as it is returned.
.word SENSE 0x0070,0,0,0x0a00,0,0,0,0,0
.equ S_KEY SENSE+1
.equ S_INFO SENSE+2
.equ S_INFO0 SENSE+3
.equ S_ASC SENSE+6
; READ SUB-CHANNEL formats 02h and 03h (SFF tables 119-121, p.165-166): no
; media catalogue number and no ISRC.
.word SUBQ2 0,0x1400,0x0002,0,0,0,0,0,0,0,0,0
.word SUBQ3 0,0x1400,0x3003,0,0,0,0,0,0,0,0,0
; READ CD-ROM CAPACITY data (SFF table 91, p.141): the block length is 2048.
.word CAP 0,0,0,0x0008

; Variables.
.var STAT                           ; DRDY and DSC, at their status bits
.var CHK
.var ERR
.var ACTIVE 1                       ; 0 after a STANDBY command
.var UA 1                           ; unit attention pending (SFF 10.6, p.90)
.var UAASC 0x29
.var LIMIT                          ; byte count limit
.var CONT                           ; where the command goes on after a transfer
.var KIND
.equ K_READ 1
.equ K_SENSE 3                      ; no kind is one less: done adds CHK
.equ K_SUBQ 5
.var OP
.var BASE
.var BYTES
.var ALLOC
.var LEFT                           ; bytes still to send
.var CHUNK                          ; bytes of this DRQ
.var NEXT
.var MARK SECTOR                    ; the word that has the LAST mark
.var LBA
.var BLOCKS
.var V
.var HI
.var LO
.var OVER
.var DT
.var T
.var U
.var DT2
.var ARG
.var R1
.var R2
.var CTRK                           ; track found last, 0: none
.var CFIRST                         ; its first LBA
.var CNEXT                          ; the first LBA after it
.var CM
.var CS
.var MSF
.var TT
.var N
.var SESSION
.var PLEN
.var LIST
.var MSOTC
.var MV0
.var MV1
.var SOTC
; Play state (SFF figure 15, p.196): 0 idle, 1 playing, 2 paused; result of
; the last play: 1 completed, 2 stopped by an error.
.var PST
.var PRES
.var POS                            ; sector playing, or last block played, read or sought
.var FETCH                          ; next sector to put in the ring
.var PEND                           ; end of the play (exclusive)
.var AFP                            ; a ring sector is on its way
.var PS
.var PE
.var SF
.var SFO
.var EF
.var CUR

; Output bits.
.equ PH_DRQ 1
.equ PH_IN 2                        ; data to the host
.equ PH_INT 4                       ; INTRQ
.equ PH_IDLE 8                      ; idle after the last word
.equ SEC_BUFFER 1
.equ SEC_RING 2
.equ SEC_SILENT 4
.equ AU_RUN 1
.equ AU_STOP 2
.equ CL_CMD 1
.equ CL_AEND 2
.equ CL_MCHG 4
.equ CL_RESET 8
.equ F_POWER 0x80000                ; MISC input bits
.equ F_HARD 0x40000
.equ F_DEVICE 0x20000

; =================================================== resets
; Started again by power-on, a hard reset, SRST (when it ends) and DEVICE
; RESET. BSY is set, the audio output and any sector transfer are stopped.
start:  LD #0
        ST PST
        ST PRES
        ST AFP
        ST CTRK
        IN MISC
        AND #F_POWER
        BR Z,st_short
        LD #"loops(POWER_ON_US*CLOCKS_PER_US)"
        JMP st_wait
st_short: LD #"loops(RESET_US*CLOCKS_PER_US)"
st_wait: SUB #1
        BRN Z,st_wait
        IN MISC
        AND #F_HARD
        BR Z,st_soft
        ; Hard reset: default modes and a unit attention (SFF 6.1.1, 10.6).
        LD #1
        ST UA
        ST ACTIVE
        LD #0x29
        ST UAASC
        LD #0
        ST STAT
        ST SOTC
        LD #0x0004
        ST M0E+PAGE_0E+1
        ST M3F+PAGE_3F+1
        LD #0xff01
        ST MV0
        LD #0xff02
        ST MV1
        CALL volume
        IN MISC
        AND #F_POWER
        BR Z,st_soft
        LD #0
        ST POS
        ST FEAT
        CALL nosense
st_soft: IN MISC
        AND #F_DEVICE
        BRN Z,st_dev
        LD STAT                     ; SRST keeps DSC, DRDY returns with the next command (SFF 6.3, p.50)
        AND #0x10
        ST STAT
        OUT DEV0
        LD #0
        JMP st_end
st_dev: LD #0                       ; DEVICE RESET (ATA5 9.11, p.292): DEV kept, status 00h
        ST STAT
        LD T_DH
        AND #0x10
st_end: ST T_DH
        CALL signature
        LD #1
        ST T_ERR
        OUT CLEAR,CL_RESET
        LD STAT
        OUT PHASE
        ; fall into the main loop

; =================================================== main loop
; Runs while the drive is idle or a DRQ block is being transferred: disc
; change, the play, and the next step of the command (TURN: BSY without DRQ).
loop:   BR MCHG,media
        BR AEND,aend
        LD PST
        BR Z,turn
        LD AFP
        BR Z,play_want
        BR ENG,turn
        LD #0
        ST AFP
        BR SERR,play_error          ; an unreadable sector ends the play (SFF table 116: 14h)
        LD FETCH
        ADD #1
        ST FETCH
        JMP turn
play_want: BRN WANT,turn
        BRN RAW,turn
        BR ENG,turn
        LD FETCH
        SUB PEND
        BR Z,turn
        LD FETCH
        ST V
        CALL lookup
        BR CMD,turn                 ; the search may have stopped for a command
        LD CTRK
        NOP
        BRN AUDIO,play_error
        IN SILENCE
        ST T
        LD FETCH
        SUB T
        BR C,play_read
        OUT SECTOR,SEC_RING|SEC_SILENT  ; pre-gap held as silence
        JMP play_going
play_read: LD CTRK
        IN OFFSET
        ST T
        LD FETCH
        SUB T
        OUT SECTOR,SEC_RING
play_going: LD #1
        ST AFP
turn:   BRN TURN,loop
        BR MCHG,loop
        BR AEND,loop
        BR CMD,command
        LD CONT
        JACC

play_error: CALL stop
        LD #2
        ST PRES
        JMP loop

; A sector of the play has been heard.
aend:   OUT CLEAR,CL_AEND
        LD PST
        BR Z,loop
        LD POS
        ADD #1
        ST T
        SUB PEND
        BR Z,play_end
        LD T
        ST POS
        JMP loop
play_end: CALL stop
        LD #1
        ST PRES
        JMP loop

; Disc inserted or removed: unit attention (SFF 10.6 item 1, p.90); a pending
; one keeps its code. A play ends. The flag is cleared last: after a reset in
; between, all of it is done again.
media:  LD UA
        BRN Z,media1
        LD #0x28
        ST UAASC
        LD #1
        ST UA
media1: CALL stop
        LD #0
        ST POS
        ST CTRK
        OUT CLEAR,CL_MCHG
        JMP loop

; =================================================== ATA commands
command: OUT CLEAR,CL_CMD
        LD #0
        ST KIND
        LD T_CMD
        AND #0xff
        ST OP
        SUB #0xa0
        BR Z,c_packet
        SUB #1
        BR Z,c_identify
        CALL stop                   ; the others end a play (SFF p.127)
        LD OP
        SUB #0x90
        BR Z,c_diag
        LD OP
        SUB #0xec
        BR Z,c_signature
        LD OP
        AND #0xfe
        SUB #0x20
        BR Z,c_signature
        LD STAT                     ; the rest needs DRDY (SFF 5.18.2.3, p.47)
        AND #0x40
        BR Z,c_abort
        LD OP
        SUB #0xef
        BR Z,c_features
        LD OP
        SUB #0xe0
        BRN C,c_abort
        SUB #4
        BRN C,c_power
        SUB #1
        BR Z,c_checkpower
c_abort: LD #4                      ; ABRT, CHK, interrupt
        ST T_ERR
        LD STAT
        ADD #1
        OUT PHASE,PH_INT
        JMP loop

; IDENTIFY DEVICE, READ SECTOR(S): aborted with the signature, DH kept (ATA5
; 6.8.1, 8.12.5.2; SFF 5.18.3, p.47).
c_signature: CALL signature
        JMP c_abort

; EXECUTE DEVICE DIAGNOSTIC (ATA5 9.10, p.288-290): code 01h, signature with
; DEV=0, status bits 6-0 cleared; only Device 0 interrupts.
c_diag: CALL signature
        LD #1
        ST T_ERR
        LD #0
        ST T_DH
        ST STAT
        OUT DEV0
        LD #"DEVICE!=0"
        BRN Z,c_diag1
        OUT PHASE,PH_INT
        JMP loop
c_diag1: LD #0
        OUT PHASE
        JMP loop

; SET FEATURES (SFF 7.1.9, p.82-84): PIO default or PIO modes 0-2; reverting
; to defaults on or off.
c_features: LD FEAT
        AND #0xff
        ST T
        SUB #0x66
        BR Z,c_ok
        LD T
        SUB #0xcc
        BR Z,c_ok
        LD T
        SUB #3
        BRN Z,c_abort
        LD T_REASON
        AND #0xff
        ST T
        SUB #2
        BRN C,c_ok                  ; 00h, 01h
        LD T
        SUB #8
        BRN C,c_abort
        SUB #3
        BR C,c_abort                ; 08h-0Ah
c_ok:   LD #0
        ST T_ERR
        LD #0x50
        ST STAT
        OUT PHASE,PH_INT
        JMP loop

; Power commands (SFF 7.1.2, 7.1.4, p.60-61): E0h and E2h standby, E1h and
; E3h active; E5h returns the mode, FFh active.
c_power: LD OP
        AND #1
        ST ACTIVE
        JMP c_ok
c_checkpower: LD ACTIVE
        BR Z,c_cp1
        LD #0xff
c_cp1:  ST T_REASON
        JMP c_ok

c_identify: LD #0
        ST T_ERR
        LD STAT
        AND #0x10
        ADD #0x40
        ST STAT
        LD #IDENT
        OUT PTR
        LD STAT
        OUT PHASE,PH_DRQ|PH_IN|PH_INT|PH_IDLE
        JMP loop

; PACKET: ready for the command packet, CoD=1, IO=0 (SFF table 15, p.57); DRQ
; within 50 us and no interrupt (IDENTIFY word 0).
c_packet: LD STAT
        AND #0x10
        ADD #0x40
        ST STAT
        LD T_REASON
        AND #0xf8
        ADD #1
        ST T_REASON
        LD T_CH
        AND #0xff
        SWAP
        ST T
        LD T_CL
        AND #0xff
        ADD T
        ST LIMIT
        SUB #0xffff                 ; FFFFh is taken as FFFEh (ATA5 8.21.4 rule 4)
        BRN Z,c_pk1
        LD #0xfffe
        ST LIMIT
c_pk1:  LD #decode
        ST CONT
        LD #"loops(BUSY_CLOCKS)"
c_pk2:  SUB #1
        BRN Z,c_pk2
        LD #W0
        OUT PTR
        LD STAT
        OUT PHASE,PH_DRQ
        JMP loop

; =================================================== packet commands
decode: LD #0
        ST CHK
        ST T_ERR
        LD #1
        ST ACTIVE
        LD W0
        AND #0x0200
        ST MSF
        LD W3                       ; the 16-bit length of bytes 7 and 8
        AND #0xff00
        ST T
        LD W4
        AND #0xff
        ADD T
        ST ALLOC
        LD FEAT
        AND #1
        BRN Z,ck_limit              ; no DMA (IDENTIFY word 49)
        LD W0
        AND #0xff
        ST OP
        SUB #0x03
        BR Z,p_sense
        CALL nosense                ; SFF 10.8.20, p.179
        LD OP
        SUB #0x12
        BR Z,p_inquiry
        LD UA
        BRN Z,ck_attention          ; SFF 10.6, p.91
        LD OP
        BR Z,p_ready
        SUB #0x1b
        BR Z,p_startstop
        SUB #0x1e-0x1b
        BR Z,p_prevent
        SUB #0x25-0x1e
        BR Z,p_capacity
        SUB #0x28-0x25
        BR Z,p_read10
        SUB #0x2b-0x28
        BR Z,p_seek
        SUB #0x42-0x2b
        BR Z,p_subq
        SUB #0x43-0x42
        BR Z,p_toc
        SUB #0x45-0x43
        BR Z,p_play
        SUB #0x47-0x45
        BR Z,p_playmsf
        SUB #0x4b-0x47
        BR Z,p_pause
        SUB #0x4e-0x4b
        BR Z,p_stop
        SUB #0x55-0x4e
        BR Z,p_modeselect
        SUB #0x5a-0x55
        BR Z,p_modesense
        SUB #0xa8-0x5a
        BR Z,p_read12
        LD #0x20
        JMP ck_illegal

; CHECK CONDITION: sense key in the Error register, ABRT for an invalid
; command or field (ATA5 8.21.6, p.139; SFF table 12, p.55).
ck_nodisc: LD #0x3a
        ST S_ASC
        LD #0x20
        ST T_ERR
        LD #2
        JMP ck_end
ck_attention: LD UAASC
        ST S_ASC
        LD #0x60
        ST T_ERR
        LD #0
        ST UA                       ; reported once (docs/design.md)
        LD #6
        JMP ck_end
ck_limit: CALL nosense              ; REQUEST SENSE is not cleared by decode: its own error replaces the old one
ck_field: LD #0x24
        JMP ck_illegal
ck_listlength: LD #0x1a
        JMP ck_illegal
ck_parameter: LD #0x26
        JMP ck_illegal
ck_range: LD #0x21
ck_illegal: ST S_ASC
        LD #0x54
        ST T_ERR
        LD #5
        ADD S_KEY                   ; bits 15-8: the high byte of the information field
ck_end: ST S_KEY
        LD #1
        ST CHK
        JMP done
; With an LBA (V) in the information field: the code is in U.
ck_lba: CALL infolba
        LD U
        JMP ck_illegal
ck_rangelba: CALL infolba
        JMP ck_range
; LBA out of range, with the LBA of the packet.
ck_rangepacket: LD #0x00f0
        ST SENSE
        LD W1
        SWAP
        ST T
        AND #0xff00
        ST S_KEY
        LD T
        AND #0xff
        ST T
        LD W2
        SWAP
        ST U
        AND #0xff00
        ADD T
        ST S_INFO
        LD U
        AND #0xff
        ADD #0x0a00
        ST S_INFO0
        JMP ck_range

p_ready: BRN DISC,ck_nodisc         ; TEST UNIT READY (SFF 10.8.26, p.199)
        ; fall into done

; Completion: IO=1, CoD=1, DRDY, INTRQ (SFF 5.8 step 10, p.25).
done:   LD #0x50
        ST STAT
        LD #3
        ST ARG
        CALL reason
        LD KIND
        SUB #K_SENSE
        ADD CHK
        BRN Z,done1
        CALL nosense                ; returned once; what the host did not get stays
done1:  LD KIND
        SUB #K_SUBQ
        BRN Z,done2
        LD CHK
        ADD PST
        BRN Z,done2
        ST PRES                     ; statuses 13h and 14h are reported once (SFF p.162)
done2:  LD STAT
        ADD CHK
        OUT PHASE,PH_INT
        JMP loop

; REQUEST SENSE (SFF 10.8.20, p.179-185): a unit attention is returned and
; cleared.
p_sense: LD UA
        BR Z,p_sense1
        CALL nosense
        LD UAASC
        ST S_ASC
        LD #6
        ST S_KEY
        LD #0
        ST UA
p_sense1: LD #K_SENSE
        ST KIND
        LD #18
        ST BYTES
        LD #SENSE
        JMP sendbyte

p_inquiry: LD #36
        ST BYTES
        LD #INQ
sendbyte: ST BASE                   ; allocation length in byte 4
        LD W2
        AND #0xff
        ST ALLOC
        JMP send

p_startstop: LD W2                  ; START/STOP UNIT (SFF 10.8.25, p.197): no eject
        AND #2
        BRN Z,ck_field
p_stop: BRN DISC,ck_nodisc          ; STOP PLAY/SCAN (SFF 10.8.24, p.195)
        CALL stop
        JMP done

p_prevent: LD W2                    ; PREVENT/ALLOW MEDIUM REMOVAL (SFF 10.8.11): no lock
        AND #1
        BRN Z,ck_field
        JMP done

p_capacity: BRN DISC,ck_nodisc      ; READ CD-ROM CAPACITY (SFF 10.8.14, p.141)
        IN LEADOUT
        SUB #1
        ST V
        LD #CAP
        ST BASE
        OUT PTR
        CALL putlba
        LD #8
        ST BYTES
        ST ALLOC
        JMP send

p_seek: BRN DISC,ck_nodisc          ; SEEK (SFF 10.8.22, p.191)
        CALL packetlba
        LD OVER
        BRN Z,ck_rangepacket
        CALL stop
        LD V
        ST POS
        JMP done

; READ (10), READ (12) (SFF 10.8.12-13, p.137-140).
p_read10: BRN DISC,ck_nodisc
        LD ALLOC
        ST BLOCKS
        LD #0
        ST T
        JMP rd1
p_read12: BRN DISC,ck_nodisc
        LD W3
        ST HI
        LD W4
        ST LO
        CALL get20
        LD V
        ST BLOCKS
        LD OVER
        ST T
rd1:    LD T
        BRN Z,rd2
        LD BLOCKS
        BR Z,done
rd2:    CALL packetlba              ; does not change T
        LD OVER
        BRN Z,ck_rangepacket
        LD V
        ST LBA
        IN LEADOUT
        ST V
        LD T
        BRN Z,ck_rangelba
        LD LBA
        ADD BLOCKS
        BR C,ck_rangelba
        ST T
        LD V
        SUB T
        BRN C,ck_rangelba
        CALL stop                   ; SFF table 74, p.127
        LD #K_READ
        ST KIND
; One block: it must be in a data track, past its index 1 (SFF 8.7, p.79).
rd_block: LD LBA
        ST V
        CALL lookup
        LD #0x64
        ST U
        LD CTRK
        NOP
        BR AUDIO,ck_lba
        IN INDEX1
        ST T
        LD #0x63
        ST U
        LD V
        SUB T
        BRN C,ck_lba
        LD V
        ST POS
rd_drain: BR ENG,rd_drain           ; a sector of a play that has ended
        LD CTRK
        IN OFFSET
        ST T
        LD LBA
        SUB T
        OUT SECTOR,SEC_BUFFER
        LD #2048
        ST LEFT
        LD #SECTOR
        ST NEXT
rd_wait: BR ENG,rd_wait
        BRN SERR,chunk
        CALL infolba
        LD #0x11
        ST S_ASC
        LD #0x30
        ST T_ERR
        LD #3
        JMP ck_end

; Send BYTES bytes at BASE, or ALLOC if that is less (SFF 10.2.5, p.89).
send:   LD BASE
        ST NEXT
        LD ALLOC
        SUB BYTES
        BR C,send1
        LD ALLOC
        JMP send2
send1:  LD BYTES
send2:  ST LEFT
        BR Z,done
; One DRQ block: all that is left when the limit covers it, else the limit
; rounded down to even (SFF 5.4, p.22; ATA5 8.21.5.2 rules 1-4, p.137). A
; limit of 0, or 1 with more to send, is an error (ATA5 8.13.46).
chunk:  LD LIMIT
        SUB LEFT
        BR C,chunk1
        LD LIMIT
        AND #0x0ffe
        BR Z,ck_limit
        JMP chunk2
chunk1: LD LEFT
chunk2: ST CHUNK
        ST T_CL
        SHR4
        SHR4
        ST T_CH
        LD MARK                     ; move the LAST mark
        OUT PTR
        LD X+
        AND #0xffff
        ST T
        LD MARK
        OUT PTR
        LD T
        ST X+
        LD CHUNK
        ADD #1
        DBL                         ; half: times 8, over 16
        DBL
        DBL
        SHR4
        ADD NEXT
        ST T
        SUB #1
        ST MARK
        OUT PTR
        LD X+
        ADD #LAST
        ST U
        LD MARK
        OUT PTR
        LD U
        ST X+
        LD #2
        ST ARG
        CALL reason
        LD #sent
        ST CONT
        LD NEXT
        OUT PTR
        LD T
        ST NEXT
        LD LEFT
        SUB CHUNK
        ST LEFT
        LD STAT
        OUT PHASE,PH_DRQ|PH_IN|PH_INT
        JMP loop

sent:   LD LEFT
        BRN Z,chunk
        LD KIND
        SUB #K_READ
        BRN Z,done
        LD BLOCKS
        SUB #1
        ST BLOCKS
        BR Z,done
        LD LBA
        ADD #1
        ST LBA
        JMP rd_block

; READ TOC (SFF 10.8.19, p.169-178).
p_toc:  BRN DISC,ck_nodisc
        IN MISC
        AND #0x7f
        ST N                        ; the last track, for now
        LD #0
        ST SESSION
        LD W1                       ; the format: byte 2, else bits 7-6 of byte 9
        AND #0x0f
        BRN Z,toc_fmt
        LD W4
        AND #0xc000
        BR Z,toc_full
        SUB #0x4000-1
toc_fmt: SUB #1
        BRN Z,ck_field
        LD #1
        ST SESSION
        JMP toc_from
toc_full: LD W3
        AND #0xff
        BR Z,toc_one
        ST TT
        SUB #0xaa
        BR Z,toc_go
        LD N
        SUB TT
        BRN C,ck_field
        JMP toc_go
toc_one: LD #1
toc_from: ST TT
toc_go: LD N
        ST U                        ; the last track
        LD #0
        ST N
        LD #SECTOR+2
        OUT PTR
; Descriptors from track TT to the last, then the lead-out, AAh (SFF tables
; 126-127, p.170-171); MSF addresses count the 150-frame offset.
toc_track: LD TT
        SUB #0xaa
        BRN Z,toc_t1
        IN LEADOUT
        ST V
        LD U
        NOP
        JMP toc_t2
toc_t1: LD TT
        IN INDEX1
        ST V
        LD TT
        NOP
toc_t2: BR AUDIO,toc_t3
        LD #0x1400
        JMP toc_t4
toc_t3: LD #0x1000
toc_t4: ST X+
        LD TT
        ST X+
        CALL putabs
        LD N
        ADD #8
        ST N
        LD SESSION
        BRN Z,toc_end
        LD TT
        SUB #0xaa
        BR Z,toc_end
        LD TT
        SUB U
        BR Z,toc_last
        LD TT
        ADD #1
        ST TT
        JMP toc_track
toc_last: LD #0xaa
        ST TT
        JMP toc_track
toc_end: LD #SECTOR
        ST BASE
        OUT PTR
        LD N
        ADD #2
        ST T
        ADD #2
        ST BYTES
        LD T
        SWAP
        AND #0xffff
        ST X+
        LD SESSION
        BRN Z,toc_end1
        LD U
        JMP toc_end2
toc_end1: LD #1
toc_end2: SWAP
        ADD #1
        ST X+
        JMP send

; READ SUB-CHANNEL (SFF 10.8.18, p.161-166).
p_subq: LD #K_SUBQ
        ST KIND
        BRN DISC,ck_nodisc
        LD W1
        AND #0xff00
        BR Z,ck_field
        ST N                        ; the format in bits 15-8
        SUB #0x0400
        BR C,ck_field
        LD N
        SUB #0x0300
        BR Z,sq1
        LD W3                       ; a track number goes with format 03h only
        AND #0xff
        BRN Z,ck_field
sq1:    LD PST                      ; audio status (SFF table 116, p.163)
        BR Z,sq2
        ADD #0x10
        JMP sq4
sq2:    LD PRES
        BR Z,sq3
        ADD #0x12
        JMP sq4
sq3:    LD #0x15
sq4:    SWAP
        ST T
        LD W1
        AND #0x40
        BR Z,sq_header
        LD N
        SUB #0x0100
        BR Z,sq_position
        SUB #0x0100
        BR Z,sq5
        LD #SUBQ3
        JMP sq6
sq5:    LD #SUBQ2
sq6:    ST BASE
        OUT PTR
        LD T
        ST X+
        LD #24
        ST BYTES
        JMP send
sq_header: LD #SECTOR
        ST BASE
        OUT PTR
        LD T
        ST X+
        LD #0
        ST X+
        LD #4
        ST BYTES
        JMP send
; Format 01h: the position of the sector playing, or of the last block.
sq_position: LD #SECTOR
        ST BASE
        OUT PTR
        LD T
        ST X+
        LD #0x0c00
        ST X+
        LD POS
        ST V
        CALL lookup
        LD CTRK
        NOP
        BR AUDIO,sq7
        LD #0x1401
        JMP sq8
sq7:    LD #0x1001
sq8:    ST X+
        LD CTRK
        IN INDEX1
        ST T
        LD V
        SUB T
        ST U                        ; relative to index 1
        BR C,sq9
        LD CTRK                     ; index 0
        ST X+
        LD T
        SUB V
        ST T                        ; magnitude
        LD #0xf0ff
        JMP sq10
sq9:    ST T
        LD CTRK
        ADD #0x100                  ; index 1
        ST X+
        LD #0
sq10:   ST N                        ; sign extension
        CALL putabs
        LD MSF
        BR Z,sq11
        LD T
        ST V
        CALL putmsf
        JMP sq12
sq11:   LD U
        SHR4
        SHR4
        AND #0x0f00
        ADD N
        ST X+
        LD U
        SWAP
        AND #0xffff
        ST X+
sq12:   LD #16
        ST BYTES
        JMP send

; PLAY AUDIO (10) (SFF 10.8.8, p.125-127). LBA FFFFFFFFh: from the current
; position; length 0: no play.
p_play: BRN DISC,ck_nodisc
        LD ALLOC
        BR Z,done
        LD W1
        SUB #0xffff
        BRN Z,pl1
        LD W2
        SUB #0xffff
        BRN Z,pl1
        LD POS
        ST PS
        ADD ALLOC
        ST PE
        LD POS
        ST V
        IN LEADOUT
        SUB PE
        BR C,play_check
        JMP ck_rangelba
pl1:    CALL packetlba
        LD OVER
        BRN Z,ck_rangepacket
        LD V
        ST PS
        ADD ALLOC
        ST PE
        BR C,ck_rangepacket
        IN LEADOUT
        SUB PE
        BRN C,ck_rangepacket
        JMP play_check

; PLAY AUDIO MSF (SFF 10.8.9, p.128-130), the end exclusive. Start FF:FF:FF:
; from the current position; start = end: no play. Bit 20 of the frame
; counts is in SFO and OVER.
p_playmsf: BRN DISC,ck_nodisc
        LD #0
        ST SFO
        ST CUR
        LD W1
        AND #0xff00
        SUB #0xff00
        BRN Z,pm1
        LD W2
        SUB #0xffff
        BRN Z,pm1
        LD #1
        ST CUR
        LD POS
        ADD #150
        ST SF
        JMP pm2
pm1:    LD W1
        SWAP
        AND #0xff
        ST CM
        LD W2
        AND #0xff
        ST CS
        LD W2
        SWAP
        AND #0xff
        ST V
        CALL frames
        LD V
        ST SF
        LD OVER
        ST SFO
pm2:    LD W3
        AND #0xff
        ST CM
        LD W3
        SWAP
        AND #0xff
        ST CS
        LD W4
        AND #0xff
        ST V
        CALL frames
        LD OVER
        SUB SFO
        BR Z,pm3
        BR C,pm4
        JMP ck_field                ; start after the end
pm3:    LD V
        SUB SF
        BR Z,done
        BRN C,ck_field
pm4:    LD OVER                     ; end past the lead-out, start before 00:02:00
        BRN Z,ck_range
        LD SFO
        BRN Z,ck_range
        LD V
        SUB #150
        BRN C,ck_range
        ST PE
        IN LEADOUT
        SUB PE
        BRN C,ck_range
        LD SF
        SUB #150
        BRN C,ck_range
        ST PS
        ; fall into play_check

; The start must be in an audio track, and the range may not reach a data
; track (SFF 10.8.8, p.125). With SOTC the play ends where the next track
; begins (SFF p.111).
play_check: LD PS
        ST V
        CALL lookup
        LD #0x64
        ST U
        LD CTRK
        NOP
        BRN AUDIO,ck_lba
        BRN RAW,ck_lba              ; blocks of 2048 bytes hold no audio
        LD SOTC
        BR Z,pc1
        LD CNEXT
        SUB PE
        BR C,pc1
        LD CNEXT
        ST PE
pc1:    IN MISC
        AND #0x7f
        ST N
        LD CTRK
        ST T
pc2:    LD T
        SUB N
        BR C,pc3
        LD T
        ADD #1
        ST T
        IN FIRST
        SUB PE
        BR C,pc3
        LD T
        NOP
        BR AUDIO,pc2
        LD #0x63
        JMP ck_illegal
pc3:    CALL stop
        LD PS
        ST POS
        ST FETCH
        LD PE
        ST PEND
play_run: LD #1
        ST PST
        OUT AUDIO,AU_RUN
        JMP done

; PAUSE/RESUME (SFF 10.8.7, p.123; MMC2 6.1.7, p.69).
p_pause: BRN DISC,ck_nodisc
        LD PST
        BRN Z,pa1
        LD #0x2c
        JMP ck_illegal
pa1:    LD W4
        AND #1
        BRN Z,play_run
        LD #2
        ST PST
        OUT AUDIO
        JMP done

; MODE SENSE (10) (SFF 10.8.5, p.105-107).
p_modesense: LD W1
        AND #0xc0
        ST T
        SUB #0xc0
        BRN Z,ms1
        LD #0x39                    ; no saved values
        JMP ck_illegal
ms1:    LD #16
        ST BYTES
        LD #M01
        ST BASE
        LD W1
        AND #0x3f
        SUB #0x01
        BR Z,ms_page
        ST U
        LD #M0D
        ST BASE
        LD U
        SUB #0x0d-0x01
        BR Z,ms_page
        ST U
        LD #24
        ST BYTES
        LD #M0E
        ST BASE
        LD U
        SUB #0x0e-0x0d
        BR Z,ms_page
        ST U
        LD #28
        ST BYTES
        LD #M2A
        ST BASE
        LD U
        SUB #0x2a-0x0e
        BR Z,ms_page
        SUB #0x3f-0x2a
        BRN Z,ck_field
        LD #60
        ST BYTES
        LD #M3F
        ST BASE
ms_page: LD T                       ; page control 0, 40h or 80h: 0, 72 or 144 words on
        SHR4
        DBL
        ADD T
        ADD BASE
        ST BASE
        LD BASE                     ; medium type: 120 mm data disc, or no disc (SFF table 59)
        ADD #1
        OUT PTR
        LD #0x70
        BRN DISC,ms3
        LD #0x01
ms3:    ST X+
        JMP send

; MODE SELECT (10) (SFF 10.8.4, p.103-104): page 0Eh only.
p_modeselect: LD W0
        AND #0x0100                 ; SP
        BRN Z,ck_field
        LD #64
        SUB ALLOC
        BRN C,ck_field
        LD LIMIT
        SUB ALLOC
        BRN C,ck_field
        LD ALLOC
        BR Z,done
        ST PLEN
        SUB #8
        BRN C,ck_listlength
        ; Data from the host: IO=0, CoD=0, the byte count in CL/CH.
        LD PLEN
        ST T_CL
        ADD #1
        DBL                         ; half: times 8, over 16
        DBL
        DBL
        SHR4
        ST T
        LD #LIST_END+1
        SUB T
        ST LIST
        OUT PTR
        LD #0
        ST T_CH
        ST ARG
        CALL reason
        LD #ml_check
        ST CONT
        LD STAT
        OUT PHASE,PH_DRQ|PH_INT
        JMP loop
; The list: a header with no block descriptor, then page 0Eh (SFF table 60).
ml_check: LD LIST
        ADD #3
        OUT PTR
        LD X+
        BRN Z,ck_parameter
        LD PLEN
        SUB #8
        BR Z,done
        SUB #24-8
        BRN C,ck_listlength
        LD X+
        AND #0xff3f
        SUB #0x0e0e
        BRN Z,ck_parameter
        LD X+
        AND #0x0002
        ST MSOTC
        LD LIST
        ADD #8
        OUT PTR
        LD X+
        ST MV0
        AND #0x00fc
        BRN Z,ck_parameter
        LD X+
        ST MV1
        AND #0x00fc
        BRN Z,ck_parameter
        LD X+
        BRN Z,ck_parameter
        LD X+
        BRN Z,ck_parameter
        LD MSOTC
        ST SOTC
        ADD #0x0004
        ST M0E+PAGE_0E+1
        ST M3F+PAGE_3F+1
        CALL volume
        JMP done

; =================================================== subroutines
; The return address is in the accumulator; arguments and results are in
; variables.

; The play ends (stopped, or replaced): the ring is emptied, a sector on its
; way is not kept, the position stays.
stop:   ST R1
        LD #0
        ST PST
        ST PRES
        ST AFP
        OUT AUDIO,AU_STOP
ret1:   LD R1
        JACC

nosense: ST R1
        LD #0
        ST S_KEY
        ST S_ASC
        ST S_INFO
        LD #0x0a00
        ST S_INFO0
        LD #0x0070
        ST SENSE
        JMP ret1

; ATA5 9.12 (p.292-293); SFF 6.1.1 (p.49). DH is set by the caller.
signature: ST R1
        LD #1
        ST T_REASON
        ST T_SN
        LD #0x14
        ST T_CL
        LD #0xeb
        ST T_CH
        JMP ret1

; Interrupt reason (SFF table 15, p.57): bits 2-0 from ARG.
reason: ST R1
        LD T_REASON
        AND #0xf8
        ADD ARG
        ST T_REASON
        JMP ret1

; The volume registers from MV0 and MV1 {volume, channel selection}, also into
; mode page 0Eh. Gain level/256 with FFh as 1 (SFF table 62, p.112), doubled
; unless both channels are selected, when the output takes half their sum.
volume: ST R2
        LD MV0
        ST M0E+PAGE_0E+4
        ST M3F+PAGE_3F+4
        ST ARG
        CALL gain
        LD ARG
        OUT PORT0
        LD MV1
        ST M0E+PAGE_0E+5
        ST M3F+PAGE_3F+5
        ST ARG
        CALL gain
        LD ARG
        OUT PORT1
        LD R2
        JACC
gain:   ST R1
        LD ARG
        AND #0xff00
        ST U
        SUB #0xff00
        BRN Z,gain1
        LD #0x10000
        ST U
gain1:  LD ARG
        AND #3
        ST T
        SUB #3
        BR Z,gain2
        LD U
        ADD U
        ST U
gain2:  LD U
        ADD T
        ST ARG
        JMP ret1

; A 32-bit big-endian field {HI, LO} to V (bits 19-0); OVER is not zero when
; bits 31-20 are not.
get20:  ST R1
        LD HI
        AND #0xf0ff
        ST OVER
        LD HI
        SWAP
        AND #0xf0000
        ST V
        LD LO
        SWAP
        AND #0xffff
        ADD V
        ST V
        JMP ret1
; The LBA of the packet to V; OVER is not zero when it is not on the disc.
packetlba: ST R2
        LD W1
        ST HI
        LD W2
        ST LO
        CALL get20
        IN LEADOUT
        ST DT
        LD V
        SUB DT
        BRN C,pk1
        LD #1
        ST OVER
pk1:    LD R2
        JACC

; The LBA V to the information field of the sense data.
infolba: ST R1
        LD #0x00f0
        ST SENSE
        LD V
        SHR4
        SHR4
        SHR4
        SHR4
        ST DT
        LD V
        AND #0xff00
        ADD DT
        ST S_INFO
        LD V
        AND #0xff
        ADD #0x0a00
        ST S_INFO0
        JMP ret1

; The track that holds the LBA V: CTRK, from CFIRST to CNEXT (exclusive). The
; search goes on from the last track found. A search for the play stops when a
; command comes (it is taken within 50 us); the three variables are then those
; of the track it had come to. During a command CMD is 0.
lookup: ST R1
        IN MISC
        AND #0x7f
        ST DT                       ; the last track
        LD CTRK
        BR Z,lk_one
        LD V
        SUB CFIRST
        BRN C,lk_down
lk_up:  BR CMD,ret1
        LD V
        SUB CNEXT
        BRN C,ret1
        LD CTRK
        SUB DT
        BR C,ret1
        LD CNEXT
        ST CFIRST
        LD CTRK
        ADD #1
        ST CTRK
lk_next: SUB DT
        BR C,lk_last
        LD CTRK
        ADD #1
        IN FIRST
        JMP lk_set
lk_last: IN LEADOUT
lk_set: ST CNEXT
        JMP lk_up
lk_one: LD #1
        ST CTRK
        IN FIRST
        ST CFIRST
        LD CTRK
        JMP lk_next
lk_down: LD CTRK
        SUB #1
        BR Z,ret1                   ; the first track holds all before it
        ST CTRK
        LD CFIRST
        ST CNEXT
        LD CTRK
        IN FIRST
        ST CFIRST
        BR CMD,ret1
        LD V
        SUB CFIRST
        BR C,ret1
        JMP lk_down

; The address V as two response words: MSF (with the 150-frame offset of
; SFF 8.6, p.78) or LBA.
putabs: ST R1
        LD MSF
        BR Z,pl_lba
        LD V
        ADD #150
        ST V
        JMP pl_msf
putlba: ST R1
pl_lba: LD V
        SHR4
        SHR4
        AND #0x0f00
        ST X+
        LD V
        SWAP
        AND #0xffff
        ST X+
        JMP ret1
putmsf: ST R1
pl_msf: LD #0
        ST CM
        ST CS
        LD V
        DIV 4500 128 CM
        DIV 4500 64 CM
        DIV 4500 32 CM
        DIV 4500 16 CM
        DIV 4500 8 CM
        DIV 4500 4 CM
        DIV 4500 2 CM
        DIV 4500 1 CM
        DIV 75 32 CS
        DIV 75 16 CS
        DIV 75 8 CS
        DIV 75 4 CS
        DIV 75 2 CS
        DIV 75 1 CS
        SWAP
        ADD CS
        ST V
        LD CM
        SWAP
        ST X+
        LD V
        ST X+
        JMP ret1

; Frames of the MSF address CM, CS, V: (60 M + S) 75 + F to V, bit 20 of it to
; OVER.
frames: ST R1
        LD CM
        DBL
        DBL
        ST DT2
        DBL
        DBL
        DBL
        DBL
        SUB DT2
        ADD CS
        ST DT2                      ; 1
        ADD V
        ST V
        LD DT2
        DBL
        ST HI                       ; 2
        DBL
        DBL
        ST LO                       ; 8
        DBL
        DBL
        DBL
        ST DT2                      ; 64
        LD #0
        ST OVER
        LD V
        ADD HI
        ADD LO
        ADD DT2
        ST V
        BRN C,frames1
        LD #1
        ST OVER
frames1: JMP ret1
