// launch_pump - drive the array from an on-chip descriptor RAM, not from the UART.
//
// Why: a 921600-baud link offers ~400-5000 launches/s while the array serves one
// in 1.2-3.6 us (up to ~800k/s).  With arrivals coming out of a RAM the array can
// be saturated, a real queue forms, and the streaming rate is measurable.
// Every launch's cycle count and queueing delay is written back into the same RAM,
// so the slow link carries the results once, after the run.
//
// Descriptor word (32 bit): [7:0] n  [23:8] k  [29:24] width  [31] mode
//   rows is fixed at 8 for this board (the array uses h=8 lanes).
//
// Memory map (4096 x 32 RAM lives in serial_top):
//   0    .. 1023  descriptors, consumed in order
//   2048 .. 3071  log: {wait[31:16], cycles[15:0]} of each completed launch
//
// Arrivals and dispatches are two independent state machines inside one clocked
// block (single driver per net): ARRIVE pops a descriptor every `gap` cycles,
// DISPATCH starts the array as soon as it is free.
module launch_pump #(
    parameter AW = 12,
    parameter QD = 4
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          start,          // one cycle: begin pumping
    input  wire [AW-1:0] count,          // number of descriptors to consume
    input  wire [15:0]   gap,            // idle cycles between arrivals
    // descriptor RAM: 1 write port (log) + 1 registered read port (fetch)
    output reg           ram_we,
    output reg  [AW-1:0] ram_waddr,
    output reg  [31:0]   ram_wdata,
    output reg  [AW-1:0] ram_raddr,
    input  wire [31:0]   ram_rdata,
    // operand stream: one real activation byte per cycle
    output reg           act_en,
    output reg  [9:0]    act_addr,
    input  wire [7:0]    act_byte,
    // array control
    output reg           arr_start,
    output reg  [31:0]   arr_n,
    output reg  [31:0]   arr_k,
    output reg  [5:0]    arr_w,
    output reg           arr_mode,
    input  wire          arr_busy,
    input  wire [31:0]   arr_cyc,
    // status
    output reg           busy,
    output reg           done,
    output reg  [31:0]   launches,
    output reg  [31:0]   sum_wait,
    output reg  [31:0]   max_wait,
    output reg  [31:0]   total_cycles,
    output reg  [31:0]   stalls          // cycles an arrival found the queue full
);

    localparam LOG_BASE = 12'd2048;
    localparam A_IDLE = 2'd0, A_WAIT = 2'd1, A_FETCH = 2'd2, A_DONE = 2'd3;
    localparam D_IDLE = 1'b0,  D_RUN  = 1'b1;

    reg [31:0] tick, t0;

    // descriptor queue
    reg [31:0] q_n [0:QD-1];
    reg [31:0] q_k [0:QD-1];
    reg [5:0]  q_w [0:QD-1];
    reg        q_m [0:QD-1];
    reg [31:0] q_t [0:QD-1];
    reg [1:0]  q_head, q_tail;
    reg [2:0]  q_cnt;

    reg [1:0]  ast;
    reg [AW-1:0] rd_ptr, nleft;
    reg [15:0] gap_cnt;

    reg        dst, armed, seen_busy;
    reg [31:0] cur_t, lt;      // arrival tick / launch tick
    reg [AW-1:0] log_ptr;

    wire [31:0] wt  = tick - cur_t;    // arrival -> completion
    wire [31:0] svc = tick - lt;       // launch  -> completion
    wire q_full  = (q_cnt == QD[2:0]);
    wire q_empty = (q_cnt == 3'd0);

    // one arrival per FETCH cycle, one dispatch when the array is free
    reg [9:0] act_ptr;
    wire push = (ast == A_FETCH);
    wire pop  = (dst == D_IDLE) && armed && !q_empty && !arr_busy;

    always @(posedge clk) begin
        if (rst) tick <= 32'd0;
        else     tick <= tick + 32'd1;
    end

    always @(posedge clk) begin
        if (rst) begin
            ast <= A_IDLE; dst <= D_IDLE;
            ram_we <= 1'b0; ram_waddr <= 12'd0; ram_wdata <= 32'd0;
            ram_raddr <= 12'd0;
            arr_start <= 1'b0; arr_n <= 32'd0; arr_k <= 32'd0;
            arr_w <= 6'd16; arr_mode <= 1'b0;
            busy <= 1'b0; done <= 1'b0;
            launches <= 32'd0; sum_wait <= 32'd0; max_wait <= 32'd0;
            total_cycles <= 32'd0; stalls <= 32'd0;
            rd_ptr <= 12'd0; nleft <= 12'd0; gap_cnt <= 16'd0;
            q_head <= 2'd0; q_tail <= 2'd0; q_cnt <= 3'd0;
            armed <= 1'b0; seen_busy <= 1'b0; cur_t <= 32'd0; lt <= 32'd0;
            act_en <= 1'b0; act_ptr <= 10'd0; act_addr <= 10'd0;
            log_ptr <= LOG_BASE[AW-1:0]; t0 <= 32'd0;
        end else begin
            ram_we    <= 1'b0;
            arr_start <= 1'b0;
            done      <= 1'b0;

            // ---------------- START ----------------
            if (start) begin
                ast      <= A_WAIT;
                dst      <= D_IDLE;
                armed    <= 1'b1;
                busy     <= 1'b1;
                t0       <= tick;
                rd_ptr   <= 12'd0;
                nleft    <= count;
                gap_cnt  <= 16'd0;
                stalls   <= 32'd0;
                launches <= 32'd0;
                sum_wait <= 32'd0;
                max_wait <= 32'd0;
                log_ptr  <= LOG_BASE[AW-1:0];
                q_head   <= 2'd0;
                q_tail   <= 2'd0;
                q_cnt    <= 3'd0;
                seen_busy<= 1'b0;
            end else begin
                // ---------------- ARRIVE ----------------
                case (ast)
                    A_WAIT: begin
                        if (nleft == {AW{1'b0}})          ast <= A_DONE;
                        else if (q_full) begin
                            stalls <= stalls + 32'd1;
                            if (gap_cnt != 16'd0) gap_cnt <= gap_cnt - 16'd1;
                        end else if (gap_cnt == 16'd0) begin
                            ram_raddr <= rd_ptr;
                            ast       <= A_FETCH;
                        end else gap_cnt <= gap_cnt - 16'd1;
                    end
                    A_FETCH: begin
                        ast     <= A_WAIT;
                        rd_ptr  <= rd_ptr + 12'd1;
                        nleft   <= nleft - 12'd1;
                        gap_cnt <= gap;
                    end
                    default: ;
                endcase

                // ---------------- OPERAND STREAM ----------------
            // One word per cycle out of the RAM region at 1024, restarting at
            // every launch, so the mesh is fed real data instead of the LFSR.
            if (dst == D_RUN && arr_busy) begin
                act_en   <= 1'b1;
                act_addr <= act_ptr;
                act_ptr  <= act_ptr + 10'd1;
            end else begin
                act_en    <= 1'b0;
            end

            // ---------------- DISPATCH / LOG ----------------
                case (dst)
                    D_IDLE: if (pop && !push) begin
                        arr_n     <= q_n[q_head];
                        arr_k     <= q_k[q_head];
                        arr_w     <= q_w[q_head];
                        arr_mode  <= q_m[q_head];
                        cur_t     <= q_t[q_head];
                        lt        <= tick;
                        arr_start <= 1'b1;
                        seen_busy <= 1'b0;
                        act_ptr   <= 10'd0;
                        dst       <= D_RUN;
                    end
                    D_RUN: begin
                        if (arr_busy) seen_busy <= 1'b1;
                        else if (seen_busy) begin
                            ram_we    <= 1'b1;
                            ram_waddr <= log_ptr;
                            // log = {queueing wait, service time}, both measured by
                            // the pump: tick stamps, not the array's own counter
                            ram_wdata <= {(wt > 32'hFFFF) ? 16'hFFFF : wt[15:0],
                                          (svc > 32'hFFFF) ? 16'hFFFF : svc[15:0]};
                            log_ptr   <= log_ptr + 12'd1;
                            launches  <= launches + 32'd1;
                            sum_wait  <= sum_wait + wt;
                            if (wt > max_wait) max_wait <= wt;
                            dst       <= D_IDLE;
                        end
                    end
                endcase

                // ---------------- QUEUE POINTERS (single driver) ----------------
                if (push) begin
                    q_n[q_tail] <= {24'd0, ram_rdata[7:0]};
                    q_k[q_tail] <= {8'd0, ram_rdata[23:8]};
                    q_w[q_tail] <= ram_rdata[29:24];
                    q_m[q_tail] <= ram_rdata[31];
                    q_t[q_tail] <= tick;
                    q_tail      <= (q_tail == QD-1) ? 2'd0 : q_tail + 2'd1;
                end
                if (pop) begin
                    q_head <= (q_head == QD-1) ? 2'd0 : q_head + 2'd1;
                end
                case ({push, pop})
                    2'b10:   q_cnt <= q_cnt + 3'd1;
                    2'b01:   q_cnt <= q_cnt - 3'd1;
                    default: ;
                endcase

                // ---------------- FINISH ----------------
                if (armed && (ast == A_DONE) && q_empty && !arr_busy && (dst == D_IDLE)) begin
                    total_cycles <= tick - t0;
                    busy         <= 1'b0;
                    done         <= 1'b1;
                    armed        <= 1'b0;
                end
            end
        end
    end
endmodule
