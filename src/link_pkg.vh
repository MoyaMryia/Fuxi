// build-time configuration (overwritten by make for a different baud rate)
localparam integer CFG_BITCLKS = 54;    // 50 MHz / 115200
localparam [7:0]   SLIP_END = 8'hC0;
localparam [7:0]   SLIP_ESC = 8'hDB;
localparam [7:0]   SLIP_TEND= 8'hDC;
localparam [7:0]   SLIP_TESC= 8'hDD;
