// pump_tb - launch_pump against a fake array with known service time.
//   gap = 0   -> the array is the bottleneck, the queue fills, waits > 0
//   gap = 200 -> arrivals are slower than service, waits == 0
`timescale 1ns/1ps
module pump_tb;
    reg clk = 0, rst = 1, start = 0;
    reg [11:0] count = 12'd6;
    reg [15:0] gap = 16'd0;

    wire        ram_we;
    wire [11:0] ram_waddr, ram_raddr;
    wire [31:0] ram_wdata;
    reg  [31:0] ram_rdata;
    reg  [31:0] mem [0:4095];

    always @(posedge clk) begin
        if (ram_we) mem[ram_waddr] <= ram_wdata;
        ram_rdata <= mem[ram_raddr];
    end

    wire        arr_start, arr_mode;
    wire [31:0] arr_n, arr_k;
    wire [5:0]  arr_w;
    reg         arr_busy = 0;
    reg  [31:0] arr_cyc = 0, left = 0;

    wire        act_en;
    wire [9:0]  act_addr;
    wire [7:0]  act_byte = 8'h5A;
    wire        busy, done;
    wire [31:0] launches, sum_wait, max_wait, total_cycles, stalls;

    launch_pump #(.AW(12), .QD(4)) dut (
        .clk(clk), .rst(rst), .start(start), .count(count), .gap(gap),
        .ram_we(ram_we), .ram_waddr(ram_waddr), .ram_wdata(ram_wdata),
        .ram_raddr(ram_raddr), .ram_rdata(ram_rdata),
        .arr_start(arr_start), .arr_n(arr_n), .arr_k(arr_k), .arr_w(arr_w),
        .arr_mode(arr_mode), .arr_busy(arr_busy), .arr_cyc(arr_cyc),
        .act_en(act_en), .act_addr(act_addr), .act_byte(act_byte),
        .busy(busy), .done(done), .launches(launches), .sum_wait(sum_wait),
        .max_wait(max_wait), .total_cycles(total_cycles), .stalls(stalls));

    // fake array: 22 fill cycles + k cycles, reports its own cycle count
    always @(posedge clk) begin
        if (arr_start) begin
            left <= 32'd21 + arr_k; arr_busy <= 1'b1; arr_cyc <= 32'd22 + arr_k;
        end else if (arr_busy) begin
            if (left == 32'd0) arr_busy <= 1'b0;
            else left <= left - 32'd1;
        end
    end

    always #5 clk = ~clk;

    integer i, j, guard;
    task run_case;
        input [15:0] g;
        begin
            rst = 1; @(posedge clk); @(posedge clk); rst = 0;
            gap = g; start = 1; @(posedge clk); start = 0;
            guard = 0;
            while (done !== 1'b1 && guard < 200000) begin
                @(posedge clk); guard = guard + 1;
            end
            @(posedge clk);
            $display("gap=%0d: launches=%0d total=%0d max_wait=%0d sum_wait=%0d stalls=%0d guard=%0d",
                     g, launches, total_cycles, max_wait, sum_wait, stalls, guard);
            $write("   log:");
            for (j = 0; j < 6; j = j + 1)
                $write(" [cyc=%0d wait=%0d]", mem[2048+j][15:0], mem[2048+j][31:16]);
            $display("");
        end
    endtask

    initial begin
        for (i = 0; i < 4096; i = i + 1) mem[i] = 32'd0;
        for (i = 0; i < 16; i = i + 1)
            mem[i] = {1'b1, 6'd16, 16'd40, 8'd16};   // n=16, k=40 -> 62 cycles each
        run_case(16'd0);
        run_case(16'd200);
        $display("PUMP TB DONE");
        $finish;
    end
endmodule
