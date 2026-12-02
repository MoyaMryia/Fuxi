// serial_top - framed, binary-safe host link + a T(n) probe array  (v3)
//
//   clk      50 MHz   (R7)
//   uart_rx  F12      CH340 TXD -> FPGA
//   uart_tx  D12      FPGA -> CH340 RXD
//
// Frame (SLIP): 0xC0 | cmd | len | payload[len] | crc8 | 0xC0
//   0xC0/0xDB in the body are escaped as 0xDB 0xDC / 0xDB 0xDD.
//   crc8 = poly 0x07 over cmd, len, payload.
//
//   0x01 PING  -                    -> 0x81  -          "0003"
//   0x10 WR    addr,d0..d3          -> 0x90  addr
//   0x11 RD    addr                 -> 0x91  addr,d0..d3
//   0x20 RUN   mode,n,k             -> 0xA0  cycles(4)   blocks until done
//
// Register map (probe array: W=8 lanes, one 16x16 MAC per lane, per cycle)
//   0 CTRL  [0]=start [1]=mode(0=pad to W, 1=wave-quantised)
//   1 N rows   2 K cycles/wave   3 STATUS [0]=busy [1]=done
//   4 CYCLES (RO)   5 ACCSUM (RO)   6..15 scratch
`include "link_pkg.vh"

module serial_top #(
    parameter PORCLKS = 500000,
    parameter BITCLKS = CFG_BITCLKS
) (
    input  wire       clk,
    input  wire       uart_rx,
    output wire       uart_tx,
    output wire [7:0] led
);
    // ---------------- power-on reset ----------------
    reg [19:0] por_cnt;
    reg        rst;
    always @(posedge clk) begin
        if (por_cnt == PORCLKS[19:0]) rst <= 1'b0;
        else begin por_cnt <= por_cnt + 20'd1; rst <= 1'b1; end
    end

    // ---------------- uart ----------------
    wire [7:0] rx_data;
    wire       rx_valid;
    wire       tx_busy;
    reg  [7:0] tx_data;
    reg        tx_send;

    uart_rx #(.BITCLKS(BITCLKS)) u_rx (
        .clk(clk), .rst(rst), .rx(uart_rx), .data(rx_data), .valid(rx_valid)
    );
    uart_tx #(.BITCLKS(BITCLKS)) u_tx (
        .clk(clk), .rst(rst), .data(tx_data), .send(tx_send), .tx(uart_tx), .busy(tx_busy)
    );

    // ---------------- slip decode ----------------
    wire [7:0] sb;
    wire       sb_valid, sb_end;
    slip_rx u_slip (
        .clk(clk), .rst(rst), .b(rx_data), .b_valid(rx_valid),
        .out(sb), .out_valid(sb_valid), .frame_end(sb_end)
    );

    // ---------------- crc8 ----------------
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

    // ---------------- register file (declared before use) ----------------
    reg [31:0] regs [0:15];

    // ---------------- signals used by the pe_array / gemm instances ----------------
    wire        pa_busy;
    wire [31:0] pa_cyc, pa_remaps, pa_rcfg, pa_macs, pa_fill, pa_acc;
    reg  [31:0] cfg_cycles_snap;
    reg         g_w_we, g_a_we, g_start;
    reg         g_wset_we;
    reg         g_cfg_we, g_ld_start;
    reg  [10:0] g_cfg_addr;
    reg  [7:0]  g_cfg_data;
    reg  [4:0]  g_ld_bw;
    reg  [1:0]  g_ld_ctx;
    wire        g_ld_busy;
    wire [31:0] g_ld_cycles, g_ctx_words;
    reg  [9:0]  g_wset_addr;
    reg  [7:0]  g_wset_data;
    reg  [4:0]  g_w_addr;
    reg  [63:0] g_w_din;
    reg  [6:0]  g_a_word;
    reg  [63:0] g_a_din;
    reg  [31:0] g_n, g_kd;
    reg  [3:0]  g_w;
    wire [7:0]  g_rbase;
    wire        g_done;
    wire [31:0] g_cyc, g_macs;
    reg        disp, w_run, busy_d, g_wait, g_ld_pending, g_ld_seen;
    reg        rv_pending;
    reg [15:0] g_bdelay;                // stream B joins after this many waves

    // ---------------- core accounting ----------------
    // Measurement boundary: cycles the core is doing something, plus the bytes it
    // moved between the array and its own RAM.  UART time is not here and never
    // should be -- the link is an interactor, not the machine.
    reg [31:0] core_cyc, mem_in, mem_out, ops;
    wire core_active = p_busy | pa_busy | xd_busy | rv_busy | g_start_busy;

    always @(posedge clk) begin
        if (rst) begin
            core_cyc <= 32'd0; mem_in <= 32'd0; mem_out <= 32'd0; ops <= 32'd0;
        end else begin
            if (core_active) core_cyc <= core_cyc + 32'd1;
            if (xd_x_we)  mem_in  <= mem_in  + 32'd8;
            if (rv_w_we)  mem_out <= mem_out + 32'd4;
            if (p_act_en) mem_in  <= mem_in  + 32'd1;
            if (g_start)  ops     <= ops     + 32'd1;
        end
    end

    // ---------------- reverse DMA: rmem -> lram ----------------
    reg        rv_go, rv_busy, rv_fin;
    reg        rv_w_we;
    reg [12:0] rv_w_addr;
    reg [31:0] rv_w_data;
    reg [12:0] rv_dst, rv_cnt, rv_i;
    reg [1:0]  rv_st;
    reg [8:0]  rm_raddr;
    wire [31:0] rm_rdata;

    always @(posedge clk) begin
        if (rst) begin
            rv_st <= 2'd0; rv_busy <= 1'b0; rv_fin <= 1'b0;
            rv_i <= 13'd0; rm_raddr <= 9'd0;
        end else begin
            rv_fin <= 1'b0;
            rv_w_we <= 1'b0;
            case (rv_st)
                2'd0: if (rv_go) begin
                    rv_busy <= 1'b1; rv_i <= 13'd0; rm_raddr <= 9'd0; rv_st <= 2'd1;
                end
                2'd1: rv_st <= 2'd2;                       // registered read lands
                default: begin
                    rv_st        <= 2'd1;
                    rv_w_we      <= 1'b1;
                    rv_w_addr    <= rv_dst + rv_i;
                    rv_w_data    <= rm_rdata;
                    rv_i      <= rv_i + 13'd1;
                    rm_raddr  <= rv_i[8:0] + 9'd1;
                    if (rv_i + 13'd1 >= rv_cnt) begin
                        rv_busy <= 1'b0; rv_fin <= 1'b1; rv_st <= 2'd0;
                    end
                end
            endcase
        end
    end

    // ---------------- on-chip DMA: lram -> engine memories ----------------
    // kind 0 = wmem (32 x 64 bit), kind 1 = amem (32 x 8 bytes).  Two lram words
    // (8 bytes) per target word, so a tile refill costs a few hundred cycles and
    // no link traffic at all.
    reg        xd_go, xd_kind, xd_busy, xd_fin, xd_pending;
    reg [12:0] xd_src, xd_cnt, xd_i, xd_raddr;
    reg [2:0]  xd_st;
    reg [31:0] xd_lo;
    reg        xd_x_we;
    reg [7:0]  xd_x_addr;
    reg [63:0] xd_x_din;
    wire       eng_w_we   = g_w_we | (xd_x_we & ~xd_kind);
    wire       eng_a_we   = g_a_we | (xd_x_we &  xd_kind);
    wire [4:0] eng_w_addr = xd_x_we ? xd_x_addr[4:0] : g_w_addr[4:0];
    wire [7:0] eng_a_word = xd_x_we ? xd_x_addr     : g_a_word;
    wire [63:0] eng_w_din = xd_x_we ? xd_x_din : g_w_din;
    wire [63:0] eng_a_din = xd_x_we ? xd_x_din : g_a_din;

    // ---------------- on-chip launch RAM (32 KB) ----------------
    // Descriptors + per-launch log live here so arrivals never touch the UART:
    // a 921600-baud link tops out around 5k launches/s, the array does ~800k/s.
    reg  [31:0] lram [0:8191];
    reg  [31:0] lram_q;
    wire        lram_we;
    wire [12:0] lram_waddr, lram_raddr;
    wire [31:0] lram_wdata;
    reg         h_lram_we;
    reg  [12:0] h_lram_waddr, h_lram_raddr;
    reg  [31:0] h_lram_wdata;
    wire        p_lram_we;
    wire [12:0] p_lram_waddr, p_lram_raddr;
    wire [31:0] p_lram_wdata;
    reg         rd_pending, rd_p2;
    reg         dw_pending;              // multi-word read in progress
    reg  [4:0]  dw_n, dw_i;
    reg  [12:0] dw_addr;
    reg  [1:0]  dw_st;
    reg  [12:0] rd_addr;
    reg  [7:0]  areg [0:1023];
    reg         h_areg_we;
    reg  [9:0]  h_areg_addr;
    reg  [7:0]  h_areg_data;
    wire [9:0]  p_act_addr;
    wire        p_act_en;
    reg  [7:0]  areg_q;
    always @(posedge clk) begin
        if (h_areg_we) areg[h_areg_addr] <= h_areg_data;
        areg_q <= areg[p_act_addr];
    end
    wire        p_busy, p_done, p_start;
    wire        g_start_busy;
    wire [31:0] p_n, p_k, p_launches, p_sum_wait, p_max_wait, p_total, p_stalls;
    wire [5:0]  p_w;
    wire        p_mode;
    reg  [1:0]  pa_bd;
    reg  [11:0] p_count;
    reg  [15:0] p_gap;
    reg         p_go;

    assign lram_we    = p_lram_we | h_lram_we | rv_w_we;
    assign lram_waddr = p_lram_we ? p_lram_waddr
                      : rv_w_we  ? rv_w_addr
                      : h_lram_waddr;
    assign lram_wdata = p_lram_we ? p_lram_wdata
                      : rv_w_we  ? rv_w_data
                      : h_lram_wdata;
    assign lram_raddr = p_busy  ? p_lram_raddr
                      : xd_busy ? xd_raddr
                      : h_lram_raddr;

    always @(posedge clk) begin
        if (lram_we) lram[lram_waddr] <= lram_wdata;
        lram_q <= lram[lram_raddr];
    end

    always @(posedge clk) begin
        if (rst) begin
            xd_st <= 3'd0; xd_busy <= 1'b0; xd_fin <= 1'b0;
            xd_i <= 13'd0; xd_lo <= 32'd0; xd_x_we <= 1'b0;
        end else begin
            xd_fin <= 1'b0;
            xd_x_we <= 1'b0;
            case (xd_st)
                3'd0: if (xd_go) begin
                    xd_busy <= 1'b1; xd_i <= 13'd0; xd_st <= 3'd1;
                end
                3'd1: begin                       // put the address on the RAM port
                    xd_raddr <= xd_src + {xd_i, 1'b0};
                    xd_st <= 3'd2;
                end
                3'd2: xd_st <= 3'd3;              // registered read lands at the end
                3'd3: begin                       // keep word 0, fetch word 1
                    xd_lo    <= lram_q;
                    xd_raddr <= xd_src + {xd_i, 1'b0} + 13'd1;
                    xd_st    <= 3'd4;
                end
                3'd4: xd_st <= 3'd5;              // registered read of word 1 lands
                default: begin                    // 3'd4: lram_q is word 1 now
                    if (xd_kind == 1'b0) begin
                        xd_x_we   <= 1'b1;
                        xd_x_addr <= xd_i[7:0];
                        xd_x_din  <= {lram_q, xd_lo};
                    end else begin
                        xd_x_we   <= 1'b1;
                        xd_x_addr <= xd_i[7:0];
                        xd_x_din  <= {lram_q, xd_lo};
                    end
                    xd_i <= xd_i + 13'd1;
                    if (xd_i + 13'd1 >= xd_cnt) begin
                        xd_busy <= 1'b0; xd_fin <= 1'b1; xd_st <= 3'd0;
                    end else xd_st <= 3'd1;
                end
            endcase
        end
    end

    launch_pump #(.AW(12), .QD(4)) u_pump (
        .clk(clk), .rst(rst), .start(p_go), .count(p_count), .gap(p_gap),
        .ram_we(p_lram_we), .ram_waddr(p_lram_waddr), .ram_wdata(p_lram_wdata),
        .ram_raddr(p_lram_raddr), .ram_rdata(lram_q),
        .arr_start(p_start), .arr_n(p_n), .arr_k(p_k), .arr_w(p_w), .arr_mode(p_mode),
        .arr_busy(pa_busy), .arr_cyc(pa_cyc),
        .act_en(p_act_en), .act_addr(p_act_addr), .act_byte(areg_q),
        .busy(p_busy), .done(p_done), .launches(p_launches), .sum_wait(p_sum_wait),
        .max_wait(p_max_wait), .total_cycles(p_total), .stalls(p_stalls)
    );

    // the pump owns the array while it runs, otherwise the host drives it
    wire        arr_start = run_pulse | p_start;
    wire [31:0] arr_n     = p_busy ? p_n : regs[1];
    wire [31:0] arr_k     = p_busy ? p_k : regs[2];
    wire [5:0]  arr_w     = p_busy ? p_w : regs[6][5:0];
    wire        arr_mode  = p_busy ? p_mode : regs[0][1];

    // ---------------- PE array (w x h, measured config cost) ----------------
    reg         run_pulse;

    pe_array #(.AW(16), .AH(16), .CFG_CLKS(4)) u_pe (
        .clk(clk), .rst(rst),
        .start(arr_start),
        .mode(arr_mode),
        .remap_en(regs[0][2]),
        .refill(regs[14][0]),
        .wset_we(g_wset_we),
        .wset_addr(g_wset_addr),
        .wset_data(g_wset_data),
        .cfg_we(g_cfg_we), .cfg_addr(g_cfg_addr), .cfg_data(g_cfg_data),
        .ld_start(g_ld_start), .ld_bw(g_ld_bw), .ld_ctx(g_ld_ctx),
        .ld_busy(g_ld_busy), .ld_cycles(g_ld_cycles), .ctx_sel(regs[14][1]),
        .ctx_words(g_ctx_words),
        .dual(regs[0][3]),
        .n(arr_n),
        .n_b(regs[11]),
        .w_a(regs[12][5:0]),
        .k(arr_k),
        .k_b(regs[13]),
        .b_delay(g_bdelay),
        .width(arr_w),
        .act_en(p_act_en), .act_data(areg_q),
        .rows(regs[9][4:0]),
        .busy(pa_busy),
        .done(),
        .cyc_out(pa_cyc),
        .remap_cnt(pa_remaps),
        .remap_clks(pa_rcfg),
        .macs_out(pa_macs),
        .fill_out(pa_fill),
        .acc_sum(pa_acc)
    );

    // ---------------- real GEMM engine ----------------
    wire [127:0] g_rd4;

    assign g_rbase = {f_pl[0][4:0], 3'b000} + {6'd0, f_pl[1][1:0], 2'b00};

    gemm_eng #(.NROW(32), .KD(32)) u_gemm (
        .clk(clk), .rst(rst),
        .w_we(eng_w_we), .w_addr(eng_w_addr), .w_din(eng_w_din),
        .a_we(eng_a_we), .a_word(eng_a_word), .a_din(eng_a_din),
        .start(g_start), .n(g_n), .kd(g_kd), .width(g_w),
        .busy(g_start_busy), .done(g_done), .cycles(g_cyc), .macs(g_macs),
        .r_base(g_rbase), .r_dout4(g_rd4),
        .rm_raddr(rm_raddr), .rm_rdata(rm_rdata)
    );

    // ---------------- frame / response logic (single driver for regs) ----------------
    reg [7:0]  f_cmd, f_len, f_pl [0:15], f_pcnt, f_crc;
    reg [1:0]  f_idx;

    reg [7:0]  r_buf [0:63];
    reg [6:0]  r_len, r_idx;
    reg        r_go, s_esc, q_push;
    reg [7:0]  r_crc, s_escb, q_byte;

    reg [7:0]  txmem [0:63];
    reg [6:0]  tqw, tqr;
    wire [6:0] tqocc = tqw - tqr;

    reg [31:0] wave_cnt;

    integer    ri;
    always @(posedge clk) begin
        if (rst) begin
            f_idx  <= 2'd0; f_cmd <= 8'd0; f_len <= 8'd0; f_pcnt <= 8'd0; f_crc <= 8'd0;
            r_buf[0] <= 8'd0; r_len <= 5'd0; r_idx <= 5'd0; r_go <= 1'b0;
            s_esc <= 1'b0; q_push <= 1'b0; r_crc <= 8'd0; s_escb <= 8'd0; q_byte <= 8'd0;
            tqw <= 7'd0; tqr <= 7'd0; disp <= 1'b0; w_run <= 1'b0; busy_d <= 1'b0;
            wave_cnt <= 32'd0;
            for (ri = 0; ri < 16; ri = ri + 1) regs[ri] <= 32'd0;
        end else begin
            disp      <= 1'b0;
            // pulses only: g_n / g_kd / g_rbase / g_wait must persist across cycles
            g_w_we    <= 1'b0;
            g_wset_we <= 1'b0;
            g_cfg_we  <= 1'b0;
            h_lram_we <= 1'b0;
            xd_go     <= 1'b0;
            rv_go     <= 1'b0;
            h_areg_we <= 1'b0;
            p_go      <= 1'b0;
            g_ld_start<= 1'b0;
            g_a_we    <= 1'b0;
            g_start   <= 1'b0;
            run_pulse <= 1'b0;      // dispatch below re-asserts it for exactly one cycle

            // ---- frame assembly ----
            if (sb_valid) begin
                case (f_idx)
                    2'd0: begin f_cmd <= sb; f_crc <= crc8(8'd0, sb); f_idx <= 2'd1; end
                    2'd1: begin f_len <= sb; f_crc <= crc8(f_crc, sb); f_pcnt <= 8'd0;
                                f_idx <= (sb == 8'd0) ? 2'd3 : 2'd2; end
                    2'd2: begin
                        f_pl[f_pcnt[3:0]] <= sb;
                        f_crc  <= crc8(f_crc, sb);
                        f_pcnt <= f_pcnt + 8'd1;
                        if (f_pcnt + 8'd1 == f_len) f_idx <= 2'd3;
                    end
                    default: begin
                        if (sb == f_crc) disp <= 1'b1;
                        f_idx <= 2'd0;
                    end
                endcase
            end
            if (sb_end) f_idx <= 2'd0;

            g_w_we  <= 1'b0;
            g_a_we  <= 1'b0;
            g_start <= 1'b0;

            // ---- dispatch ----
            if (disp) begin
                case (f_cmd)
                    8'h01: begin
                        r_buf[0] <= 8'h81; r_buf[1] <= 8'd4;
                        r_buf[2] <= "0"; r_buf[3] <= "0"; r_buf[4] <= "0"; r_buf[5] <= "3";
                        r_len <= 5'd6; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h10: begin
                        regs[f_pl[0][3:0]] <= {f_pl[4], f_pl[3], f_pl[2], f_pl[1]};
                        r_buf[0] <= 8'h90; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h11: begin
                        r_buf[0] <= 8'h91; r_buf[1] <= 8'd5; r_buf[2] <= f_pl[0];
                        r_buf[3] <= regs[f_pl[0][3:0]][7:0];
                        r_buf[4] <= regs[f_pl[0][3:0]][15:8];
                        r_buf[5] <= regs[f_pl[0][3:0]][23:16];
                        r_buf[6] <= regs[f_pl[0][3:0]][31:24];
                        r_len <= 5'd7; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h3B: begin                       // XDMA kind, src(2), cnt(2)
                        xd_kind <= f_pl[0][0];
                        xd_src  <= {f_pl[2][4:0], f_pl[1]};
                        xd_cnt  <= {f_pl[4][4:0], f_pl[3]};
                        xd_go   <= 1'b1;
                        xd_pending <= 1'b1;
                    end
                    8'h39: begin                       // RVMA dst(2), cnt(2)
                        rv_dst <= {f_pl[1][4:0], f_pl[0]};
                        rv_cnt <= {f_pl[3][4:0], f_pl[2]};
                        rv_go  <= 1'b1;
                        rv_pending <= 1'b1;
                    end
                    8'h43: begin                       // CSTAT -> core accounting
                        r_buf[0] <= 8'hC3; r_buf[1] <= 8'd16;
                        r_buf[2] <= core_cyc[7:0];   r_buf[3] <= core_cyc[15:8];
                        r_buf[4] <= core_cyc[23:16]; r_buf[5] <= core_cyc[31:24];
                        r_buf[6] <= mem_in[7:0];     r_buf[7] <= mem_in[15:8];
                        r_buf[8] <= mem_in[23:16];   r_buf[9] <= mem_in[31:24];
                        r_buf[10] <= mem_out[7:0];   r_buf[11] <= mem_out[15:8];
                        r_buf[12] <= mem_out[23:16]; r_buf[13] <= mem_out[31:24];
                        r_buf[14] <= ops[7:0];       r_buf[15] <= ops[15:8];
                        r_buf[16] <= ops[23:16];     r_buf[17] <= ops[31:24];
                        r_len <= 5'd18; r_go <= 1'b1; r_idx <= 7'd0;
                    end
                    8'h42: begin                       // LRDW addr(2), n
                        dw_addr <= {f_pl[1][4:0], f_pl[0]};
                        dw_n    <= {3'd0, f_pl[2][4:0]};
                        dw_i    <= 5'd0;
                        dw_pending <= 1'b1;
                    end
                    8'h3A: begin                       // AWR addr_lo, addr_hi, byte
                        h_areg_addr <= {f_pl[1][1:0], f_pl[0]};
                        h_areg_data <= f_pl[2];
                        h_areg_we   <= 1'b1;
                        r_buf[0] <= 8'hBA; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h3C: begin                       // LWR addr_lo, addr_hi, b0..b3
                        h_lram_waddr <= {f_pl[1][3:0], f_pl[0]};
                        h_lram_wdata <= {f_pl[5], f_pl[4], f_pl[3], f_pl[2]};
                        h_lram_we    <= 1'b1;
                        r_buf[0] <= 8'hBC; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h3D: begin                       // PGO count(2), gap(2)
                        p_count <= {f_pl[1][3:0], f_pl[0]};
                        p_gap   <= {f_pl[3], f_pl[2]};
                        p_go    <= 1'b1;
                        r_buf[0] <= 8'hBD; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h3E: begin                       // LRD addr_lo, addr_hi
                        rd_addr    <= {f_pl[1][3:0], f_pl[0]};
                        h_lram_raddr <= {f_pl[1][3:0], f_pl[0]};
                        rd_pending <= 1'b1;
                    end
                    8'h3F: begin                       // LSTAT -> launches,max_wait,total,stalls
                        r_buf[0] <= 8'hBF; r_buf[1] <= 8'd16;
                        r_buf[2] <= p_launches[7:0];   r_buf[3] <= p_launches[15:8];
                        r_buf[4] <= p_launches[23:16]; r_buf[5] <= p_launches[31:24];
                        r_buf[6] <= p_max_wait[7:0];   r_buf[7] <= p_max_wait[15:8];
                        r_buf[8] <= p_max_wait[23:16]; r_buf[9] <= p_max_wait[31:24];
                        r_buf[10] <= p_total[7:0];     r_buf[11] <= p_total[15:8];
                        r_buf[12] <= p_total[23:16];   r_buf[13] <= p_total[31:24];
                        r_buf[14] <= p_stalls[7:0];    r_buf[15] <= p_stalls[15:8];
                        r_buf[16] <= p_stalls[23:16];  r_buf[17] <= p_stalls[31:24];
                        r_len <= 5'd18; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h35: begin                        // CFGWR ctx, addr_lo, addr_hi, byte
                        g_cfg_addr <= {f_pl[2][2:0], f_pl[1]};
                        g_cfg_data <= f_pl[3];
                        g_cfg_we   <= 1'b1;
                        r_buf[0] <= 8'hB5; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[1];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h36: begin                        // CFGLOAD bw, ctx
                        g_ld_bw    <= f_pl[0][4:0];
                        g_ld_ctx   <= f_pl[1][1:0];
                        g_ld_start   <= 1'b1;
                        g_ld_pending <= 1'b1;      // answer comes from the load-finished path
                    end
                    8'h37: begin                        // CTX ctx
                        regs[14][2:1] <= f_pl[0][1:0];
                        r_buf[0] <= 8'hB7; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h34: begin                        // WREG  pe_addr, byte
                        g_wset_addr <= {2'd0, f_pl[0]};
                        g_wset_data <= f_pl[1];
                        g_wset_we   <= 1'b1;
                        r_buf[0] <= 8'hB4; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h30: begin                        // WLOAD  k, b0..b7
                        g_w_addr <= f_pl[0][4:0];
                        g_w_din  <= {f_pl[8], f_pl[7], f_pl[6], f_pl[5],
                                     f_pl[4], f_pl[3], f_pl[2], f_pl[1]};
                        g_w_we   <= 1'b1;
                        r_buf[0] <= 8'hB0; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h31: begin                        // ALOAD  word, b0..b7
                        g_a_word <= f_pl[0][6:0];
                        g_a_din  <= {f_pl[8], f_pl[7], f_pl[6], f_pl[5],
                                     f_pl[4], f_pl[3], f_pl[2], f_pl[1]};
                        g_a_we   <= 1'b1;
                        r_buf[0] <= 8'hB1; r_buf[1] <= 8'd1; r_buf[2] <= f_pl[0];
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h32: begin                        // GEMM n, kd
                        g_n      <= {24'd0, f_pl[0]};
                        g_kd     <= {24'd0, f_pl[1]};
                        g_w      <= f_pl[2][3:0];
                        g_start  <= 1'b1;
                        g_wait   <= 1'b1;
                    end
                    8'h33: begin                        // RESP row, half
                        r_buf[0] <= 8'h93; r_buf[1] <= 8'd16;
                        r_buf[2]  <= g_rd4[7:0];   r_buf[3]  <= g_rd4[15:8];
                        r_buf[4]  <= g_rd4[23:16]; r_buf[5]  <= g_rd4[31:24];
                        r_buf[6]  <= g_rd4[39:32]; r_buf[7]  <= g_rd4[47:40];
                        r_buf[8]  <= g_rd4[55:48]; r_buf[9]  <= g_rd4[63:56];
                        r_buf[10] <= g_rd4[71:64]; r_buf[11] <= g_rd4[79:72];
                        r_buf[12] <= g_rd4[87:80]; r_buf[13] <= g_rd4[95:88];
                        r_buf[14] <= g_rd4[103:96]; r_buf[15] <= g_rd4[111:104];
                        r_buf[16] <= g_rd4[119:112]; r_buf[17] <= g_rd4[127:120];
                        r_len <= 5'd18; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h38: begin                       // BDELAY waves(2)  B joins late
                        g_bdelay <= {f_pl[1], f_pl[0]};
                        r_buf[0] <= 8'hB8; r_buf[1] <= 8'd2;
                        r_buf[2] <= f_pl[0]; r_buf[3] <= f_pl[1];
                        r_len <= 5'd4; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                    8'h21: begin                       // RUN2: nA,nB,k(2),wa,rows,remap,kb(2)
                        regs[0][1] <= 1'b1;
                        regs[0][2] <= f_pl[5][0];
                        regs[0][3] <= 1'b1;
                        regs[1]    <= {24'd0, f_pl[0]};
                        regs[11]   <= {24'd0, f_pl[1]};
                        regs[2]    <= {16'd0, f_pl[3], f_pl[2]};
                        regs[12]   <= {27'd0, f_pl[4][4:0]};
                        regs[9]    <= {24'd0, f_pl[5]};
                        regs[13]   <= {16'd0, f_pl[8], f_pl[7]};
                        regs[6]    <= 32'd16;
                        run_pulse  <= 1'b1;
                        w_run      <= 1'b1;
                    end
                    8'h20: begin                       // RUN mode,n,k(2),width,rows,remap
                        regs[0][1] <= f_pl[0][0];
                        regs[0][2] <= f_pl[6][0];
                        regs[0][3] <= 1'b0;
                        regs[1]    <= {24'd0, f_pl[1]};
                        regs[2]    <= {16'd0, f_pl[3], f_pl[2]};
                        regs[13]   <= {16'd0, f_pl[3], f_pl[2]};
                        regs[6]    <= {24'd0, f_pl[4]};
                        regs[9]    <= {24'd0, f_pl[5]};
                        regs[14]   <= {31'd0, f_pl[7][0]};
                        run_pulse  <= 1'b1;
                        w_run      <= 1'b1;
                    end
                    default: begin
                        r_buf[0] <= 8'hFF; r_buf[1] <= 8'd1; r_buf[2] <= f_cmd;
                        r_len <= 5'd3; r_go <= 1'b1; r_idx <= 5'd0;
                    end
                endcase
            end

            // ---- RUN bookkeeping: start pulse, wait for done, then answer ----
            // status registers follow the array whoever launched it (host or pump)
            pa_bd <= {pa_bd[0], pa_busy};
            if (pa_bd == 2'b10) begin    // one cycle after busy falls: acc_sum is fresh
                regs[4]  <= pa_cyc;
                regs[5]  <= pa_acc;
                regs[7]  <= pa_remaps;
                regs[8]  <= pa_rcfg;
                regs[10] <= pa_macs;
                regs[15] <= pa_fill;
            end
            if (w_run && busy_d && !pa_busy) begin
                regs[3][1] <= 1'b1;
                regs[4]    <= pa_cyc;
                regs[5]    <= pa_acc;
                regs[7]    <= pa_remaps;
                regs[8]    <= pa_rcfg;
                regs[10]   <= pa_macs;
                regs[15]   <= pa_fill;
                r_buf[0] <= regs[0][3] ? 8'hA1 : 8'hA0; r_buf[1] <= 8'd4;
                r_buf[2] <= pa_cyc[7:0];
                r_buf[3] <= pa_cyc[15:8];
                r_buf[4] <= pa_cyc[23:16];
                r_buf[5] <= pa_cyc[31:24];
                r_len <= 5'd6; r_go <= 1'b1; r_idx <= 5'd0;
                w_run <= 1'b0;
            end
            // ---- reverse DMA completion ----
            if (rv_pending && rv_fin) begin
                rv_pending <= 1'b0;
                r_buf[0] <= 8'hB9; r_buf[1] <= 8'd2;
                r_buf[2] <= rv_cnt[7:0]; r_buf[3] <= {3'd0, rv_cnt[12:8]};
                r_len <= 5'd4; r_go <= 1'b1; r_idx <= 5'd0;
            end
            // ---- multi-word read: fill the frame straight out of the RAM ----
            if (dw_pending) begin
                if (dw_st == 2'd0) begin
                    h_lram_raddr <= dw_addr + {8'd0, dw_i};
                    dw_st <= 2'd1;
                end else if (dw_st == 2'd1) begin
                    dw_st <= 2'd2;              // registered read lands here
                end else begin
                    r_buf[{dw_i, 2'b00} + 5'd2] <= lram_q[7:0];
                    r_buf[{dw_i, 2'b00} + 5'd3] <= lram_q[15:8];
                    r_buf[{dw_i, 2'b00} + 5'd4] <= lram_q[23:16];
                    r_buf[{dw_i, 2'b00} + 5'd5] <= lram_q[31:24];
                    if (dw_i + 5'd1 >= dw_n) begin
                        r_buf[0] <= 8'hC2;
                        r_buf[1] <= {dw_n, 2'b00};
                        r_len    <= {dw_n, 2'b00} + 7'd2;
                        r_go     <= 1'b1; r_idx <= 7'd0;
                        dw_pending <= 1'b0; dw_i <= 5'd0; dw_st <= 2'd0;
                    end else begin
                        dw_i <= dw_i + 5'd1;
                        h_lram_raddr <= dw_addr + {8'd0, dw_i} + 13'd1;
                        dw_st <= 2'd1;
                    end
                end
            end
            if (xd_pending && xd_fin) begin
                xd_pending <= 1'b0;
                r_buf[0] <= 8'hBB; r_buf[1] <= 8'd2;
                r_buf[2] <= xd_cnt[7:0]; r_buf[3] <= {3'd0, xd_cnt[12:8]};
                r_len <= 5'd4; r_go <= 1'b1; r_idx <= 5'd0;
            end
            if (rd_pending) begin
                rd_pending <= 1'b0; rd_p2 <= 1'b1;
            end else if (rd_p2) begin
                r_buf[0] <= 8'hBE; r_buf[1] <= 8'd6;
                r_buf[2] <= rd_addr[7:0]; r_buf[3] <= {4'd0, rd_addr[11:8]};
                r_buf[4] <= lram_q[7:0];  r_buf[5] <= lram_q[15:8];
                r_buf[6] <= lram_q[23:16]; r_buf[7] <= lram_q[31:24];
                r_len <= 5'd8; r_go <= 1'b1; r_idx <= 5'd0;
                rd_p2 <= 1'b0;
            end
            if (g_ld_busy) g_ld_seen <= 1'b1;
            if (g_ld_pending && g_ld_seen && !g_ld_busy) begin
                r_buf[0] <= 8'hA3; r_buf[1] <= 8'd4;
                r_buf[2] <= g_ld_cycles[7:0];   r_buf[3] <= g_ld_cycles[15:8];
                r_buf[4] <= g_ld_cycles[23:16]; r_buf[5] <= g_ld_cycles[31:24];
                r_len <= 5'd6; r_go <= 1'b1; r_idx <= 5'd0;
                g_ld_pending <= 1'b0;
            g_ld_seen    <= 1'b0;
            end
            if (g_wait && g_done) begin
                r_buf[0] <= 8'hA2; r_buf[1] <= 8'd4;
                r_buf[2] <= g_cyc[7:0];   r_buf[3] <= g_cyc[15:8];
                r_buf[4] <= g_cyc[23:16]; r_buf[5] <= g_cyc[31:24];
                r_len <= 5'd6; r_go <= 1'b1; r_idx <= 5'd0;
                g_wait <= 1'b0;
            end
            if (w_run) wave_cnt <= wave_cnt + 32'd1;
            busy_d     <= pa_busy;
            regs[3][0] <= pa_busy;

            // ---- sender ----
            q_push <= 1'b0;
            if (r_go) begin
                if (s_esc) begin
                    if (tqocc < 7'd58) begin q_byte <= s_escb; q_push <= 1'b1; s_esc <= 1'b0; end
                end else if (tqocc < 7'd58) begin
                    if (r_idx < r_len) begin
                        if (r_buf[r_idx] == SLIP_END) begin
                            q_byte <= SLIP_ESC; q_push <= 1'b1; s_escb <= SLIP_TEND; s_esc <= 1'b1;
                        end else if (r_buf[r_idx] == SLIP_ESC) begin
                            q_byte <= SLIP_ESC; q_push <= 1'b1; s_escb <= SLIP_TESC; s_esc <= 1'b1;
                        end else begin
                            q_byte <= r_buf[r_idx]; q_push <= 1'b1;
                        end
                        r_crc <= (r_idx == 5'd0) ? crc8(8'd0, r_buf[0]) : crc8(r_crc, r_buf[r_idx]);
                        r_idx <= r_idx + 5'd1;
                    end else if (r_idx == r_len) begin
                        // the crc byte must be escaped like any other body byte
                        if (r_crc == SLIP_END) begin
                            q_byte <= SLIP_ESC; q_push <= 1'b1; s_escb <= SLIP_TEND; s_esc <= 1'b1;
                        end else if (r_crc == SLIP_ESC) begin
                            q_byte <= SLIP_ESC; q_push <= 1'b1; s_escb <= SLIP_TESC; s_esc <= 1'b1;
                        end else begin
                            q_byte <= r_crc; q_push <= 1'b1;
                        end
                        r_idx <= r_idx + 5'd1;
                    end else begin
                        q_byte <= SLIP_END; q_push <= 1'b1;
                        r_go <= 1'b0; r_idx <= 5'd0;
                    end
                end
            end

            // ---- tx queue ----
            if (q_push && tqocc < 7'd60) begin
                txmem[tqw[5:0]] <= q_byte;
                tqw <= tqw + 7'd1;
            end
            tx_send <= 1'b0;
            if (tqocc > 7'd0 && !tx_busy && !tx_send) begin
                tx_data <= txmem[tqr[5:0]];
                tx_send <= 1'b1;
            end
            if (tx_send) tqr <= tqr + 7'd1;
        end
    end

    // ---------------- debug leds ----------------
    reg [23:0] hb;
    always @(posedge clk) hb <= hb + 24'd1;
    assign led[0]   = hb[23];
    assign led[7:1] = {4'd0, tqocc[2:0]};
endmodule
