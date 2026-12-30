// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit). See LICENSE.
// Comparison of palim_cdrom_atapi (0) and palim_cdrom_atapi_small (1): the
// same host accesses and the same discs, random commands with legal and
// illegal fields, aborted transfers, resets and disc changes, also during a
// play. Whenever both drives are out of BSY their registers, data words,
// interrupts and settings must be equal; the audio frames are compared one by
// one. Only the time a command takes may differ. Prints FAIL|COMPARE|... and
// stops at the first difference.
// Plusargs: +seed=N +steps=N +trace
`timescale 1ns/1ps
module palim_cdrom_atapi_compare_tb;
    parameter integer CLOCK_HZ=10_000_000;   // low, so that a second of sound is short
    parameter integer DEVICE=1;
    parameter integer SHADOW=0;
    parameter integer RING_BITS=11;

    reg clk=0;always #5 clk=~clk;
    reg reset=1,host_reset=0;
    reg [1:0] valid=0;reg write=0,cs0=0,cs1=0;reg [2:0] address=0;reg [15:0] wdata=0;
    wire [1:0] ready,rsp_valid,rsp_float,rsp_d7,iocs16,intrq,intrq_enable,active;
    wire [15:0] rdata[0:1];
    reg media_present=0,media_change=0,media_raw=0;reg [19:0] media_leadout=0;reg [6:0] media_last=1;
    wire [1:0] sec_req_valid,sec_rd_ready,sec_done_ready;wire [19:0] sec_req_lba[0:1];
    reg [1:0] sec_rd_valid=0,sec_done_valid=0,sec_done_error=0;reg [15:0] sec_rd_data[0:1];
    wire [1:0] sec_req_ready;
    wire [6:0] toc_addr[0:1];reg [80:0] toc_q[0:1];
    wire [1:0] audio_valid;wire signed [15:0] audio_left[0:1],audio_right[0:1];

`define PORTS(N) .clk(clk),.reset(reset),.host_reset(host_reset),.valid(valid[N]),.ready(ready[N]), \
        .write(write),.cs0(cs0),.cs1(cs1),.address(address),.wdata(wdata),.rsp_valid(rsp_valid[N]), \
        .rsp_ready(1'b1),.rdata(rdata[N]),.rsp_float(rsp_float[N]),.rsp_d7_float(rsp_d7[N]), \
        .iocs16(iocs16[N]),.intrq(intrq[N]),.intrq_enable(intrq_enable[N]),.active(active[N]), \
        .media_present(media_present),.media_change(media_change),.media_raw(media_raw), \
        .media_last_track(media_last),.media_leadout(media_leadout),.toc_addr(toc_addr[N]),.toc_data(toc_q[N]), \
        .sec_req_valid(sec_req_valid[N]),.sec_req_ready(sec_req_ready[N]),.sec_req_lba(sec_req_lba[N]), \
        .sec_rd_valid(sec_rd_valid[N]),.sec_rd_ready(sec_rd_ready[N]),.sec_rd_data(sec_rd_data[N]), \
        .sec_done_valid(sec_done_valid[N]),.sec_done_ready(sec_done_ready[N]),.sec_done_error(sec_done_error[N]), \
        .audio_valid(audio_valid[N]),.audio_left(audio_left[N]),.audio_right(audio_right[N])
    palim_cdrom_atapi #(.CLOCK_HZ(CLOCK_HZ),.DEVICE(DEVICE),.SHADOW_DEVICE1(SHADOW),.POWER_ON_US(20),.RESET_US(4),.AUDIO_RING_BITS(RING_BITS))
        d0(`PORTS(0));
    palim_cdrom_atapi_small #(.CLOCK_HZ(CLOCK_HZ),.DEVICE(DEVICE),.SHADOW_DEVICE1(SHADOW),.POWER_ON_US(20),.RESET_US(4),.AUDIO_RING_BITS(RING_BITS))
        d1(`PORTS(1));

    integer steps=2000,seed=1;reg trace=0;
    integer cyc=0;always @(posedge clk)cyc<=cyc+1;
    string what="start";
    task automatic fail(input string text);
        $display("FAIL|COMPARE|seed %0d step %0d clock %0d|%s|%s",seed,step,cyc,what,text);
        if($test$plusargs("dump"))begin
            $display("pc %0d acc %05h ptr %0d es %0d idx %0d to_ring %0d silent %0d ring %0d want %0d playing %0d ms %0d d0: af %0d play %0d fetch %0d end %0d frame %0d",
                d1.pc,d1.acc,d1.ptr,d1.es,d1.idx,d1.to_ring,d1.silent,d1.ring_sectors,d1.play_want,d1.playing,disc[1].ms,d0.af,d0.play_lba,d0.fetch_lba,d0.end_lba,d0.frame);
            for(int k=509;k<575;k++)$write("%0d:%0d ",k,d1.data_ram.mem[k]);
            $display("");
        end
        $fatal(1,"difference");
    endtask
    integer step=0;
    function automatic integer rnd(input integer n);rnd=int'($urandom()%n);endfunction

    // ------------------------------------------------------------ discs
    reg [80:0] toc[0:127];
    always @(posedge clk)begin toc_q[0]<=toc[toc_addr[0]];toc_q[1]<=toc[toc_addr[1]];end
    reg errors_on=0;
    function automatic [15:0] word_of(input [19:0] s,input [10:0] i);
        reg [31:0] h;
        h=({12'd0,s}*32'h9e3779b1)^({21'd0,i}*32'h85ebca6b);h=h^(h>>15);word_of=h[15:0];
    endfunction
    function automatic reg bad(input [19:0] s);bad=errors_on && (({12'd0,s}*32'h9e3779b1)>>27)==0;endfunction
    // The clocks a request waits until it is taken: the same in both drives.
    reg slow_on=0;integer late=0;
    function automatic integer delay(input [19:0] s);
        reg [31:0] h;
        h=({12'd0,s}*32'h85ebca6b);h=h^(h>>13);delay=slow_on && h[1:0]!=0 ? int'(h[14:2]):0;
    endfunction
    // Every sector has to be taken to its end, in the format it was asked for.
    integer still=0;                      // clocks without a request or a sector in either drive
    always @(posedge clk)still<=sec_req_valid==0 && disc[0].ms==0 && disc[1].ms==0 && d0.af==0 && d1.es==0 ? still+1:0;
    genvar g;
    generate for(g=0;g<2;g=g+1)begin:disc
        reg [1:0] ms=0;reg [19:0] s=0;reg [10:0] i=0;integer w=0,held=0;reg raw=0,err=0;
        assign sec_req_ready[g]=ms==0 && sec_req_valid[g] && held>=delay(sec_req_lba[g]);
        always @(posedge clk)begin
            held<=sec_req_valid[g] && ms==0 ? held+1:0;
            if(sec_req_valid[g] && ms!=0)fail($sformatf("drive %0d: a request during the sector before it",g));
            if(sec_req_valid[g] && held==1)late<=late+1;
            case(ms)
                2'd0:if(sec_req_ready[g])begin s<=sec_req_lba[g];i<=0;w<=10+int'(sec_req_lba[g][4:0]);raw<=media_raw;err<=bad(sec_req_lba[g]);ms<=1;end
                2'd1:if(w==0)begin sec_rd_valid[g]<=1;sec_rd_data[g]<=word_of(s,0);ms<=2;end else w<=w-1;
                2'd2:if(sec_rd_ready[g] && sec_rd_valid[g])begin
                    if(i==(raw ? 11'd1175:11'd1023))begin sec_rd_valid[g]<=0;sec_done_valid[g]<=1;sec_done_error[g]<=err;ms<=3;end
                    else begin i<=i+1;sec_rd_data[g]<=word_of(s,i+11'd1);end
                end
                2'd3:if(sec_done_ready[g])begin sec_done_valid[g]<=0;ms<=0;end
            endcase
        end
    end endgenerate

    integer mid_changes=0;
    // Both drives in the middle of the same sector. 0: it did not come.
    task automatic mid_sector(output reg ok);
        integer n;n=0;ok=0;
        while(!ok && n<200000)begin
            @(negedge clk);n++;
            ok=disc[0].ms==2 && disc[1].ms==2 && disc[0].s==disc[1].s && disc[0].i>50 && disc[1].i>50 && disc[0].i<900 && disc[1].i<900;
        end
    endtask
    task automatic new_disc();
        integer t,l,idx,off,n,kind;reg a;
        // Also in the middle of a sector, but not while a request waits or
        // drive 0 is about to make one for a play: it takes the sector of a
        // play to be a raw one.
        while(sec_req_valid!=0 || d0.af==d0.AF_LOOK)@(negedge clk);
        if(disc[0].ms!=0 || disc[1].ms!=0)mid_changes++;
        kind=rnd(10);
        media_present=kind!=0;media_raw=kind>3;errors_on=rnd(3)==0;slow_on=rnd(2)==0;
        n=rnd(4)==0 ? 99:rnd(3)==0 ? 1:1+rnd(12);
        l=rnd(8)==0 ? rnd(200):0;off=0;
        for(t=1;t<=n;t=t+1)begin
            a=(media_raw || rnd(20)==0) && (kind==9 || rnd(3)!=0 || (kind==8 && t!=1));
            idx=l+(rnd(3)==0 ? 1+rnd(6):0);
            if(rnd(2)==0)begin toc[t]={a,20'(l),20'(l),20'(idx),20'(off)};end
            else begin off=off+idx-l;toc[t]={a,20'(l),20'(idx),20'(idx),20'(off)};end
            l=idx+(rnd(12)==0 ? 1000+rnd(40000/n):1+rnd(12));
        end
        media_last=7'(n);media_leadout=20'(l);
        media_change=1;@(negedge clk);media_change=0;
    endtask

    // ------------------------------------------------------------ sound
    // Every frame played, with the number of its play and the port settings.
    typedef struct packed {logic [15:0] play;logic [23:0] ports;logic [15:0] l,r;} frame_t;
    frame_t q0[$],q1[$];
    reg [15:0] play0=0,play1=0;reg stopped1=1;integer heard=0,tail=0,tail_max=0,settings=0;
    function automatic [11:0] port_of(input [3:0] s,input [7:0] v);
        reg [9:0] gain;
        gain=v==8'hff ? 10'd256:{2'b00,v};
        port_of={s[1:0],s==4'd3 ? gain:10'(gain<<1)};
    endfunction
    wire [23:0] ports0={port_of(d0.sel0,d0.vol0),port_of(d0.sel1,d0.vol1)};
    wire [23:0] ports1={d1.sel0,d1.gain0,d1.sel1,d1.gain1};
    // The settings in force when the frame was scaled.
    reg done0=0;reg [23:0] used0=0,used1=0;reg moved1=0;
    always @(posedge clk)begin
        if(d0.state==d0.S_PCHK && d0.step==5'd5)play0<=play0+1;
        if(d1.audio_stop)stopped1<=1;
        if(d1.out_audio && d1.ob[0] && stopped1)begin play1<=play1+1;stopped1<=0;end
        done0<=d0.o_st==3'd4 && d0.o_have && d0.pstate==d0.P_PLAY;
        used0<=ports0;
        if(d1.o_st[3])used1<=ports1;
        if(d1.o_st[4])moved1<=used1!=ports1;
        if(done0)q0.push_back('{play0,used0,audio_left[0],audio_right[0]});
        if(d1.frame_done)q1.push_back('{play1,moved1 ? ~used1:used1,audio_left[1],audio_right[1]});
        // A play that is stopped may end a few frames apart.
        while(q0.size()!=0 && q1.size()!=0)begin
            if(q0[0].play!=q1[0].play)begin
                if(q0[0].play<q1[0].play)void'(q0.pop_front());else void'(q1.pop_front());
                tail=tail+1;if(tail>tail_max)tail_max=tail;
                if(tail>60)fail($sformatf("a play is %0d frames longer in one drive",tail));
            end else begin
                tail=0;
                if(q0[0].ports!=q1[0].ports)settings=settings+1;
                else if(q0[0].l!=q1[0].l || q0[0].r!=q1[0].r)
                    fail($sformatf("audio frame %0d: %04h %04h and %04h %04h",heard,q0[0].l,q0[0].r,q1[0].l,q1[0].r));
                heard=heard+1;
                void'(q0.pop_front());void'(q1.pop_front());
            end
        end
        if(q0.size()>80 || q1.size()>80)
            if((q0.size()>80 && play1==q0[0].play && !stopped1) || (q1.size()>80 && play0==q1[0].play && d0.pstate!=0))
                fail($sformatf("one drive plays, the other not: %0d and %0d frames waiting",q0.size(),q1.size()));
    end

    // ------------------------------------------------------------- host
    reg [15:0] q[0:1];reg [1:0] fl;
    integer t_start[0:1];
    task automatic access(input w,input c0,input c1,input [2:0] a,input [15:0] d);
        reg [1:0] got;
        @(negedge clk);
        while(ready!=2'b11)@(negedge clk);
        write=w;cs0=c0;cs1=c1;address=a;wdata=d;valid=2'b11;
        @(negedge clk);valid=0;got=0;
        while(got!=2'b11)begin
            if(rsp_valid[0] && !got[0])begin q[0]=rdata[0];fl[0]=rsp_float[0];if(rsp_d7[0]!=rsp_float[0])fail("DD7 float");got[0]=1;end
            if(rsp_valid[1] && !got[1])begin q[1]=rdata[1];fl[1]=rsp_float[1];if(rsp_d7[1]!=rsp_float[1])fail("DD7 float");got[1]=1;end
            if(got!=2'b11)@(negedge clk);
        end
    endtask
    task automatic same(input string name);
        if(q[0]!==q[1] || fl[0]!==fl[1])fail($sformatf("%s: %04h (float %0d) and %04h (float %0d)",name,q[0],fl[0],q[1],fl[1]));
    endtask
    task automatic wr(input [2:0] a,input [7:0] d);access(1,1,0,a,{8'($urandom()),d});endtask
    integer lat[0:1],lat_max[0:1],lat_sum[0:1],lat_n=0;string lat_what;
    integer op_max[0:255],op_max0[0:255];
    // Both drives out of BSY; the clocks each took.
    task automatic settle(input integer op);
        integer n,c0;reg [1:0] b;reg poll;
        n=0;lat[0]=0;lat[1]=0;c0=cyc;poll=rnd(3)==0;
        while(active!=0)begin
            if(poll && rnd(4)==0)begin
                // While BSY every register reads as status; drive 1 also has to
                // give way to the host while it takes a sector.
                b=active;
                if(rnd(2)==0)access(0,0,1,3'd6,0);else access(0,1,0,3'(1+rnd(6)),0);
                for(int d=0;d<2;d=d+1)if(b[d] && active[d] && !fl[d] && q[d][7:0]!=8'h80 && !SHADOW)
                    fail($sformatf("drive %0d reads %02h while BSY",d,q[d][7:0]));
            end else @(negedge clk);
            n=cyc-c0;
            if(active[0])lat[0]=n;if(active[1])lat[1]=n;
            if(n>400000)fail($sformatf("BSY never ends: %b",active));
        end
        if(op>=0)begin
            if(lat[1]>op_max[op])op_max[op]=lat[1];
            if(lat[0]>op_max0[op])op_max0[op]=lat[0];
        end
        repeat(2)@(negedge clk);
    endtask
    // All that the host can see without moving data.
    task automatic look(input string at,input reg clear);
        integer a;
        if(intrq!=2'b00 && intrq!=2'b11)fail({at,": INTRQ differs"});
        if(intrq_enable!=2'b00 && intrq_enable!=2'b11)fail({at,": INTRQ enable differs"});
        access(0,0,1,3'd6,0);same({at,": alternate status"});
        for(a=1;a<7;a=a+1)begin access(0,1,0,3'(a),0);same($sformatf("%s: register %0d",at,a));end
        if(iocs16!=2'b00 && iocs16!=2'b11)fail({at,": IOCS16 differs"});
        if(rnd(8)==0)begin access(0,0,1,3'd7,0);same({at,": 3F7h"});end
        if(clear)begin
            access(0,1,0,3'd7,0);same({at,": status"});
            if(intrq!=0)fail({at,": INTRQ after the status read"});
        end
    endtask
    // A play is not near a sector's end or the next sector's fetch, where the
    // drives may be on different sides: an unreadable sector ends the play
    // when it is fetched, and one drive may start a play later.
    integer frame1=0;
    always @(posedge clk)
        if(d1.audio_stop || d1.sector_heard)frame1<=0;else if(d1.frame_done)frame1<=frame1+1;
    localparam integer FETCH=(((1<<RING_BITS)/1176+1)*1176-(1<<RING_BITS))/2;   // the frame at which the next sector fits
    function automatic reg calm(input integer f);calm=f>8 && f<480 && !(f>FETCH-20 && f<FETCH+60);endfunction
    task automatic quiet();
        integer n;n=0;
        // (A disc of 2048-byte blocks has no sound to play.)
        while(media_raw && (((d0.pstate!=0 || d1.playing) && still<8000) || ((d0.pstate==d0.P_PLAY || d1.playing) &&
              !(calm(int'(d0.frame)) && calm(frame1)))))begin @(negedge clk);n++;if(n>2000000)fail("a play does not move");end
        repeat(4)@(negedge clk);
    endtask

    reg [7:0] pk[0:11];reg [15:0] limit;
    function automatic [31:0] some_lba();
        integer t;
        case(rnd(12))
            0:some_lba=$urandom();
            1:some_lba=32'hffffffff;
            2:some_lba={12'd0,media_leadout}+32'(rnd(5))-32'd2;
            3:some_lba=32'(rnd(20));
            4:some_lba=32'd1<<rnd(32);
            5:some_lba=32'($urandom()%(media_leadout+1));
            default:begin t=1+rnd(int'(media_last));some_lba={12'd0,(rnd(2)==0 ? toc[t][79:60]:toc[t][39:20])}+32'(rnd(5))-32'(rnd(2));end
        endcase
    endfunction
    function automatic [23:0] msf_of(input [31:0] l);
        integer f;f=int'(l[19:0])+150;msf_of={8'(f/4500),8'((f%4500)/75),8'(f%75)};
    endfunction
    function automatic [15:0] some_length();
        case(rnd(10))
            0:some_length=0;1:some_length=1;2:some_length=16'(rnd(40));3:some_length=16'(rnd(900));
            4:some_length=16'hffff;5:some_length=16'($urandom());6:some_length=16'd4;7:some_length=16'd255;
            default:some_length=16'd12+16'(rnd(60));
        endcase
    endfunction
    integer made[0:255];integer asc_n[0:255];
    task automatic make_packet();
        integer i,t;reg [31:0] l,e;reg [7:0] ops[0:18];
        ops='{8'h00,8'h03,8'h12,8'h1b,8'h1e,8'h25,8'h28,8'ha8,8'h2b,8'h42,8'h43,8'h45,8'h47,8'h4b,8'h4e,8'h55,8'h5a,8'h45,8'h42};
        for(i=0;i<12;i=i+1)pk[i]=rnd(6)==0 ? 8'($urandom()):8'h00;
        pk[0]=rnd(25)==0 ? 8'($urandom()):ops[rnd(19)];
        // A play in progress is mostly left alone.
        if(d0.pstate!=0 && rnd(5)!=0)case(rnd(7))0,1:pk[0]=8'h42;2:pk[0]=8'h4b;3:pk[0]=8'h43;4:pk[0]=8'h55;5:pk[0]=8'h5a;default:pk[0]=8'h03;endcase
        if(d0.ua && rnd(3)!=0)pk[0]=8'h03;
        l=some_lba();
        case(pk[0])
            8'h03,8'h12:pk[4]=8'(some_length());
            8'h1b,8'h1e:pk[4]=8'(rnd(4));
            8'h28,8'h2b,8'h45,8'ha8:begin
                {pk[2],pk[3],pk[4],pk[5]}=l;
                {pk[7],pk[8]}=pk[0]==8'h45 && rnd(4)!=0 ? 16'(1+rnd(30)):rnd(10)==0 ? some_length():16'(rnd(5));
                if(pk[0]==8'ha8){pk[6],pk[7],pk[8],pk[9]}=rnd(10)==0 ? $urandom():rnd(10)==0 ? 32'd1<<rnd(32):32'(rnd(4));
            end
            8'h47:begin
                e=rnd(8)==0 ? some_lba():l+32'(rnd(20));
                {pk[3],pk[4],pk[5]}=rnd(6)==0 ? 24'hffffff:rnd(10)==0 ? 24'($urandom()):msf_of(l);
                {pk[6],pk[7],pk[8]}=rnd(10)==0 ? 24'($urandom()):msf_of(e);
            end
            8'h42:begin
                pk[1]=8'(rnd(4));pk[2]=rnd(5)==0 ? 8'h00:8'h40;pk[3]=rnd(8)==0 ? 8'($urandom()):8'(rnd(3)==0 ? rnd(5):1);
                pk[6]=rnd(6)==0 ? 8'(rnd(20)):8'h00;{pk[7],pk[8]}=some_length();
            end
            8'h43:begin
                pk[1]=8'(rnd(4));pk[2]=rnd(6)==0 ? 8'($urandom()):8'h00;
                pk[6]=rnd(3)==0 ? 8'haa:rnd(2)==0 ? 8'h00:8'(rnd(int'(media_last)+2));
                {pk[7],pk[8]}=some_length();pk[9]=rnd(4)==0 ? 8'($urandom()):8'h00;
            end
            8'h4b:pk[8]=8'(rnd(4));
            8'h55:begin pk[1]=rnd(10)==0 ? 8'h11:8'h10;pk[7]=rnd(15)==0 ? 8'h01:8'h00;pk[8]=rnd(3)==0 ? 8'(rnd(70)):8'd24;end
            8'h5a:begin
                case(rnd(7))0:pk[2]=8'h01;1:pk[2]=8'h0d;2,3:pk[2]=8'h0e;4:pk[2]=8'h2a;5:pk[2]=8'h3f;default:pk[2]=8'($urandom());endcase
                pk[2][7:6]=2'(rnd(4));{pk[7],pk[8]}=some_length();
            end
            default:;
        endcase
        // A play that is accepted: from an audio track, a few sectors.
        if(media_present && media_raw && !d0.ua && d0.pstate==0 && rnd(5)==0)begin
            t=1+rnd(int'(media_last));
            for(i=0;i<99 && !toc[t][80];i=i+1)t=t==int'(media_last) ? 1:t+1;
            l={12'd0,toc[t][79:60]}+32'(rnd(4));
            pk[1]=0;
            if(rnd(2)==0)begin pk[0]=8'h45;{pk[2],pk[3],pk[4],pk[5]}=l;{pk[7],pk[8]}=16'(1+rnd(6));end
            else begin pk[0]=8'h47;{pk[3],pk[4],pk[5]}=msf_of(l);{pk[6],pk[7],pk[8]}=msf_of(l+32'(1+rnd(6)));end
        end
        // A read that is accepted, from a data track.
        if(media_present && !d0.ua && d0.pstate==0 && rnd(6)==0)begin
            t=1+rnd(int'(media_last));
            for(i=0;i<99 && toc[t][80];i=i+1)t=t==int'(media_last) ? 1:t+1;
            l={12'd0,toc[t][39:20]}+32'(rnd(2));e=32'(1+rnd(4));
            for(i=0;i<12;i=i+1)pk[i]=0;
            pk[0]=rnd(2)==0 ? 8'h28:8'ha8;{pk[2],pk[3],pk[4],pk[5]}=l;
            if(pk[0]==8'h28)pk[8]=e[7:0];else pk[9]=e[7:0];
        end
        case(rnd(12))
            0:limit=16'd0;1:limit=16'd1;2:limit=16'd2+16'(rnd(12));3:limit=16'd512;4:limit=16'd2048;5:limit=16'd2047+16'(rnd(4));
            6:limit=16'hffff;7:limit=16'($urandom());default:limit=16'hfffe;
        endcase
    endtask

    // MODE SELECT parameter list, mostly a valid one.
    reg [15:0] list[0:127];
    task automatic make_list();
        integer i;
        for(i=0;i<128;i=i+1)list[i]=0;
        list[0]=16'($urandom());list[4]={8'h0e,2'($urandom()),6'h0e};list[5]=16'($urandom());list[7]=16'h4b00;
        list[8]={rnd(3)==0 ? 8'hff:8'($urandom()),8'(rnd(4))};list[9]={rnd(3)==0 ? 8'hff:8'($urandom()),8'(rnd(4))};
        if(rnd(3)==0)begin i=rnd(12);list[i]=list[i]^(16'd1<<rnd(16));end
    endtask

    // Ends whatever runs; both drives wait for the host (or idle).
    // busy: they may have been at different points of a command.
    integer aborts[0:5];
    task automatic interrupt_it(input reg busy);
        integer k;
        k=busy ? rnd(3):rnd(5);aborts[k]++;
        case(k)
            0:begin what={what," + SRST"};access(1,0,1,3'd6,16'h0004);repeat(rnd(40))@(negedge clk);access(1,0,1,3'd6,16'h0000);end
            1:begin what={what," + DEVICE RESET"};wr(3'd7,8'h08);end
            2:begin what={what," + hard reset"};@(negedge clk);host_reset=1;repeat(1+rnd(5))@(negedge clk);host_reset=0;end
            3:begin what={what," + disc change"};new_disc();end
            default:what={what," + new command"};
        endcase
        if(busy)repeat(3)@(negedge clk);
        settle(-1);
        if(busy)begin
            // One drive may have finished the command: start both again from
            // the same state.
            @(negedge clk);host_reset=1;@(negedge clk);host_reset=0;
            settle(-1);
            new_disc();
            while(still<8000)@(negedge clk);
            // The sense data of a command that ended is discarded.
            selected();
            for(k=0;k<12;k=k+1)pk[k]=0;
            limit=16'hfffe;pk[0]=8'h00;quick();
            q0.delete();q1.delete();play0=100+play0;play1=play0;
        end
        selected();
        look("after the interruption",1);
    endtask
    // A packet command whose data is not looked at.
    task automatic quick();
        integer i;
        wr(3'd1,0);wr(3'd4,limit[7:0]);wr(3'd5,limit[15:8]);wr(3'd7,8'ha0);settle(-1);
        for(i=0;i<6;i=i+1)access(1,1,0,3'd0,{pk[2*i+1],pk[2*i]});
        settle(-1);access(0,1,0,3'd7,0);
    endtask
    task automatic selected();
        wr(3'd6,DEVICE!=0 ? 8'hb0:8'ha0);
    endtask

    integer goods=0,checks=0,words=0,cut;reg [7:0] seen[0:255];integer blocks_seen;reg kindread;
    // One packet command from start to end, or cut somewhere.
    task automatic packet();
        integer i,n,op,cutat;reg cutting,met;reg [15:0] st;
        make_packet();op=int'(pk[0]);made[op]++;
        what=$sformatf("packet %02h %02h %02h %02h %02h %02h %02h %02h %02h %02h limit %04h",pk[0],pk[1],pk[2],pk[3],pk[4],pk[5],pk[6],pk[7],pk[8],pk[9],limit);
        if(trace)$display("%0d %0d %s present %0d raw %0d last %0d leadout %0d play %0d",step,cyc,what,media_present,media_raw,media_last,media_leadout,d0.pstate);
        cutting=rnd(12)==0;cutat=rnd(6);
        wr(3'd1,rnd(40)==0 ? 8'h01:8'h00);wr(3'd4,limit[7:0]);wr(3'd5,limit[15:8]);
        if(rnd(4)==0)wr(3'd2,8'($urandom()));
        wr(3'd7,8'ha0);
        if(cutting && cutat==0)begin repeat(rnd(300))@(negedge clk);interrupt_it(1);return;end
        settle(256-1);
        if(lat[1]>50*(40))fail($sformatf("DRQ for the packet after %0d clocks, over 50 us at 40 MHz",lat[1]));
        look("packet DRQ",0);
        if(rnd(20)==0)begin access(0,1,0,3'd0,0);same("data register read in the packet phase");end
        quiet();
        for(i=0;i<6;i=i+1)begin
            if(cutting && cutat==1 && i==3)begin interrupt_it(0);return;end
            access(1,1,0,3'd0,{pk[2*i+1],pk[2*i]});
        end
        if(cutting && cutat==2)begin repeat(rnd(1500))@(negedge clk);interrupt_it(1);return;end
        blocks_seen=0;kindread=pk[0]==8'h28 || pk[0]==8'ha8;
        // The disc changes in the middle of the first sector of a read.
        if(kindread && rnd(5)==0)begin
            repeat(20)@(negedge clk);
            met=0;while(active==2'b11 && !met)begin
                @(negedge clk);
                met=disc[0].ms==2 && disc[1].ms==2 && disc[0].s==disc[1].s && disc[0].i<900 && disc[1].i<900;
            end
            if(met)begin what={what," + disc change in the sector"};new_disc();end
        end
        forever begin
            settle(blocks_seen>0 && kindread ? 254:op);
            if(rnd(6)==0)repeat(rnd(2000))@(negedge clk);
            look("after BSY",1);
            st=q[0];
            if(!st[3])begin
                access(0,1,0,3'd1,0);
                if(st[0])begin checks++;asc_n[d0.sense_asc]++;end else goods++;
                break;
            end
            blocks_seen++;
            access(0,1,0,3'd2,0);i=int'(q[0][2:0]);
            access(0,1,0,3'd4,0);n=int'(q[0][7:0]);access(0,1,0,3'd5,0);n=n+256*int'(q[0][7:0]);
            n=(n+1)/2;
            if(rnd(10)==0)begin
                // The host may write the registers while DRQ is set.
                wr(3'd4,8'($urandom()));wr(3'd2,8'($urandom()));wr(3'd1,8'h00);
            end
            if((cutting && cutat>=3 && rnd(2)==0) || blocks_seen>1400 || words>words_stop)begin
                if(i==2)for(i=rnd(n);i>0;i=i-1)begin access(0,1,0,3'd0,0);same("data word");end
                quiet();interrupt_it(0);return;
            end
            if(i[1:0]==2'd0)begin
                make_list();
                for(i=0;i<n;i=i+1)access(1,1,0,3'd0,list[i]);
            end else for(i=0;i<n;i=i+1)begin
                if(rnd(200)==0)access(1,1,0,3'd0,16'hdead);   // not taken
                if(rnd(60)==0)begin access(0,0,1,3'd6,0);same("alternate status in the data");end
                access(0,1,0,3'd0,0);same($sformatf("data word %0d of block %0d",i,blocks_seen));words++;
            end
        end
        if(rnd(10)==0)begin access(0,1,0,3'd0,0);same("data register after the end");end
        if(ports0!=ports1)fail($sformatf("port settings %06h and %06h",ports0,ports1));
    endtask
    integer words_stop=2_000_000_000;

    task automatic ata();
        integer i,n;reg [7:0] c;
        case(rnd(14))
            0,1:c=8'ha1;2:c=8'hec;3:c=8'h20;4:c=8'h90;5,6:c=8'hef;7:c=8'he0+8'(rnd(7));8:c=8'he5;9:c=8'he5;10:c=8'he0;
            11:c=8'h08;12:c=8'($urandom());default:c=8'h00;
        endcase
        if(c==8'ha0)c=8'h00;
        what=$sformatf("ATA %02h",c);
        if(trace)$display("%0d %0d %s",step,cyc,what);
        case(rnd(5))0:wr(3'd1,8'h66);1:wr(3'd1,8'hcc);2:wr(3'd1,8'($urandom()));default:wr(3'd1,8'h03);endcase
        wr(3'd2,rnd(4)==0 ? 8'($urandom()):8'(rnd(12)));
        wr(3'd4,8'($urandom()));
        wr(3'd7,c);settle(-1);
        if(c==8'h90 || rnd(3)==0)selected();
        look("ATA command",1);
        if(q[0][3])begin
            n=rnd(5)==0 ? rnd(256):256;
            for(i=0;i<n;i=i+1)begin access(0,1,0,3'd0,0);same($sformatf("IDENTIFY word %0d",i));end
            if(n!=256)begin quiet();interrupt_it(0);end
            else begin access(0,0,1,3'd6,0);same("status after IDENTIFY");look("after IDENTIFY",1);end
        end
    endtask

    integer i;
    initial begin
        for(i=0;i<128;i=i+1)toc[i]=0;
        for(i=0;i<256;i=i+1)begin made[i]=0;asc_n[i]=0;op_max[i]=0;op_max0[i]=0;end
        for(i=0;i<6;i=i+1)aborts[i]=0;
        void'($value$plusargs("seed=%d",seed));void'($value$plusargs("steps=%d",steps));
        trace=$test$plusargs("trace");
        void'($urandom(seed));
        repeat(4)@(negedge clk);reset=0;
        repeat(4)@(negedge clk);
        settle(-1);selected();look("power on",1);
        for(step=0;step<steps;step=step+1)begin
            quiet();
            if(d0.pstate==1 && rnd(3)==0)begin repeat(rnd(400000))@(negedge clk);quiet();end
            case(rnd(40))
                0:begin what="disc change";new_disc();end
                1,2:ata();
                3:begin what="nIEN";access(1,0,1,3'd6,{8'($urandom()),8'(rnd(2)<<1)});look("nIEN",0);end
                4:begin
                    what="other device";
                    wr(3'd6,DEVICE!=0 ? 8'ha0:8'hb0);look("other device",0);
                    access(0,1,0,3'd7,0);same("other device: status");
                    if(rnd(2)==0)begin wr(3'd7,8'ha1);repeat(3000)@(negedge clk);end
                    if(rnd(4)==0)begin wr(3'd7,8'h90);settle(-1);end
                    selected();look("device selected",1);
                end
                5:begin what="wait";repeat(rnd(400000))@(negedge clk);end
                6:begin what="idle";interrupt_it(0);end
                7:if(d0.pstate==1)begin
                    reg met;
                    what="disc change in a sector of a play";mid_sector(met);
                    if(met)begin new_disc();repeat(300)@(negedge clk);look("after the disc change",1);end
                end
                default:begin packet();if(rnd(40)==0)repeat(rnd(100000))@(negedge clk);end
            endcase
        end
        what="end";
        $display("PASS|COMPARE|seed %0d: %0d steps, %0d good, %0d with CHECK CONDITION, %0d data words, %0d audio frames (%0d at a change of settings, last %0d of a stopped play), interruptions %0d SRST %0d DEVICE RESET %0d hard %0d disc %0d command, %0d disc changes in a sector, %0d requests that waited",
            seed,steps,goods,checks,words,heard,settings,tail_max,aborts[0],aborts[1],aborts[2],aborts[3],aborts[4],mid_changes,late);
        for(i=0;i<256;i=i+1)if(op_max[i]!=0 && (made[i]>5 || i>=254))
            $display("LATENCY|%s %02h|%0d times|longest BSY in clocks: %0d and %0d",i==255 ? "PACKET DRQ":i==254 ? "next DRQ block of a READ":"packet",i,made[i],op_max0[i],op_max[i]);
        $write("SENSE|codes met:");
        for(i=0;i<256;i=i+1)if(asc_n[i]!=0)$write(" %02h:%0d",i,asc_n[i]);
        $display("");
        $finish;
    end
endmodule
