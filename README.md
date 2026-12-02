# Fuxi

伏羲：面向动态深度的波前阵列（CGRA）实现与映射评估。

当前实现为一块 ANLOGIC EG4S20 上的 16 × 16 八位 PE 阵列，带二维 mesh 互联、每 PE 微指令 RAM、
配置装载通路与可真值校验的 GEMM，通过板载 CH340 串口与主机交互。

**Fuxi** is a wavefront (CGRA) implementation for dynamic-depth workloads, evaluated on an
ANLOGIC EG4S20. It provides a 16 × 16 8-bit PE array with a 2-D mesh, per-PE microinstruction
RAM, a bandwidth-configurable context loader and a verifiable 8-bit GEMM over a framed UART link.

## 目录

| 目录 | 内容 |
| --- | --- |
| `src/` | RTL：串口、SLIP 分帧、PE 阵列、GEMM、顶层 |
| `tb/` | Verilator 自检 testbench |
| `constraints/` | 引脚约束（`pins.adc`） |
| `flow/` | 综合/下载脚本与共用 Makefile 片段（Tang Dynasty） |
| `host/` | 主机侧脚本：分帧协议、实验入口 |
| `docs/` | 长期维护的说明与索引 |
| `reports/` | 带日期的实测记录 |
| `tools/` | 仓库检查脚本 |

## 构建与运行

```bash
make lint     # verilator 静态检查
make sim      # 自检 testbench，必须打印 ALL PASS
make bit      # 综合 + 布局布线 + 生成比特流
make prog     # 经板载 USB-JTAG 下载
make report   # 引脚与面积报告
```

依赖：Verilator 5.x（仿真与 lint）、Tang Dynasty 5.6（`/opt/td`，综合与下载）、Python 3 + pyserial（主机）。

主机侧实验：

```bash
python3 host/fpga_link.py --selftest  # 默认 921600，与 link_pkg.vh 的 CFG_BITCLKS 一致      # 链路与语义
python3 host/fpga_link.py --baud 921600 --tn            # 波前量化
python3 host/fpga_link.py --baud 921600 --mesh          # 传输填充
python3 host/fpga_link.py --baud 921600 --cfg           # 配置装载带宽
python3 host/fpga_link.py --baud 921600 --optw          # 最优映射宽度
python3 host/fpga_link.py --baud 921600 --pack          # 打包收益
python3 host/fpga_link.py --baud 921600 --dual          # 双流共驻
python3 host/fpga_link.py --baud 921600 --gemm          # 真值校验
python3 host/fpga_link.py --baud 921600 --gemm-matrix   # 换映射不改语义
python3 host/fpga_link.py --baud 921600 --diagram       # 共驻相图
```

## 板端真实模型

`host/digits_board.py` 在板上跑完整的 64→32→10 手写数字分类器：int8 权重经串口真实写入 GEMM 引擎，乘加由阵列完成。浮点 98.0%，板上 int8 在 90% 早退率下同为 98.0%，与浮点判定一致 99.7%。297 个样本的阵列计算合计 2.85 ms，装载与回读 98 秒。

## 真实负载

`host/mnist_ee.py` 在真实 MNIST 上训练带两个出口的三段 MLP，用真实测试集得到退出分布，再逐批在板上执行。平均省 10.6%，p99 省 7.4%；94.8% 的样本在第一个出口退出，但结构上限只有 15.7%，因为第一段 `784×128` 人人要付。

## 四项缺口

出口头每行 40 拍（`kd=32`，占一层波前的 40%，随 `kd` 增长而接近 100%）。权重装载分两条通路：片上 `⌈N_PE/BW⌉`（16–256 拍），链路约 10⁶ 拍/层。深层权重换入即便走片上通路也要 16–256 拍，走链路则远超一次波前。真实 `K` 是映射结果，实测 16–72 拍，不是固定值。

## 两条实验结论

B 流晚进场（`b_delay`，板上实测）：`T = fill + max(wA, d+wB)·K + (d>0)·fill`。延迟每加一个波前就多付一拍的钱，第一次延迟还要再付一次填充，四组逐点吻合。

队列回放与在线测量（`--queue` 在实测 `T(n)` 表上回放，`--p99` 每批真跑）给出相同结果：`B=32`、`w=16`、存活率 0.35 时平均收益 21.9%，p99 收益 0.0%，约 3% 的批次完全没有收益。平均收益不蕴含尾部收益。

## 代价模型

单流 `T = (w-1)+(h-1) + ⌈n/w⌉·K`；双流共驻每个共享波前按 `max(K_A,K_B)` 计费；
配置装载 `R = ⌈N_PE/BW_cfg⌉`。三项均在板上逐点核对。

## 资源占用

| 项 | 值 |
| --- | --- |
| LUT | 10143 / 19600（51.75%） |
| FF | 3386 / 19600 |
| DSP | 14 / 29 |
| 主频 | 50 MHz |

## 检查

```bash
tools/ci-local.sh repo      # 仓库卫生：体积上限、索引与忽略规则一致
tools/ci-local.sh docs      # Markdown 结构与链接检查
tools/ci-local.sh hdl       # Verilator lint（无 verilator 时跳过）
tools/ci-local.sh all       # 依次运行全部阶段
```

## 文档

| 文档 | 内容 |
| --- | --- |
| [AGENTS.md](AGENTS.md) | 代理与提交者的工作约定 |
| `docs/cgra-mapping/README.md` | 成本模型、判据与记录索引 |
| `reports/2026-12-02-cgra-mapping-bench/RESULTS.md` | 实测数据与平台参数 |
| `reports/2026-12-02-late-join-and-queue/RESULTS.md` | 晚进场与队列回放 |
| `reports/2026-12-02-config-load-coverage/RESULTS.md` | 上下文装载：定时对、数据不全（已修） |
| `reports/2026-12-02-ucode-area/RESULTS.md` | 微码进不了 BRAM：端口数不够，不是容量不够 |
| `reports/2026-12-02-concurrent-p99/RESULTS.md` | 两批共驻的收益分布（真实退出计数） |
| `reports/2026-12-02-realtrace-packing/RESULTS.md` | 真实轨迹上的打包判决：15–19% 批次亏损 |
| `reports/2026-12-02-core-vs-host/RESULTS.md` | 口径：核的拍数 vs 串口墙钟，两列分开报 |
| `reports/2026-12-02-memfed-pump/RESULTS.md` | 片上 RAM 喂阵列：84.9 万次发射/秒（串口的 150–2130 倍） |
| `reports/2026-12-02-k-tiling/RESULTS.md` | 784 层整层驻留：器件实测可放 128 KB，整层 98 KB 装得下 |
| `reports/2026-12-02-four-gaps/RESULTS.md` | 出口头、权重流量、换入与真实 K |
| `reports/2026-12-02-mnist-early-exit/RESULTS.md` | 真实 MNIST 早退实测 |
| `reports/2026-12-02-board-digits/RESULTS.md` | 板端 int8 数字识别，权重真实加载 |

## 许可

见 [LICENSE](LICENSE)。
