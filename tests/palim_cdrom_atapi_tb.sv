// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
// Bench of palim_cdrom_atapi as Device 1 on a cable with no Device 0: a host
// that runs the sequence of a DOS ATAPI driver, and a disc model that answers
// sector reads with a pattern after a random latency. The first disc is a
// data disc of 2048-byte blocks; the second a made-up mixed disc of 2352-byte
// sectors (a data track, two audio tracks, one with a pre-gap that is not in
// the image, and a last data track). Each check prints FAIL|<check>|... and
// stops with an error; each group of checks prints PASS|ATAPI-<group>| when
// it holds. Simulation only; the sectors are synthetic, no disc data.
`timescale 1ns/1ps
`ifndef ATAPI_DUT
`define ATAPI_DUT palim_cdrom_atapi
`endif
module palim_cdrom_atapi_tb #(parameter integer RING_BITS=11);
    localparam integer BLOCKS=20'd1234;   // a small data disc
    localparam [19:0] BAD_LBA=20'd77;     // unreadable block of the first image

    reg clk=0;always #10 clk=~clk;        // 50 MHz
    reg reset=1,host_reset=0;
    reg valid=0,write=0,cs0=0,cs1=0;reg [2:0] address=0;reg [15:0] wdata=0;
    wire ready,rsp_valid,rsp_float,rsp_d7_float,iocs16,intrq,intrq_enable,active;
    wire [15:0] rdata;
    reg media_present=0,media_change=0,media_raw=0;reg [19:0] media_leadout=BLOCKS;reg [6:0] media_last=7'd1;
    wire sec_req_valid,sec_rd_ready,sec_done_ready;wire [19:0] sec_req_lba;
    reg sec_rd_valid=0,sec_done_valid=0,sec_done_error=0;reg [15:0] sec_rd_data=0;
    wire sec_req_ready;
    wire [6:0] toc_addr;reg [80:0] toc_q=0;
    wire audio_valid;wire signed [15:0] audio_left,audio_right;

    `ATAPI_DUT #(.CLOCK_HZ(50_000_000),.DEVICE(1),.POWER_ON_US(20),.RESET_US(2),.AUDIO_RING_BITS(RING_BITS)) dut(
        .clk(clk),.reset(reset),.host_reset(host_reset),.valid(valid),.ready(ready),.write(write),
        .cs0(cs0),.cs1(cs1),.address(address),.wdata(wdata),.rsp_valid(rsp_valid),.rsp_ready(1'b1),
        .rdata(rdata),.rsp_float(rsp_float),.rsp_d7_float(rsp_d7_float),.iocs16(iocs16),.intrq(intrq),
        .intrq_enable(intrq_enable),.active(active),.media_present(media_present),.media_change(media_change),
        .media_raw(media_raw),.media_last_track(media_last),.media_leadout(media_leadout),
        .toc_addr(toc_addr),.toc_data(toc_q),
        .sec_req_valid(sec_req_valid),.sec_req_ready(sec_req_ready),
        .sec_req_lba(sec_req_lba),.sec_rd_valid(sec_rd_valid),.sec_rd_ready(sec_rd_ready),
        .sec_rd_data(sec_rd_data),.sec_done_valid(sec_done_valid),.sec_done_ready(sec_done_ready),
        .sec_done_error(sec_done_error),.audio_valid(audio_valid),.audio_left(audio_left),.audio_right(audio_right));

    // ------------------------------------------------------- disc model
    // Track table, read one clock after the address.
    reg [80:0] toc[0:127];
    always @(posedge clk)toc_q<=toc[toc_addr];
    function automatic [80:0] entry(input audio,input [19:0] first,silence,index1,offset);
        entry={audio,first,silence,index1,offset};
    endfunction
    function automatic [15:0] pattern(input [19:0] lba,input [9:0] i);
        pattern={lba[7:0]^{i[9:2]},i[7:0]+lba[15:8]+8'h5a};
    endfunction
    // Word i of a 2352-byte image sector: the user data of a MODE1 sector at
    // bytes 16-2063, other words made up. An audio sector is the same words,
    // read as samples (left, right).
    function automatic [15:0] rawword(input [19:0] fs,input [10:0] i);
        rawword=(i>=11'd8 && i<11'd1032) ? pattern(fs,10'(i-11'd8)):{fs[7:0]+8'h11,i[7:0]^8'h5a};
    endfunction
    reg [1:0] mstate=0;reg [19:0] mlba=0;reg [10:0] midx=0;integer mwait=0;
    reg [15:0] lfsr=16'hace1;
    reg mraw=0;                           // a sector keeps the format it was asked for in
    wire [10:0] mlast=mraw ? 11'd1175:11'd1023;
    function automatic [15:0] mword(input [19:0] fs,input [10:0] i);
        mword=mraw ? rawword(fs,i):pattern(fs,i[9:0]);
    endfunction
    // eager: ready stays high while a sector is on its way; hold: the sector
    // stops where it is; slow: no request is taken.
    reg eager=0,hold=0,slow=0;
    assign sec_req_ready=(mstate==2'd0 || eager) && !slow;
    reg waiting=0;reg [19:0] waiting_lba=0;
    always @(posedge clk)begin
        waiting<=sec_req_valid && !sec_req_ready;waiting_lba<=sec_req_lba;
        if(waiting && sec_req_valid && sec_req_lba!=waiting_lba)fail("REQUEST","the LBA of a waiting request changed");
    end
    always @(posedge clk)if(sec_req_valid && mstate!=2'd0)fail("REQUEST","a request during the sector before it");
    integer requests=0;
    integer late_at=-1,late_clocks=0;     // the request that is answered late
    always @(posedge clk)begin
        lfsr<={lfsr[14:0],lfsr[15]^lfsr[13]^lfsr[12]^lfsr[10]};
        case(mstate)
            2'd0:if(sec_req_valid && !slow)begin mlba<=sec_req_lba;mraw<=media_raw;mwait<=requests==late_at ? late_clocks:20+lfsr[5:0];midx<=0;mstate<=2'd1;requests<=requests+1;end
            2'd1:if(hold)begin end else if(mwait==0)begin sec_rd_valid<=1;sec_rd_data<=mword(mlba,11'd0);mstate<=2'd2;end else mwait<=mwait-1;
            2'd2:begin
                if(sec_rd_valid && sec_rd_ready)begin
                    if(midx==mlast)begin sec_rd_valid<=0;sec_done_valid<=1;sec_done_error<=!mraw && mlba==BAD_LBA;mstate<=2'd3;end
                    else begin midx<=midx+11'd1;sec_rd_data<=mword(mlba,midx+11'd1);sec_rd_valid<=(lfsr[0] | lfsr[3]) && !hold;end
                end else if(!sec_rd_valid && !hold)sec_rd_valid<=1;
            end
            2'd3:if(sec_done_ready)begin sec_done_valid<=0;mstate<=2'd0;end
        endcase
    end

    // Audio output record.
    reg rec_on=0,rec_clear=0;integer nrec=0;
    reg signed [15:0] recl[0:32767],recr[0:32767];
    always @(posedge clk)
        if(rec_clear)nrec<=0;
        else if(rec_on && audio_valid && nrec<32768)begin recl[nrec]<=audio_left;recr[nrec]<=audio_right;nrec<=nrec+1;end

    // -------------------------------------------------------- host model
    task automatic fail(input string check,input string text);
        $display("FAIL|%s|%s",check,text);
        $fatal(1,"%s",check);
    endtask
    reg [15:0] q;reg fl;
    task automatic access(input w,input c0,input c1,input [2:0] a,input [15:0] d);
        @(negedge clk);
        while(!ready)@(negedge clk);
        valid=1;write=w;cs0=c0;cs1=c1;address=a;wdata=d;
        @(negedge clk);valid=0;
        while(!rsp_valid)@(negedge clk);
        q=rdata;fl=rsp_float;
    endtask
    task automatic wr(input [2:0] a,input [7:0] d);access(1,1,0,a,{8'h00,d});endtask
    task automatic rd(input [2:0] a);access(0,1,0,a,16'h0);endtask
    task automatic ctl(input [7:0] d);access(1,0,1,3'd6,{8'h00,d});endtask
    task automatic alt();access(0,0,1,3'd6,16'h0);endtask
    task automatic expect8(input string check,input [2:0] a,input [7:0] v);
        rd(a);
        if(fl || q[7:0]!==v)fail(check,$sformatf("register %0d read %02h (float %0d), expected %02h",a,q[7:0],fl,v));
    endtask
    task automatic wait_not_busy();
        integer n;n=0;
        do begin alt();n++;if(n>200000)fail("busy-timeout","BSY never cleared");end while(q[7]);
    endtask
    task automatic wait_intrq(input string check);
        integer n;n=0;
        while(!intrq)begin @(negedge clk);n++;if(n>400000)fail(check,"no INTRQ");end
    endtask
    task automatic select1();wr(3'd6,8'hb0);endtask
    // Select Device 1 once it takes register writes again, and wait for BSY=0.
    task automatic select1_ready();
        integer n;n=0;
        do begin select1();alt();n++;if(n>200000)fail("select-timeout","Device 1 never answered");end
        while(fl || q[7]);
    endtask

    // Data of the last packet command, its DRQ byte counts and its end.
    reg [7:0] data[0:65535];integer nbytes;integer counts[0:63];integer ndrq;
    reg [7:0] end_status,end_error,end_reason;
    reg [7:0] pk[0:11];
    reg [7:0] odata[0:63];integer nout=0;
    task automatic packet(input string check,input [15:0] limit);
        integer i,bc;
        nbytes=0;ndrq=0;
        wait_not_busy();
        wr(3'd1,8'h00);wr(3'd4,limit[7:0]);wr(3'd5,limit[15:8]);wr(3'd7,8'ha0);
        wait_not_busy();
        if(q[3]!==1'b1)fail(check,$sformatf("no DRQ for the packet, status %02h",q[7:0]));
        rd(3'd2);if(q[1:0]!==2'b01)fail(check,$sformatf("interrupt reason %02h before the packet",q[7:0]));
        if(intrq)fail(check,"INTRQ with the packet DRQ");
        for(i=0;i<6;i++)access(1,1,0,3'd0,{pk[2*i+1],pk[2*i]});
        forever begin
            wait_intrq(check);
            rd(3'd7);
            if(intrq)fail(check,"INTRQ still asserted after the status read");
            if(q[7])fail(check,"BSY with INTRQ");
            if(!q[3])begin
                end_status=q[7:0];
                rd(3'd2);end_reason=q[7:0];rd(3'd1);end_error=q[7:0];
                if(end_reason[1:0]!==2'b11)fail(check,$sformatf("completion reason %02h",end_reason));
                break;
            end
            rd(3'd2);
            if(q[1:0]==2'b00)begin
                // Data to the drive (MODE SELECT): the parameter list in odata.
                rd(3'd4);bc=q[7:0];rd(3'd5);bc=bc|(q[7:0]<<8);
                if(bc!=nout)fail(check,$sformatf("data-out byte count %0d, expected %0d",bc,nout));
                for(i=0;i<(bc+1)/2;i++)access(1,1,0,3'd0,{odata[2*i+1],odata[2*i]});
                continue;
            end
            if(q[1:0]!==2'b10)fail(check,$sformatf("data reason %02h",q[7:0]));
            rd(3'd4);bc=q[7:0];rd(3'd5);bc=bc|(q[7:0]<<8);
            if(bc==0 || bc>limit)fail(check,$sformatf("byte count %0d with limit %0d",bc,limit));
            counts[ndrq]=bc;ndrq++;
            for(i=0;i<(bc+1)/2;i++)begin
                access(0,1,0,3'd0,16'h0);
                if(fl)fail(check,"data register floating during DRQ");
                data[nbytes]=q[7:0];if(2*i+1<bc)data[nbytes+1]=q[15:8];
                nbytes+=(2*i+1<bc) ? 2:1;
            end
        end
    endtask
    task automatic pkt12(input [7:0] b0,b1,b2,b3,b4,b5,b6,b7,b8,b9);
        pk[0]=b0;pk[1]=b1;pk[2]=b2;pk[3]=b3;pk[4]=b4;pk[5]=b5;pk[6]=b6;pk[7]=b7;pk[8]=b8;pk[9]=b9;
        pk[10]=0;pk[11]=0;
    endtask
    task automatic good(input string check);
        if(end_status!==8'h50)fail(check,$sformatf("status %02h, expected 50h",end_status));
    endtask
    task automatic checked(input string check,input [3:0] key);
        if(end_status!==8'h51)fail(check,$sformatf("status %02h, expected 51h",end_status));
        if(end_error[7:4]!==key)fail(check,$sformatf("error %02h, expected sense key %h",end_error,key));
    endtask
    task automatic sense(input string check,input [3:0] key,input [7:0] asc);
        pkt12(8'h03,0,0,0,8'd18,0,0,0,0,0);packet({check,"-sense"},16'hfffe);
        good({check,"-sense"});
        if(nbytes!=18)fail(check,$sformatf("%0d sense bytes",nbytes));
        if(data[0][6:0]!==7'h70 || data[2][3:0]!==key || data[12]!==asc || data[7]!==8'h0a)
            fail(check,$sformatf("sense %02h key %h asc %02h, expected key %h asc %02h",data[0],data[2][3:0],data[12],key,asc));
    endtask
    task automatic tur(input string check);
        pkt12(8'h00,0,0,0,0,0,0,0,0,0);packet(check,16'hfffe);
    endtask
    function automatic integer be32(input integer at);
        be32=(data[at]<<24)|(data[at+1]<<16)|(data[at+2]<<8)|data[at+3];
    endfunction
    task automatic read_blocks(input string check,input [7:0] op,input integer lba,input integer n,input [15:0] limit);
        integer b,i,expect_drq;reg [15:0] w;
        if(op==8'h28)pkt12(8'h28,0,lba[31:24],lba[23:16],lba[15:8],lba[7:0],0,n[15:8],n[7:0],0);
        else pkt12(8'ha8,0,lba[31:24],lba[23:16],lba[15:8],lba[7:0],n[31:24],n[23:16],n[15:8],n[7:0]);
        packet(check,limit);good(check);
        if(nbytes!=n*2048)fail(check,$sformatf("%0d bytes for %0d blocks",nbytes,n));
        for(b=0;b<n;b++)for(i=0;i<1024;i++)begin
            w=pattern(20'(lba+b),10'(i));
            if(data[b*2048+2*i]!==w[7:0] || data[b*2048+2*i+1]!==w[15:8])
                fail(check,$sformatf("block %0d word %0d is %02h%02h, expected %04h",lba+b,i,data[b*2048+2*i+1],data[b*2048+2*i],w));
        end
        expect_drq=(limit>=16'd2048) ? n:n*((2048+((limit&16'hfffe)-1))/(limit&16'hfffe));
        if(ndrq!=expect_drq)fail(check,$sformatf("%0d DRQ blocks, expected %0d",ndrq,expect_drq));
        for(i=0;i<ndrq;i++)if(counts[i]>(limit&16'hfffe) && limit<16'hfffe)
            fail(check,$sformatf("DRQ %0d of %0d bytes over the limit %0d",i,counts[i],limit));
    endtask

    // Start a READ (10) of one block and reset the drive at a point of its
    // sector: 0 with the request, 1 before the first word, 2 in the middle,
    // 3 with the done beat. The disc model waits until each word is taken, so
    // the next read works only if the drive takes the rest. The old sector
    // stands still until the next read has been asked for some time ago.
    task automatic reset_reads(input string check,input integer lba);
        integer how,point,i,n;
        eager=1;
        for(how=0;how<3;how++)for(point=0;point<4;point++)begin
            wait_not_busy();
            wr(3'd1,8'h00);wr(3'd4,8'hfe);wr(3'd5,8'hff);wr(3'd7,8'ha0);
            do alt();while(q[7]);
            pkt12(8'h28,0,0,0,8'(lba>>8),8'(lba),0,0,8'd1,0);
            for(i=0;i<6;i++)access(1,1,0,3'd0,{pk[2*i+1],pk[2*i]});
            n=0;
            while(!(point==0 ? sec_req_valid:point==1 ? mstate==2'd1:point==2 ? mstate==2'd2 && midx==11'd500:sec_done_valid))begin
                @(negedge clk);n++;if(n>100000)fail(check,$sformatf("reset %0d point %0d never came",how,point));
            end
            hold=1;
            if(how==0)begin host_reset=1;@(negedge clk);host_reset=0;end
            else if(how==1)begin ctl(8'h04);ctl(8'h00);end
            else wr(3'd7,8'h08);
            // The next read comes at once, while the old sector may be on its way.
            select1_ready();
            if(how==0)begin tur(check);checked(check,4'h6);sense(check,4'h6,8'h29);end
            fork
                read_blocks(check,8'h28,lba+20+point,2,16'hfffe);
                begin repeat(4000)@(negedge clk);hold=0;end
            join
            if(mstate!=2'd0)fail(check,"the disc model is still busy after the read");
        end
        eager=0;
    endtask

    // A packet command up to its last packet word.
    task automatic send_packet();
        integer i;
        wait_not_busy();
        wr(3'd1,8'h00);wr(3'd4,8'hfe);wr(3'd5,8'hff);wr(3'd7,8'ha0);
        wait_not_busy();
        for(i=0;i<6;i++)access(1,1,0,3'd0,{pk[2*i+1],pk[2*i]});
    endtask
    task automatic wait_word(input string check,input integer w);
        integer n;n=0;
        while(!(mstate==2'd2 && midx==11'(w)))begin @(negedge clk);n++;if(n>400000)fail(check,"the sector never came");end
    endtask
    task automatic wait_request(input string check,input integer lba);
        integer n;n=0;
        while(!sec_req_valid)begin @(negedge clk);n++;if(n>400000)fail(check,"no request");end
        if(sec_req_lba!=20'(lba))fail(check,$sformatf("request for %0d, expected %0d",sec_req_lba,lba));
    endtask
    // Another disc: one data track of 2048-byte blocks, or the mixed disc.
    task automatic insert(input raw);
        @(negedge clk);
        media_raw=raw;media_last=raw ? 7'd4:7'd1;media_leadout=raw ? 20'd1600:BLOCKS;media_change=1;
        @(negedge clk);media_change=0;
    endtask
    task automatic attention(input string check);
        tur(check);checked(check,4'h6);sense(check,4'h6,8'h28);
    endtask

    // ------------------------------------------------- audio helpers
    // The image sector of an LBA of the mixed disc; -1: the pre-gap of
    // track 3, silence that is not in the image.
    function automatic integer fs_of(input integer l);
        fs_of=(l>=1000 && l<1003) ? -1:l>=1003 ? l-3:l;
    endfunction
    task automatic record();
        @(negedge clk);rec_clear=1;@(negedge clk);rec_clear=0;rec_on=1;
    endtask
    task automatic wait_frames(input integer n);
        integer t;t=0;
        while(nrec<n)begin @(negedge clk);t++;if(t>40_000_000)fail("audio-timeout","no audio frames");end
    endtask
    // The recorded output from its first non-zero frame: nsect sectors from
    // LBA first, then silence. mode 0: ports 0 and 1 on channels 0 and 1 at
    // full volume; mode 1: port 0 on channel 1 at volume 80h, port 1 muted.
    task automatic expect_audio(input string check,input integer first,input integer nsect,input integer mode);
        integer p,k,j,l,fs;reg signed [15:0] el,er;
        wait_frames(nsect*588+80);rec_on=0;
        p=0;while(p<nrec && recl[p]==0 && recr[p]==0)p++;
        if(p>60)fail(check,$sformatf("first frame after %0d silent frames",p));
        for(k=0;k<nsect*588;k++)begin
            l=first+k/588;j=k%588;fs=fs_of(l);
            el=fs<0 ? 16'sd0:$signed(rawword(20'(fs),11'(2*j)));
            er=fs<0 ? 16'sd0:$signed(rawword(20'(fs),11'(2*j+1)));
            if(mode==1)begin el=er>>>1;er=0;end
            if(recl[p+k]!==el || recr[p+k]!==er)
                fail(check,$sformatf("LBA %0d frame %0d: %04h %04h, expected %04h %04h",l,j,recl[p+k],recr[p+k],el,er));
        end
        for(k=nsect*588;k<nsect*588+20;k++)
            if(recl[p+k]!==0 || recr[p+k]!==0)fail(check,$sformatf("sound %0d frames after the end",k-nsect*588));
    endtask
    task automatic subq(input string check,input msfbit,input [7:0] fmt);
        pkt12(8'h42,msfbit ? 8'h02:8'h00,8'h40,fmt,0,0,0,0,8'd48,0);packet(check,16'hfffe);good(check);
    endtask
    task automatic mode_select(input string check,input sotc,input [3:0] s0,input [7:0] v0,input [3:0] s1,
                               input [7:0] v1,input [7:0] page,input integer len);
        integer k;
        for(k=0;k<64;k++)odata[k]=0;
        odata[8]=page;odata[9]=8'h0e;odata[10]={5'd0,1'b1,sotc,1'b0};odata[15]=8'h4b;
        odata[16]={4'd0,s0};odata[17]=v0;odata[18]={4'd0,s1};odata[19]=v1;nout=len;
        pkt12(8'h55,8'h10,0,0,0,0,0,0,8'(len),0);packet(check,16'hfffe);
    endtask

    // The words of the packet, and its end, without looking at the data.
    task automatic packet_rest(input string check);
        integer i;
        alt();if(!q[3])fail(check,"no DRQ for the packet");
        for(i=0;i<6;i++)access(1,1,0,3'd0,{pk[2*i+1],pk[2*i]});
        forever begin
            wait_intrq(check);rd(3'd7);
            if(!q[3])break;
            while(q[3])begin access(0,1,0,3'd0,16'h0);alt();end
        end
        if(q[7:0]!==8'h50)fail(check,$sformatf("status %02h",q[7:0]));
    endtask

    integer i,m,s,f,frames,n_drq;
    initial begin
        for(i=0;i<128;i++)toc[i]=0;
        toc[1]=entry(1'b0,20'd0,20'd0,20'd0,20'd0);
        repeat(4)@(negedge clk);reset=0;

        // ---- 1. power on and signature (SFF 6.1.1; ATA5 9.12)
        rd(3'd7);if(!fl)fail("SIGNATURE","Device 1 answered while Device 0 is selected");
        select1_ready();
        expect8("SIGNATURE",3'd7,8'h00);
        expect8("SIGNATURE",3'd1,8'h01);
        expect8("SIGNATURE",3'd2,8'h01);expect8("SIGNATURE",3'd3,8'h01);
        expect8("SIGNATURE",3'd4,8'h14);expect8("SIGNATURE",3'd5,8'heb);
        access(0,0,1,3'd7,16'h0);if(!rsp_d7_float)fail("SIGNATURE","DD7 driven at 3F7h");
        // ATA commands other than the ATAPI ones are aborted before DRDY.
        wr(3'd7,8'he5);wait_intrq("SIGNATURE");expect8("SIGNATURE",3'd7,8'h01);expect8("SIGNATURE",3'd1,8'h04);
        // IDENTIFY DEVICE: aborted, and the signature written again.
        wr(3'd4,8'h00);wr(3'd5,8'h00);wr(3'd7,8'hec);wait_intrq("SIGNATURE-IDENTIFY-DEVICE");
        expect8("SIGNATURE-IDENTIFY-DEVICE",3'd7,8'h01);expect8("SIGNATURE-IDENTIFY-DEVICE",3'd1,8'h04);
        expect8("SIGNATURE-IDENTIFY-DEVICE",3'd4,8'h14);expect8("SIGNATURE-IDENTIFY-DEVICE",3'd5,8'heb);
        expect8("SIGNATURE-IDENTIFY-DEVICE",3'd6,8'hb0);
        $display("PASS|ATAPI-SIGNATURE|signature EB14h, status 00h, IDENTIFY DEVICE aborted with the signature");

        // ---- 2. IDENTIFY PACKET DEVICE (ATA5 8.13)
        wr(3'd7,8'ha1);wait_intrq("IDENTIFY");rd(3'd7);
        if(q[7:0]!==8'h48)fail("IDENTIFY",$sformatf("status %02h with the data, expected 48h",q[7:0]));
        for(i=0;i<256;i++)begin
            access(0,1,0,3'd0,16'h0);
            if(!iocs16 && i==0)fail("IDENTIFY","no IOCS16");
            if(i==0 && q!==16'h85c0)fail("IDENTIFY",$sformatf("word 0 %04h",q));
            if(i==27 && q!==16'h5041)fail("IDENTIFY",$sformatf("word 27 %04h, expected 'PA'",q));
            if(i==49 && q!==16'h0200)fail("IDENTIFY",$sformatf("word 49 %04h",q));
            if(i>=64 && q!==16'h0000)fail("IDENTIFY",$sformatf("word %0d %04h, expected 0",i,q));
        end
        alt();if(q[7:0]!==8'h40)fail("IDENTIFY",$sformatf("status %02h after the data, expected 40h",q[7:0]));
        if(intrq)fail("IDENTIFY","INTRQ after the last word");
        $display("PASS|ATAPI-IDENTIFY|256 words, word 0 85C0h, model, LBA; DRDY afterwards");

        // ---- 3. INQUIRY, with the power-on unit attention pending (SFF 10.6)
        pkt12(8'h12,0,0,0,8'd36,0,0,0,0,0);packet("INQUIRY",16'hfffe);good("INQUIRY");
        if(nbytes!=36 || data[0]!==8'h05 || data[1]!==8'h80 || data[3]!==8'h21 || data[4]!==8'd31)
            fail("INQUIRY",$sformatf("%0d bytes: %02h %02h %02h %02h %02h",nbytes,data[0],data[1],data[2],data[3],data[4]));
        if(data[8]!=="P" || data[15]!=="T" || data[16]!=="A")fail("INQUIRY","vendor or product text");
        pkt12(8'h12,0,0,0,8'd5,0,0,0,0,0);packet("INQUIRY-ALLOCATION",16'hfffe);good("INQUIRY-ALLOCATION");
        if(nbytes!=5 || ndrq!=1 || counts[0]!=5)fail("INQUIRY-ALLOCATION",$sformatf("%0d bytes, count %0d",nbytes,counts[0]));
        $display("PASS|ATAPI-INQUIRY|36 bytes, CD-ROM removable, ATAPI 2; allocation length 5 gives an odd count of 5");

        // ---- 4. TEST UNIT READY: attention, then no disc, then a disc
        tur("TUR-ATTENTION");checked("TUR-ATTENTION",4'h6);
        sense("TUR-ATTENTION",4'h6,8'h29);
        tur("TUR-NO-DISC");checked("TUR-NO-DISC",4'h2);
        if(end_error!==8'h20)fail("TUR-NO-DISC",$sformatf("error %02h",end_error));
        sense("TUR-NO-DISC",4'h2,8'h3a);
        sense("SENSE-CLEARED",4'h0,8'h00);
        @(negedge clk);media_present=1;media_change=1;@(negedge clk);media_change=0;
        tur("TUR-CHANGED");checked("TUR-CHANGED",4'h6);
        sense("TUR-CHANGED",4'h6,8'h28);
        tur("TUR-READY");good("TUR-READY");
        // A host that repeats the command and never asks for the sense data.
        @(negedge clk);media_change=1;@(negedge clk);media_change=0;
        tur("TUR-REPEATED");checked("TUR-REPEATED",4'h6);
        tur("TUR-REPEATED");good("TUR-REPEATED");
        sense("TUR-REPEATED",4'h0,8'h00);
        $display("PASS|ATAPI-TUR|power-on 06/29, no disc 02/3A, disc inserted 06/28 once, then ready with or without REQUEST SENSE");
        $display("PASS|ATAPI-SENSE|sense data 70h, 18 bytes, cleared once read");

        // ---- 5. READ CD-ROM CAPACITY
        pkt12(8'h25,0,0,0,0,0,0,0,0,0);packet("CAPACITY",16'hfffe);good("CAPACITY");
        if(nbytes!=8 || be32(0)!=BLOCKS-1 || be32(4)!=2048)fail("CAPACITY",$sformatf("last %0d length %0d",be32(0),be32(4)));
        $display("PASS|ATAPI-CAPACITY|last block %0d, 2048 bytes",BLOCKS-1);

        // ---- 6. READ TOC, LBA and MSF
        pkt12(8'h43,0,0,0,0,0,0,0,8'd100,0);packet("TOC-LBA",16'hfffe);good("TOC-LBA");
        if(nbytes!=20 || data[1]!==8'h12 || data[2]!==1 || data[3]!==1 || data[5]!==8'h14 || data[6]!==1 ||
           be32(8)!=0 || data[14]!==8'haa || be32(16)!=BLOCKS)fail("TOC-LBA",$sformatf("%0d bytes, lead-out %0d",nbytes,be32(16)));
        pkt12(8'h43,8'h02,0,0,0,0,0,0,8'd100,0);packet("TOC-MSF",16'hfffe);good("TOC-MSF");
        frames=BLOCKS+150;m=frames/4500;s=(frames%4500)/75;f=frames%75;
        if(nbytes!=20 || be32(8)!=32'h00000200 || data[16]!==0 || data[17]!=m || data[18]!=s || data[19]!=f)
            fail("TOC-MSF",$sformatf("track 1 %08h, lead-out %0d:%0d:%0d, expected %0d:%0d:%0d",be32(8),data[17],data[18],data[19],m,s,f));
        pkt12(8'h43,8'h02,0,0,0,0,8'haa,0,8'd100,0);packet("TOC-LEADOUT",16'hfffe);good("TOC-LEADOUT");
        if(nbytes!=12 || data[1]!==8'h0a || data[6]!==8'haa || data[9]!=m || data[10]!=s || data[11]!=f)
            fail("TOC-LEADOUT",$sformatf("%0d bytes",nbytes));
        pkt12(8'h43,0,0,0,0,0,0,0,8'd12,8'h40);packet("TOC-SESSION",16'hfffe);good("TOC-SESSION");
        if(nbytes!=12 || data[1]!==8'h0a || data[2]!==1 || data[3]!==1 || data[6]!==1 || be32(8)!=0)
            fail("TOC-SESSION",$sformatf("%0d bytes",nbytes));
        pkt12(8'h43,0,0,0,0,0,8'd5,0,8'd100,0);packet("TOC-BAD-TRACK",16'hfffe);checked("TOC-BAD-TRACK",4'h5);
        sense("TOC-BAD-TRACK",4'h5,8'h24);
        $display("PASS|ATAPI-TOC|track 1 and lead-out in LBA and MSF (%0d:%0d:%0d), lead-out only, session format",m,s,f);

        // ---- 7. MODE SENSE (10)
        pkt12(8'h5a,0,8'h2a,0,0,0,0,0,8'd255,0);packet("MODE-2A",16'hfffe);good("MODE-2A");
        if(nbytes!=28 || data[1]!==8'd26 || data[2]!==8'h01 || data[8]!==8'h2a || data[9]!==8'h12)
            fail("MODE-2A",$sformatf("%0d bytes, length %0d, medium %02h, page %02h",nbytes,data[1],data[2],data[8]));
        pkt12(8'h5a,0,8'h3f,0,0,0,0,0,8'd255,0);packet("MODE-ALL",16'hfffe);good("MODE-ALL");
        if(nbytes!=60 || data[1]!==8'd58 || data[8]!==8'h01 || data[16]!==8'h0d || data[24]!==8'h0e || data[40]!==8'h2a ||
           data[21]!==8'h3c || data[23]!==8'h4b)
            fail("MODE-ALL",$sformatf("%0d bytes, pages %02h %02h %02h %02h",nbytes,data[8],data[16],data[24],data[40]));
        pkt12(8'h5a,0,8'h4d,0,0,0,0,0,8'd255,0);packet("MODE-CHANGEABLE",16'hfffe);good("MODE-CHANGEABLE");
        if(nbytes!=16 || data[8]!==8'h0d || data[9]!==8'h06 || data[13]!==0 || data[15]!==0)
            fail("MODE-CHANGEABLE",$sformatf("%0d bytes, %02h %02h",nbytes,data[13],data[15]));
        pkt12(8'h5a,0,8'hea,0,0,0,0,0,8'd255,0);packet("MODE-SAVED",16'hfffe);checked("MODE-SAVED",4'h5);
        sense("MODE-SAVED",4'h5,8'h39);
        pkt12(8'h5a,0,8'h05,0,0,0,0,0,8'd255,0);packet("MODE-BAD-PAGE",16'hfffe);checked("MODE-BAD-PAGE",4'h5);
        sense("MODE-BAD-PAGE",4'h5,8'h24);
        $display("PASS|ATAPI-MODE|pages 01h, 0Dh, 0Eh, 2Ah and 3Fh; changeable all zero; saved and unknown pages refused");

        // ---- 8. READ (10) and READ (12)
        read_blocks("READ10",8'h28,100,3,16'hfffe);
        read_blocks("READ10-LIMIT",8'h28,BLOCKS-2,2,16'd1000);
        for(i=0;i<ndrq;i++)if(counts[i]!=((i%3==2) ? 48:1000))
            fail("READ10-LIMIT",$sformatf("DRQ %0d: %0d bytes",i,counts[i]));
        read_blocks("READ10-ODD-LIMIT",8'h28,5,1,16'd1001);
        if(counts[0]!=1000)fail("READ10-ODD-LIMIT",$sformatf("first DRQ %0d bytes, expected 1000",counts[0]));
        read_blocks("READ12",8'ha8,0,2,16'hffff);
        if(ndrq!=2 || counts[0]!=2048)fail("READ12",$sformatf("%0d DRQ blocks",ndrq));
        pkt12(8'h28,0,0,0,0,0,0,0,0,0);packet("READ10-ZERO",16'hfffe);good("READ10-ZERO");
        if(nbytes!=0)fail("READ10-ZERO","data for a zero length");
        m=requests;
        pkt12(8'h28,0,0,0,8'h04,8'hd1,0,0,8'd2,0);packet("READ10-RANGE",16'hfffe);checked("READ10-RANGE",4'h5);
        if(requests!=m)fail("READ10-RANGE","block requested past the end");
        sense("READ10-RANGE",4'h5,8'h21);
        if(!data[0][7] || be32(3)!=BLOCKS)fail("READ10-RANGE",$sformatf("information %0d valid %0d",be32(3),data[0][7]));
        pkt12(8'h28,0,0,0,0,BAD_LBA[7:0],0,0,8'd1,0);packet("READ10-ERROR",16'hfffe);checked("READ10-ERROR",4'h3);
        sense("READ10-ERROR",4'h3,8'h11);
        pkt12(8'h28,0,0,0,0,0,0,0,8'd1,0);packet("READ10-LIMIT-ZERO",16'h0000);checked("READ10-LIMIT-ZERO",4'h5);
        if(!end_error[2])fail("READ10-LIMIT-ZERO","ABRT not set");
        $display("PASS|ATAPI-READ|READ(10)/(12), limits FFFEh, 1000, 1001 (even), FFFFh; range, medium error, limit 0");

        // ---- 9. other packet commands
        pkt12(8'h2b,0,0,0,0,8'd9,0,0,0,0);packet("SEEK",16'hfffe);good("SEEK");
        pkt12(8'h1b,0,0,0,8'h01,0,0,0,0,0);packet("START",16'hfffe);good("START");
        pkt12(8'h1b,0,0,0,8'h02,0,0,0,0,0);packet("EJECT",16'hfffe);checked("EJECT",4'h5);
        pkt12(8'h1e,0,0,0,8'h00,0,0,0,0,0);packet("ALLOW",16'hfffe);good("ALLOW");
        pkt12(8'h1e,0,0,0,8'h01,0,0,0,0,0);packet("PREVENT",16'hfffe);checked("PREVENT",4'h5);
        pkt12(8'hbe,0,0,0,0,0,0,0,0,0);packet("OPCODE",16'hfffe);checked("OPCODE",4'h5);
        if(end_error!==8'h54)fail("OPCODE",$sformatf("error %02h",end_error));
        sense("OPCODE",4'h5,8'h20);
        $display("PASS|ATAPI-COMMANDS|SEEK, START, no eject, no lock, unknown opcode 05/20");

        // ---- 10. media change with a disc in the drive
        @(negedge clk);media_change=1;@(negedge clk);media_change=0;
        pkt12(8'h25,0,0,0,0,0,0,0,0,0);packet("CHANGE",16'hfffe);checked("CHANGE",4'h6);
        sense("CHANGE",4'h6,8'h28);
        tur("CHANGE-READY");good("CHANGE-READY");
        @(negedge clk);media_present=0;media_change=1;@(negedge clk);media_change=0;
        tur("CHANGE-EJECTED");checked("CHANGE-EJECTED",4'h6);sense("CHANGE-EJECTED",4'h6,8'h28);
        tur("CHANGE-EMPTY");checked("CHANGE-EMPTY",4'h2);
        @(negedge clk);media_present=1;media_change=1;@(negedge clk);media_change=0;
        tur("CHANGE-BACK");checked("CHANGE-BACK",4'h6);sense("CHANGE-BACK",4'h6,8'h28);
        $display("PASS|ATAPI-MEDIA-CHANGE|unit attention 06/28 on insertion and on removal");

        // ---- 11. ATA commands and resets
        wr(3'd7,8'he5);wait_intrq("ATA");expect8("ATA",3'd7,8'h50);expect8("ATA",3'd2,8'hff);
        wr(3'd1,8'h03);wr(3'd2,8'h0a);wr(3'd7,8'hef);wait_intrq("ATA");expect8("ATA",3'd7,8'h50);
        wr(3'd1,8'h02);wr(3'd7,8'hef);wait_intrq("ATA");expect8("ATA",3'd7,8'h51);expect8("ATA",3'd1,8'h04);
        wr(3'd7,8'h00);wait_intrq("ATA");expect8("ATA",3'd7,8'h51);
        wr(3'd4,8'h55);wr(3'd7,8'h08);
        do alt();while(q[7]);
        if(intrq)fail("DEVICE-RESET","INTRQ after DEVICE RESET");
        expect8("DEVICE-RESET",3'd7,8'h00);expect8("DEVICE-RESET",3'd6,8'h10);
        expect8("DEVICE-RESET",3'd4,8'h14);expect8("DEVICE-RESET",3'd5,8'heb);expect8("DEVICE-RESET",3'd1,8'h01);
        tur("DEVICE-RESET");good("DEVICE-RESET");
        ctl(8'h04);ctl(8'h00);
        // Device 1 stays BSY, then shows the signature with DEV=0.
        i=0;do begin alt();i++;if(i>200000)fail("SRST","BSY never cleared");end while(!fl && q[7]);
        rd(3'd7);if(!fl)fail("SRST","Device 1 still selected after SRST");
        select1_ready();
        expect8("SRST",3'd7,8'h10);expect8("SRST",3'd4,8'h14);expect8("SRST",3'd5,8'heb);
        tur("SRST");good("SRST");
        wr(3'd7,8'h90);
        repeat(400)@(negedge clk);
        if(intrq)fail("DIAGNOSTIC","Device 1 interrupted");
        select1_ready();
        if(intrq)fail("DIAGNOSTIC","interrupt pending in Device 1 after the diagnostic");
        expect8("DIAGNOSTIC",3'd1,8'h01);expect8("DIAGNOSTIC",3'd4,8'h14);
        ctl(8'h02);if(intrq_enable)fail("NIEN","INTRQ driven with nIEN set");ctl(8'h00);
        $display("PASS|ATAPI-ATA|CHECK POWER MODE, SET FEATURES, NOP abort, DEVICE RESET keeps DEV, SRST, diagnostic");
        host_reset=1;@(negedge clk);host_reset=0;
        select1_ready();
        tur("HARD-RESET");checked("HARD-RESET",4'h6);sense("HARD-RESET",4'h6,8'h29);
        $display("PASS|ATAPI-RESET|hard reset gives unit attention 06/29");

        reset_reads("RESET-SECTOR",100);
        // A REQUEST SENSE that ends with CHECK CONDITION leaves its reason.
        pkt12(8'h03,0,0,0,8'd18,0,0,0,0,0);packet("SENSE-LIMIT-0",16'h0000);checked("SENSE-LIMIT-0",4'h5);
        sense("SENSE-LIMIT-0",4'h5,8'h24);
        // It replaces the sense data of the error before it, all of it.
        for(i=0;i<2;i++)begin
            if(i==0)begin pkt12(8'hff,0,0,0,0,0,0,0,0,0);packet("SENSE-REPLACED",16'hfffe);end
            else begin pkt12(8'h28,0,8'h00,8'h7f,8'h12,8'h34,0,0,8'd1,0);packet("SENSE-REPLACED",16'hfffe);end
            checked("SENSE-REPLACED",4'h5);
            pkt12(8'h03,0,0,0,8'd18,0,0,0,0,0);packet("SENSE-REPLACED",16'h0000);checked("SENSE-REPLACED",4'h5);
            sense("SENSE-REPLACED",4'h5,8'h24);
            if(data[0]!==8'h70 || be32(3)!=0)fail("SENSE-REPLACED",$sformatf("byte 0 %02h, information %08h of the error before",data[0],be32(3)));
        end
        // The same with a unit attention that REQUEST SENSE was to return.
        @(negedge clk);media_change=1;@(negedge clk);media_change=0;
        pkt12(8'h03,0,0,0,8'd18,0,0,0,0,0);packet("SENSE-REPLACED-UA",16'h0000);checked("SENSE-REPLACED-UA",4'h5);
        sense("SENSE-REPLACED-UA",4'h5,8'h24);
        tur("SENSE-REPLACED-UA");good("SENSE-REPLACED-UA");
        $display("PASS|ATAPI-SENSE-KEPT|REQUEST SENSE with a byte count limit of 0: its 05/24 can be read, with nothing of an earlier error");

        // ---- 12. audio commands on a data disc
        pkt12(8'h45,0,0,0,0,0,0,0,8'd1,0);packet("PLAY-DATA-DISC",16'hfffe);checked("PLAY-DATA-DISC",4'h5);
        sense("PLAY-DATA-DISC",4'h5,8'h64);

        // An audio track in an image of 2048-byte blocks cannot play.
        toc[1]=entry(1'b1,20'd0,20'd0,20'd0,20'd0);
        pkt12(8'h45,0,0,0,0,0,0,0,8'd2,0);packet("PLAY-NOT-RAW",16'hfffe);checked("PLAY-NOT-RAW",4'h5);
        sense("PLAY-NOT-RAW",4'h5,8'h64);
        subq("PLAY-NOT-RAW",0,8'h01);if(data[1]!==8'h15)fail("PLAY-NOT-RAW",$sformatf("status %02h",data[1]));
        $display("PASS|ATAPI-PLAY-NOT-RAW|audio track in 2048-byte blocks: 05/64, no play");

        // ---- 13. a mixed disc of 2352-byte sectors
        toc[1]=entry(1'b0,20'd0,20'd0,20'd0,20'd0);
        toc[2]=entry(1'b1,20'd300,20'd300,20'd450,20'd0);       // index 0 in the image
        toc[3]=entry(1'b1,20'd1000,20'd1003,20'd1003,20'd3);    // 3-sector pre-gap not in the image
        toc[4]=entry(1'b0,20'd1500,20'd1500,20'd1500,20'd3);
        @(negedge clk);media_raw=1;media_last=7'd4;media_leadout=20'd1600;media_change=1;@(negedge clk);media_change=0;
        tur("MIXED-CHANGE");checked("MIXED-CHANGE",4'h6);sense("MIXED-CHANGE",4'h6,8'h28);
        pkt12(8'h25,0,0,0,0,0,0,0,0,0);packet("MIXED-CAPACITY",16'hfffe);good("MIXED-CAPACITY");
        if(nbytes!=8 || be32(0)!=1599 || be32(4)!=2048)fail("MIXED-CAPACITY",$sformatf("last %0d",be32(0)));
        pkt12(8'h43,0,0,0,0,0,0,0,8'd255,0);packet("MIXED-TOC",16'hfffe);good("MIXED-TOC");
        if(nbytes!=44 || data[0]!==0 || data[1]!==8'd42 || data[2]!==1 || data[3]!==4)
            fail("MIXED-TOC",$sformatf("%0d bytes, length %0d, tracks %0d-%0d",nbytes,data[1],data[2],data[3]));
        if(data[5]!==8'h14 || data[6]!==1 || be32(8)!=0 || data[13]!==8'h10 || data[14]!==2 || be32(16)!=450 ||
           data[21]!==8'h10 || data[22]!==3 || be32(24)!=1003 || data[29]!==8'h14 || data[30]!==4 || be32(32)!=1500 ||
           data[37]!==8'h14 || data[38]!==8'haa || be32(40)!=1600)
            fail("MIXED-TOC",$sformatf("descriptors: %0d %0d %0d %0d %0d",be32(8),be32(16),be32(24),be32(32),be32(40)));
        pkt12(8'h43,8'h02,0,0,0,0,8'd3,0,8'd255,0);packet("MIXED-TOC-MSF",16'hfffe);good("MIXED-TOC-MSF");
        // Track 3: 1003+150 = 00:15:28; lead-out 1600+150 = 00:23:25.
        if(nbytes!=28 || data[1]!==8'd26 || data[6]!==3 || be32(8)!=32'h00000f1c || data[14]!==4 ||
           data[22]!==8'haa || be32(24)!=32'h00001719)
            fail("MIXED-TOC-MSF",$sformatf("%0d bytes, track 3 at %08h, lead-out %08h",nbytes,be32(8),be32(24)));
        pkt12(8'h43,0,0,0,0,0,8'd5,0,8'd255,0);packet("MIXED-TOC-TRACK5",16'hfffe);checked("MIXED-TOC-TRACK5",4'h5);
        $display("PASS|ATAPI-MIXED-TOC|four tracks, data/audio control, pre-gaps, LBA and MSF, from track 3");

        read_blocks("MIXED-READ",8'h28,5,2,16'hfffe);
        reset_reads("RESET-SECTOR-RAW",7);
        $display("PASS|ATAPI-RESET-SECTOR|a sector in progress is taken to its end after SRST, DEVICE RESET and a hard reset");
        pkt12(8'h28,0,0,0,8'h05,8'hdc,0,0,8'd1,0);packet("MIXED-READ-T4",16'hfffe);good("MIXED-READ-T4");
        for(i=0;i<1024;i++)if({data[2*i+1],data[2*i]}!==pattern(20'd1497,10'(i)))
            fail("MIXED-READ-T4",$sformatf("word %0d of LBA 1500 (image sector 1497)",i));
        pkt12(8'h28,0,0,0,8'h01,8'hf4,0,0,8'd1,0);packet("MIXED-READ-AUDIO",16'hfffe);checked("MIXED-READ-AUDIO",4'h5);
        sense("MIXED-READ-AUDIO",4'h5,8'h64);
        $display("PASS|ATAPI-RAW-READ|MODE1 user data at byte 16 of 2352-byte sectors; audio block 05/64");

        // ---- 14. PLAY AUDIO, READ SUB-CHANNEL
        subq("SUBQ-IDLE",0,8'h01);if(data[1]!==8'h15)fail("SUBQ-IDLE",$sformatf("audio status %02h",data[1]));
        pkt12(8'h4b,0,0,0,0,0,0,0,0,0);packet("PAUSE-IDLE",16'hfffe);checked("PAUSE-IDLE",4'h5);
        sense("PAUSE-IDLE",4'h5,8'h2c);
        pkt12(8'h45,0,0,0,0,8'd10,0,0,8'd1,0);packet("PLAY-IN-DATA",16'hfffe);checked("PLAY-IN-DATA",4'h5);
        sense("PLAY-IN-DATA",4'h5,8'h64);
        pkt12(8'h45,0,0,0,8'h05,8'hd2,0,0,8'd20,0);packet("PLAY-INTO-DATA",16'hfffe);checked("PLAY-INTO-DATA",4'h5);
        sense("PLAY-INTO-DATA",4'h5,8'h63);
        pkt12(8'h45,0,0,0,8'h06,8'h3b,0,0,8'd10,0);packet("PLAY-RANGE",16'hfffe);checked("PLAY-RANGE",4'h5);
        sense("PLAY-RANGE",4'h5,8'h21);
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd0,0);packet("PLAY-ZERO",16'hfffe);good("PLAY-ZERO");
        $display("PASS|ATAPI-PLAY-CHECKS|data track 05/64, into data 05/63, range 05/21, length 0, pause idle 05/2C");

        record();
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd3,0);packet("PLAY",16'hfffe);good("PLAY");   // LBA 450, 3 sectors
        wait_frames(700);
        subq("PLAY-SUBQ",0,8'h01);
        if(nbytes!=16 || data[1]!==8'h11 || data[3]!==8'd12 || data[4]!==1 || data[5]!==8'h10 || data[6]!==2 ||
           data[7]!==1 || be32(8)<450 || be32(8)>452 || be32(12)!=be32(8)-450)
            fail("PLAY-SUBQ",$sformatf("%0d bytes, status %02h, track %0d index %0d, at %0d, relative %0d",
                 nbytes,data[1],data[6],data[7],be32(8),be32(12)));
        expect_audio("PLAY",450,3,0);
        subq("PLAY-DONE",0,8'h01);
        if(data[1]!==8'h13 || be32(8)!=452)fail("PLAY-DONE",$sformatf("status %02h at %0d",data[1],be32(8)));
        subq("PLAY-DONE-ONCE",0,8'h01);if(data[1]!==8'h15)fail("PLAY-DONE-ONCE",$sformatf("status %02h",data[1]));
        $display("PASS|ATAPI-PLAY|LBA 450-452: 1764 frames, sample for sample; status 11h, 13h once, then 15h");

        record();
        pkt12(8'h47,0,0,8'd0,8'd15,8'd23,8'd0,8'd15,8'd30,0);packet("PLAY-MSF",16'hfffe);good("PLAY-MSF");   // LBA 998-1004
        expect_audio("PLAY-MSF",998,7,0);
        $display("PASS|ATAPI-PLAY-MSF|00:15:23-00:15:30 across tracks 2 and 3; the pre-gap not in the image is silence");
        pkt12(8'h2b,0,0,0,8'h03,8'he9,0,0,0,0);packet("SUBQ-PREGAP",16'hfffe);good("SUBQ-PREGAP");   // SEEK 1001
        subq("SUBQ-PREGAP",0,8'h01);
        if(data[6]!==3 || data[7]!==0 || be32(8)!=1001 || be32(12)!=32'hfffffffe)
            fail("SUBQ-PREGAP",$sformatf("track %0d index %0d at %0d relative %08h",data[6],data[7],be32(8),be32(12)));
        subq("SUBQ-PREGAP-MSF",1,8'h01);
        if(be32(8)!=32'h00000f1a || be32(12)!=32'h00000002)
            fail("SUBQ-PREGAP-MSF",$sformatf("%08h %08h",be32(8),be32(12)));
        subq("SUBQ-MCN",0,8'h02);if(nbytes!=24 || data[3]!==8'd20 || data[4]!==2 || data[8]!==0)fail("SUBQ-MCN","format 02h");
        pkt12(8'h42,0,8'h40,8'h01,0,0,8'd2,0,8'd48,0);packet("SUBQ-TRACK",16'hfffe);checked("SUBQ-TRACK",4'h5);
        $display("PASS|ATAPI-SUBCHANNEL|pre-gap index 0, relative -2 (LBA) and 00:00:02 (MSF); catalogue format; bad field");

        record();
        pkt12(8'h45,0,0,0,8'h01,8'hcc,0,0,8'd4,0);packet("PAUSE",16'hfffe);good("PAUSE");   // LBA 460
        wait_frames(300);
        pkt12(8'h4b,0,0,0,0,0,0,0,0,0);packet("PAUSE",16'hfffe);good("PAUSE");
        subq("PAUSE",0,8'h01);if(data[1]!==8'h12)fail("PAUSE",$sformatf("status %02h",data[1]));
        m=nrec;wait_frames(m+300);
        for(i=m;i<m+300;i++)if(recl[i]!==0 || recr[i]!==0)fail("PAUSE",$sformatf("sound %0d frames into the pause",i-m));
        pkt12(8'h4b,0,0,0,0,0,0,0,8'd1,0);packet("RESUME",16'hfffe);good("RESUME");
        subq("RESUME",0,8'h01);if(data[1]!==8'h11)fail("RESUME",$sformatf("status %02h",data[1]));
        m=nrec;wait_frames(m+100);
        if(recl[m+90]===0 && recr[m+90]===0)fail("RESUME","no sound after the resume");
        pkt12(8'h4e,0,0,0,0,0,0,0,0,0);packet("STOP",16'hfffe);good("STOP");
        subq("STOP",0,8'h01);if(data[1]!==8'h15)fail("STOP",$sformatf("status %02h",data[1]));
        rec_on=0;
        pkt12(8'h4b,0,0,0,0,0,0,0,8'd1,0);packet("RESUME-STOPPED",16'hfffe);checked("RESUME-STOPPED",4'h5);
        $display("PASS|ATAPI-PAUSE|pause 12h and silence, resume 11h, stop 15h, resume after stop 05/2C");

        // ---- 15. audio control page: SOTC, channels and volume
        pkt12(8'h5a,0,8'h4e,0,0,0,0,0,8'd255,0);packet("MODE-0E-CHANGEABLE",16'hfffe);good("MODE-0E-CHANGEABLE");
        if(nbytes!=24 || data[10]!==8'h02 || data[16]!==8'h0f || data[17]!==8'hff || data[18]!==8'h0f || data[19]!==8'hff ||
           data[20]!==0 || data[21]!==0)fail("MODE-0E-CHANGEABLE","mask");
        mode_select("MODE-SELECT-SOTC",1'b1,4'd1,8'hff,4'd2,8'hff,8'h0e,24);good("MODE-SELECT-SOTC");
        // Page control 10b: the defaults, not the values just set (SFF 10.8.5).
        pkt12(8'h5a,0,8'h8e,0,0,0,0,0,8'd255,0);packet("MODE-0E-DEFAULT-SOTC",16'hfffe);good("MODE-0E-DEFAULT-SOTC");
        if(nbytes!=24 || data[8]!==8'h0e || data[10]!==8'h04 || data[16]!==8'h01 || data[17]!==8'hff ||
           data[18]!==8'h02 || data[19]!==8'hff || data[20]!==0 || data[21]!==0)
            fail("MODE-0E-DEFAULT-SOTC",$sformatf("%02h %02h %02h %02h %02h",data[10],data[16],data[17],data[18],data[19]));
        record();
        pkt12(8'h45,0,0,0,8'h03,8'he5,0,0,8'd6,0);packet("SOTC",16'hfffe);good("SOTC");   // LBA 997, 6 sectors
        expect_audio("SOTC",997,3,0);
        // The play ended at track 3 (without SOTC it would still be in its pre-gap).
        subq("SOTC-END",0,8'h01);if(data[1]!==8'h13)fail("SOTC",$sformatf("status %02h after track 2",data[1]));
        mode_select("MODE-SELECT-VOLUME",1'b0,4'd2,8'h80,4'd0,8'hff,8'h0e,24);good("MODE-SELECT-VOLUME");
        pkt12(8'h5a,0,8'h0e,0,0,0,0,0,8'd255,0);packet("MODE-0E",16'hfffe);good("MODE-0E");
        if(data[10]!==8'h04 || data[16]!==8'h02 || data[17]!==8'h80 || data[18]!==8'h00 || data[19]!==8'hff)
            fail("MODE-0E",$sformatf("%02h %02h %02h %02h %02h",data[10],data[16],data[17],data[18],data[19]));
        pkt12(8'h5a,0,8'h8e,0,0,0,0,0,8'd255,0);packet("MODE-0E-DEFAULT-VOLUME",16'hfffe);good("MODE-0E-DEFAULT-VOLUME");
        if(nbytes!=24 || data[8]!==8'h0e || data[10]!==8'h04 || data[16]!==8'h01 || data[17]!==8'hff ||
           data[18]!==8'h02 || data[19]!==8'hff || data[20]!==0 || data[21]!==0)
            fail("MODE-0E-DEFAULT-VOLUME",$sformatf("%02h %02h %02h %02h %02h",data[10],data[16],data[17],data[18],data[19]));
        record();
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd1,0);packet("VOLUME",16'hfffe);good("VOLUME");
        expect_audio("VOLUME",450,1,1);
        mode_select("MODE-SELECT-PAGE",1'b0,4'd1,8'hff,4'd2,8'hff,8'h01,24);checked("MODE-SELECT-PAGE",4'h5);
        sense("MODE-SELECT-PAGE",4'h5,8'h26);
        mode_select("MODE-SELECT-LENGTH",1'b0,4'd1,8'hff,4'd2,8'hff,8'h0e,16);checked("MODE-SELECT-LENGTH",4'h5);
        sense("MODE-SELECT-LENGTH",4'h5,8'h1a);
        $display("PASS|ATAPI-MODE-DEFAULTS|page control 10b gives SOTC 0, channels 1 and 2, volume FFh");
        mode_select("MODE-SELECT-DEFAULT",1'b0,4'd1,8'hff,4'd2,8'hff,8'h0e,24);good("MODE-SELECT-DEFAULT");
        $display("PASS|ATAPI-AUDIO-PAGE|SOTC stops at track 3; port 0 on channel 1 at 80h, port 1 muted; bad page and length");

        // ---- 16. one sector comes late: 80 % of the time that the ring holds
        // when it asks for a sector. The sound goes on without a gap.
        m=(1<<RING_BITS)/1176+2;
        late_clocks=(((1<<RING_BITS)-1176)/2)*907;late_at=requests+m;   // 907 clocks: 0.8 of a frame
        record();
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'(m+4),0);packet("PLAY-LATE",16'hfffe);good("PLAY-LATE");
        expect_audio("PLAY-LATE",450,m+4,0);
        if(requests<=late_at)fail("PLAY-LATE","the late sector was never asked for");
        late_at=-1;
        $display("PASS|ATAPI-PLAY-LATE|ring of %0d words: a sector %0d us late leaves no gap",1<<RING_BITS,late_clocks/50);

        // ---- 17. a read ends the play
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd50,0);packet("READ-STOPS-PLAY",16'hfffe);good("READ-STOPS-PLAY");
        repeat(20000)@(negedge clk);
        read_blocks("READ-STOPS-PLAY",8'h28,7,1,16'hfffe);
        subq("READ-STOPS-PLAY",0,8'h01);if(data[1]!==8'h15)fail("READ-STOPS-PLAY",$sformatf("status %02h",data[1]));
        $display("PASS|ATAPI-PLAY-STOP|READ (10) during a play ends it");

        // ---- 18. the disc is changed for one of the other sector size in the
        // middle of a sector. The sector keeps the size it was asked for in.
        for(i=0;i<4;i++)begin
            // A read: raw to 2048 and back; then the same with a reset as well.
            m=(i%2==0) ? 0:1;hold=0;
            if(i<2)fork
                read_blocks("DISC-CHANGE-READ",8'h28,8,1,16'hfffe);
                begin wait_word("DISC-CHANGE-READ",500);insert(m[0]);end
            join else begin
                pkt12(8'h28,0,0,0,0,8'd8,0,0,8'd1,0);send_packet();
                wait_word("DISC-CHANGE-RESET",500);hold=1;insert(m[0]);
                wr(3'd7,8'h08);select1_ready();
                fork attention("DISC-CHANGE-RESET");begin repeat(4000)@(negedge clk);hold=0;end join
            end
            if(i<2)attention("DISC-CHANGE-READ");
            read_blocks("DISC-CHANGE-READ",8'h28,30+i,2,16'hfffe);
        end
        // A reset right after the change does not lose the unit attention.
        for(i=0;i<60;i++)begin
            insert(1'b1);repeat(2*i)@(negedge clk);
            if(i%2==0)wr(3'd7,8'h08);else begin ctl(8'h04);ctl(8'h00);end
            select1_ready();attention("DISC-CHANGE-THEN-RESET");
        end
        // A play: raw to 2048. The sound ends.
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd3,0);packet("DISC-CHANGE-PLAY",16'hfffe);good("DISC-CHANGE-PLAY");
        wait_word("DISC-CHANGE-PLAY",500);insert(1'b0);
        attention("DISC-CHANGE-PLAY");
        subq("DISC-CHANGE-PLAY",0,8'h01);if(data[1]!==8'h15)fail("DISC-CHANGE-PLAY",$sformatf("status %02h",data[1]));
        read_blocks("DISC-CHANGE-PLAY",8'h28,40,2,16'hfffe);
        // 2048 to raw (a 2048-byte image is not played): a play that waits for
        // a sector of the disc before.
        pkt12(8'h28,0,0,0,0,8'd8,0,0,8'd1,0);send_packet();
        wait_word("DISC-CHANGE-PLAY",500);hold=1;
        wr(3'd7,8'h08);select1_ready();insert(1'b1);attention("DISC-CHANGE-PLAY");
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd2,0);packet("DISC-CHANGE-PLAY",16'hfffe);good("DISC-CHANGE-PLAY");
        repeat(2000)@(negedge clk);
        record();hold=0;expect_audio("DISC-CHANGE-PLAY",450,2,0);
        $display("PASS|ATAPI-DISC-CHANGE-SECTOR|a sector keeps its size when the disc changes in the middle of it, read and play");

        // ---- 19. a source that does not take a request for a long time
        slow=1;
        pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd3,0);packet("REQUEST-WAITS",16'hfffe);good("REQUEST-WAITS");
        wait_request("REQUEST-WAITS",450);
        for(i=0;i<3;i++)begin
            subq("REQUEST-WAITS",0,8'h01);
            if(data[1]!==8'h11 || be32(8)!=450)fail("REQUEST-WAITS",$sformatf("status %02h at %0d",data[1],be32(8)));
        end
        // Neither a stop, a reset nor another play withdraws or changes it.
        pkt12(8'h4e,0,0,0,0,0,0,0,0,0);packet("REQUEST-WAITS",16'hfffe);good("REQUEST-WAITS");
        wait_request("REQUEST-WAITS",450);
        wr(3'd7,8'h08);select1_ready();wait_request("REQUEST-WAITS",450);
        ctl(8'h04);ctl(8'h00);select1_ready();wait_request("REQUEST-WAITS",450);
        pkt12(8'h45,0,0,0,8'h01,8'hcc,0,0,8'd2,0);packet("REQUEST-WAITS",16'hfffe);good("REQUEST-WAITS");   // LBA 460
        repeat(2000)@(negedge clk);wait_request("REQUEST-WAITS",450);
        record();slow=0;expect_audio("REQUEST-WAITS",460,2,0);
        // The request of a read is withdrawn by a reset.
        slow=1;
        pkt12(8'h28,0,0,0,0,8'd8,0,0,8'd1,0);send_packet();wait_request("REQUEST-WITHDRAWN",8);
        repeat(500)@(negedge clk);wait_request("REQUEST-WITHDRAWN",8);
        wr(3'd7,8'h08);repeat(3)@(negedge clk);
        if(sec_req_valid)fail("REQUEST-WITHDRAWN","the request of a read stays after DEVICE RESET");
        select1_ready();slow=0;
        read_blocks("REQUEST-WITHDRAWN",8'h28,12,1,16'hfffe);
        $display("PASS|ATAPI-REQUEST-WAITS|commands go on while a play waits for the image; its request stays, a read's ends with a reset");

        // ---- 20. DRQ for the packet within 50 us (IDENTIFY word 0) at 40 MHz,
        // 2000 clocks, during a play on a disc of 99 tracks. Before each
        // PACKET a play that is refused looks for a track at the other end of
        // the table; the PACKET comes about when the next sector is fetched.
        for(i=1;i<100;i++)toc[i]=entry(i!=1 && i!=99,20'((i-1)*30),20'((i-1)*30),20'((i-1)*30),i>34 ? 20'd3:20'd0);
        @(negedge clk);media_last=7'd99;media_leadout=20'd2970;media_change=1;@(negedge clk);media_change=0;
        attention("PACKET-DRQ");
        s=0;                                  // the longest time
        for(f=0;f<2;f++)begin
            m=f==0 ? 30:2910;                 // tracks 2 and 98, 14 sectors
            record();
            pkt12(8'h45,0,0,0,8'(m>>8),8'(m),0,0,8'd14,0);packet("PACKET-DRQ",16'hfffe);good("PACKET-DRQ");
            frames=0;while(frames>=nrec || (recl[frames]==0 && recr[frames]==0))begin
                if(frames<nrec)frames++;else @(negedge clk);
                if(frames>100)fail("PACKET-DRQ","no sound");
            end
            for(i=1;i<12;i++)begin
                wait_frames(frames+588*i-60);
                // A play in the data track at the other end: refused.
                pkt12(8'h45,0,0,0,f==0 ? 8'h0b:8'h00,f==0 ? 8'h7c:8'h01,0,0,8'd1,0);
                packet("PACKET-DRQ",16'hfffe);checked("PACKET-DRQ",4'h5);
                // The next sector fits in the ring from this frame on.
                wait_frames(frames+588*i+(((1<<RING_BITS)/1176+1)*1176-(1<<RING_BITS))/2-1);
                repeat(900+(i-1)*400)@(negedge clk);
                wr(3'd7,8'ha0);
                n_drq=0;while(active)begin @(negedge clk);n_drq++;if(n_drq>100000)fail("PACKET-DRQ","no DRQ");end
                if(n_drq>s)s=n_drq;
                pkt12(8'h42,0,8'h40,8'h01,0,0,0,0,8'd4,0);
                packet_rest("PACKET-DRQ");
            end
            expect_audio("PACKET-DRQ",m,14,0);
        end
        if(s>2000)fail("PACKET-DRQ",$sformatf("DRQ for the packet %0d clocks after the command, over 2000",s));
        $display("PASS|ATAPI-PACKET-DRQ|99 tracks: at most %0d clocks to the packet DRQ (%0d ns at 40 MHz), no gap in the sound",s,s*25);
        // ---- 21. the disc is changed for one of 2048-byte blocks during a
        // play: point 0 while the request of an audio sector waits, point 1
        // in the middle of the sector.
        for(m=0;m<2;m++)begin
            pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd50,0);
            slow=m==0;
            packet("PLAY-CHANGE",16'hfffe);good("PLAY-CHANGE");
            i=0;while(!(m==0 ? sec_req_valid:mstate==2'd2 && midx==11'd500))begin
                @(negedge clk);i++;if(i>4_000_000)fail("PLAY-CHANGE",$sformatf("point %0d never came",m));
            end
            hold=1;
            media_raw=0;media_last=7'd1;media_leadout=BLOCKS;media_change=1;@(negedge clk);media_change=0;
            tur("PLAY-CHANGE");checked("PLAY-CHANGE",4'h6);sense("PLAY-CHANGE",4'h6,8'h28);
            fork
                read_blocks("PLAY-CHANGE",8'h28,20+m,2,16'hfffe);
                begin repeat(4000)@(negedge clk);slow=0;hold=0;end
            join
            if(mstate!=2'd0)fail("PLAY-CHANGE","the disc model is still busy after the read");
            subq("PLAY-CHANGE",0,8'h01);if(data[1]!==8'h15)fail("PLAY-CHANGE",$sformatf("status %02h",data[1]));
            @(negedge clk);media_raw=1;media_last=7'd4;media_leadout=20'd1600;media_change=1;@(negedge clk);media_change=0;
            tur("PLAY-CHANGE");checked("PLAY-CHANGE",4'h6);sense("PLAY-CHANGE",4'h6,8'h28);
            record();
            pkt12(8'h45,0,0,0,8'h01,8'hc2,0,0,8'd1,0);packet("PLAY-CHANGE",16'hfffe);good("PLAY-CHANGE");
            expect_audio("PLAY-CHANGE",450,1,0);
        end
        $display("PASS|ATAPI-PLAY-CHANGE|a disc of 2048-byte blocks during a play, with the request waiting and in the sector");
        $display("PASS|ATAPI|all checks");
        $finish;
    end
    initial begin #3000ms;$display("FAIL|TIMEOUT|bench did not finish");$fatal(1,"timeout");end
endmodule
