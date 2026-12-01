// 8N1 UART transmitter, pure Verilog-2001.
// BITCLKS = clk frequency / baud  (50 MHz / 115200 = 434)
module uart_tx #(
    parameter BITCLKS = 434
) (
    input  wire       clk,
    input  wire       rst,        // synchronous, active high
    input  wire [7:0] data,
    input  wire       send,       // one-cycle pulse
    output reg        tx,
    output reg        busy
);
    localparam S_IDLE = 2'd0, S_START = 2'd1, S_DATA = 2'd2, S_STOP = 2'd3;

    reg [1:0]  state;
    reg [15:0] cnt;
    reg [2:0]  bit_idx;
    reg [7:0]  shreg;

    always @(posedge clk) begin
        if (rst) begin
            state   <= S_IDLE;
            tx      <= 1'b1;
            busy    <= 1'b0;
            cnt     <= 16'd0;
            bit_idx <= 3'd0;
            shreg   <= 8'd0;
        end else begin
            case (state)
                S_IDLE: begin
                    tx   <= 1'b1;
                    busy <= 1'b0;
                    if (send) begin
                        shreg   <= data;
                        busy    <= 1'b1;
                        cnt     <= 16'd0;
                        state   <= S_START;
                        tx      <= 1'b0;          // start bit
                    end
                end
                S_START: begin
                    if (cnt == BITCLKS - 1) begin
                        cnt     <= 16'd0;
                        bit_idx <= 3'd0;
                        tx      <= shreg[0];
                        state   <= S_DATA;
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
                S_DATA: begin
                    if (cnt == BITCLKS - 1) begin
                        cnt <= 16'd0;
                        if (bit_idx == 3'd7) begin
                            tx    <= 1'b1;        // stop bit
                            state <= S_STOP;
                        end else begin
                            bit_idx <= bit_idx + 3'd1;
                            tx      <= shreg[bit_idx + 3'd1];
                        end
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
                default: begin // S_STOP
                    if (cnt == BITCLKS - 1) begin
                        cnt   <= 16'd0;
                        busy  <= 1'b0;
                        state <= S_IDLE;
                        tx    <= 1'b1;
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
            endcase
        end
    end
endmodule
