// gemm_eng - real 8-bit GEMM: C[n][8] = A[n][kd] * W[kd][8], int32 accumulators.
//
// Weights are stored transposed so one 64-bit word feeds all 8 lane multipliers:
//   wmem[k]  = { w[k][7] .. w[k][0] }        k < KD
//   amem[r*KD + k] = A[r][k]                 byte addressed, loaded 8 bytes at a time
//   rmem[r*8 + p]  = C[r][p]
module gemm_eng #(
    parameter NROW = 32,
    parameter KD   = 32
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         w_we,
    input  wire [4:0]   w_addr,
    input  wire [63:0]  w_din,
    input  wire         a_we,
    input  wire [6:0]   a_word,          // word index = r*(KD/8) + kblock
    input  wire [63:0]  a_din,
    input  wire         start,
    input  wire [31:0]  n,
    input  wire [31:0]  kd,
    input  wire [3:0]   width,          // active output lanes per pass: 1,2,4,8
    output reg          busy,
    output reg          done,
    output reg  [31:0]  cycles,
    output reg  [31:0]  macs,
    input  wire [7:0]   r_base,          // row*8 + half*4
    input  wire [8:0]   rm_raddr,        // sequential read port for the result DMA
    output wire [31:0]  rm_rdata,
    output wire [127:0] r_dout4          // four int32 starting at r_base
);
    reg [63:0] wmem [0:KD-1];
    reg [7:0]  amem [0:NROW*KD-1];
    reg [31:0] rmem [0:NROW*8-1];

    reg [31:0] rrow, rk, cyc, macc;
    reg [3:0]  pg, passes;
    reg [31:0] acc [0:7];
    reg [3:0]  sp;
    reg [2:0]  st;
    integer    i;

    localparam S_IDLE = 3'd0, S_MAC = 3'd1, S_STORE = 3'd2;

    wire [63:0] w_word = wmem[rk[4:0]];
    wire [7:0]  col_base = pg * width;                  // first column of this pass
    wire [63:0] w_shift = w_word >> {col_base, 3'b000}; // align that column to lane 0
    wire  [7:0] a_byte = amem[rrow[4:0]*KD + rk[4:0]];

    wire [4:0] col_idx = (pg * width) + sp;            // column within the 8 outputs
    reg  [31:0] rm_q;
    always @(posedge clk) rm_q <= rmem[rm_raddr];
    assign rm_rdata = rm_q;

    assign r_dout4 = { rmem[r_base + 8'd3], rmem[r_base + 8'd2],
                       rmem[r_base + 8'd1], rmem[r_base] };

    wire [7:0] w0 = w_shift[7:0],   w1 = w_shift[15:8],  w2 = w_shift[23:16], w3 = w_shift[31:24];
    wire [7:0] w4 = w_shift[39:32], w5 = w_shift[47:40], w6 = w_shift[55:48], w7 = w_shift[63:56];


    always @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE; busy <= 1'b0; done <= 1'b0;
            cycles <= 32'd0; macs <= 32'd0;
            rrow <= 32'd0; rk <= 32'd0; cyc <= 32'd0; macc <= 32'd0; sp <= 4'd0;
            pg <= 4'd0; passes <= 4'd1; sp <= 4'd0;
            for (i = 0; i < 8; i = i + 1) acc[i] <= 32'd0;
        end else begin
            done <= 1'b0;
            if (w_we) wmem[w_addr] <= w_din;
            if (a_we) begin
                amem[a_word*8 + 0] <= a_din[7:0];
                amem[a_word*8 + 1] <= a_din[15:8];
                amem[a_word*8 + 2] <= a_din[23:16];
                amem[a_word*8 + 3] <= a_din[31:24];
                amem[a_word*8 + 4] <= a_din[39:32];
                amem[a_word*8 + 5] <= a_din[47:40];
                amem[a_word*8 + 6] <= a_din[55:48];
                amem[a_word*8 + 7] <= a_din[63:56];
            end

            case (st)
                S_IDLE: begin
                    if (start) begin
                        busy <= 1'b1;
                        cyc  <= 32'd0;
                        macc <= 32'd0;
                        rrow <= 32'd0;
                        rk   <= 32'd0;
                        sp   <= 4'd0;
                        pg   <= 4'd0;
                        case (width)
                            4'd1: passes <= 4'd8;
                            4'd2: passes <= 4'd4;
                            4'd4: passes <= 4'd2;
                            default: passes <= 4'd1;
                        endcase
                        for (i = 0; i < 8; i = i + 1) acc[i] <= 32'd0;
                        st   <= (n == 32'd0 || kd == 32'd0) ? S_IDLE : S_MAC;
                        if (n == 32'd0 || kd == 32'd0) begin
                            busy <= 1'b0; done <= 1'b1;
                        end
                    end
                end
                S_MAC: begin
                    if (width >= 4'd1) acc[0] <= acc[0] + ({24'd0, a_byte} * {24'd0, w0});
                    if (width >= 4'd2) acc[1] <= acc[1] + ({24'd0, a_byte} * {24'd0, w1});
                    if (width >= 4'd4) begin
                        acc[2] <= acc[2] + ({24'd0, a_byte} * {24'd0, w2});
                        acc[3] <= acc[3] + ({24'd0, a_byte} * {24'd0, w3});
                    end
                    if (width >= 4'd8) begin
                        acc[4] <= acc[4] + ({24'd0, a_byte} * {24'd0, w4});
                        acc[5] <= acc[5] + ({24'd0, a_byte} * {24'd0, w5});
                        acc[6] <= acc[6] + ({24'd0, a_byte} * {24'd0, w6});
                        acc[7] <= acc[7] + ({24'd0, a_byte} * {24'd0, w7});
                    end
                    rk   <= rk + 32'd1;
                    cyc  <= cyc + 32'd1;
                    macc <= macc + {28'd0, width};
                    if (rk + 32'd1 >= kd) begin
                        st <= S_STORE;
                        sp <= 4'd0;
                    end
                end
                default: begin // S_STORE
                    rmem[{rrow[4:0], col_idx[2:0]}] <= acc[sp[2:0]];
                    cyc <= cyc + 32'd1;
                    sp  <= sp + 4'd1;
                    if (sp + 4'd1 >= width) begin
                        rk <= 32'd0;
                        sp <= 4'd0;
                        for (i = 0; i < 8; i = i + 1) acc[i] <= 32'd0;
                        if (pg + 4'd1 >= passes) begin
                            pg <= 4'd0;
                            if (rrow + 32'd1 >= n) begin
                                busy   <= 1'b0;
                                done   <= 1'b1;
                                cycles <= cyc + 32'd1;
                                macs   <= macc;
                                st     <= S_IDLE;
                            end else begin
                                rrow <= rrow + 32'd1;
                                st   <= S_MAC;
                            end
                        end else begin
                            pg <= pg + 4'd1;
                            st <= S_MAC;
                        end
                    end
                end
            endcase
        end
    end
endmodule
