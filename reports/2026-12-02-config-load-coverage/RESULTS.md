# 上下文装载的覆盖率：定时对，数据不全

## 适用范围

对象是 `pe_array` 的微指令装载路径（`CFGLOAD`，`0x36`）。结论只涉及**一个上下文 256 个字是否全部写入**，不涉及装载带宽对性能的影响（那部分见 `2026-12-02-cgra-mapping-bench`）。
证据来自 RTL 仿真（`tb/cfg_load_tb.v`）与板上定时（`host/fpga_link.py --cfg`）。板上没有微码回读端口，所以"写没写完"只能在仿真里看；"装多少拍"在板上量。

## 结论

装载**定时**一直是对的，装载**数据**不是：

| bw（字/拍） | 装载拍数 | 未写入字（旧） | 未写入字（修后） |
| --- | --- | --- | --- |
| 1 | 256 | 0 | 0 |
| 2 | 128 | 0 | 0 |
| 4 | 64 | 0 | 0 |
| 8 | 32 | 64 | 0 |
| 16 | 16 | 96 | 0 |

旧实现每拍最多写 4 个字（`ld_cnt+0..3` 四条显式语句），所以 `bw=8/16` 时有四分之一到二分之一的字保持原值。`--cfg` 只核对了返回的装载周期数，与这套缺陷共存了很久。

修复后 `bw=1..16` 全部 256 字写满，且**装载拍数不变**（仍是 `⌈256/bw⌉`），因此所有基于 `R=⌈N_PE/BW⌉` 的结论（`R/D` 2.56 → 0.16）不受影响。

## 怎么测的

`tb/cfg_load_tb.v`：先用哨兵值写满 256 个字，跑一次装载，数还剩多少个字保持哨兵。被写入的字可能碰巧等于哨兵，所以换三个哨兵（`A5`/`5A`/`3C`）各跑一次，取交集——三次都保持原值的字就是真的没被写。

```
bw= 1  load cycles=256  untouched=  0  OK
bw= 2  load cycles=128  untouched=  0  OK
bw= 4  load cycles= 64  untouched=  0  OK
bw= 8  load cycles= 32  untouched=  0  OK
bw=16  load cycles= 16  untouched=  0  OK
```

反向对照：把装载语句换回旧的四条显式写，同一个 testbench 报 `bw=8: untouched=64`、`bw=16: untouched=96`（INCOMPLETE），说明这个测试不是空转。

## 修复

```verilog
for (lk = 0; lk < 16; lk = lk + 1)
    if ((lk < ld_bw_r) && (ld_cnt + lk < CFG_WORDS))
        cfg[ld_ctx_r*CFG_WORDS + ((ld_cnt + lk) & (CFG_WORDS-1))] <= lfsr + lk;
```

每拍写 `ld_bw` 个字，字 i 写入 `lfsr+i`；`bw=1` 的行为与旧实现相同。

## 副作用：面积反而降了

| 项 | 修复前 | 修复后 |
| --- | --- | --- |
| LUT | 10236 / 19600（52.2%） | **9207 / 19600（47.0%）** |
| FF | 2927 | 2924 |
| DSP | 14 / 29 | 14 / 29 |
| BRAM | 0 / 64 | 0 / 64 |

四条显式写（各自带 9 位地址加法与比较）比一个带掩码的循环更费资源。

## 板上复核（修复后）

```
bw      load cycles   model    R/D(K=100)
1          256          256       2.56x
2          128          128       1.28x
4           64           64       0.64x
8           32           32       0.32x
16          16           16       0.16x
CFG PASS
```

`--tn` 60 点、`--optw`、`--util`、`--selftest` 全部与修复前逐点相同。

## 复现

```bash
make lint                      # verilator lint
flow/runsim.sh src/pe_array.v tb/cfg_load_tb.v
make bit && make prog
python3 host/fpga_link.py --cfg
```
