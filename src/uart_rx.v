// 8N1 UART receiver, pure Verilog-2001.
// Samples at mid-bit: half a bit after the start edge, then every BITCLKS.
module uart_rx #(
    parameter BITCLKS = 434
) (
    input  wire       clk,
    input  wire       rst,        // synchronous, active high
    input  wire       rx,
    output reg  [7:0] data,
    output reg        valid       // one-cycle pulse
);
    localparam S_IDLE  = 2'd0,
               S_START = 2'd1,
               S_DATA  = 2'd2,
               S_STOP  = 2'd3;

    localparam [15:0] HALFBIT = BITCLKS / 2;

    reg [1:0]  state;
    reg [15:0] cnt;
    reg [2:0]  bit_idx;
    reg [7:0]  shreg;
    reg        rx_d0, rx_d1;

    wire rx_sync = rx_d1;
    wire falling = rx_d1 & ~rx_d0;

    always @(posedge clk) begin
        rx_d0 <= rx;
        rx_d1 <= rx_d0;
    end

    always @(posedge clk) begin
        if (rst) begin
            state   <= S_IDLE;
            valid   <= 1'b0;
            data    <= 8'd0;
            cnt     <= 16'd0;
            bit_idx <= 3'd0;
            shreg   <= 8'd0;
        end else begin
            valid <= 1'b0;
            case (state)
                S_IDLE: begin
                    cnt <= 16'd0;
                    if (falling) state <= S_START;      // start bit edge
                end
                S_START: begin
                    if (cnt == HALFBIT - 16'd1) begin   // middle of start bit
                        cnt <= 16'd0;
                        if (!rx_sync) begin
                            state   <= S_DATA;
                            bit_idx <= 3'd0;
                        end else begin
                            state <= S_IDLE;            // glitch, not a start bit
                        end
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
                S_DATA: begin
                    if (cnt == BITCLKS - 1) begin       // middle of this data bit
                        cnt   <= 16'd0;
                        shreg <= {rx_sync, shreg[7:1]};
                        if (bit_idx == 3'd7) state <= S_STOP;
                        else                 bit_idx <= bit_idx + 3'd1;
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
                default: begin // S_STOP
                    if (cnt == BITCLKS - 1) begin
                        cnt   <= 16'd0;
                        data  <= shreg;
                        valid <= 1'b1;
                        state <= S_IDLE;
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
            endcase
        end
    end
endmodule
