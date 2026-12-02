#!/usr/bin/env bash
# Probe how much inferred RAM the device actually takes.
#
# Generates a one-array module of the requested size, runs TD synthesis +
# place/route, and reports whether TD accepted it (SYN-8478 means "not enough
# BRAM").  Used by reports/2026-12-02-k-tiling to bracket the ERAM envelope
# instead of trusting a datasheet number.
#
#   tools/memprobe/run.sh 98     # 98 KiB, 8-bit
#   tools/memprobe/run.sh 49 4   # 49 KiB, 4-bit
set -eu
kb=$1; width=${2:-8}
bytes=$(( kb * 1024 ))
n=$(( bytes * 8 / width ))
name="m${kb}k_w${width}"
dir=/tmp/memprobe/$name
aw=$(python3 -c "print(max(1,($n-1).bit_length()))")
mkdir -p "$dir" /tmp/memprobe/src
cat > "/tmp/memprobe/src/$name.v" <<V
module $name (input wire clk, input wire we, input wire [$((aw-1)):0] addr,
              input wire [$((width-1)):0] din, output reg [$((width-1)):0] dout);
  reg [$((width-1)):0] mem [0:$((n-1))];
  always @(posedge clk) begin
    if (we) mem[addr] <= din;
    dout <= mem[addr];
  end
endmodule
V
cd "$dir"
cat > b.tcl <<TCL
create_project -family EG4 -device EG4S20BG256 $name proj
add_files /tmp/memprobe/src/$name.v
analyze -dir /tmp/memprobe/src
top_module $name
import_device eagle_s20.db -package EG4S20BG256
elaborate -top $name
optimize_rtl
optimize_gate -maparea $dir/gate.area
legalize_phy_inst
export_db $dir/gate.db
import_db $dir/gate.db
place
route
report_area -file $dir/area.rpt
TCL
timeout 600 /opt/td/bin/td.sh < b.tcl > "$dir/td.log" 2>&1 || true
if grep -q "SYN-8478" "$dir/td.log"; then
    echo "${kb} KiB (${width}-bit): FAIL -- SYN-8478 BRAM resource is not enough"
else
    printf "%s KiB (%s-bit): OK   " "$kb" "$width"
    grep -E "^#bram9k|^#bram32k" "$dir/area.rpt" | tr '\n' ' '; echo
fi
