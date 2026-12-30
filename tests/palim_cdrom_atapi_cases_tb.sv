// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
// Single cases for the drive chosen with ATAPI_DUT.
// READ-AFTER-RESET: a DEVICE RESET or SRST while a data sector is on its way
// from the image, then a new READ (10). The disc side holds each sector word
// until it is taken, as an image bridge does. PASS when the second read
// returns its data, FAIL when it never ends.
// CHANGE-WHILE-WAITING: a raw disc is changed for one of 2048-byte blocks
// while the request of a play waits; then a READ (10). PASS when it returns
// its data, FAIL when it never ends.
// The NOTE lines print what the drive returns where docs/design.md or the
// documents may ask for something else; both drives return the same.
`timescale 1ns/1ps
`ifndef ATAPI_DUT
`define ATAPI_DUT palim_cdrom_atapi
`endif
module palim_cdrom_atapi_cases_tb;
    reg clk=0;always #12.5 clk=~clk;      // 40 MHz
    reg reset=1,valid=0,write=0,cs0=0,cs1=0,media_change=0;reg [2:0] address=0;reg [15:0] wdata=0;
    wire ready,rsp_valid;wire [15:0] rdata;wire active;
    wire req,rdy,done_ready;wire [19:0] lba;
    reg rv=0,dv=0;reg [15:0] rd=0;reg [1:0] ms=0;reg [10:0] i=0;integer w=0;reg [19:0] s=0;reg audio=0,raw=0,sraw=0,slow=0;
    `ATAPI_DUT #(.CLOCK_HZ(40_000_000),.POWER_ON_US(10),.RESET_US(5)) dut(
        .clk(clk),.reset(reset),.host_reset(1'b0),.valid(valid),.ready(ready),.write(write),.cs0(cs0),.cs1(cs1),
        .address(address),.wdata(wdata),.rsp_valid(rsp_valid),.rsp_ready(1'b1),.rdata(rdata),.rsp_float(),
        .rsp_d7_float(),.iocs16(),.intrq(),.intrq_enable(),.active(active),.media_present(1'b1),
        .media_change(media_change),.media_raw(raw),.media_last_track(7'd1),.media_leadout(20'd1000),
        .toc_addr(),.toc_data({audio,80'd0}),.sec_req_valid(req),.sec_req_ready(ms==0 && !slow),.sec_req_lba(lba),
        .sec_rd_valid(rv),.sec_rd_ready(rdy),.sec_rd_data(rd),.sec_done_valid(dv),.sec_done_ready(done_ready),
        .sec_done_error(1'b0),.audio_valid(),.audio_left(),.audio_right());
    always @(posedge clk)case(ms)
        0:if(req && !slow)begin s<=lba;sraw<=raw;i<=0;w<=50;ms<=1;end
        1:if(w==0)begin rv<=1;rd<={s[7:0],8'd0};ms<=2;end else w<=w-1;
        2:if(rdy)begin i<=i+1;rd<={s[7:0],i[7:0]+8'd1};if(i==(sraw ? 1175:1023))begin rv<=0;dv<=1;ms<=3;end end
        3:if(done_ready)begin dv<=0;ms<=0;end
    endcase
    reg [15:0] q;
    task access(input wr,input c1,input [2:0] a,input [15:0] d);
        begin
            @(negedge clk);while(!ready)@(negedge clk);
            valid=1;write=wr;cs0=!c1;cs1=c1;address=a;wdata=d;
            @(negedge clk);valid=0;while(!rsp_valid)@(negedge clk);
            q=rdata;
        end
    endtask
    integer n;
    task settle();
        begin
            n=0;while(active && n<400000)begin @(negedge clk);n=n+1;end
        end
    endtask
    task command(input [7:0] op,input [7:0] block);
        begin
            access(1,0,6,16'hb0);settle();access(1,0,1,0);access(1,0,4,16'hfe);access(1,0,5,16'hff);access(1,0,7,16'ha0);settle();
            access(1,0,0,{8'd0,op});access(1,0,0,0);access(1,0,0,{block,8'd0});access(1,0,0,0);
            access(1,0,0,16'h0001);access(1,0,0,0);
        end
    endtask
    task packet(input [15:0] limit,input [15:0] w0,input [15:0] w1,input [15:0] w2,input [15:0] w3,input [15:0] w4);
        begin
            settle();access(1,0,1,0);access(1,0,4,limit[7:0]);access(1,0,5,limit[15:8]);access(1,0,7,16'ha0);settle();
            // w4 is the 16-bit length of bytes 7 and 8.
            access(1,0,0,w0);access(1,0,0,w1);access(1,0,0,w2);access(1,0,0,{w4[15:8],w3[7:0]});access(1,0,0,{8'd0,w4[7:0]});access(1,0,0,0);
            settle();
        end
    endtask
    integer how;
    initial begin
        repeat(4)@(negedge clk);reset=0;settle();
        command(8'h03,0);settle();
        for(how=0;how<2;how=how+1)begin
            command(8'h03,0);settle();
            command(8'h28,8'd7);
            repeat(700)@(negedge clk);
            if(how==0)access(1,0,7,16'h08);else begin access(1,1,6,16'h04);access(1,1,6,16'h00);end
            repeat(4)@(negedge clk);settle();
            command(8'h28,8'd9);settle();
            access(0,0,0,0);
            if(active || q!==16'h0900)
                $display("FAIL|READ-AFTER-RESET|%0s: BSY %0d after 10 ms, first word %04h",how==0 ? "DEVICE RESET":"SRST",active,q);
            else $display("PASS|READ-AFTER-RESET|%0s: the next read returns its data",how==0 ? "DEVICE RESET":"SRST");
            reset=1;ms=0;rv=0;dv=0;repeat(4)@(negedge clk);reset=0;settle();
            command(8'h03,0);settle();
        end
        // A REQUEST SENSE that fails for its byte count limit of 0.
        packet(16'hfffe,16'h00ff,16'h0000,16'h0000,16'h0000,16'h0000);          // unknown operation code
        packet(16'h0000,16'h0003,16'h0000,16'h0012,16'h0000,16'h0000);access(0,0,1,0);
        packet(16'hfffe,16'h0003,16'h0000,16'h0012,16'h0000,16'h0000);
        access(0,0,0,0);access(0,0,0,0);
        $display("NOTE|SENSE-LIMIT-0|sense key %0d after a REQUEST SENSE that ended with CHECK CONDITION 05/24",q[3:0]);
        // MODE SELECT of a volume, then MODE SENSE of the default values.
        packet(16'hfffe,16'h1055,16'h0000,16'h0000,16'h0000,16'h0018);
        for(n=0;n<12;n=n+1)access(1,0,0,n==4 ? 16'h0e0e:n==8 ? 16'h4001:n==9 ? 16'h4002:16'h0000);
        settle();
        packet(16'hfffe,16'h005a,16'h008e,16'h0000,16'h0000,16'h0018);
        for(n=0;n<9;n=n+1)access(0,0,0,0);
        $display("NOTE|MODE-DEFAULT|page control 10b (default values) returns volume %02h; the default is ff, the current value 40",q[15:8]);
        // An odd final byte.
        packet(16'hfffe,16'h0012,16'h0000,16'h0009,16'h0000,16'h0000);
        for(n=0;n<5;n=n+1)access(0,0,0,0);
        $display("NOTE|ODD-BYTE|bits 15-8 with the last byte of 9 are %02h",q[15:8]);
        // A play on an image of 2048-byte blocks whose table has an audio track.
        audio=1;
        packet(16'hfffe,16'h0045,16'h0000,16'h0000,16'h0000,16'h0002);
        repeat(4000000)@(negedge clk);
        packet(16'hfffe,16'h0042,16'h0140,16'h0000,16'h0000,16'h0010);access(0,0,0,0);
        $display("NOTE|PLAY-2048|audio status %02h 100 ms after a play of 2 sectors (27 ms) on a 2048-byte image",q[15:8]);
        reset=1;ms=0;rv=0;dv=0;raw=1;repeat(4)@(negedge clk);reset=0;settle();access(1,0,6,16'hb0);
        packet(16'hfffe,16'h0003,16'h0000,16'h0012,16'h0000,16'h0000);
        slow=1;
        packet(16'hfffe,16'h0045,16'h0000,16'h0000,16'h0000,16'h0002);
        repeat(2000)@(negedge clk);
        if(!req)$display("FAIL|CHANGE-WHILE-WAITING|the play makes no request");
        raw=0;audio=0;media_change=1;@(negedge clk);media_change=0;
        repeat(200)@(negedge clk);slow=0;
        packet(16'hfffe,16'h0003,16'h0000,16'h0012,16'h0000,16'h0000);
        command(8'h28,8'd9);settle();access(0,0,0,0);
        if(active || q!==16'h0900)$display("FAIL|CHANGE-WHILE-WAITING|BSY %0d after 10 ms, first word %04h",active,q);
        else $display("PASS|CHANGE-WHILE-WAITING|the next read returns its data");
        $finish;
    end
endmodule
