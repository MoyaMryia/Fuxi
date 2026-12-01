# Headless TD build: Verilog + ADC -> bitstream. No GUI involved.
# Env vars EXP_* (set by flow/week.mk) -- never use TD_* names, TD reserves
# TD_ROOT for its own installation.
#
#   create_project / add_files / analyze / top_module
#   import_device / elaborate / read_adc
#   optimize_rtl / optimize_gate / legalize_phy_inst
#   place / route / bitgen
#
# TD quirks worked around here:
#   * import_device wants a BARE db name (eagle_s20.db), not a path.
#   * create_project re-opens "<name>.al" relative to the CWD, so we cd into
#     the build dir first (otherwise a GUI .al in the project dir gets picked up).
#   * use plain "$var/path" -- some commands silently drop [file join ...].
set root   $::env(EXP_ROOT)
set family $::env(EXP_FAMILY)
set device $::env(EXP_DEVICE)
set dbfile $::env(EXP_DBFILE)
set top    $::env(EXP_TOP)
set adc    $::env(EXP_ADC)
set out    $::env(EXP_BUILD)
set name   $::env(EXP_NAME)
set bitf   $::env(EXP_BITNAME)
set srcs   [split $::env(EXP_SRCS)]

file mkdir $out
cd $out
file delete -force proj

create_project -family $family -device $device $name proj
foreach f $srcs { add_files $root/$f }
add_files $root/$adc          ;# so the generated .al also records the constraint

# analyzes every .v in the project root (not recursive -- tb/ is ignored)
analyze -dir $root
top_module $top

import_device $dbfile -package $device
elaborate -top $top
read_adc $root/$adc

optimize_rtl
optimize_gate -maparea $out/gate.area
legalize_phy_inst
export_db $out/gate.db

import_db $out/gate.db
place
route

report_io   -file $out/io.rpt
report_area -file $out/area.rpt
bitgen -bit $out/$bitf

puts "=== TD BUILD DONE ==="
