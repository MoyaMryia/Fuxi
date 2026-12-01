// self-checking testbench for serial_top v3 (framed binary-safe link + probe array)
`timescale 1ns/1ps
module serial_tb;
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
            #(TBIT * 4);
        end
    endtask

    // response under test
    reg [7:0] rp [0:15];
    reg [7:0] rcmd, rlen, rcrc, rb, c;
    integer   j, nbad;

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
        output [7:0] crc_got;
        output [7:0] crc_exp;
        integer j2;
        begin
            get_unesc(cmd);
            get_unesc(len);
            c = crc8(8'd0, cmd);
            c = crc8(c, len);
            for (j2 = 0; j2 < len; j2 = j2 + 1) begin
                get_unesc(rp[j2]);
                c = crc8(c, rp[j2]);
            end
            get_unesc(crc_got);
            crc_exp = c;
            getc(rb);                        // trailing END, not escaped
            if (rb !== 8'hC0) begin
                $display("FAIL frame end byte %02h", rb);
                nbad = nbad + 1;
            end
        end
    endtask

    localparam [31:0] C_LE = 0;

    task chk;
        input [31:0] got;
        input [31:0] exp;
        input [127:0] what;
        begin
            if (got !== exp) begin
                $display("FAIL %0s: got %0d exp %0d", what, got, exp);
                nbad = nbad + 1;
            end else
                $display("INFO %0s = %0d", what, got);
        end
    endtask

    reg [31:0] got32;
    integer   jj, kk2;

    initial begin
        clk = 1'b0; uart_rx_i = 1'b1;
        qh = 0; qt = 0; nbad = 0;
        $dumpfile("serial_tb.vcd");
        $dumpvars(0, serial_tb);

        #(4000);                     // PORCLKS=30 -> 600 ns, plus margin

        // ---- 1. PING ----
        tlen = 8'd0;
        frame_tx(8'h01, tlen);
        frame_rx(rcmd, rlen, rcrc, j);
        if (rcmd !== 8'h81) begin $display("FAIL ping cmd %02h", rcmd); nbad = nbad + 1; end
        if (rcrc !== j)     begin $display("FAIL ping crc %02h/%02h", rcrc, j); nbad = nbad + 1; end
        if (rlen !== 8'd4)  begin $display("FAIL ping len %0d", rlen); nbad = nbad + 1; end
        $display("INFO ping payload %c%c%c%c", rp[0], rp[1], rp[2], rp[3]);

        // ---- 2. WR  reg1 = 0xC0 (escape path), then RD reg1 ----
        tp[0] = 8'd1; tp[1] = 8'hC0; tp[2] = 8'd0; tp[3] = 8'd0; tp[4] = 8'd0;
        frame_tx(8'h10, 8'd5);
        frame_rx(rcmd, rlen, rcrc, j);
        if (rcmd !== 8'h90) begin $display("FAIL wr cmd %02h", rcmd); nbad = nbad + 1; end
        if (rcrc !== j)     begin $display("FAIL wr crc"); nbad = nbad + 1; end

        tp[0] = 8'd1;
        frame_tx(8'h11, 8'd1);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[4], rp[3], rp[2], rp[1]};
        chk(got32, 32'h000000C0, "rd reg1 (escape)");

        // ---- 3. RUN mode1 n=5 k=10  -> ceil(5/8)=1 wave -> 10 cycles ----
        tp[0]=8'd1; tp[1]=8'd5; tp[2]=8'd10; tp[3]=8'd0; tp[4]=8'd8; tp[5]=8'd4; tp[6]=8'd0;
        tp[7]=8'd0; frame_tx(8'h20, 8'd8);
        frame_rx(rcmd, rlen, rcrc, j);
        if (rcmd !== 8'hA0) begin $display("FAIL run cmd %02h", rcmd); nbad = nbad + 1; end
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd20, "run n=5 fill10");

        // ---- 4. RUN mode1 n=17 k=10 -> 3 waves -> 30 cycles ----
        tp[0]=8'd1; tp[1]=8'd17; tp[2]=8'd10; tp[3]=8'd0; tp[4]=8'd8; tp[5]=8'd4; tp[6]=8'd0;
        tp[7]=8'd0; frame_tx(8'h20, 8'd8);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd40, "run n=17 fill10");

        // ---- 5. RUN mode0 n=5 k=10 -> padded to W -> 10 cycles ----
        tp[0]=8'd0; tp[1]=8'd5; tp[2]=8'd10; tp[3]=8'd0; tp[4]=8'd8; tp[5]=8'd4; tp[6]=8'd0;
        tp[7]=8'd0; frame_tx(8'h20, 8'd8);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd28, "run pad fill18");

        // ---- 6. ACCSUM != 0 ----
        tp[0] = 8'd5;
        frame_tx(8'h11, 8'd1);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[4], rp[3], rp[2], rp[1]};
        if (got32 == 32'd0) begin $display("FAIL accsum is zero"); nbad = nbad + 1; end
        else $display("INFO accsum = %0d", got32);


        // ---- 7. width=4: ceil(5/4)=2 waves ----
        tp[0]=8'd1; tp[1]=8'd5; tp[2]=8'd10; tp[3]=8'd0; tp[4]=8'd4; tp[5]=8'd4; tp[6]=8'd0;
        tp[7]=8'd0; frame_tx(8'h20, 8'd8);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd26, "run w4 fill6");

        // ---- 8. remap on: 64 cfg cycles + 2 waves ----
        tp[0]=8'd1; tp[1]=8'd5; tp[2]=8'd10; tp[3]=8'd0; tp[4]=8'd4; tp[5]=8'd4; tp[6]=8'd1;
        tp[7]=8'd0; frame_tx(8'h20, 8'd8);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd90, "remap w4 64cfg");

        tp[0] = 8'd7;
        frame_tx(8'h11, 8'd1);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[4], rp[3], rp[2], rp[1]};
        chk(got32, 32'd1, "remap count");

        tp[0] = 8'd8;
        frame_tx(8'h11, 8'd1);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[4], rp[3], rp[2], rp[1]};
        chk(got32, 32'd64, "remap cycles");

        // ---- 9. same shape again: no reload ----
        tp[0]=8'd1; tp[1]=8'd5; tp[2]=8'd10; tp[3]=8'd0; tp[4]=8'd4; tp[5]=8'd4; tp[6]=8'd1;
        tp[7]=8'd0; frame_tx(8'h20, 8'd8);
        frame_rx(rcmd, rlen, rcrc, j);
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd26, "remap again");


        // ---- 10. real GEMM over the link (n=1, kd=8) ----
        // A = [1,1,1,1,1,1,1,1], W[k][p] = k+p  ->  C[p] = 28 + 8p
        for (jj = 0; jj < 8; jj = jj + 1) begin
            tp[0] = jj[7:0];
            for (kk2 = 0; kk2 < 8; kk2 = kk2 + 1) tp[1 + kk2] = jj[7:0] + kk2[7:0];
            frame_tx(8'h30, 8'd9);
            frame_rx(rcmd, rlen, rcrc, j);
            $display("INFO wload[%0d] rsp=%02h len=%0d", jj, rcmd, rlen);
        end
        tp[0] = 8'd0;
        for (kk2 = 0; kk2 < 8; kk2 = kk2 + 1) tp[1 + kk2] = 8'd1;
        frame_tx(8'h31, 8'd9);
        frame_rx(rcmd, rlen, rcrc, j);
        $display("INFO aload rsp=%02h", rcmd);
        tp[0] = 8'd1; tp[1] = 8'd8; tp[2] = 8'd8;
        frame_tx(8'h32, 8'd3);
        frame_rx(rcmd, rlen, rcrc, j);
        if (rcmd !== 8'hA2) begin $display("FAIL gemm cmd %02h", rcmd); nbad = nbad + 1; end
        got32 = {rp[3], rp[2], rp[1], rp[0]};
        chk(got32, 32'd16, "gemm cycles n=1 kd=8");
        tp[0] = 8'd0; tp[1] = 8'd0;
        frame_tx(8'h33, 8'd2);
        frame_rx(rcmd, rlen, rcrc, j);
        if (rcmd !== 8'h93) begin $display("FAIL resp cmd %02h", rcmd); nbad = nbad + 1; end
        for (kk2 = 0; kk2 < 4; kk2 = kk2 + 1) begin
            got32 = {rp[kk2*4 + 3], rp[kk2*4 + 2], rp[kk2*4 + 1], rp[kk2*4]};
            chk(got32, 28 + 8*kk2, "gemm C[p]");
        end

        if (nbad == 0) $display("ALL PASS: ping + escape + wave quantisation + accsum");
        else           $display("FAILED: %0d checks", nbad);
        $finish;
    end

    initial begin
        #(20000000);
        $display("FAILED: timeout");
        $finish;
    end
endmodule
