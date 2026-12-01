NAME := serial
TOP  := serial_top
SRCS := src/uart_tx.v src/uart_rx.v src/slip_rx.v src/pe_array.v src/gemm_eng.v src/serial_top.v
TBS  := tb/serial_tb.v

include flow/week.mk

# src/link_pkg.vh carries the baud divider -> rebuild the bitstream when it changes
$(BIT): src/link_pkg.vh

# host side
talk:
	@python3 host/fpga_link.py --port /dev/ttyUSB0 --selftest

tn:
	@python3 host/fpga_link.py --port /dev/ttyUSB0 --tn

# change the baud rate:  make baud BAUD=921600 && make bit && make prog
baud:
	@python3 host/setbaud.py $(BAUD)
