// self-checking testbench for serial_top v3 (framed binary-safe link + probe array)
`timescale 1ns/1ps
module xdma_tb;
    localparam BITCLKS = 8;
    localparam TBIT    = BITCLKS * 20;      // 160 ns

    reg        clk, uart_rx_i;
    wire       uart_tx_o;
    wire [7:0] led;

    serial_top #(.PORCLKS(30), .BITCLKS(8)) dut (
        .clk(clk), .uart_rx(uart_rx_i), .uart_tx(uart_tx_o), .led(led)
    );

    always #10 clk = ~clk;

    // ---------------- background receiver ----------------
    reg [7:0] q [0:255];
    integer   qh, qt, kk;
    reg [7:0] tmp;

    always @(negedge uart_tx_o) begin
        #(TBIT + TBIT / 2);
        for (kk = 0; kk < 8; kk = kk + 1) begin
            tmp[kk] = uart_tx_o;
            #(TBIT);
        end
        q[qt % 256] = tmp;
        qt = qt + 1;
    end

    task getc;
        output [7:0] d;
        begin
            while (qh == qt) #(TBIT);
            d  = q[qh % 256];
            qh = qh + 1;
        end
    endtask

    // ---------------- transmitter ----------------
    task tx_byte;
        input [7:0] d;
        integer i;
        begin
            uart_rx_i = 1'b0;
            #(TBIT);
            for (i = 0; i < 8; i = i + 1) begin
                uart_rx_i = d[i];
                #(TBIT);
            end
            uart_rx_i = 1'b1;
            #(TBIT);
        end
    endtask

    task slip_put;
        input [7:0] d;
        begin
            if (d == 8'hC0) begin tx_byte(8'hDB); tx_byte(8'hDC); end
            else if (d == 8'hDB) begin tx_byte(8'hDB); tx_byte(8'hDD); end
            else tx_byte(d);
        end
    endtask

    function [7:0] crc8;
        input [7:0] c;
        input [7:0] d;
        integer k;
        reg [7:0] t;
        begin
            t = c ^ d;
            for (k = 0; k < 8; k = k + 1)
                t = t[7] ? ((t << 1) ^ 8'h07) : (t << 1);
            crc8 = t;
        end
    endfunction

    // frame under test
    // ---- frame helpers (same as serial_tb) ----
    reg [7:0] tp [0:15];
    reg [7:0] tcmd, tlen;
    integer   ii;

    task frame_tx;
        input [7:0] cmd;
        input [7:0] len;
        reg [7:0] c;
        integer j;
        begin
            c = crc8(8'd0, cmd);
            slip_put(cmd);
            c = crc8(c, len);
            slip_put(len);
            for (j = 0; j < len; j = j + 1) begin
                c = crc8(c, tp[j]);
                slip_put(tp[j]);
            end
            slip_put(c);
            tx_byte(8'hC0);
            #(TBIT * 60);
        end
    endtask

    reg [7:0] rp [0:15];
    reg [7:0] rcmd, rlen, rcrc, rb, c;
    integer   j, nbad, j2;

    task get_unesc;
        output [7:0] d;
        reg [7:0] e;
        begin
            getc(e);
            if (e == 8'hDB) begin
                getc(e);
                if      (e == 8'hDC) d = 8'hC0;
                else if (e == 8'hDD) d = 8'hDB;
                else                 d = e;
            end else d = e;
        end
    endtask

    task frame_rx;
        output [7:0] cmd;
        output [7:0] len;
        integer j3;
        begin
            get_unesc(cmd);
            get_unesc(len);
            for (j3 = 0; j3 < len; j3 = j3 + 1) get_unesc(rp[j3]);
            get_unesc(rb);          // crc
            getc(rb);               // trailing END, not escaped
        end
    endtask

    task lwr;
        input [12:0] addr;
        input [31:0] word;
        begin
            tp[0] = addr[7:0];
            tp[1] = {3'd0, addr[12:8]};
            tp[2] = word[7:0];
            tp[3] = word[15:8];
            tp[4] = word[23:16];
            tp[5] = word[31:24];
            $display("TB: lwr addr=%0d", addr);
            frame_tx(8'h3C, 8'd6);
            frame_rx(rcmd, rlen);
        end
    endtask

    task xdma;
        input        kind;
        input [12:0] src;
        input [12:0] cnt;
        begin
            tp[0] = {7'd0, kind};
            tp[1] = src[7:0];
            tp[2] = {3'd0, src[12:8]};
            tp[3] = cnt[7:0];
            tp[4] = {3'd0, cnt[12:8]};
            frame_tx(8'h3B, 8'd5);
            frame_rx(rcmd, rlen);
            if (rcmd !== 8'hBB) begin
                $display("FAIL xdma ack %02h", rcmd); nbad = nbad + 1;
            end
        end
    endtask

    reg [31:0] got32;

    initial begin                       // watchdog: never let a hang look like silence
        #(9000000);
        $display("WATCHDOG: stuck");
        $finish;
    end

    initial begin
        clk = 1'b0; uart_rx_i = 1'b1;

        qh = 0; qt = 0; nbad = 0;
        #(4000);

        $display("TB: por done, ping");
        tlen = 8'd0;
        frame_tx(8'h01, tlen);
        frame_rx(rcmd, rlen);
        $display("TB: ping -> %02h len %0d", rcmd, rlen);
        tlen = 8'd0;
        frame_tx(8'h01, tlen);
        frame_rx(rcmd, rlen);
        $display("TB: ping2 -> %02h len %0d", rcmd, rlen);

        // wmem[0] shall become bytes 1..8, amem[0..7] shall become {7x0, 1}
        lwr(13'd100, 32'h04030201);
        lwr(13'd101, 32'h08070605);
        lwr(13'd164, 32'h00000001);
        lwr(13'd165, 32'h00000000);
        $display("INFO lram[100]=%08h lram[101]=%08h", dut.lram[100], dut.lram[101]);

        xdma(1'b0, 13'd100, 13'd1);
        xdma(1'b1, 13'd164, 13'd1);

        $display("INFO wmem[0]=%016h (expect 0807060504030201)", dut.u_gemm.wmem[0]);
        $display("INFO amem[0..7]=%02h %02h %02h %02h %02h %02h %02h %02h (expect 00..01)",
                 dut.u_gemm.amem[0], dut.u_gemm.amem[1], dut.u_gemm.amem[2], dut.u_gemm.amem[3],
                 dut.u_gemm.amem[4], dut.u_gemm.amem[5], dut.u_gemm.amem[6], dut.u_gemm.amem[7]);
        if (dut.u_gemm.wmem[0] !== 64'h0807060504030201) nbad = nbad + 1;
        if (dut.u_gemm.amem[0] !== 8'h01) nbad = nbad + 1;

        // and the same data must give C[0][0..7] = 1..8 through a real GEMM
        tp[0] = 8'd1; tp[1] = 8'd1; tp[2] = 8'd8;
        frame_tx(8'h32, 8'd3);
        frame_rx(rcmd, rlen);
        tp[0] = 8'd0; tp[1] = 8'd0;
        frame_tx(8'h33, 8'd2);
        frame_rx(rcmd, rlen);
        $display("INFO C[0][0..3] = %0d %0d %0d %0d (expect 1 2 3 4)",
                 {rp[3],rp[2],rp[1],rp[0]}, {rp[7],rp[6],rp[5],rp[4]},
                 {rp[11],rp[10],rp[9],rp[8]}, {rp[15],rp[14],rp[13],rp[12]});

        // ---- reverse DMA: rmem -> lram, then a multi-word read back ----
        tp[0] = 8'd200; tp[1] = 8'd0; tp[2] = 8'd4; tp[3] = 8'd0;
        frame_tx(8'h39, 8'd4);
        frame_rx(rcmd, rlen);
        $display("TB: rvma -> %02h (4 result words into lram[200..203])", rcmd);
        $display("INFO lram[200..203] = %08h %08h %08h %08h (expect 1 2 3 4)",
                 dut.lram[200], dut.lram[201], dut.lram[202], dut.lram[203]);
        if (dut.lram[200] !== 32'd1) nbad = nbad + 1;
        if (dut.lram[203] !== 32'd4) nbad = nbad + 1;

        tp[0] = 8'd200; tp[1] = 8'd0; tp[2] = 8'd4;
        frame_tx(8'h42, 8'd3);
        frame_rx(rcmd, rlen);
        $display("TB: lrdw -> %02h len %0d : %02h %02h %02h %02h ...",
                 rcmd, rlen, rp[0], rp[1], rp[2], rp[3]);
        if (rlen !== 8'd16) nbad = nbad + 1;
        if ({rp[3],rp[2],rp[1],rp[0]} !== 32'd1) nbad = nbad + 1;

        if (nbad == 0) $display("XDMA TB PASS");
        else $display("XDMA TB FAIL (%0d)", nbad);
        $finish;
    end
endmodule
