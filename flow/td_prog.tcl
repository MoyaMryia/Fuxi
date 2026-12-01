# Headless JTAG download of a bitstream over the on-board USB-JTAG cable.
set bit  $::env(EXP_BIT)
set mode [expr {[info exists ::env(EXP_PROG_MODE)] ? $::env(EXP_PROG_MODE) : "jtag"}]

set dev [read_device_id]
puts "=== cable ok, device: $dev ==="
download -mode $mode -bit $bit
puts "=== TD PROG DONE ==="
