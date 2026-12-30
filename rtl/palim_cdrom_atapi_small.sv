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
// error.
//
// Audio output: audio_valid is a one-clock pulse at 44.1 kHz (the mean
// rate is exact, from CLOCK_HZ); audio_left and audio_right are output
// ports 0 and 1, two's complement, held between pulses, zero while no
// audio is played.
//
// Timing parameters are model choices: POWER_ON_US and RESET_US are the BSY
// times after power-on and after a reset; a command takes at least
// BUSY_CLOCKS, plus the image latency. No seek, spin-up or rotation time is
// modelled.
//
// Structure: the registers, the DRQ transfers, the sector transfers and the
// audio output are logic. Commands, sense data, track searches and the
// sequence of a play are the program of a small controller
// (palim_cdrom_atapi_small.asm), with its memories in
// palim_cdrom_atapi_small_mem.sv. The sector buffer, the command packet, the
// task file and the response data are words of the controller's data memory.
module palim_cdrom_atapi_small #(
    parameter integer CLOCK_HZ=48000000,
    parameter integer DEVICE=1,
    parameter integer SHADOW_DEVICE1=0,
    parameter integer POWER_ON_US=1000,
    parameter integer RESET_US=100,
    parameter integer BUSY_CLOCKS=16,
    parameter integer AUDIO_RING_BITS=11,   // audio ring of 2^n words, 11 or more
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
    // ----------------------------------------------------- controller
    // 20-bit accumulator machine, three clocks per instruction: phase 0
    // decodes the instruction, addresses the data memory and sets the next
    // program address; phase 1 waits for the memories; phase 2 executes.
    // Instruction word (tools/atapi_asm.py):
    //   [19]=1: branch to [10:0] (or to the accumulator, [13]) when
    //           condition [18:15], inverted by [14], holds;
    //   [19]=0: [18] store, [17] output to port [10:8], else accumulator <=
    //           result [14:13] (function [16:15], byte swap, shift by 4) with
    //           the operand from the data memory or from input port [2:0]
    //           ([12]); [11]: the address is ptr, which then counts up.
    reg [2:0] ph;                      // one-hot phase
    reg live;                          // ir holds an instruction of the program
    reg [10:0] pc;
    wire [19:0] ir;
    reg [19:0] acc;reg carry;
    wire [19:0] mem_q;
    reg [10:0] ptr;                    // word of a DRQ or sector transfer, or of an indexed access

    // Restart: a reset, SRST while it is set, or DEVICE RESET.
    wire device_reset;reg srst,nien;
    wire restart=reset || host_reset || srst || device_reset;

    wire exec=ph[2] && live && !restart;
    wire is_store=!ir[19] && ir[18];
    wire is_out=!ir[19] && !ir[18] && ir[17];
    wire is_alu=!ir[19] && !ir[18] && !ir[17];
    wire do_store=exec && is_store;
    wire do_out=exec && is_out;
    wire do_index=exec && !ir[19] && ir[11];
    wire [7:0] ob=ir[7:0];
    wire out_ptr   =do_out && ir[10:8]==3'd0;    // ptr <= accumulator
    wire out_phase =do_out && ir[10:8]==3'd1;    // end of BSY: status bits, DRQ, INTRQ
    wire out_sector=do_out && ir[10:8]==3'd2;    // sector transfer
    wire out_audio =do_out && ir[10:8]==3'd3;    // play, pause, stop
    wire out_port0 =do_out && ir[10:8]==3'd4;    // volume of output port 0
    wire out_port1 =do_out && ir[10:8]==3'd5;    // volume of output port 1
    wire out_clear =do_out && ir[10:8]==3'd6;    // event flags
    wire out_dev0  =do_out && ir[10:8]==3'd7;    // DEV=0

    // Events and states the program reads.
    reg f_power,f_hard,f_device;       // which reset
    reg f_command,f_change,f_end;      // command written, disc change, sector heard
    reg bsy,drq,drq_in,drq_idle,drdy,dsc,chk,pending;
    localparam [1:0] E_IDLE=0,E_REQ=1,E_DATA=2,E_DONE=3;
    reg [1:0] es;                      // sector transfer
    reg sec_error;
    reg play_want;

    reg cond;
    always @*case(ir[18:15])
        4'd0:cond=1'b1;
        4'd1:cond=acc==20'd0;
        4'd2:cond=carry;               // no borrow after a subtraction
        4'd3:cond=bsy;                 // the program's turn: BSY, no transfer
        4'd4:cond=f_command;
        4'd5:cond=es!=E_IDLE;
        4'd6:cond=sec_error;
        4'd7:cond=f_end;
        4'd8:cond=play_want;
        4'd9:cond=f_change;
        4'd10:cond=media_present;
        4'd11:cond=media_raw;
        default:cond=toc_data[80];
    endcase

    assign toc_addr=acc[6:0];          // the table entry is read with the track in the accumulator
    reg [19:0] port_in;
    always @*case(ir[2:0])
        3'd0:port_in=toc_data[79:60];
        3'd1:port_in=toc_data[59:40];
        3'd2:port_in=toc_data[39:20];
        3'd3:port_in=toc_data[19:0];
        3'd4:port_in=media_leadout;
        default:port_in={f_power,f_hard,f_device,10'd0,media_last_track};
    endcase
    wire [19:0] operand=ir[12] ? port_in:mem_q;
    wire [1:0] fn=ir[16:15];           // LD, ADD, SUB, AND
    wire [19:0] add_a=fn==2'd0 ? 20'd0:fn==2'd3 ? acc&operand:acc;
    wire [19:0] add_b=fn==2'd2 ? ~operand:fn==2'd3 ? 20'd0:operand;
    wire [20:0] sum={1'b0,add_a}+{1'b0,add_b}+21'(fn==2'd2);
    always @(posedge clk)begin
        if(exec && is_alu)begin
            acc<=ir[13] ? {acc[11:8],acc[7:0],acc[15:8]}:ir[14] ? {4'd0,acc[19:4]}:sum[19:0];
            carry<=sum[20];
        end
        if(restart)begin
            pc<=0;ph<=3'b001;live<=0;
        end else begin
            ph<={ph[1:0],ph[2]};
            if(ph[2])live<=1;
            if(ph[0] && live)pc<=ir[19] && cond!=ir[14] ? (ir[13] ? acc[10:0]:ir[10:0]):pc+11'd1;
        end
    end
    palim_cdrom_atapi_small_rom program_rom(.clk(clk),.enable(ph[2]),.address(pc),.q(ir));

    // ------------------------------------------------------- bus decode
    localparam DEV_BIT=DEVICE!=0;
    localparam [7:0] TASK_FILE=8'd60;  // data memory words 480-487
    reg dev;                           // DEV, bit 4 of Device/Head
    wire sel=dev==DEV_BIT;
    wire shadow=SHADOW_DEVICE1!=0 && DEVICE==0 && !sel;
    // SFF table 11 (p.55): BSY DRDY DF DSC DRQ CORR 0 CHECK.
    wire [7:0] status={bsy,drdy && !bsy,1'b0,dsc && !bsy,drq,2'b00,chk && !bsy};
    reg pend,pend_word,pend_byte;
    assign ready=!rsp_valid && !pend;
    wire accept=valid && ready;
    wire cmd_sel=cs0 && !cs1;
    wire ctl_reg=cs1 && !cs0 && address==3'd6;
    wire at_data=address==3'd0;
    wire at_cmd=address==3'd7;
    wire host_rd=accept && !write && cmd_sel;
    wire host_wr=accept && write && cmd_sel;
    wire read_data=host_rd && at_data && sel && drq && drq_in;
    wire write_data=host_wr && at_data && sel && drq && !drq_in;
    // Registers are written by the host in both devices (SFF 5.0, p.21); a
    // device takes them while it is not busy (ATA5 7.15.6.1).
    wire task_write=host_wr && !at_data && !at_cmd && !bsy;
    // Only the selected device executes a command, except EXECUTE DEVICE
    // DIAGNOSTIC (ATA5 8.9.8, p.86); DEVICE RESET is taken while busy (8.7.7).
    wire cmd_write=host_wr && at_cmd &&
        ((sel && (!bsy || wdata[7:0]==8'h08)) || (!bsy && wdata[7:0]==8'h90));
    assign device_reset=cmd_write && wdata[7:0]==8'h08;
    assign iocs16=cmd_sel && at_data && sel && drq;
    assign intrq_enable=sel && !nien;
    assign intrq=intrq_enable && pending;
    assign active=bsy;

    // What a read returns. While BSY the registers read as status. SFF table
    // 9 (p.53): status 00h for an absent Device 1, the other registers are
    // Device 0's. Not selected, or 3F7h, is not driven (table 10 note 1, p.54).
    wire read_status=sel && (ctl_reg || (cmd_sel && !at_data && (bsy || at_cmd)));
    wire read_reg=cmd_sel && !at_data && !at_cmd && (shadow || (sel && !bsy));
    wire driven=read_data || ((sel || shadow) && (ctl_reg || (cmd_sel && !at_data)));

    // The last word of a DRQ block: marked in the memory for a read, at the
    // end of a 32-word block for a write.
    wire [19:0] host_q;
    wire drq_end=(pend_word && host_q[16]) || (write_data && ptr[4:0]==5'd31);

    always @(posedge clk)begin
        if(rsp_valid && rsp_ready)rsp_valid<=0;
        pend<=accept;pend_word<=read_data;pend_byte<=accept && !write && read_reg;
        if(pend)rsp_valid<=1;
        if(accept)begin
            rdata<={8'd0,!write && read_status ? status:8'd0};
            rsp_float<=!write && !driven;rsp_d7_float<=!write && !driven;
        end else if(pend_word || pend_byte)rdata<={pend_word ? host_q[15:8]:8'd0,host_q[7:0]};
        if(reset)begin pend<=0;rsp_valid<=0;pend_word<=0;pend_byte<=0;end
    end

    always @(posedge clk)begin
        if(host_rd && at_cmd && sel)pending<=0;   // SFF 5.8 step 8 (p.25): reading Status negates INTRQ
        if(task_write && address==3'd6)dev<=wdata[4];
        if(out_dev0)dev<=0;
        if(accept && write && ctl_reg)begin srst<=wdata[2];nien<=wdata[1];end
        if(out_phase)begin
            {drdy,dsc,chk}<={acc[6],acc[4],acc[0]};
            bsy<=0;drq<=ob[0];drq_in<=ob[1];drq_idle<=ob[3];
            if(ob[2])pending<=1;
        end
        if(drq_end)begin drq<=0;bsy<=!drq_idle;end
        if(out_clear)begin
            if(ob[0])f_command<=0;
            if(ob[2])f_change<=0;
            if(ob[3])begin f_power<=0;f_hard<=0;f_device<=0;end
        end
        // A new command ends the one in progress (SFF 5.6, p.23).
        if(cmd_write)begin bsy<=1;drq<=0;pending<=0;f_command<=1;end
        if(media_change)f_change<=1;
        if(restart)begin bsy<=1;drq<=0;pending<=0;f_command<=0;end
        if(device_reset)f_device<=1;
        if(srst)f_device<=0;
        if(host_reset || reset)begin srst<=0;nien<=0;f_hard<=1;f_device<=0;end
        if(reset)begin f_power<=1;f_change<=0;dev<=0;end
    end

    // ------------------------------------------------- sector transfer
    // One sector at a time, into the buffer or the ring; with neither, the
    // words are taken and dropped. A reset withdraws the request of a read
    // that has not been taken; every other request is carried to its done
    // beat, whatever ends the command or the play it was for. The size of the
    // sector is the image's when the request is taken.
    reg to_buffer,to_ring,silent,sec_raw;
    reg [19:0] req_lba;
    reg [10:0] idx;
    wire audio_stop=restart || (out_audio && ob[1]);
    assign sec_req_valid=es==E_REQ;
    assign sec_req_lba=req_lba;
    wire sec_taken=es==E_REQ && sec_req_ready;
    assign sec_rd_ready=es==E_DATA && !silent && !accept;
    assign sec_done_ready=es==E_DONE;
    wire word_in=es==E_DATA && (silent || (sec_rd_valid && !accept));
    wire word_last=idx==11'd1175 || (!sec_raw && idx==11'd1023);
    wire sector_ok=es==E_DONE && (silent || (sec_done_valid && !sec_done_error));
    wire ring_full=sector_ok && to_ring && !audio_stop;
    always @(posedge clk)begin
        case(es)
            E_IDLE:;
            E_REQ:if(sec_req_ready)begin es<=E_DATA;sec_raw<=media_raw;end else if(restart && to_buffer)es<=E_IDLE;
            E_DATA:if(word_in)begin idx<=idx+11'd1;if(word_last)es<=E_DONE;end
            default:if(silent || sec_done_valid)begin es<=E_IDLE;sec_error<=!sector_ok;end
        endcase
        if(out_sector)begin
            es<=ob[2] ? E_DATA:E_REQ;idx<=0;{silent,to_ring,to_buffer}<=ob[2:0];req_lba<=acc;sec_raw<=1;
        end
        if(audio_stop)to_ring<=0;
        if(restart)to_buffer<=0;
        if(reset)begin es<=E_IDLE;silent<=0;end
    end

    // ----------------------------------------------------- data memory
    // The user data of a sector starts at word 880 in either format.
    localparam [10:0] SECTOR=11'd880,SECTOR_RAW=11'd872;
    wire word_buffer=word_in && to_buffer;
    wire at_ptr=!accept || at_data;    // sector and data register words, else the task file
    always @(posedge clk)
        if(out_ptr)ptr<=acc[10:0];
        else if(sec_taken && to_buffer)ptr<=media_raw ? SECTOR_RAW:SECTOR;
        else if(do_index || word_buffer || read_data || write_data)ptr<=ptr+11'd1;
    palim_cdrom_atapi_small_ram #(
        .CLOCK_HZ(CLOCK_HZ),.DEVICE(DEVICE),.POWER_ON_US(POWER_ON_US),.RESET_US(RESET_US),
        .BUSY_CLOCKS(BUSY_CLOCKS),.MODEL(MODEL),.FIRMWARE(FIRMWARE),.VENDOR(VENDOR),
        .PRODUCT(PRODUCT),.REVISION(REVISION)
    ) data_ram(
        .clk(clk),.a_we(do_store),.a_address(ir[11] ? ptr:ir[10:0]),.a_data(acc),.a_q(mem_q),
        .b_we(word_buffer || write_data || task_write || cmd_write),
        // Features, written at the address of Error, has a word of its own.
        .b_address(at_ptr ? ptr:{TASK_FILE,address[2:1],address[0] && !(write && address==3'd1)}),
        .b_data({4'd0,accept ? wdata:sec_rd_data}),.b_q(host_q)
    );

    // ----------------------------------------------------------- audio
    // The ring holds stereo frames, left then right. Bits 16-18 of a word:
    // silence; the last frame of its sector; far enough into its sector for
    // one more to fit after it. A sector fits while fewer than RING_FULL are
    // in the ring, or with RING_FULL when RING_NEED words of the first of
    // them have been played.
    localparam integer RB=AUDIO_RING_BITS;
    localparam integer RING_WORDS=1<<RB;
    localparam integer RING_FULL=RING_WORDS/1176;
    localparam integer RING_NEED=(RING_FULL+1)*1176-RING_WORDS;
    localparam integer SW=$clog2(RING_FULL+2);
    localparam integer AUDIO_HZ=44100;
    function automatic integer gcd(input integer a,input integer b);
        integer x,y,t;
        begin
            x=a;y=b;
            while(y!=0)begin t=x%y;x=y;y=t;end
            gcd=x;
        end
    endfunction
    localparam integer RATE_GCD=gcd(CLOCK_HZ,AUDIO_HZ);
    localparam integer RATE_CLOCK=CLOCK_HZ/RATE_GCD;
    localparam integer RATE_AUDIO=AUDIO_HZ/RATE_GCD;
    localparam integer PW=$clog2(RATE_CLOCK)+1;
    reg [PW-1:0] o_phase;              // two's complement; a frame is due when it is not negative
    wire o_tick=!o_phase[PW-1];
    (* ramstyle="M10K, no_rw_check" *) reg [18:0] ring[0:RING_WORDS-1];
    reg [18:0] ring_word,ring_q;
    reg [RB-1:0] ring_wr;reg [RB-2:0] ring_rd;reg [SW-1:0] ring_sectors;
    reg playing,o_have,past_mark;
    reg [5:0] o_st;                    // one-hot steps of a frame
    reg signed [15:0] o_l;
    reg [1:0] sel0,sel1;reg [9:0] gain0,gain1;
    reg signed [16:0] mix0,mix1;
    wire frame_done=o_st[5] && o_have && playing;
    wire sector_heard=frame_done && ring_q[17];
    always @(posedge clk)begin
        if(word_in && to_ring)
            ring[ring_wr]<={idx[10:1]>=10'(RING_NEED/2-1),word_last,silent,sec_rd_data};
        ring_word<=ring[{ring_rd,|o_st[5:1]}];ring_q<=ring_word;
    end
    // Output port: the selected channels (SFF table 61, p.112), or half
    // their sum for both, at the port's volume.
    function automatic signed [16:0] mix(input [1:0] s,input signed [15:0] l,input signed [15:0] r);
        reg signed [16:0] t;
        begin
            t=(s[0] ? 17'(l):17'sd0)+(s[1] ? 17'(r):17'sd0);
            mix={t[16:1],t[0] && !(&s)};
        end
    endfunction
    wire signed [27:0] level0=mix0*$signed({1'b0,gain0});
    wire signed [27:0] level1=mix1*$signed({1'b0,gain1});
    initial begin audio_left=0;audio_right=0;end
    wire sound=o_have && !ring_q[16];
    always @(posedge clk)begin
        o_phase<=o_phase+(o_tick ? PW'(RATE_AUDIO-RATE_CLOCK):PW'(RATE_AUDIO));
        o_st<={o_st[4:0],o_tick};
        if(o_st[0])o_have<=playing && ring_sectors!=0;
        if(o_st[2])o_l<=$signed(ring_q[15:0]);
        if(o_st[3])begin
            mix0<=mix(sel0&{2{sound}},o_l,$signed(ring_q[15:0]));
            mix1<=mix(sel1&{2{sound}},o_l,$signed(ring_q[15:0]));
        end
        // Zero again with the first frame after a reset.
        if(o_st[4])begin audio_left<=level0[24:9];audio_right<=level1[24:9];end
        audio_valid<=o_st[4];

        if(word_in && to_ring)ring_wr<=ring_wr+RB'(1);
        if(frame_done)begin ring_rd<=ring_rd+(RB-1)'(1);past_mark<=ring_q[18] && !ring_q[17];end
        if(ring_full!=sector_heard)ring_sectors<=ring_full ? ring_sectors+SW'(1):ring_sectors-SW'(1);
        play_want<=ring_sectors<SW'(RING_FULL) || (ring_sectors==SW'(RING_FULL) && past_mark);
        if(out_clear && ob[1])f_end<=0;
        if(sector_heard)f_end<=1;
        if(out_audio)playing<=ob[0];
        if(out_port0)begin sel0<=acc[1:0];gain0<=acc[17:8];end
        if(out_port1)begin sel1<=acc[1:0];gain1<=acc[17:8];end
        if(audio_stop)begin
            ring_wr<=0;ring_rd<=0;ring_sectors<=0;past_mark<=0;o_have<=0;playing<=0;f_end<=0;
        end
        if(reset)begin o_phase<=PW'(RATE_AUDIO-RATE_CLOCK);o_st<=0;audio_valid<=0;end
    end
endmodule
