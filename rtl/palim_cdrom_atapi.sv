// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
// ATAPI CD-ROM drive: one device on an IDE (ATA) cable, with data and audio
// tracks. Written from SFF-8020i rev 2.6 ("SFF", printed page), the T13
// working draft 1321D rev 3, ATA/ATAPI-5 ("ATA5", clause and printed page)
// and the X3T10 working draft 1228D rev 2.0, MMC-2 ("MMC2"). docs/design.md
// lists every reading, and marks "unknown" each choice the documents leave
// open.
//
// Host side: the drive's end of the cable, one register access per accepted
// request with a held response. cs0 is CS1FX- (command block, 1F0h-1F7h on
// the primary channel) and cs1 is CS3FX- (control block, 3F6h-3F7h), both
// active high here; address is DA2-DA0 (SFF 6.7 table 10, p.54). The data
// register moves one 16-bit word per strobe, the other registers bits 7-0.
// rsp_float: the drive leaves the data lines in high impedance for that
// read; rsp_d7_float: it leaves DD7 floating. intrq_enable: the drive drives
// INTRQ (selected and nIEN=0, SFF table 17 p.57); intrq: its level.
// DEVICE is the master/slave jumper (0 Device 0, 1 Device 1). With DEVICE=0
// and SHADOW_DEVICE1=1 the drive also answers register reads for a Device 1
// that is not on the cable (SFF 6.5 tables 8 and 9, p.52-53).
//
// Disc side. The disc is a table of tracks and an image of sectors.
// media_present: a disc is in the drive. media_change: a one-clock pulse when
// a disc has been inserted or removed. media_raw: the image holds 2352-byte
// sectors (audio, or MODE1 with the user data at byte 16); else 2048-byte
// user data blocks. media_last_track: the number of the last track, the
// first being 1. media_leadout: the LBA of the lead-out. All static while
// media_present.
// Track table: toc_addr is a track number, toc_data the entry of the
// toc_addr of the clock before (a registered read):
//   [80]    1: audio track, 0: data track;
//   [79:60] first LBA of the track (its pre-gap, index 0, if it has one);
//   [59:40] first LBA held in the image (the LBAs before it are silence);
//   [39:20] LBA of index 1, the track's start in the TOC;
//   [19:0]  image sector of an LBA of the track = LBA - this value.
// For a read the drive asks for one image sector (sec_req_*), takes 1176
// words (media_raw) or 1024, bytes 2n and 2n+1 of the sector in bits 7-0
// and 15-8, then one done beat; sec_done_error 1 is an unrecovered read
// error. A sector that has been asked for is always taken to its done beat,
// also when SRST, RESET- or DEVICE RESET ends the read; only reset (power
// on) abandons it. No other sector is asked for until then.
//
// Audio output: audio_valid is a one-clock pulse at 44.1 kHz (the mean
// rate is exact, from CLOCK_HZ); audio_left and audio_right are output
// ports 0 and 1, two's complement, held between pulses, zero while no
// audio is played.
//
// Timing parameters are model choices: POWER_ON_US and RESET_US are the BSY
// times after power-on and after a reset; a command is BUSY_CLOCKS long plus
// the image latency. No seek, spin-up or rotation time is modelled.
module palim_cdrom_atapi #(
    parameter integer CLOCK_HZ=48000000,
    parameter integer DEVICE=1,
    parameter integer SHADOW_DEVICE1=0,
    parameter integer POWER_ON_US=1000,
    parameter integer RESET_US=100,
    parameter integer BUSY_CLOCKS=16,
    // Words of the audio ring, log2 (11: 2048 words, 23 ms; 11 or more). The
    // next sector may take as long as the ring less one sector (1176 words) plays.
    parameter integer AUDIO_RING_BITS=11,
    parameter [319:0] MODEL="PALIMBIT ATAPI CD-ROM                   ",   // IDENTIFY words 27-46
    parameter [63:0] FIRMWARE="0.2     ",                                   // IDENTIFY words 23-26
    parameter [63:0] VENDOR="PALIMBIT",                                     // INQUIRY bytes 8-15
    parameter [127:0] PRODUCT="ATAPI CD-ROM    ",                           // INQUIRY bytes 16-31
    parameter [31:0] REVISION="0.2 "                                        // INQUIRY bytes 32-35
)(
    input wire clk,reset,              // reset: power on
    input wire host_reset,             // RESET- asserted
    input wire valid,output wire ready,input wire write,input wire cs0,cs1,
    input wire [2:0] address,input wire [15:0] wdata,
    output reg rsp_valid,input wire rsp_ready,output reg [15:0] rdata,output reg rsp_float,output reg rsp_d7_float,
    output wire iocs16,                // IOCS16- asserted for the addressed data register
    output wire intrq,intrq_enable,
    output wire active,                // busy, for an activity light
    input wire media_present,media_change,media_raw,
    input wire [6:0] media_last_track,
    input wire [19:0] media_leadout,
    output wire [6:0] toc_addr,
    input wire [80:0] toc_data,
    output wire sec_req_valid,input wire sec_req_ready,output wire [19:0] sec_req_lba,
    input wire sec_rd_valid,output wire sec_rd_ready,input wire [15:0] sec_rd_data,
    input wire sec_done_valid,output wire sec_done_ready,input wire sec_done_error,
    output reg audio_valid,
    output reg signed [15:0] audio_left,audio_right
);
    localparam integer CLOCKS_PER_US=(CLOCK_HZ+999999)/1000000;
    localparam [31:0] POWER_ON_CLOCKS=32'(POWER_ON_US*CLOCKS_PER_US);
    localparam [31:0] RESET_CLOCKS=32'(RESET_US*CLOCKS_PER_US);
    localparam [7:0] BUSY_N=8'(BUSY_CLOCKS<1 ? 1:BUSY_CLOCKS);
    localparam integer AUDIO_HZ=44100;
    // Widths of the time counter (the longest BSY time, at least the
    // command count of 8 bits) and of the 44.1 kHz phase accumulator.
    localparam integer COUNT_MAX=POWER_ON_CLOCKS>RESET_CLOCKS ? POWER_ON_CLOCKS:RESET_CLOCKS;
    localparam integer COUNT_W=COUNT_MAX<256 ? 8:$clog2(COUNT_MAX+1);
    localparam integer PHASE_W=$clog2(CLOCK_HZ+1);

    // ---------------------------------------------------------------- ROM
    // Fixed parts of the data the drive returns, 16-bit words in the order
    // they cross the data register: byte 2n of a packet response in bits
    // 7-0, byte 2n+1 in bits 15-8 (ATA5 8.21.5.2 rule 5); IDENTIFY strings
    // with their first character in bits 15-8 (ATA5 8.13.8, p.111). Fields
    // that depend on the disc or the request are zero here and are filled in
    // by patch() below.
    localparam [7:0] A_IDENT=8'd0;     // 64 words; words 64-255 are zero
    localparam [7:0] A_INQ=8'd64;      // 18 words, 36 bytes
    localparam [7:0] A_SENSE=8'd82;    // 9 words, 18 bytes
    localparam [7:0] A_CAP=8'd91;      // 4 words, 8 bytes
    localparam [7:0] A_MODE=8'd105;    // 4 header words, then pages 01h, 0Dh, 0Eh, 2Ah
    localparam [7:0] A_ZERO=8'd255;
    function automatic [15:0] rom_init(input integer a);
        rom_init=16'h0000;
        // IDENTIFY PACKET DEVICE (ATA5 8.13 table 22, p.112-117; SFF table 19-20, p.62-63).
        if(a==0)rom_init=16'h85c0;     // ATAPI, CD-ROM (05h), removable, DRQ within 50 us, 12-byte packets
        if(a>=23 && a<=26)rom_init=FIRMWARE[63-16*(a-23) -:16];
        if(a>=27 && a<=46)rom_init=MODEL[319-16*(a-27) -:16];
        if(a==49)rom_init=16'h0200;    // LBA supported; no DMA, IORDY or overlap
        if(a==51)rom_init=16'h0200;    // PIO data transfer cycle timing mode 2
        // INQUIRY data (SFF 10.8.1 table 39, p.94-95).
        if(a==64)rom_init=16'h8005;    // CD-ROM device, removable
        if(a==65)rom_init=16'h2100;    // ATAPI version 2, response format 1
        if(a==66)rom_init=16'h001f;    // 31 more bytes
        if(a>=68 && a<=71)rom_init={VENDOR[55-16*(a-68) -:8],VENDOR[63-16*(a-68) -:8]};
        if(a>=72 && a<=79)rom_init={PRODUCT[119-16*(a-72) -:8],PRODUCT[127-16*(a-72) -:8]};
        if(a>=80 && a<=81)rom_init={REVISION[23-16*(a-80) -:8],REVISION[31-16*(a-80) -:8]};
        // REQUEST SENSE data, error code 70h, 10 more bytes (SFF table 137, p.180).
        if(a==82)rom_init=16'h0070;
        if(a==85)rom_init=16'h0a00;
        // READ CD-ROM CAPACITY data: block length 2048 (SFF table 91, p.141).
        if(a==94)rom_init=16'h0008;
        // Mode pages (SFF 10.8.6, p.108-120), default values.
        if(a==109)rom_init=16'h0601;   // 01h read error recovery, 6 bytes, all zero
        if(a==113)rom_init=16'h060d;   // 0Dh CD-ROM parameters, 6 bytes
        if(a==115)rom_init=16'h3c00;   //   60 S units per M unit
        if(a==116)rom_init=16'h4b00;   //   75 F units per S unit
        if(a==117)rom_init=16'h0e0e;   // 0Eh audio control, 14 bytes (table 60, p.111)
        if(a==118)rom_init=16'h0004;   //   Immed always 1; SOTC from the register
        if(a==120)rom_init=16'h4b00;   //   75 blocks per second of playback
        if(a==125)rom_init=16'h122a;   // 2Ah capabilities, 18 bytes (table 68, p.118)
        if(a==127)rom_init=16'h0001;   //   audio play
        if(a==128)rom_init=16'h0320;   //   tray loading; separate volume and mute; no lock or eject
        if(a==129)rom_init=16'hb000;   //   maximum speed 176 kbytes/s
        if(a==130)rom_init=16'h0001;   //   256 volume levels
        if(a==131)rom_init=16'h0200;   //   buffer 2 kbytes
        if(a==132)rom_init=16'hb000;   //   current speed 176 kbytes/s
    endfunction
    reg [15:0] rom[0:255];
    integer ri;
    initial for(ri=0;ri<256;ri=ri+1)rom[ri]=rom_init(ri);

    // -------------------------------------------------------------- state
    localparam [4:0] S_POWERON=0,S_RESET=1,S_IDLE=2,S_BUSY=3,S_PKT=4,S_DECODE=5,S_PREP=6,S_BUILD=7,
        S_CHUNK=8,S_DRQ=9,S_MREQ=10,S_MDATA=11,S_MDONE=12,S_DONE=13,S_LOCK=14,S_RLOOK=15,S_TOC=16,
        S_SUBQ=17,S_PCHK=18,S_DOUT=19,S_MSEL=20;
    localparam [3:0] OP_ABORT=0,OP_PACKET=1,OP_IDENT=2,OP_SIGNATURE=3,OP_DIAG=4,OP_FEATURES=5,
        OP_POWER=6,OP_DEVRESET=7;
    localparam [3:0] K_NONE=0,K_IDENT=1,K_INQ=2,K_SENSE=3,K_CAP=4,K_TOC=5,K_MODE=6,K_READ=7,K_SUBQ=8;
    // Sense keys and additional sense codes (SFF table 140-141, p.183-185;
    // MMC2 table A.1, p.201-205).
    localparam [3:0] SK_NOT_READY=4'h2,SK_MEDIUM=4'h3,SK_ILLEGAL=4'h5,SK_UNIT_ATTENTION=4'h6;
    localparam [7:0] ASC_NOT_PRESENT=8'h3a,ASC_LBA_RANGE=8'h21,ASC_OPCODE=8'h20,ASC_FIELD=8'h24,
        ASC_SAVING=8'h39,ASC_CHANGED=8'h28,ASC_POWER_ON=8'h29,ASC_UNRECOVERED=8'h11,
        ASC_LIST_LENGTH=8'h1a,ASC_PARAMETER=8'h26,ASC_SEQUENCE=8'h2c,ASC_END_OF_AREA=8'h63,ASC_MODE=8'h64;
    // Play state (SFF figure 15, p.196) and the result of the last play.
    localparam [1:0] P_IDLE=0,P_PLAY=1,P_PAUSE=2;
    localparam [1:0] R_NONE=0,R_DONE=1,R_ERROR=2;

    reg [4:0] state,after_lock;
    reg [COUNT_W-1:0] count;
    reg [7:0] err_r,feat,sc,sn,cl,ch,dh;
    reg srst,nien,pending,chk,drdy_en,dsc,standby;
    reg [3:0] op;
    reg [7:0] cmd;
    reg [7:0] pkt[0:11];
    reg [2:0] pkt_word;
    reg [3:0] kind;
    reg ata_pio;               // IDENTIFY PACKET DEVICE: an ATA data-in transfer
    reg [15:0] limit;          // byte count limit of the PACKET command
    reg [11:0] xfer_left;      // bytes of the buffer still to transfer
    reg [11:0] chunk;          // bytes of the current DRQ
    reg [10:0] words_left;     // words of the current DRQ
    reg [9:0] rd_ptr;
    reg [10:0] wr_word;
    reg [19:0] lba,blocks_left,file_lba;
    // Sense data (SFF table 137, p.180); the qualifier is always 00h here.
    reg [3:0] sense_key;reg [7:0] sense_asc;reg [31:0] sense_info;reg sense_valid;
    // Unit attention (SFF 10.6, p.90-91): pending, and its code.
    reg ua;reg [7:0] ua_asc;
    // Response build.
    reg [8:0] b_w,b_total,b_wq;reg b_vq;reg [7:0] b_aq;
    reg [6:0] seg0_len;reg [5:0] seg1_len;reg [7:0] seg1_base;
    reg [11:0] resp_bytes;
    reg msf;reg [7:0] mode_len;reg pc_changeable,pc_default;
    // Direct word writes into the buffer (TOC and sub-channel data).
    reg dw_we;reg [9:0] dw_addr;reg [15:0] dw_data;
    reg [4:0] step;
    reg mlock;                 // the command holds the track table
    // Audio control page 0Eh (SFF table 60-61, p.111-112).
    reg sotc;reg [3:0] sel0,sel1;reg [7:0] vol0,vol1;

    localparam DEV_BIT=DEVICE!=0;
    wire sel=dh[4]==DEV_BIT;
    wire shadow=SHADOW_DEVICE1!=0 && DEVICE==0 && !sel;
    wire bsy=!(state==S_IDLE || state==S_PKT || state==S_DRQ || state==S_DOUT);
    wire drq=state==S_PKT || state==S_DRQ || state==S_DOUT;
    // SFF table 11 (p.55): BSY DRDY DF DSC DRQ CORR 0 CHECK.
    wire [7:0] status={bsy,drdy_en && !bsy,1'b0,dsc && !bsy,drq,2'b00,chk && !bsy};

    // ------------------------------------------------------- bus decode
    reg pend,pend_ram;reg [15:0] pend_data;reg pend_float,pend_d7;
    assign ready=!rsp_valid && !pend;
    wire accept=valid && ready;
    wire cmd_sel=cs0 && !cs1;
    wire ctl_sel=cs1 && !cs0;
    wire host_read_data=accept && !write && cmd_sel && address==3'd0 && sel && state==S_DRQ;
    wire host_write_data=accept && write && cmd_sel && address==3'd0 && sel && state==S_PKT;
    wire host_write_out=accept && write && cmd_sel && address==3'd0 && sel && state==S_DOUT;
    // Registers are written by the host in both devices (SFF 5.0, p.21); a
    // device takes them while it is not busy (ATA5 7.15.6.1).
    wire task_write=accept && write && cmd_sel && address!=3'd0 && address!=3'd7 && !bsy;
    // Only the selected device executes a command, except EXECUTE DEVICE
    // DIAGNOSTIC (ATA5 8.9.8, p.86); DEVICE RESET is taken while busy (8.7.7).
    wire cmd_write=accept && write && cmd_sel && address==3'd7 &&
        ((sel && (!bsy || wdata[7:0]==8'h08)) || (!bsy && wdata[7:0]==8'h90));
    wire status_read=accept && !write && cmd_sel && address==3'd7 && sel;
    wire ctl_write=accept && write && ctl_sel && address==3'd6;
    assign iocs16=cmd_sel && address==3'd0 && sel && drq;
    assign intrq_enable=sel && !nien;
    assign intrq=intrq_enable && pending;
    assign active=bsy;

    reg [15:0] rvalue;reg rfloat,rd7,rram;
    always @*begin
        rvalue=16'd0;rfloat=0;rd7=0;rram=0;
        if(cmd_sel && (sel || shadow))begin
            if(shadow)begin
                // SFF table 9 (p.53): status 00h for the absent Device 1,
                // the other registers are Device 0's; no data.
                if(address==3'd0)rfloat=1;
                else if(address==3'd7)rvalue=16'd0;
                else case(address)
                    3'd1:rvalue={8'd0,err_r};3'd2:rvalue={8'd0,sc};3'd3:rvalue={8'd0,sn};
                    3'd4:rvalue={8'd0,cl};3'd5:rvalue={8'd0,ch};default:rvalue={8'd0,dh};
                endcase
            end else if(bsy)begin
                if(address==3'd0)rfloat=1;
                else rvalue={8'd0,status};   // while BSY the registers read as status
            end else case(address)
                3'd0:begin rram=state==S_DRQ;rfloat=state!=S_DRQ;end
                3'd1:rvalue={8'd0,err_r};3'd2:rvalue={8'd0,sc};3'd3:rvalue={8'd0,sn};
                3'd4:rvalue={8'd0,cl};3'd5:rvalue={8'd0,ch};3'd6:rvalue={8'd0,dh};
                default:rvalue={8'd0,status};
            endcase
        end else if(ctl_sel && address==3'd6 && (sel || shadow))rvalue=shadow ? 16'd0:{8'd0,status};
        else rfloat=1;     // not selected; 3F7h is not driven (SFF table 10 note 1, p.54)
    end

    // ------------------------------------------------------ track table
    // One search at a time: the track that holds an LBA (lk_t) and the
    // first LBA of the track after it, or the lead-out (lk_next). In the
    // clock of lk_done toc_data is the entry of track lk_t.
    reg lk_busy,lk_done,lk_ph,lk_final;
    reg [6:0] lk_t,lk_addr;
    reg [19:0] lk_lba,lk_next;
    reg [6:0] main_toc_addr;
    assign toc_addr=lk_busy ? lk_addr:main_toc_addr;
    wire e_audio=toc_data[80];
    wire [19:0] e_first=toc_data[79:60],e_silence=toc_data[59:40],e_index1=toc_data[39:20],e_offset=toc_data[19:0];
    wire lk_more=lk_t<media_last_track;
    // The searched LBA against its track's entry: image sector, and the
    // position from index 1 (negative in the pre-gap).
    wire [19:0] lk_file=lk_lba-e_offset;
    wire [20:0] lk_rel={1'b0,lk_lba}-{1'b0,e_index1};

    // ---------------------------------------------------------- buffer
    // One 2048-byte block, or the data of a non-read command.
    reg [15:0] buffer[0:1023];reg [15:0] ram_q;reg [15:0] rom_q;
    // Sector fetch for the play. af_raw: the sector size when the request was
    // taken; the disc may be changed while the request waits.
    localparam [2:0] AF_IDLE=0,AF_LOOK=1,AF_REQ=2,AF_DATA=3,AF_DONE=4,AF_ZERO=5;
    reg [2:0] af;reg af_abort,af_raw;reg [10:0] af_idx;reg [19:0] af_file;
    // The sector of a read, from the request to its done beat. It goes on when
    // a reset ends the command; its words are then taken and not kept.
    localparam [1:0] MD_IDLE=0,MD_DATA=1,MD_DONE=2;
    reg [1:0] md;reg md_raw;reg [10:0] md_word;
    wire md_accept=state==S_MREQ && md==MD_IDLE && af==AF_IDLE && sec_req_ready;
    wire md_last=sec_rd_valid && md_word==(md_raw ? 11'd1175:11'd1023);
    wire fill_we=state==S_MDATA && sec_rd_valid && (!md_raw || (md_word>=11'd8 && md_word<11'd1032));
    wire out_we=host_write_out;
    wire build_we=b_vq;
    wire [9:0] fill_addr=md_raw ? 10'(md_word-11'd8):md_word[9:0];
    wire [9:0] ram_waddr=fill_we ? fill_addr:out_we ? wr_word[9:0]:dw_we ? dw_addr:{1'b0,b_wq};
    reg [15:0] patched;
    wire [15:0] ram_wdata=fill_we ? sec_rd_data:out_we ? wdata:dw_we ? dw_data:patched;
    always @(posedge clk)begin
        if(fill_we || out_we || dw_we || build_we)buffer[ram_waddr]<=ram_wdata;
        ram_q<=buffer[rd_ptr];
    end

    // Response words: the ROM address of output word w.
    wire [8:0] seg_end=9'(seg0_len)+9'(seg1_len);
    wire [7:0] rom_raddr=b_w<9'(seg0_len) ? (kind==K_IDENT ? A_IDENT:kind==K_INQ ? A_INQ:kind==K_SENSE ? A_SENSE:
        kind==K_CAP ? A_CAP:A_MODE)+b_w[7:0]:
        b_w<seg_end ? seg1_base+8'(b_w-9'(seg0_len)):A_ZERO;
    always @(posedge clk)rom_q<=rom[rom_raddr];

    // Fields that depend on the disc or the request.
    wire [19:0] last_lba=media_leadout-20'd1;
    wire mode_body=b_aq>=A_MODE+8'd4 && b_aq!=A_MODE+8'd4 && b_aq!=A_MODE+8'd8 &&
        b_aq!=A_MODE+8'd12 && b_aq!=A_MODE+8'd20;
    always @*begin
        patched=rom_q;
        case(b_aq)
            A_SENSE:patched=rom_q|{8'd0,sense_valid,7'd0};
            A_SENSE+8'd1:patched={sense_info[31:24],4'd0,sense_key};
            A_SENSE+8'd2:patched={sense_info[15:8],sense_info[23:16]};
            A_SENSE+8'd3:patched=rom_q|{8'd0,sense_info[7:0]};
            A_SENSE+8'd6:patched={8'd0,sense_asc};
            A_CAP:patched={4'd0,last_lba[19:16],8'd0};
            A_CAP+8'd1:patched={last_lba[7:0],last_lba[15:8]};
            A_MODE:patched={mode_len,8'd0};
            A_MODE+8'd1:patched={8'd0,media_present ? 8'h01:8'h70};  // 120 mm data disc, or no disc (SFF table 59)
            A_MODE+8'd13:patched={8'd0,5'd0,1'b1,sotc && !pc_default,1'b0};
            A_MODE+8'd16:patched=pc_default ? 16'hff01:{vol0,4'd0,sel0};
            A_MODE+8'd17:patched=pc_default ? 16'hff02:{vol1,4'd0,sel1};
            default:;
        endcase
        // Changeable values: SOTC and the channel selection and volume of
        // output ports 0 and 1 (MODE SELECT, page 0Eh); nothing else.
        if(pc_changeable && mode_body)
            patched=b_aq==A_MODE+8'd13 ? 16'h0002:(b_aq==A_MODE+8'd16 || b_aq==A_MODE+8'd17) ? 16'hff0f:16'd0;
    end

    // ------------------------------------------------- packet decoding
    wire [7:0] opcode=pkt[0];
    wire [31:0] p_lba={pkt[2],pkt[3],pkt[4],pkt[5]};
    wire [31:0] p_len=opcode==8'ha8 ? {pkt[6],pkt[7],pkt[8],pkt[9]}:{16'd0,pkt[7],pkt[8]};
    wire [15:0] p_alloc16={pkt[7],pkt[8]};
    wire p_ff=p_lba==32'hffffffff;                  // PLAY AUDIO (10): the current position
    wire msf_ff={pkt[3],pkt[4],pkt[5]}==24'hffffff;  // PLAY AUDIO MSF: the current position
    wire [3:0] toc_format=pkt[2][3:0]!=4'd0 ? pkt[2][3:0]:{2'b00,pkt[9][7:6]};
    wire [5:0] page=pkt[2][5:0];
    wire [1:0] page_control=pkt[2][7:6];
    // MSF addresses of PLAY AUDIO MSF: frames from 00:00:00 less the 150 of
    // the lead-in offset (SFF 8.6, p.78). One address per clock: the start,
    // then the end once msf_pick is set.
    function automatic [20:0] msf_frames(input [7:0] m,input [7:0] s,input [7:0] f);
        msf_frames=21'(m)*21'd4500+21'(s)*21'd75+21'(f);
    endfunction
    reg msf_pick;reg [20:0] msf_q;
    always @(posedge clk)msf_q<=msf_frames(msf_pick ? pkt[6]:pkt[3],msf_pick ? pkt[7]:pkt[4],msf_pick ? pkt[8]:pkt[5]);
    // Range checks and play addresses, taken one step per clock after the
    // last packet word (state S_PREP) and used in S_DECODE.
    reg lba_beyond,end_beyond,base_beyond,start_low,end_low;
    reg msf_same,msf_order_bad,msf_start_out,msf_end_out,ff_same,ff_order_bad;
    // A byte count limit of FFFFh is taken as FFFEh (ATA5 8.21.4 rule 4).
    wire [15:0] lim_eff=limit==16'hffff ? 16'hfffe:limit;
    wire [11:0] lim_even={lim_eff[11:1],1'b0};
    wire limit_covers=lim_eff>={4'd0,xfer_left};

    // ------------------------------------------------------ audio play
    reg [1:0] pstate,presult;
    reg [19:0] play_lba,fetch_lba,end_lba,head_lba;
    reg [9:0] frame;
    localparam integer RB=AUDIO_RING_BITS;
    reg [RB:0] ring_wr,ring_rd;     // word pointers of the ring
    wire [RB:0] ring_count=ring_wr-ring_rd;
    wire [7:0] audio_status=pstate==P_PLAY ? 8'h11:pstate==P_PAUSE ? 8'h12:
        presult==R_DONE ? 8'h13:presult==R_ERROR ? 8'h14:8'h15;   // SFF table 116, p.163
    reg [15:0] ring[0:(1<<RB)-1];reg [15:0] ring_q;
    wire ring_we=(af==AF_DATA && sec_rd_valid) || af==AF_ZERO;
    wire [RB-1:0] ring_waddr=ring_wr[RB-1:0]+RB'(af_idx);
    reg [RB-1:0] o_addr;
    always @(posedge clk)begin
        if(ring_we)ring[ring_waddr]<=af==AF_ZERO ? 16'd0:sec_rd_data;
        ring_q<=ring[o_addr];
    end
    // 44.1 kHz from the clock: exact mean rate.
    reg [PHASE_W-1:0] o_phase;
    wire o_tick=o_phase>=PHASE_W'(CLOCK_HZ-AUDIO_HZ);
    reg [2:0] o_st;reg o_have;
    reg signed [15:0] o_l,o_r;
    // Output port: the selected channels (SFF table 61, p.112) at the
    // port's volume, gain level/256 with FFh as 1 (20 log(level/256), table
    // 62, p.112).
    function automatic signed [15:0] port_out(input [3:0] s,input [7:0] v,input signed [15:0] l,input signed [15:0] r);
        reg signed [16:0] x;reg signed [26:0] p;reg [9:0] g;
        begin
            x=s==4'd1 ? 17'(l):s==4'd2 ? 17'(r):s==4'd3 ? 17'((18'(l)+18'(r))>>>1):17'sd0;
            g=v==8'hff ? 10'd256:{2'b00,v};
            p=x*$signed({1'b0,g});
            port_out=16'(p>>>8);
        end
    endfunction

    task automatic signature(input keep_dev);
        // ATA5 9.12 (p.292-293); SFF 6.1.1 (p.49).
        sc<=8'h01;sn<=8'h01;cl<=8'h14;ch<=8'heb;
        dh<=keep_dev ? {3'b000,dh[4],4'b0000}:8'h00;
    endtask
    task automatic check(input [3:0] key,input [7:0] asc,input info_valid,input [31:0] info);
        // CHECK CONDITION: sense key in the Error register, ABRT for an
        // invalid command or field (ATA5 8.21.6, p.139; SFF table 12, p.55).
        sense_key<=key;sense_asc<=asc;sense_valid<=info_valid;sense_info<=info;
        err_r<={key,1'b0,key==SK_ILLEGAL,2'b00};chk<=1;mlock<=0;state<=S_DONE;
    endtask
    task automatic respond(input [3:0] k,input [6:0] len0,input [7:0] base1,input [5:0] len1,
                           input [11:0] bytes,input [15:0] alloc);
        kind<=k;seg0_len<=len0;seg1_base<=base1;seg1_len<=len1;
        b_total<=9'(len0)+9'(len1);b_w<=0;
        // Allocation length (SFF 10.2.5, p.89): the shorter of the two.
        resp_bytes<=alloc<{4'd0,bytes} ? alloc[11:0]:bytes;
        state<=(alloc==16'd0 || bytes==12'd0) ? S_DONE:S_BUILD;
    endtask
    // Data built in the buffer: send the shorter of it and the allocation.
    task automatic send(input [11:0] bytes,input [15:0] alloc);
        resp_bytes<=alloc<{4'd0,bytes} ? alloc[11:0]:bytes;
        xfer_left<=alloc<{4'd0,bytes} ? alloc[11:0]:bytes;rd_ptr<=0;mlock<=0;
        state<=(alloc==16'd0 || bytes==12'd0) ? S_DONE:S_CHUNK;
    endtask
    // The play ends (stopped, or replaced by another command): the ring is
    // emptied and a sector on its way is not kept.
    task automatic stop_play(input [1:0] result);
        pstate<=P_IDLE;presult<=result;ring_wr<=0;ring_rd<=0;af_abort<=1;o_have<=0;
        if(pstate!=P_IDLE)head_lba<=play_lba;
    endtask

    // TOC, sub-channel and MODE SELECT working registers.
    reg [7:0] tt;reg [6:0] toc_n;reg session;
    reg [3:0] sq_fmt;reg sq_subq;reg [3:0] sq_i;reg [6:0] sq_track;reg sq_index;reg [20:0] sq_rel;
    reg [19:0] play_s,play_e;reg [6:0] pu;
    reg [7:0] plen;reg [3:0] ms_i;reg ms_sotc;reg [3:0] ms_sel0,ms_sel1;reg [7:0] ms_vol0,ms_vol1;
    wire [19:0] cur_lba=pstate!=P_IDLE ? play_lba:head_lba;
    wire [19:0] p_base=p_ff ? head_lba:p_lba[19:0];
    wire [7:0] sq_len=!sq_subq ? 8'd0:sq_fmt==4'd1 ? 8'd12:8'd20;
    wire [3:0] sq_words=!sq_subq ? 4'd2:sq_fmt==4'd1 ? 4'd8:4'd12;

    // One adder for the command steps, which run one after the other:
    // acc_y=acc+b, acc-b, b (load) or -b (load and subtract).
    reg [20:0] acc;
    reg [20:0] acc_b;reg acc_sub,acc_load;
    wire [20:0] acc_a=acc_load ? 21'd0:acc;
    wire [21:0] acc_y={1'b0,acc_a}+{1'b0,acc_sub ? ~acc_b:acc_b}+22'(acc_sub);
    wire acc_lt=!acc_y[21];                 // subtract: acc<b
    wire acc_eq=acc_y[20:0]==21'd0;         // subtract: acc=b
    // The result of the step before, for the range checks of S_PREP, which
    // compare it one clock after the adder.
    reg [21:0] acc_q;
    wire q_lt=!acc_q[21];
    wire q_eq=acc_q[20:0]==21'd0;
    always @(posedge clk)acc_q<=acc_y;

    // MSF of a frame count in acc (SFF 8.6, p.78): minutes, then seconds,
    // one subtraction per clock; the frames are what is left in acc.
    reg cv_busy,cv_phase;reg [7:0] cv_m;reg [5:0] cv_s;
    wire [6:0] cv_f=acc[6:0];
    // A position word pair of the TOC and sub-channel data: MSF, or the
    // signed LBA in acc (SFF tables 115 and 127, p.164 and p.171).
    wire [15:0] pos_hi=msf ? {cv_m,8'd0}:{{3{acc[20]}},acc[20:16],{8{acc[20]}}};
    wire [15:0] pos_lo=msf ? {1'b0,cv_f,2'b00,cv_s}:{acc[7:0],acc[15:8]};

    always @*begin
        acc_b=21'd0;acc_sub=0;acc_load=0;
        if(cv_busy)begin acc_sub=1;acc_b=cv_phase ? 21'd75:21'd4500;end
        else case(state)
            S_PREP:case(step)
                5'd0:begin acc_load=1;acc_b={1'b0,media_leadout};end
                5'd1:begin acc_sub=1;acc_b={1'b0,p_base};end
                5'd2:begin acc_sub=1;acc_b={1'b0,p_len[19:0]};end
                5'd3:begin acc_load=1;acc_b={1'b0,p_base};end
                5'd4:acc_b={1'b0,p_len[19:0]};
                5'd5,5'd10:begin acc_load=1;acc_b=msf_q;end
                5'd7,5'd15:begin acc_sub=1;acc_b=msf_q;end
                5'd8,5'd11:begin acc_sub=1;acc_b=21'd150;end
                5'd9,5'd12:begin acc_sub=1;acc_b={1'b0,media_leadout};end
                5'd13:begin acc_load=1;acc_b={1'b0,head_lba};end
                5'd14:acc_b=21'd150;
                default:;
            endcase
            S_TOC:if(step==5'd2)begin acc_load=1;acc_b={1'b0,tt==8'haa ? media_leadout:e_index1};end
                else acc_b=21'd150;
            S_SUBQ:if(step==5'd1)begin acc_load=1;acc_b={1'b0,lk_lba};end
                else if(step==5'd4)begin acc_load=1;acc_sub=msf && sq_rel[20];acc_b=sq_rel;end
                else acc_b=21'd150;
            default:;
        endcase
    end
    task automatic convert();
        cv_busy<=1;cv_phase<=0;cv_m<=0;cv_s<=0;
    endtask
    wire [9:0] toc_bytes_len=10'd2+{toc_n,3'b000};
    wire [3:0] ms_addr=ms_i==4'd0 ? 4'd3:ms_i==4'd1 ? 4'd4:ms_i==4'd2 ? 4'd5:ms_i==4'd3 ? 4'd8:
        ms_i==4'd4 ? 4'd9:ms_i==4'd5 ? 4'd10:4'd11;

    always @(posedge clk)begin
        if(rsp_valid && rsp_ready)rsp_valid<=0;
        if(pend)begin
            pend<=0;rsp_valid<=1;rdata<=pend_ram ? ram_q:pend_data;rsp_float<=pend_float;rsp_d7_float<=pend_d7;
        end
        if(accept)begin
            pend<=1;pend_ram<=!write && rram;pend_data<=write ? 16'd0:rvalue;
            pend_float<=!write && rfloat;pend_d7<=!write && (rfloat || rd7);
        end
        if(status_read)pending<=0;     // SFF 5.8 step 8 (p.25): reading Status negates INTRQ

        if(task_write)case(address)
            3'd1:feat<=wdata[7:0];3'd2:sc<=wdata[7:0];3'd3:sn<=wdata[7:0];
            3'd4:cl<=wdata[7:0];3'd5:ch<=wdata[7:0];default:dh<=wdata[7:0];
        endcase
        if(ctl_write)begin srst<=wdata[2];nien<=wdata[1];end

        // ------------------------------------------ track table search
        lk_done<=0;
        if(lk_busy)begin
            lk_ph<=!lk_ph;
            if(lk_ph)begin
                if(!lk_final)begin
                    if(lk_more && e_first<=lk_lba)begin lk_t<=lk_t+7'd1;lk_addr<=lk_t+7'd2;end
                    else begin lk_next<=lk_more ? e_first:media_leadout;lk_final<=1;lk_addr<=lk_t;end
                end else begin lk_busy<=0;lk_done<=1;end
            end
        end
        // ----------------------------------------- MSF conversion
        if(cv_busy)begin
            if(!acc_lt)begin
                acc<=acc_y[20:0];
                if(!cv_phase)cv_m<=cv_m+8'd1;else cv_s<=cv_s+6'd1;
            end else if(!cv_phase)cv_phase<=1;
            else cv_busy<=0;
        end

        // ------------------------------------------------ audio output
        audio_valid<=0;
        if(o_tick)o_phase<=o_phase+PHASE_W'(AUDIO_HZ)-PHASE_W'(CLOCK_HZ);
        else o_phase<=o_phase+PHASE_W'(AUDIO_HZ);
        case(o_st)
            3'd0:if(o_tick)begin o_st<=3'd1;o_have<=pstate==P_PLAY && ring_count>=(RB+1)'(2);o_addr<=ring_rd[RB-1:0];end
            3'd1:begin o_addr<=ring_rd[RB-1:0]+RB'(1);o_st<=3'd2;end
            3'd2:begin o_l<=o_have ? ring_q:16'sd0;o_st<=3'd3;end
            3'd3:begin o_r<=o_have ? ring_q:16'sd0;o_st<=3'd4;end
            default:begin
                audio_left<=port_out(sel0,vol0,o_l,o_r);audio_right<=port_out(sel1,vol1,o_l,o_r);
                audio_valid<=1;o_st<=3'd0;
                // One stereo frame of 4 bytes played; 588 frames per sector.
                if(o_have && pstate==P_PLAY)begin
                    ring_rd<=ring_rd+(RB+1)'(2);head_lba<=play_lba;
                    if(frame==10'd587)begin
                        frame<=0;
                        if(play_lba+20'd1==end_lba)begin pstate<=P_IDLE;presult<=R_DONE;end
                        else play_lba<=play_lba+20'd1;
                    end else frame<=frame+10'd1;
                end
            end
        endcase

        // ------------------------------------------- sector fetch
        case(af)
            AF_IDLE:begin
                if(af_abort)af_abort<=0;
                else if(pstate!=P_IDLE && media_raw && fetch_lba!=end_lba && ring_count<=(RB+1)'((1<<RB)-1176) &&
                        !mlock && state!=S_LOCK && !lk_busy)begin
                    lk_busy<=1;lk_ph<=0;lk_final<=0;lk_t<=7'd1;lk_addr<=7'd2;lk_lba<=fetch_lba;af<=AF_LOOK;
                end
            end
            AF_LOOK:if(lk_done)begin
                af_idx<=0;
                if(af_abort)af<=AF_IDLE;
                else if(!e_audio)begin stop_play(R_ERROR);af<=AF_IDLE;end
                else if(lk_lba<e_silence)af<=AF_ZERO;           // pre-gap held as silence
                else begin af_file<=lk_file;af<=AF_REQ;end
            end
            AF_REQ:if(sec_req_ready && md==MD_IDLE)begin af_raw<=media_raw;af<=AF_DATA;end
            AF_DATA:if(sec_rd_valid)begin
                af_idx<=af_idx+11'd1;
                if(af_idx==(af_raw ? 11'd1175:11'd1023))af<=AF_DONE;
            end
            AF_DONE:if(sec_done_valid)begin
                af<=AF_IDLE;
                if(!af_abort)begin
                    // An unreadable sector ends the play (SFF table 116: 14h).
                    if(sec_done_error)stop_play(R_ERROR);
                    else begin ring_wr<=ring_wr+(RB+1)'(1176);fetch_lba<=fetch_lba+20'd1;end
                end
            end
            AF_ZERO:begin
                af_idx<=af_idx+11'd1;
                if(af_idx==11'd1175)begin
                    af<=AF_IDLE;
                    if(!af_abort)begin ring_wr<=ring_wr+(RB+1)'(1176);fetch_lba<=fetch_lba+20'd1;end
                end
            end
            default:af<=AF_IDLE;
        endcase

        // Disc inserted or removed: unit attention (SFF 10.6 item 1, p.90);
        // a pending power-on attention keeps its code. A play ends.
        if(media_change)begin
            ua<=1;if(!ua)ua_asc<=ASC_CHANGED;
            stop_play(R_NONE);head_lba<=0;
        end

        // ------------------------------------------- sector of a read
        case(md)
            MD_IDLE:if(md_accept)begin md<=MD_DATA;md_raw<=media_raw;md_word<=0;end
            MD_DATA:if(sec_rd_valid)begin md_word<=md_word+11'd1;if(md_last)md<=MD_DONE;end
            default:if(sec_done_valid)md<=MD_IDLE;
        endcase

        b_vq<=0;dw_we<=0;
        case(state)
            S_POWERON:if(count>=POWER_ON_CLOCKS)begin
                signature(1'b0);err_r<=8'h01;state<=S_IDLE;
            end else count<=count+1'b1;
            S_RESET:if(!srst)begin
                if(count>=RESET_CLOCKS)begin
                    if(op==OP_DEVRESET)begin
                        // ATA5 9.11 (p.292): DEV kept, bit 7 of Error clear, Status 00h.
                        signature(1'b1);err_r<=8'h01;drdy_en<=0;dsc<=0;
                    end else begin signature(1'b0);err_r<=8'h01;end
                    state<=S_IDLE;
                end else count<=count+1'b1;
            end
            S_BUSY:if(count[7:0]>=BUSY_N-8'd1)begin
                count<=0;
                case(op)
                    OP_PACKET:begin
                        // Ready for the command packet: CoD=1, IO=0 (SFF table 15,
                        // p.57). DRQ within 50 us, no interrupt (IDENTIFY word 0).
                        sc<={sc[7:3],3'b001};limit<={ch,cl};pkt_word<=0;state<=S_PKT;
                    end
                    OP_IDENT:begin
                        // 256 words, words 64-255 zero (ATA5 8.13.8, p.110).
                        ata_pio<=1;kind<=K_IDENT;seg0_len<=7'd64;seg1_base<=A_ZERO;seg1_len<=6'd0;
                        b_w<=0;b_total<=9'd256;resp_bytes<=12'd512;state<=S_BUILD;
                    end
                    OP_SIGNATURE:begin
                        // IDENTIFY DEVICE and READ SECTOR(S): aborted, with the
                        // signature (ATA5 6.8.1, 8.12.5.2; SFF 5.18.3, p.47).
                        sc<=8'h01;sn<=8'h01;cl<=8'h14;ch<=8'heb;
                        err_r<=8'h04;chk<=1;pending<=1;state<=S_IDLE;
                    end
                    OP_DIAG:begin
                        // ATA5 9.10 (p.288-290): code 01h, signature, Status
                        // bits 6-0 cleared; Device 0 interrupts, Device 1 does
                        // not (it is no longer selected).
                        signature(1'b0);err_r<=8'h01;drdy_en<=0;dsc<=0;chk<=0;
                        if(DEVICE==0)pending<=1;
                        state<=S_IDLE;
                    end
                    OP_FEATURES:begin
                        // SFF 7.1.9 (p.82-84): set transfer mode to PIO default
                        // or PIO modes 0-2; reverting to defaults on or off.
                        if((feat==8'h03 && (sc==8'h00 || sc==8'h01 || sc==8'h08 || sc==8'h09 || sc==8'h0a)) ||
                           feat==8'h66 || feat==8'hcc)begin dsc<=1;pending<=1;state<=S_IDLE;end
                        else begin err_r<=8'h04;chk<=1;pending<=1;state<=S_IDLE;end
                    end
                    OP_POWER:begin
                        // SFF 7.1.2, 7.1.4 (p.60-61).
                        case(cmd)
                            8'he0,8'he2:standby<=1;
                            8'he1,8'he3:standby<=0;
                            default:sc<=standby ? 8'h00:8'hff;   // E5h CHECK POWER MODE
                        endcase
                        dsc<=1;pending<=1;state<=S_IDLE;
                    end
                    default:begin err_r<=8'h04;chk<=1;pending<=1;state<=S_IDLE;end   // command aborted
                endcase
            end else count<=count+1'b1;
            S_PKT:if(host_write_data)begin
                pkt[{pkt_word,1'b0}]<=wdata[7:0];pkt[{pkt_word,1'b1}]<=wdata[15:8];
                pkt_word<=pkt_word+3'd1;
                if(pkt_word==3'd5)begin step<=0;state<=S_PREP;end
            end
            S_PREP:begin
                // Range checks: the LBA against the lead-out, then the
                // length against what is left (SFF 10.8.12, p.137). Each
                // comparison takes the result of the step before (acc_q).
                step<=step+5'd1;
                case(step)
                    5'd0:begin acc<=acc_y[20:0];msf_pick<=0;end
                    5'd1:acc<=acc_y[20:0];
                    5'd2:begin
                        base_beyond<=q_lt;
                        lba_beyond<=p_lba[31:20]!=12'd0 || q_lt || q_eq;
                    end
                    5'd3:begin acc<=acc_y[20:0];end_beyond<=p_len[31:20]!=12'd0 || base_beyond || q_lt;end
                    5'd4:begin
                        // PLAY AUDIO (10): from the base, for the length.
                        play_s<=p_base;play_e<=acc_y[19:0];
                        if(opcode!=8'h47)state<=S_DECODE;
                    end
                    // PLAY AUDIO MSF: the start against the end, each one
                    // against the lead-out, and the current position.
                    5'd5:begin acc<=acc_y[20:0];msf_pick<=1;end
                    5'd8:begin
                        acc<=acc_y[20:0];play_s<=msf_ff ? head_lba:acc_y[19:0];
                        msf_same<=q_eq;msf_order_bad<=!q_lt && !q_eq;
                    end
                    5'd9:start_low<=q_lt;
                    5'd10:begin acc<=acc_y[20:0];msf_start_out<=start_low || !q_lt;end
                    5'd11:begin acc<=acc_y[20:0];play_e<=acc_y[19:0];end
                    5'd12:end_low<=q_lt;
                    5'd13:begin acc<=acc_y[20:0];msf_end_out<=end_low || (!q_lt && !q_eq);end
                    5'd14:acc<=acc_y[20:0];
                    5'd16:begin ff_same<=q_eq;ff_order_bad<=!q_lt && !q_eq;state<=S_DECODE;end
                    default:;
                endcase
            end
            S_DECODE:begin
                ata_pio<=0;chk<=0;err_r<=8'h00;standby<=0;msf<=pkt[1][1];pc_changeable<=page_control==2'd1;pc_default<=page_control==2'd2;
                step<=0;
                // Any command but REQUEST SENSE discards the sense data (SFF 10.8.20, p.179).
                if(opcode!=8'h03)begin sense_key<=4'h0;sense_asc<=8'h00;sense_valid<=0;sense_info<=0;end
                if(feat[0])check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);     // no DMA (IDENTIFY word 49)
                else if(ua && opcode!=8'h12 && opcode!=8'h03)begin
                    // Reported once: the command that gets the CHECK CONDITION
                    // clears the attention, its sense data stay for REQUEST
                    // SENSE. SFF 10.6 (p.91) names REQUEST SENSE alone as what
                    // clears it; hosts that only repeat the command exist
                    // (docs/design.md).
                    check(SK_UNIT_ATTENTION,ua_asc,1'b0,32'd0);
                    if(!media_change)ua<=0;
                end
                else case(opcode)
                    8'h00:begin   // TEST UNIT READY (SFF 10.8.26, p.199)
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else state<=S_DONE;
                    end
                    8'h03:begin   // REQUEST SENSE (SFF 10.8.20, p.179-185)
                        if(ua)begin
                            sense_key<=SK_UNIT_ATTENTION;sense_asc<=ua_asc;sense_valid<=0;sense_info<=0;ua<=0;
                        end
                        respond(K_SENSE,7'd9,A_ZERO,6'd0,12'd18,{8'd0,pkt[4]});
                    end
                    8'h12:respond(K_INQ,7'd18,A_ZERO,6'd0,12'd36,{8'd0,pkt[4]});   // INQUIRY (SFF 10.8.1)
                    8'h1b:begin   // START/STOP UNIT (SFF 10.8.25, p.197): no load or eject; ends a play (table 74)
                        if(pkt[4][1])check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                        else if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else begin stop_play(R_NONE);state<=S_DONE;end
                    end
                    8'h1e:begin   // PREVENT/ALLOW MEDIUM REMOVAL (SFF 10.8.11, table 84): no lock
                        if(pkt[4][0])check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                        else state<=S_DONE;
                    end
                    8'h25:begin   // READ CD-ROM CAPACITY (SFF 10.8.14, p.141)
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else respond(K_CAP,7'd4,A_ZERO,6'd0,12'd8,16'd8);
                    end
                    8'h28,8'ha8:begin   // READ (10), READ (12) (SFF 10.8.12-13, p.137-140)
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else if(p_len==32'd0)state<=S_DONE;
                        else if(lba_beyond || end_beyond)
                            check(SK_ILLEGAL,ASC_LBA_RANGE,1'b1,lba_beyond ? p_lba:{12'd0,media_leadout});
                        else begin
                            stop_play(R_NONE);   // SFF table 74, p.127
                            kind<=K_READ;lba<=p_lba[19:0];blocks_left<=p_len[19:0];
                            after_lock<=S_RLOOK;state<=S_LOCK;
                        end
                    end
                    8'h2b:begin   // SEEK (SFF 10.8.22, p.191): completes at once; ends a play
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else if(lba_beyond)check(SK_ILLEGAL,ASC_LBA_RANGE,1'b1,p_lba);
                        else begin stop_play(R_NONE);head_lba<=p_lba[19:0];state<=S_DONE;end
                    end
                    8'h42:begin   // READ SUB-CHANNEL (SFF 10.8.18, p.161-166)
                        sq_fmt<=pkt[3][3:0];sq_subq<=pkt[2][6];kind<=K_SUBQ;
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else if(pkt[3]==8'h00 || pkt[3]>8'h03 || (pkt[6]!=8'h00 && pkt[3]!=8'h03))
                            check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                        else begin after_lock<=S_SUBQ;state<=S_LOCK;end
                    end
                    8'h43:begin   // READ TOC (SFF 10.8.19, p.169-178)
                        toc_n<=0;
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else if(toc_format==4'd0 && (pkt[6]==8'haa || pkt[6]<={1'b0,media_last_track}))begin
                            session<=0;tt<=pkt[6]==8'h00 ? 8'd1:pkt[6];after_lock<=S_TOC;state<=S_LOCK;
                        end else if(toc_format==4'd1)begin
                            session<=1;tt<=8'd1;after_lock<=S_TOC;state<=S_LOCK;
                        end else check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                    end
                    8'h45,8'h47:begin   // PLAY AUDIO (10), PLAY AUDIO MSF (SFF 10.8.8-9, p.125-130)
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else if(opcode==8'h45)begin
                            // FFFFFFFFh: from the current position; length 0: no play.
                            if({pkt[7],pkt[8]}==16'd0)state<=S_DONE;
                            else if(!p_ff && (lba_beyond || end_beyond))
                                check(SK_ILLEGAL,ASC_LBA_RANGE,1'b1,p_lba);
                            else if(p_ff && end_beyond)
                                check(SK_ILLEGAL,ASC_LBA_RANGE,1'b1,{12'd0,head_lba});
                            else begin after_lock<=S_PCHK;state<=S_LOCK;end
                        end else begin
                            // Start FF:FF:FF: the current position; start = end: no play.
                            if(!msf_ff && msf_same)state<=S_DONE;
                            else if(msf_ff && ff_same)state<=S_DONE;
                            else if((!msf_ff && msf_order_bad) || (msf_ff && ff_order_bad))
                                check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                            else if((!msf_ff && msf_start_out) || msf_end_out)
                                check(SK_ILLEGAL,ASC_LBA_RANGE,1'b0,32'd0);
                            else begin after_lock<=S_PCHK;state<=S_LOCK;end
                        end
                    end
                    8'h4b:begin   // PAUSE/RESUME (SFF 10.8.7, p.123; MMC2 6.1.7, p.69)
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else if(pstate==P_IDLE)check(SK_ILLEGAL,ASC_SEQUENCE,1'b0,32'd0);
                        else begin pstate<=pkt[8][0] ? P_PLAY:P_PAUSE;state<=S_DONE;end
                    end
                    8'h4e:begin   // STOP PLAY/SCAN (SFF 10.8.24, p.195)
                        if(!media_present)check(SK_NOT_READY,ASC_NOT_PRESENT,1'b0,32'd0);
                        else begin stop_play(R_NONE);state<=S_DONE;end
                    end
                    8'h55:begin   // MODE SELECT (10) (SFF 10.8.4, p.103-104): page 0Eh only
                        plen<=pkt[8];ms_i<=0;
                        if(pkt[1][0] || pkt[7]!=8'h00 || pkt[8]>8'd64 || {8'd0,pkt[8]}>lim_eff)
                            check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                        else if(pkt[8]==8'h00)state<=S_DONE;
                        else if(pkt[8]<8'd8)check(SK_ILLEGAL,ASC_LIST_LENGTH,1'b0,32'd0);
                        else begin
                            // Data from the host: IO=0, CoD=0, the byte count in CL/CH.
                            wr_word<=0;words_left<=11'(pkt[8][7:1])+11'(pkt[8][0]);
                            cl<=pkt[8];ch<=8'd0;sc<={sc[7:3],3'b000};pending<=1;state<=S_DOUT;
                        end
                    end
                    8'h5a:begin   // MODE SENSE (10) (SFF 10.8.5, p.105-107)
                        if(page_control==2'd3)check(SK_ILLEGAL,ASC_SAVING,1'b0,32'd0);
                        else case(page)
                            6'h01:begin mode_len<=8'd14;respond(K_MODE,7'd4,A_MODE+8'd4,6'd4,12'd16,p_alloc16);end
                            6'h0d:begin mode_len<=8'd14;respond(K_MODE,7'd4,A_MODE+8'd8,6'd4,12'd16,p_alloc16);end
                            6'h0e:begin mode_len<=8'd22;respond(K_MODE,7'd4,A_MODE+8'd12,6'd8,12'd24,p_alloc16);end
                            6'h2a:begin mode_len<=8'd26;respond(K_MODE,7'd4,A_MODE+8'd20,6'd10,12'd28,p_alloc16);end
                            6'h3f:begin mode_len<=8'd58;respond(K_MODE,7'd4,A_MODE+8'd4,6'd26,12'd60,p_alloc16);end
                            default:check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                        endcase
                    end
                    default:check(SK_ILLEGAL,ASC_OPCODE,1'b0,32'd0);
                endcase
            end
            S_LOCK:if(!lk_busy)begin mlock<=1;step<=0;state<=after_lock;end
            S_RLOOK:begin
                // The block's track: a data block past its index 1.
                if(step==5'd0)begin
                    lk_busy<=1;lk_ph<=0;lk_final<=0;lk_t<=7'd1;lk_addr<=7'd2;lk_lba<=lba;step<=5'd1;
                end else if(lk_done)begin
                    if(e_audio)check(SK_ILLEGAL,ASC_MODE,1'b1,{12'd0,lba});             // SFF 8.7, p.79
                    else if(lk_rel[20])check(SK_ILLEGAL,ASC_END_OF_AREA,1'b1,{12'd0,lba});
                    else begin file_lba<=lk_file;head_lba<=lba;state<=S_MREQ;end
                end
            end
            S_TOC:begin
                // Descriptors from track tt to the last, then the lead-out
                // (AAh); MSF addresses count the 150-frame offset.
                case(step)
                    5'd0:begin main_toc_addr<=tt==8'haa ? media_last_track:tt[6:0];step<=5'd1;end
                    5'd1:step<=5'd2;
                    5'd2:begin acc<=acc_y[20:0];step<=5'd3;end   // the address, LBA
                    5'd3:begin
                        if(msf)begin acc<={1'b0,acc_y[19:0]};convert();end
                        step<=5'd4;
                    end
                    // The descriptor's words (SFF table 126-127, p.170-171);
                    // toc_data is still the track's entry.
                    5'd4,5'd5,5'd6,5'd7:if(!cv_busy)begin
                        dw_we<=1;dw_addr<=10'd2+{1'b0,toc_n,2'b00}+10'(step[1:0]);
                        case(step[1:0])
                            2'd0:dw_data<={4'h1,1'b0,!e_audio,2'b00,8'h00};
                            2'd1:dw_data<={8'd0,tt};
                            2'd2:dw_data<=pos_hi;
                            default:dw_data<=pos_lo;
                        endcase
                        step<=step+5'd1;
                        if(step==5'd7)begin
                            toc_n<=toc_n+7'd1;
                            if(session || tt==8'haa)step<=5'd8;
                            else begin step<=5'd0;tt<=tt[6:0]==media_last_track ? 8'haa:tt+8'd1;end
                        end
                    end
                    5'd8:begin dw_we<=1;dw_addr<=10'd0;dw_data<={toc_bytes_len[7:0],6'd0,toc_bytes_len[9:8]};step<=5'd9;end
                    5'd9:begin
                        dw_we<=1;dw_addr<=10'd1;
                        dw_data<=session ? 16'h0101:{1'b0,media_last_track,8'h01};
                        kind<=K_TOC;send(12'(toc_bytes_len)+12'd2,p_alloc16);
                    end
                    default:step<=5'd0;
                endcase
            end
            S_SUBQ:begin
                // Position of the sector played last, or of the last block
                // read (SFF 10.8.18.1, p.163).
                // Each word of the data (SFF tables 113-121, p.161-166) is
                // written when it is known.
                case(step)
                    5'd0:begin
                        sq_i<=4'd2;
                        if(sq_subq && sq_fmt==4'd1)begin
                            lk_busy<=1;lk_ph<=0;lk_final<=0;lk_t<=7'd1;lk_addr<=7'd2;lk_lba<=cur_lba;step<=5'd1;
                        end else step<=5'd9;
                    end
                    5'd1:if(lk_done)begin
                        // Control and ADR, track and index; the absolute address.
                        dw_we<=1;dw_addr<=10'd2;dw_data<={4'h1,1'b0,!e_audio,2'b00,8'h01};
                        sq_track<=lk_t;sq_index<=!lk_rel[20];
                        sq_rel<=lk_rel;
                        acc<=acc_y[20:0];step<=5'd2;
                    end
                    5'd2:begin
                        dw_we<=1;dw_addr<=10'd3;dw_data<={7'd0,sq_index,1'b0,sq_track};
                        if(msf)begin acc<={1'b0,acc_y[19:0]};convert();end
                        step<=5'd3;
                    end
                    5'd3:if(!cv_busy)begin dw_we<=1;dw_addr<=10'd4;dw_data<=pos_hi;step<=5'd4;end
                    5'd4:begin
                        // The relative address: its magnitude in MSF.
                        dw_we<=1;dw_addr<=10'd5;dw_data<=pos_lo;
                        if(msf)begin acc<={1'b0,acc_y[19:0]};convert();end
                        else acc<=acc_y[20:0];
                        step<=5'd5;
                    end
                    5'd5:if(!cv_busy)begin dw_we<=1;dw_addr<=10'd6;dw_data<=pos_hi;step<=5'd6;end
                    5'd6:begin dw_we<=1;dw_addr<=10'd7;dw_data<=pos_lo;step<=5'd7;end
                    // Header: audio status and data length.
                    5'd7:begin dw_we<=1;dw_addr<=10'd0;dw_data<={audio_status,8'd0};step<=5'd8;end
                    5'd8:begin
                        dw_we<=1;dw_addr<=10'd1;dw_data<={sq_len,8'd0};
                        send({7'd0,sq_words,1'b0},p_alloc16);
                    end
                    // Formats 02h and 03h: format code, then zeros.
                    5'd9:if(sq_i==sq_words)step<=5'd7;
                    else begin
                        dw_we<=1;dw_addr<={6'd0,sq_i};sq_i<=sq_i+4'd1;
                        dw_data<=sq_i!=4'd2 ? 16'd0:sq_fmt==4'd2 ? 16'h0002:16'h3003;
                    end
                    default:step<=5'd0;
                endcase
            end
            S_PCHK:begin
                // The start must be in an audio track, and the range may
                // not reach a data track (SFF 10.8.8, p.125). With SOTC the
                // play ends where the next track begins (SFF p.111).
                case(step)
                    5'd0:begin lk_busy<=1;lk_ph<=0;lk_final<=0;lk_t<=7'd1;lk_addr<=7'd2;lk_lba<=play_s;step<=5'd1;end
                    5'd1:if(lk_done)begin
                        // Audio needs 2352-byte sectors: blocks of 2048 bytes hold none.
                        if(!e_audio || !media_raw)check(SK_ILLEGAL,ASC_MODE,1'b1,{12'd0,play_s});
                        else begin
                            if(sotc && lk_next<play_e)play_e<=lk_next;
                            pu<=lk_t+7'd1;step<=5'd2;
                        end
                    end
                    5'd2:if(pu>media_last_track)step<=5'd5;
                    else begin main_toc_addr<=pu;step<=5'd3;end
                    5'd3:step<=5'd4;
                    5'd4:if(e_first>=play_e)step<=5'd5;
                    else if(!e_audio)check(SK_ILLEGAL,ASC_END_OF_AREA,1'b0,32'd0);
                    else begin pu<=pu+7'd1;step<=5'd2;end
                    5'd5:begin
                        stop_play(R_NONE);
                        pstate<=P_PLAY;play_lba<=play_s;fetch_lba<=play_s;end_lba<=play_e;frame<=0;head_lba<=play_s;
                        mlock<=0;state<=S_DONE;
                    end
                    default:step<=5'd0;
                endcase
            end
            S_DOUT:if(host_write_out)begin
                wr_word<=wr_word+11'd1;words_left<=words_left-11'd1;
                if(words_left==11'd1)begin step<=0;state<=S_MSEL;end
            end
            S_MSEL:begin
                // Parameter list (SFF 10.8.4, p.103-104; 10.8.6, table 60):
                // header with no block descriptor, then page 0Eh.
                case(step)
                    5'd0:begin rd_ptr<={6'd0,ms_addr};step<=5'd1;end
                    5'd1:step<=5'd2;
                    5'd2:begin
                        step<=5'd0;ms_i<=ms_i+4'd1;
                        case(ms_i)
                            4'd0:if(ram_q!=16'd0)check(SK_ILLEGAL,ASC_PARAMETER,1'b0,32'd0);
                                 else if(plen==8'd8)state<=S_DONE;
                                 else if(plen<8'd24)check(SK_ILLEGAL,ASC_LIST_LENGTH,1'b0,32'd0);
                            4'd1:if(ram_q[5:0]!=6'h0e || ram_q[15:8]!=8'h0e)check(SK_ILLEGAL,ASC_PARAMETER,1'b0,32'd0);
                            4'd2:ms_sotc<=ram_q[1];
                            4'd3:begin ms_sel0<=ram_q[3:0];ms_vol0<=ram_q[15:8];
                                 if(ram_q[7:2]!=6'd0)check(SK_ILLEGAL,ASC_PARAMETER,1'b0,32'd0);end
                            4'd4:begin ms_sel1<=ram_q[3:0];ms_vol1<=ram_q[15:8];
                                 if(ram_q[7:2]!=6'd0)check(SK_ILLEGAL,ASC_PARAMETER,1'b0,32'd0);end
                            4'd5:if(ram_q!=16'd0)check(SK_ILLEGAL,ASC_PARAMETER,1'b0,32'd0);
                            default:if(ram_q!=16'd0)check(SK_ILLEGAL,ASC_PARAMETER,1'b0,32'd0);
                                 else begin
                                     sotc<=ms_sotc;sel0<=ms_sel0;vol0<=ms_vol0;sel1<=ms_sel1;vol1<=ms_vol1;
                                     state<=S_DONE;
                                 end
                        endcase
                    end
                    default:step<=5'd0;
                endcase
            end
            S_BUILD:begin
                if(b_w!=b_total)begin b_w<=b_w+9'd1;b_wq<=b_w;b_aq<=rom_raddr;b_vq<=1;end
                else if(!b_vq)begin xfer_left<=resp_bytes;rd_ptr<=0;state<=S_CHUNK;end
            end
            S_CHUNK:begin
                // Bytes for this DRQ: all that is left when the limit covers
                // it, else the limit rounded down to even (SFF 5.4, p.22;
                // ATA5 8.21.5.2 rules 1-4, p.137). An IDENTIFY PACKET DEVICE
                // transfer is 256 words.
                if(ata_pio)begin
                    chunk<=xfer_left;words_left<=11'(xfer_left[11:1]);pending<=1;state<=S_DRQ;
                end else if(limit_covers)begin
                    chunk<=xfer_left;words_left<=11'(xfer_left[11:1])+11'(xfer_left[0]);
                    cl<=xfer_left[7:0];ch<={4'd0,xfer_left[11:8]};
                    sc<={sc[7:3],3'b010};pending<=1;state<=S_DRQ;      // IO=1, CoD=0: data to the host
                end else if(lim_even==12'd0)begin
                    // A limit of 0 (IDENTIFY word 126 is 0000h, ATA5 8.13.46)
                    // or 1 with more data to send: command aborted.
                    check(SK_ILLEGAL,ASC_FIELD,1'b0,32'd0);
                end else begin
                    chunk<=lim_even;words_left<=11'(lim_even[11:1]);
                    cl<=lim_even[7:0];ch<={4'd0,lim_even[11:8]};
                    sc<={sc[7:3],3'b010};pending<=1;state<=S_DRQ;
                end
            end
            S_DRQ:if(host_read_data)begin
                rd_ptr<=rd_ptr+10'd1;words_left<=words_left-11'd1;
                if(words_left==11'd1)begin
                    xfer_left<=xfer_left-chunk;
                    if(xfer_left!=chunk)state<=S_CHUNK;
                    else if(ata_pio)state<=S_IDLE;            // ATA PIO data-in: no completion interrupt
                    else if(kind==K_READ && blocks_left!=20'd1)begin
                        blocks_left<=blocks_left-20'd1;lba<=lba+20'd1;step<=0;state<=S_RLOOK;
                    end else state<=S_DONE;
                end
            end
            S_MREQ:if(md_accept)state<=S_MDATA;
            S_MDATA:if(md_last)state<=S_MDONE;
            S_MDONE:if(sec_done_valid)begin
                if(sec_done_error)check(SK_MEDIUM,ASC_UNRECOVERED,1'b1,{12'd0,lba});
                else begin xfer_left<=12'd2048;rd_ptr<=0;state<=S_CHUNK;end
            end
            S_DONE:begin
                // Completion: IO=1, CoD=1, DRDY, INTRQ (SFF 5.8 step 10, p.25).
                sc<={sc[7:3],3'b011};dsc<=1;pending<=1;state<=S_IDLE;mlock<=0;
                // Sense data that the host did not get stay.
                if(kind==K_SENSE && !chk)begin sense_key<=4'h0;sense_asc<=8'h00;sense_valid<=0;sense_info<=0;end
                // Statuses 13h and 14h are reported once (SFF 10.8.18.1, p.162).
                if(kind==K_SUBQ && !chk && pstate==P_IDLE)presult<=R_NONE;
            end
            default:;   // S_IDLE
        endcase

        // A command (SFF 5.6, p.23: a new ATA command ends the one in progress).
        if(cmd_write)begin
            cmd<=wdata[7:0];count<=0;pending<=0;chk<=0;kind<=K_NONE;mlock<=0;cv_busy<=0;
            // ATA commands other than PACKET and IDENTIFY PACKET DEVICE end a play (SFF p.127).
            if(wdata[7:0]!=8'ha0 && wdata[7:0]!=8'ha1)stop_play(R_NONE);
            case(wdata[7:0])
                8'h08:begin op<=OP_DEVRESET;state<=S_RESET;end    // DEVICE RESET (ATA5 8.7, 9.11)
                8'h90:begin op<=OP_DIAG;state<=S_BUSY;end                     // EXECUTE DEVICE DIAGNOSTIC
                8'ha0:begin op<=OP_PACKET;drdy_en<=1;state<=S_BUSY;end        // PACKET (ATA5 8.21)
                8'ha1:begin op<=OP_IDENT;drdy_en<=1;err_r<=8'h00;state<=S_BUSY;end   // IDENTIFY PACKET DEVICE
                8'hec,8'h20,8'h21:begin op<=OP_SIGNATURE;state<=S_BUSY;end
                // ATA commands other than the three ATAPI ones are aborted
                // until DRDY is set (SFF 5.18.2.3, p.47).
                8'hef:begin op<=drdy_en ? OP_FEATURES:OP_ABORT;err_r<=8'h00;state<=S_BUSY;end
                8'he0,8'he1,8'he2,8'he3,8'he5:begin op<=drdy_en ? OP_POWER:OP_ABORT;err_r<=8'h00;state<=S_BUSY;end
                default:begin op<=OP_ABORT;state<=S_BUSY;end                  // NOP and the rest (SFF 7.1.5)
            endcase
        end
        // SRST: the drive holds BSY and then shows the signature; commands in
        // progress end, DSC is kept, DRDY returns with the next command (SFF
        // 6.3, p.50-51; 5.18.2.3, p.47).
        if(srst && state!=S_POWERON)begin
            state<=S_RESET;op<=OP_ABORT;count<=0;pending<=0;chk<=0;drdy_en<=0;mlock<=0;cv_busy<=0;stop_play(R_NONE);
        end
        if(host_reset)begin
            // Hard reset: default modes and a unit attention (SFF 6.1.1, 10.6).
            state<=S_RESET;op<=OP_ABORT;count<=0;srst<=0;nien<=0;pending<=0;chk<=0;drdy_en<=0;dsc<=0;
            standby<=0;ua<=1;ua_asc<=ASC_POWER_ON;mlock<=0;cv_busy<=0;stop_play(R_NONE);
            sotc<=0;sel0<=4'd1;sel1<=4'd2;vol0<=8'hff;vol1<=8'hff;
        end
        if(reset)begin
            state<=S_POWERON;count<=0;srst<=0;nien<=0;pending<=0;chk<=0;drdy_en<=0;dsc<=0;standby<=0;
            ua<=1;ua_asc<=ASC_POWER_ON;op<=OP_ABORT;cmd<=0;kind<=K_NONE;ata_pio<=0;
            err_r<=8'h00;feat<=0;sc<=0;sn<=0;cl<=0;ch<=0;dh<=0;limit<=0;pkt_word<=0;
            xfer_left<=0;chunk<=0;words_left<=0;rd_ptr<=0;wr_word<=0;lba<=0;blocks_left<=0;file_lba<=0;
            sense_key<=0;sense_asc<=0;sense_info<=0;sense_valid<=0;
            b_w<=0;b_total<=0;b_wq<=0;b_vq<=0;b_aq<=0;seg0_len<=0;seg1_len<=0;seg1_base<=0;resp_bytes<=0;
            msf<=0;mode_len<=0;pc_changeable<=0;pc_default<=0;dw_we<=0;step<=0;mlock<=0;after_lock<=S_IDLE;
            pend<=0;pend_ram<=0;pend_data<=0;pend_float<=0;pend_d7<=0;
            rsp_valid<=0;rdata<=0;rsp_float<=0;rsp_d7_float<=0;
            lk_busy<=0;lk_done<=0;cv_busy<=0;main_toc_addr<=0;
            sotc<=0;sel0<=4'd1;sel1<=4'd2;vol0<=8'hff;vol1<=8'hff;
            pstate<=P_IDLE;presult<=R_NONE;ring_wr<=0;ring_rd<=0;af<=AF_IDLE;af_abort<=0;
            md<=MD_IDLE;md_raw<=0;md_word<=0;
            play_lba<=0;fetch_lba<=0;end_lba<=0;head_lba<=0;frame<=0;
            o_phase<=0;o_st<=0;audio_valid<=0;audio_left<=0;audio_right<=0;
        end
    end

    assign sec_req_valid=((state==S_MREQ && af==AF_IDLE) || af==AF_REQ) && md==MD_IDLE;
    assign sec_req_lba=af==AF_REQ ? af_file:file_lba;
    assign sec_rd_ready=md==MD_DATA || af==AF_DATA;
    assign sec_done_ready=md==MD_DONE || af==AF_DONE;
endmodule
