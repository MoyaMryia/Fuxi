// pe_array - W x H grid of 8-bit PEs, optional two-stream residency, measured costs.
//
//   T = R*r + D*waves      waves = number of wave fronts actually needed
//     D = K cycles per wave        (register K)
//     R = CFG_CLKS * width * rows  (context reload, only when the shape changes)
//   single stream : lanes = width, waves = ceil(n / width)
//   dual stream   : wA lanes for stream A, width-wA for stream B,
//                   waves = max(ceil(nA/wA), ceil(nB/wB))   (no division: the FSM
//                   keeps issuing waves until both buckets are drained)
//   MACS counts PE-cycles of real work -> duty = MACS / (cycles * width * rows)
module pe_array #(
    parameter       AW       = 16,
    parameter       AH       = 16,
    parameter integer CFG_CLKS = 4
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        start,
    input  wire        mode,           // 0 = pad to full width (1 wave), 1 = wave quantised
    input  wire        remap_en,
    input  wire        dual,           // 1 = two streams share the array
    input  wire        refill,         // 1 = stream operands through the mesh every wave
    input  wire        wset_we,        // per-PE weight write
    input  wire [8:0]  wset_addr,
    input  wire [7:0]  wset_data,
    // microinstruction (context) RAM
    input  wire        cfg_we,
    input  wire [10:0] cfg_addr,
    input  wire [7:0]  cfg_data,
    input  wire        ld_start,       // start a context load
    input  wire [4:0]  ld_bw,          // config words per cycle (bandwidth)
    input  wire        ld_ctx,         // which context to load
    output reg         ld_busy,
    output reg  [31:0] ld_cycles,      // measured load time
    input  wire        ctx_sel,        // context used by the compute path
    output reg  [31:0] ctx_words,      // size of one context (PE count)
    input  wire [31:0] n,              // rows of stream A
    input  wire [31:0] n_b,            // rows of stream B (dual only)
    input  wire [31:0] k,              // cycles per wave for stream A
    input  wire [31:0] k_b,            // cycles per wave for stream B (interference)
    input  wire [15:0] b_delay,        // stream B joins after this many waves (0 = together)
    input  wire [5:0]  width,          // total lanes in use
    input  wire [5:0]  w_a,            // lanes assigned to stream A
    input  wire [4:0]  rows,
    output reg         busy,
    output reg         done,
    output reg  [31:0] cyc_out,
    output reg  [31:0] remap_cnt,
    output reg  [31:0] remap_clks,
    output reg  [31:0] macs_out,
    output reg  [31:0] fill_out,       // cycles spent filling the mesh (transport)
    output reg  [31:0] acc_sum
);

    localparam CFG_WORDS = AW * AH;    // one 8-bit microinstruction per PE
    reg  [7:0] cfg [0:2*AW*AH-1];      // 2 contexts
    reg [31:0] ld_cnt;
    reg        ld_ctx_r;
    reg [4:0]  ld_bw_r;
    integer    lk;

    localparam S_IDLE = 3'd0, S_CFG = 3'd1, S_COMP = 3'd2, S_NEXT = 3'd3, S_FILL = 3'd4;

    reg [31:0] acc [0:AW*AH-1];
    reg  [7:0] mesh [0:AW*AH-1];        // operand in flight, one hop per cycle
    reg  [7:0] lfsr;                     // walking operand source (real, not constant)
    reg  [7:0] wreg [0:AW*AH-1];         // per-PE weight register (host programmable)
    wire       lfsr_fb = lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3];
    reg [31:0] fill_cnt;
    reg        filled;
    reg [2:0]  st;
    reg [31:0] cyc, j16, ccnt, cfg_words, macs;
    reg [31:0] wcnt;                    // waves completed so far
    reg        b_go;                    // stream B is on the array
    reg        b_join;                  // stream B has not injected yet
    reg [31:0] rcnt, rclks, done_a, done_b, act_a, act_b;
    reg [5:0]  ld_w;
    reg [4:0]  ld_r;
    integer    i, j, idx;

    // effective shape
    wire [5:0]  eff_w = mode ? width : AW[5:0];
    wire [5:0]  lw_a  = dual ? w_a : eff_w;
    wire [5:0]  lw_b  = (dual && (w_a < eff_w)) ? (eff_w - w_a) : 6'd0;
    wire [31:0] nb    = (dual && (lw_b != 6'd0)) ? n_b : 32'd0;
    wire [31:0] k_eff = (dual && (k_b > k)) ? k_b : k;   // a shared wave costs the slower stream
    wire        cfg_dirty = (ld_w != eff_w) || (ld_r != rows);
    wire        need_cfg  = remap_en && cfg_dirty;

    function [31:0] lane_count;
        input [31:0] total;
        input [31:0] processed;
        input [5:0]  lanes;
        input        pad;
        reg   [31:0] left;
        begin
            if (lanes == 6'd0)          lane_count = 32'd0;
            else if (pad)               lane_count = {26'd0, lanes};
            else begin
                left = (total > processed) ? (total - processed) : 32'd0;
                lane_count = (left > {26'd0, lanes}) ? {26'd0, lanes} : left;
            end
        end
    endfunction

    integer mi, mj;
    always @(posedge clk) begin
        if (rst) begin
            lfsr <= 8'hA5;
            for (mi = 0; mi < AW*AH; mi = mi + 1) wreg[mi] <= 8'h01 + mi[7:0];
        end else begin
            lfsr <= {lfsr[6:0], lfsr_fb};
            if (wset_we) wreg[wset_addr] <= wset_data;
        end
    end

    // 2-D mesh: west neighbour first, else north neighbour, else the injector.
    // A value issued at (0,0) reaches PE(x,y) after exactly x+y cycles.
    always @(posedge clk) begin
        for (mi = 0; mi < AW; mi = mi + 1) begin
            for (mj = 0; mj < AH; mj = mj + 1) begin
                if (mi == 0 && mj == 0)
                    mesh[0] <= lfsr;
                else if (mi == 0)
                    mesh[mi*AH+mj] <= mesh[mi*AH + (mj-1)];
                else
                    mesh[mi*AH+mj] <= mesh[(mi-1)*AH + mj];
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            ld_busy <= 1'b0; ld_cycles <= 32'd0; ld_cnt <= 32'd0;
            ld_ctx_r <= 1'b0; ld_bw_r <= 5'd1; ctx_words <= CFG_WORDS;
            for (lk = 0; lk < 2*AW*AH; lk = lk + 1) cfg[lk] <= 8'h00;
        end else begin
            if (cfg_we) cfg[cfg_addr[8:0]] <= cfg_data;
            if (ld_start && !ld_busy) begin
                ld_busy  <= 1'b1;
                ld_cnt   <= 32'd0;
                ld_cycles<= 32'd0;
                ld_ctx_r <= ld_ctx;
                ld_bw_r  <= (ld_bw == 5'd0) ? 5'd1 : ld_bw;
            end else if (ld_busy) begin
                ld_cycles <= ld_cycles + 32'd1;
                ld_cnt    <= ld_cnt + {27'd0, ld_bw_r};
                if ((ld_cnt + 32'd0) < CFG_WORDS)
                    cfg[ld_ctx_r*CFG_WORDS + ld_cnt[8:0]] <= lfsr;
                if ((ld_bw_r >= 5'd2) && (ld_cnt + 32'd1) < CFG_WORDS)
                    cfg[ld_ctx_r*CFG_WORDS + ld_cnt[8:0] + 9'd1] <= lfsr + 8'd1;
                if ((ld_bw_r >= 5'd4) && (ld_cnt + 32'd2) < CFG_WORDS)
                    cfg[ld_ctx_r*CFG_WORDS + ld_cnt[8:0] + 9'd2] <= lfsr + 8'd2;
                if ((ld_bw_r >= 5'd4) && (ld_cnt + 32'd3) < CFG_WORDS)
                    cfg[ld_ctx_r*CFG_WORDS + ld_cnt[8:0] + 9'd3] <= lfsr + 8'd3;
                if (ld_cnt + {27'd0, ld_bw_r} >= CFG_WORDS) ld_busy <= 1'b0;
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE; busy <= 1'b0; done <= 1'b0;
            cyc <= 32'd0; cyc_out <= 32'd0; j16 <= 32'd0; ccnt <= 32'd0;
            cfg_words <= 32'd0; rcnt <= 32'd0; remap_cnt <= 32'd0;
            remap_clks <= 32'd0; rclks <= 32'd0; macs <= 32'd0; macs_out <= 32'd0;
            done_a <= 32'd0; done_b <= 32'd0; act_a <= 32'd0; act_b <= 32'd0;
            ld_w <= 6'd0; ld_r <= 5'd0; acc_sum <= 32'd0;
            for (idx = 0; idx < AW*AH; idx = idx + 1) acc[idx] <= 32'd0;
        end else begin
            done <= 1'b0;

            if (start && !busy) begin
                busy       <= 1'b1;
                st         <= S_FILL;
                fill_cnt   <= 32'd0;
                filled     <= 1'b0;
                cyc        <= 32'd0;
                j16        <= 32'd0;
                ccnt       <= 32'd0;
                rcnt       <= 32'd0;
                rclks      <= 32'd0;
                macs       <= 32'd0;
                remap_cnt  <= 32'd0;
                remap_clks <= 32'd0;
                done_a     <= 32'd0;
                done_b     <= 32'd0;
                wcnt       <= 32'd0;
                b_go       <= (b_delay == 16'd0);
                b_join     <= (b_delay != 16'd0);
                cfg_words  <= ({26'd0, eff_w} * {27'd0, rows});
                for (idx = 0; idx < AW*AH; idx = idx + 1) acc[idx] <= 32'd0;
            end else if (busy) begin
                case (st)
                    S_FILL: begin
                        // transport: (w-1) hops east + (h-1) hops south
                        cyc <= cyc + 32'd1;
                        fill_cnt <= fill_cnt + 32'd1;
                        if (fill_cnt + 32'd1 >= ({26'd0, eff_w[5:0]} - 32'd1)
                                              + ({27'd0, rows[4:0]} - 32'd1)) begin
                            st <= S_NEXT;
                            filled <= 1'b1;
                            fill_out <= fill_out + fill_cnt + 32'd1;
                            if (b_join && (wcnt >= {16'd0, b_delay})) begin
                                b_join <= 1'b0;
                                b_go   <= 1'b1;
                            end
                        end
                    end
                    S_NEXT: begin
                        if ((done_a >= n) && (done_b >= nb)) begin
                            busy     <= 1'b0;
                            done     <= 1'b1;
                            cyc_out  <= cyc;
                            macs_out <= macs;
                            st       <= S_IDLE;
                        end else if (need_cfg) begin
                            st   <= S_CFG;
                            ccnt <= 32'd0;
                        end else if ((refill && !filled) || (b_join && (wcnt >= {16'd0, b_delay}))) begin
                            st       <= S_FILL;
                            fill_cnt <= 32'd0;
                        end else begin
                            st    <= S_COMP;
                            j16   <= 32'd0;
                            act_a <= lane_count(n,  done_a, lw_a, mode);
                            act_b <= b_go ? lane_count(nb, done_b, lw_b, 1'b0) : 32'd0;
                        end
                    end
                    S_CFG: begin
                        ccnt  <= ccnt + 32'd1;
                        cyc   <= cyc + 32'd1;
                        rclks <= rclks + 32'd1;
                        if (ccnt + 32'd1 >= (cfg_words * CFG_CLKS)) begin
                            st         <= S_COMP;
                            ccnt       <= 32'd0;
                            j16        <= 32'd0;
                            ld_w       <= eff_w;
                            ld_r       <= rows;
                            remap_cnt  <= rcnt + 32'd1;
                            rcnt       <= rcnt + 32'd1;
                            remap_clks <= rclks + 32'd1;
                            act_a      <= lane_count(n,  done_a, lw_a, mode);
                            act_b      <= lane_count(nb, done_b, lw_b, 1'b0);
                        end
                    end
                    S_COMP: begin
                        for (i = 0; i < AW; i = i + 1) begin
                            for (j = 0; j < AH; j = j + 1) begin
                                if ((i < eff_w) && (j < rows) && lane_busy(i))
                                    acc[i*AH+j] <= acc[i*AH+j]
                                        + op_add(cfg[ctx_sel*CFG_WORDS + i*AH + j][1:0],
                                                 mesh[i*AH+j], wreg[i*AH+j])
                                        + ((i >= lw_a) ? {24'd0, j16[7:0]} : 32'd0);
                            end
                        end
                        j16  <= j16 + 32'd1;
                        cyc  <= cyc + 32'd1;
                        macs <= macs + ((act_a + act_b) * {27'd0, rows});
                        if (j16 + 32'd1 >= k_eff) begin
                            st        <= S_NEXT;
                            j16       <= 32'd0;
                            done_a    <= done_a + act_a;
                            done_b    <= done_b + act_b;
                            filled    <= 1'b0;      // next wave needs its own operands
                            wcnt      <= wcnt + 32'd1;
                            if (b_join && (wcnt + 32'd1 >= {16'd0, b_delay}))
                                b_go <= 1'b1;
                        end
                    end
                    default: st <= S_IDLE;
                endcase
            end

            if ((st == S_IDLE) && !busy) begin
                acc_sum <= acc[0]  + acc[1]  + acc[2]  + acc[3]
                         + acc[4]  + acc[5]  + acc[6]  + acc[7]
                         + acc[8]  + acc[9]  + acc[10] + acc[11]
                         + acc[12] + acc[13] + acc[14] + acc[15];
            end
        end
    end

    // 8-bit ALU: op selects what the PE actually does this configuration
    function [31:0] op_add;
        input [1:0] op;
        input [7:0] a;
        input [7:0] b;
        begin
            case (op)
                2'b00: op_add = {16'd0, a} * {16'd0, b};
                2'b01: op_add = {24'd0, a};
                2'b10: op_add = {24'd0, b};
                default: op_add = {24'd0, a ^ b};
            endcase
        end
    endfunction

    // a lane does real work this cycle iff its stream still has rows to place
    function lane_busy;
        input integer lane;
        begin
            if (lw_b == 6'd0)      lane_busy = (lane < act_a);
            else if (lane < lw_a)  lane_busy = (lane < act_a);
            else                   lane_busy = (lane < ({26'd0, lw_a} + act_b));
        end
    endfunction
endmodule
