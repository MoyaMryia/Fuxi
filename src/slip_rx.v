// SLIP decoder: byte stream -> frame bytes (END delimited, ESC unescaped).
module slip_rx (
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] b,
    input  wire       b_valid,
    output reg  [7:0] out,
    output reg        out_valid,
    output reg        frame_end
);
    localparam S_NORM = 1'b0, S_ESC = 1'b1;

    reg        state;
    reg        started;

    always @(posedge clk) begin
        if (rst) begin
            state     <= S_NORM;
            started   <= 1'b0;
            out       <= 8'd0;
            out_valid <= 1'b0;
            frame_end <= 1'b0;
        end else begin
            out_valid <= 1'b0;
            frame_end <= 1'b0;
            if (b_valid) begin
                case (state)
                    S_NORM: begin
                        if (b == 8'hC0) begin
                            if (started) begin
                                frame_end <= 1'b1;
                                started   <= 1'b0;
                            end
                        end else if (b == 8'hDB) begin
                            state   <= S_ESC;
                            started <= 1'b1;
                        end else begin
                            out       <= b;
                            out_valid <= 1'b1;
                            started   <= 1'b1;
                        end
                    end
                    default: begin // S_ESC
                        state <= S_NORM;
                        out       <= (b == 8'hDC) ? 8'hC0 :
                                     (b == 8'hDD) ? 8'hDB : b;
                        out_valid <= 1'b1;
                        started   <= 1'b1;
                    end
                endcase
            end
        end
    end
endmodule
