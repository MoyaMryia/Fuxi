// cfg_load_tb - does a context load really write every microcode word?
//
// CFGLOAD takes `bw` words per cycle, so it finishes in ceil(256/bw) cycles.
// That is a *timing* claim, and the board measures it (host/fpga_link.py --cfg).
// Whether every word actually gets written is a different question, and the
// answer is only visible from inside the array -- which is what this TB does.
//
// Method: pre-fill all 256 words with a sentinel, run one load, count the words
// that still hold the sentinel.  A written word can coincidentally equal the
// sentinel, so the test repeats with three different sentinels and reports the
// intersection: a word untouched by all three loads was never written.
//
//   expected: 0 untouched words at every bw
`timescale 1ns/1ps
module cfg_load_tb;
    localparam NW = 256;

    reg clk = 0, rst = 1;
    reg start = 0, mode = 0, remap_en = 0, dual = 0, refill = 0;
    reg wset_we = 0;  reg [8:0]  wset_addr = 0; reg [7:0] wset_data = 0;
    reg cfg_we = 0;   reg [10:0] cfg_addr = 0;  reg [7:0] cfg_data = 0;
    reg ld_start = 0; reg [4:0]  ld_bw = 1;     reg ld_ctx = 0;
    reg ctx_sel = 0;
    reg [31:0] n = 4, n_b = 0, k = 10, k_b = 10;
    reg [15:0] b_delay = 0;
    reg [5:0]  width = 8, w_a = 8;
    reg [4:0]  rows = 8;
    wire ld_busy;
    wire [31:0] ld_cycles, ctx_words, cyc_out, remap_cnt, remap_clks, macs_out, fill_out, acc_sum;
    wire busy, done;

    pe_array dut (
        .clk(clk), .rst(rst), .start(start), .mode(mode), .remap_en(remap_en),
        .dual(dual), .refill(refill),
        .wset_we(wset_we), .wset_addr(wset_addr), .wset_data(wset_data),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_data(cfg_data),
        .ld_start(ld_start), .ld_bw(ld_bw), .ld_ctx(ld_ctx),
        .ld_busy(ld_busy), .ld_cycles(ld_cycles),
        .ctx_sel(ctx_sel), .ctx_words(ctx_words),
        .n(n), .n_b(n_b), .k(k), .k_b(k_b), .b_delay(b_delay),
        .width(width), .w_a(w_a), .rows(rows),
        .busy(busy), .done(done), .cyc_out(cyc_out),
        .remap_cnt(remap_cnt), .remap_clks(remap_clks),
        .macs_out(macs_out), .fill_out(fill_out), .acc_sum(acc_sum)
    );

    always #5 clk = ~clk;

    integer bw, j, s, cyc, untouched, first_gap;
    integer miss [0:255];          // 1 = untouched under every sentinel
    reg [7:0] sent [0:2];
    reg [4:0] bws [0:4];

    reg [10:0] aw;
    task prefill;                  // write a sentinel into every word
        input [7:0] v;
        begin
            for (j = 0; j < NW; j = j + 1) begin
                aw = j;
                cfg_addr = aw; cfg_data = v; cfg_we = 1;
                @(posedge clk);
            end
            #1 cfg_we = 0;
            @(posedge clk);
        end
    endtask

    task load;                     // one context load at the current ld_bw
        begin
            ld_ctx = 0; ld_start = 1;
            @(posedge clk); #1 ld_start = 0;
            repeat (300) @(posedge clk);
        end
    endtask

    initial begin
        sent[0] = 8'hA5; sent[1] = 8'h5A; sent[2] = 8'h3C;
        bws[0] = 1; bws[1] = 2; bws[2] = 4; bws[3] = 8; bws[4] = 16;
        rst = 1;
        repeat (3) @(posedge clk);
        rst = 0;
        @(posedge clk);

        $display("context-load coverage, 256 words per context");
        $display("untouched = still holding the sentinel after all three runs (= never written)");
        for (bw = 0; bw < 5; bw = bw + 1) begin
            for (j = 0; j < NW; j = j + 1) miss[j] = 1;
            for (s = 0; s < 3; s = s + 1) begin
                prefill(sent[s]);
                ld_bw = bws[bw];
                load;
                if (s == 0) cyc = ld_cycles;
                for (j = 0; j < NW; j = j + 1)
                    if (dut.cfg[j] !== sent[s]) miss[j] = 0;
            end
            untouched = 0; first_gap = -1;
            for (j = 0; j < NW; j = j + 1)
                if (miss[j]) begin
                    untouched = untouched + 1;
                    if (first_gap < 0) first_gap = j;
                end
            $display("  bw=%2d  load cycles=%3d  untouched=%3d  first gap=%4d  %s",
                     bws[bw], cyc, untouched, first_gap,
                     (untouched == 0) ? "OK" : "INCOMPLETE");
        end
        $finish;
    end
endmodule
