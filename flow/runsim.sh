#!/usr/bin/env bash
# 跑一组自检 testbench。默认用 Verilator（--binary --timing），没有就用 Icarus Verilog。
# 两边都按 **纯 Verilog-2001** 编译（verilator --language 1364-2005 / iverilog -g2005），
# 所以 testbench 里不能出现 SystemVerilog 语法（$fatal、ref/expect 这类关键字等）。
# 强制换模拟器：SIM=iverilog ../flow/runsim.sh ...
# testbench 永远不参与综合。
#
#   usage: flow/runsim.sh "<design sources>" tb/a_tb.v tb/b_tb.v ...
#   在哪个目录调用就在哪个目录跑：VCD 落在 ./sim/，失败返回非 0。
set -u
design="$1"; shift
[ $# -ge 1 ] || { echo "usage: runsim.sh \"<design>\" tb1.v [tb2.v ...]" >&2; exit 2; }

mkdir -p sim
fail=0

if [ "${SIM:-verilator}" != "iverilog" ] && command -v verilator >/dev/null 2>&1; then
    for tb in "$@"; do
        name="$(basename "$tb" .v)"
        if ! verilator --binary --timing --trace --language 1364-2005 \
                -Wno-fatal -Wno-TIMESCALEMOD -Isrc --top-module "$name" -Mdir "sim/obj_$name" -o "$name" \
                $design "$tb" > "sim/$name.cc" 2>&1; then
            echo "!! COMPILE FAILED  $tb"; sed -n '1,20p' "sim/$name.cc"; fail=1; continue
        fi
        ( cd sim && "./obj_$name/$name" 2>&1 | tee "$name.log.out" | grep -a -E '^(FAIL|PASS:|ALL PASS|FAILED|INFO )' )
        grep -aq 'ALL PASS' "sim/$name.log.out" || { echo "!! $name did not report ALL PASS"; fail=1; }
    done
elif command -v iverilog >/dev/null 2>&1; then
    for tb in "$@"; do
        name="$(basename "$tb" .v)"
        if ! iverilog -g2005 -DIVERILOG -o "sim/$name.vvp" $design "$tb" 2> "sim/$name.cc"; then
            echo "!! COMPILE FAILED  $tb"; sed -n '1,20p' "sim/$name.cc"; fail=1; continue
        fi
        if ! ( cd sim && vvp "$name.vvp" 2>&1 | tee "$name.log.out" | grep -a -E '^(FAIL|PASS:|ALL PASS|FAILED|== )' ); then :; fi
        if grep -aqE '^(FAIL|FAILED)' "sim/$name.log.out"; then
            echo "!! $name FAILED"; fail=1
        fi
        if ! grep -aq 'ALL PASS' "sim/$name.log.out"; then
            echo "!! $name did not report ALL PASS"; fail=1
        fi
    done
else
    echo "!! 既没有 verilator 也没有 iverilog"; exit 1
fi

if [ $fail -eq 0 ]; then echo "== ALL TESTS PASSED =="; else echo "== TESTS FAILED =="; fi
exit $fail
