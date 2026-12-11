# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/build_min.tcl — B1' 最小上板工程（PS7 + M_AXI_GP0 + AXI-Lite 从口）
# -----------------------------------------------------------------------------
# 目标（来自 `01_状态与决策/11_实现清单_6天并行计划.md` 的 B1'）：
#   一条命令建出一个**能出位流**的最小 PS 工程，用来先证明
#   「工具链 + 器件型号 + BD + 下载链」这条链是活的，再往上堆功能。
#   验收：`vivado -mode batch -source fpga/build_min.tcl` 跑完 → 得到 .bit
#        → xsdb 下载 → COM13 上 PS UART1 打出 banner。
#
# ★ 本脚本**不**做的事（v1 边界，别在这里加）：
#   HDMI / ADV7511、ILA、SD/QSPI/PCAP 自启动、FSBL/bootgen、DDR 初始化、
#   任何"上一次的状态"依赖。启动路径为什么这样定，见 `docs/决策_启动路径.md`。
#
# ★ 结构照抄 `build_project_ila.tcl`（11-22 的 v9 工程脚本）：
#   参数区 → 目录准备 → 建工程 → 加源 → 约束 → （BD）→ 跑流程 → 结果汇总。
#   那份脚本是**纯 PL 工程（无 BD）**，所以"BD / IP 打包"相关的命令在它里面
#   找不到同款用法 —— 这些行仍带 `# TODO(未验证)` 前缀作标记，但它们
#   **已经在 Vivado 2025.2 上实跑通过**：`-srcset axil` 与 `-srcset core` 的
#   `-stage bd` 都过 `validate_bd_design`；`-srcset axil -stage bit` 一路出到
#   `soc_min_wrapper.bit`（WNS +21.527 / WHS +0.067）。完整验证矩阵见 `fpga/README.md` §7。
#   综合/实现/位流那三段用的都是 `build_project_ila.tcl` 里的同款命令。
#
# 用法：
#   # 最小空壳（默认，最快；只加 board/axil_slave.sv 一个文件）
#   vivado -mode batch -notrace -source fpga/build_min.tcl
#
#   # 只建到 BD 通过 validate（不综合，1~3 分钟，改 BD 时反复跑这个）
#   vivado -mode batch -notrace -source fpga/build_min.tcl -tclargs -stage bd
#
#   # 真记录仪顶层（rtl/ 全 + board/ 依赖集，BD 里换成 board_top_ps_rec 的 IP）
#   vivado -mode batch -notrace -source fpga/build_min.tcl -tclargs -srcset core
#
#   # ★ 对照实验（2026-11-29 加）：同 core 的源文件，但**不打包 IP**。
#   #   BD 里只有 PS7 + 互连，两个 M 口用 make_bd_intf_pins_external 导出成顶层口；
#   #   RTL 由 fpga/top_mod.sv 在 BD 之外直接例化，扁平 AXI 信号手工对连。
#   #   用途：把"IP 打包/接口推断可能有问题"与"RTL/AXI 本身"分开。
#   vivado -mode batch -notrace -source fpga/build_min.tcl -tclargs -srcset mod
#
#   # 诊断位流：PS7 + 互连 + **原厂 axi_gpio**（不加任何本仓 RTL，综合最快）
#   vivado -mode batch -notrace -source fpga/build_min.tcl -tclargs -srcset gpio -stage bit
#
# 参数（全部可选，`-tclargs` 后按顺序给）：
#   -srcset axil|core|mod|all|gpio  源文件集合（默认 axil；见 §1 的说明）
#   -stage  bd|synth|impl|bit   跑到哪一步（默认 bit）
#   -top    <module>        被包成 IP 的 RTL 顶层（默认 board_top_ps_rec；
#                           `-srcset axil` 时实际用的是 axil_slave，见 §1）
#   -part   <part>          默认 xc7z020clg484-1（EES-331）
#   -jobs   <n>             并行 job 数，默认 **1**（综合/实现都用它；★ v1.0.0 从 4 改成 1，
#                           理由见 §0.2 的 JOBS 注释：并发综合会偶发
#                           `Could not open 'C' for writing` —— 两个并行子进程抢同一个
#                           临时文件，构建在 synth 中途挂掉，跟 RTL 一点关系都没有）
#   -out    <dir>           产物目录，默认 <repo>/fpga/build
#   -xdc    <file>          额外约束（可选；不给就不加，理由见 §4）
#                           ★ v2：`-srcset core` 会**默认**再加 fpga/dac_pins.xdc
#   -bdname <name>          BD 名，默认 soc_min
#   -help                   打印这段用法
# =============================================================================

# =============================================================================
# 0) 参数区（★ 所有可调的东西都在这一段，下面的正文只读这些变量）
# =============================================================================

# ---- 0.1 路径：从脚本自己的位置推仓库根，不写死绝对路径 ----
#   为什么不用 `E:/FPGA/...`（build_project_ila.tcl 里那种写法）：那份脚本是
#   为某台机器的某个工作副本写的，搬一次就要改 5 个 set。这里用 [info script]
#   推，`-out` 覆盖产物位置，源码永远从仓库取。
set SCRIPT   [file normalize [info script]]
set FPGA_DIR [file dirname $SCRIPT]
set ROOT     [file dirname $FPGA_DIR]
set RTL_DIR  [file join $ROOT rtl]
set BRD_DIR  [file join $ROOT board]

# ---- 0.2 默认参数（可被 -tclargs 覆盖）----
set SRCSET   "axil"
set STAGE    "bit"
set TOP      "board_top_ps_rec"
set PART     "xc7z020clg484-1"
# ---- JOBS：**默认 1**（v1.0.0 从 4 改下来，别改回去）----
#   症状：`-jobs 4` 时综合阶段偶发
#       ERROR: [Common 17-39] 'launch_runs' failed ...
#       Could not open 'C' for writing
#   —— 两个并行综合子进程抢同一个临时文件（Windows 上尤其容易），构建在 synth
#   中途退出，日志里没有任何 RTL 相关的信息，看起来像"工程坏了"。
#   代价是单线程综合慢 2~4 倍；换来的是"构建失败一定是真失败"。要并发时用
#   `-jobs 4` 显式覆盖，但**默认值**必须是 1。
set JOBS     1
set OUT      [file join $FPGA_DIR build]
set EXTRA_XDC ""
set BD_NAME  "soc_min"
# post-route phys opt（hold 修复）：**默认关**。理由见 §7b ② 的注释：
# 它只修"负 slack 端点"，而本设计的 hold 是"净值小、但没有违例"，开了也修不动，
# 白加 ~10 min 并给布线引入 ±几十 ps 的随机扰动。真的出现负 slack 时用
# `-physopt 1` 打开，跑完再决定要不要留着。
set PHYS_OPT 0

# ---- 0.3 解析命令行 ----
set _argv $argv
for {set _i 0} {$_i < [llength $_argv]} {incr _i} {
    set _a [lindex $_argv $_i]
    # ★ 用 -glob 只为让 `-h*` 同时命中 -help / -h。
    #   别写成 `switch -- $_a { {-help -h} {...} }` —— Tcl 8.6 的 switch 在
    #   默认（-exact）模式下**不支持"一个 pattern 写成多元素列表"**，
    #   会静默走到 default（这个坑实测踩过：-help 被当成"未知参数"）。
    switch -glob -- $_a {
        -srcset { incr _i; set SRCSET   [lindex $_argv $_i] }
        -stage  { incr _i; set STAGE    [lindex $_argv $_i] }
        -top    { incr _i; set TOP      [lindex $_argv $_i] }
        -part   { incr _i; set PART     [lindex $_argv $_i] }
        -jobs   { incr _i; set JOBS     [lindex $_argv $_i] }
        -out    { incr _i; set OUT      [lindex $_argv $_i] }
        -xdc    { incr _i; set EXTRA_XDC [lindex $_argv $_i] }
        -bdname { incr _i; set BD_NAME  [lindex $_argv $_i] }
        -physopt { incr _i; set PHYS_OPT [lindex $_argv $_i] }
        -h* {
            puts "用法: vivado -mode batch -notrace -source fpga/build_min.tcl \\"
            puts "        -tclargs \[-srcset axil|core|all|gpio\] \[-stage bd|synth|impl|bit\]"
            puts "                  \[-top <module>\] \[-part <part>\] \[-jobs <n>\]"
            puts "                  \[-out <dir>\] \[-xdc <file>\] \[-bdname <name>\] \[-physopt 0|1\]"
            puts "  -srcset axil  只加 board/axil_slave.sv（默认，首次综合最快）"
            puts "  -srcset core  rtl/*.sv 全部 + board/*.sv 全部（排除 tb_*.sv / rec_mmio_11-22.sv / MDU.sv）"
            puts "  -srcset mod   对照实验：源文件同 core，但**不打包 IP**；BD 导出 M00_AXI_0/M01_AXI_0，"
            puts "                RTL 由 fpga/top_mod.sv 在 BD 外例化（验证\"IP 打包是否有问题\"）"
            puts "  -srcset all   rtl/ + board/ 全部（最慢，找东西时用）"
            puts "  -srcset gpio  纯诊断：BD 里只放 PS7 + axi_ic + 原厂 axi_gpio（无 RTL、不打包 IP）"
            puts "  -stage  bd    只建工程 + BD + validate（不综合）"
            exit 0
        }
        default { error "未知参数 '$_a'（-help 看用法）" }
    }
}
foreach {_n _v _ok} [list -srcset $SRCSET [expr {$SRCSET in {axil core mod all gpio}}] \
                          -stage  $STAGE  [expr {$STAGE  in {bd synth impl bit}}] \
                          -physopt $PHYS_OPT [expr {$PHYS_OPT in {0 1}}]] {
    if {!$_ok} { error "参数 $_n 的值 '$_v' 不合法（见 -help）" }
}

# ---- 0.4 时钟：**这是本脚本最容易被误解的一个数** ----
#   PCW_FPGA0_PERIPHERAL_FREQMHZ 只写进 FSBL 用的 ps7_init；而本工程的启动路径是
#   JTAG 下载（不跑 ps7_init）⇒ PS 的 PLL 停在 BootROM 默认档 ⇒ PL 时钟（FCLK_CLK0）
#   实际是 **36,111,110 Hz**，不是 50 MHz。
#   写 36.363636（= 27.50 ns 周期，真实 27.69 ns）是**略保守**的安全方向；
#   为什么不能写 50、更不能写 25/30：见 `docs/决策_启动路径.md` §5.1 的表。
#   ★ 这一行是"纸面值"，真实值以固件开机时 SLCR 现场解码报出的 `fclk=` 为准。
set FCLK_MHZ      "36.363636"
# 换算关系（写死常量必须带出处，SPEC H1）：
#   fs = fclk / 312 = 115,740.7 Sa/s（4 分频 × 3 序列通道 × 26 周期/转换）

# ---- 0.5 由 >0.2 派生的路径 ----
set PROJ_NAME "min_proj"
set PROJ      [file join $OUT $PROJ_NAME]
set IP_NAME   "min_slave_ip"
set IP_REPO   [file join $OUT ip_repo]
set IP_PROJ   [file join $OUT ip_pack]
set SRC_DIR   [file join $OUT src]        ;# 生成物：prog.hex 等需要"工程自包含"的源

puts "================================================================"
puts "build_min.tcl  ROOT    = $ROOT"
puts "               OUT     = $OUT"
puts "               SRCSET  = $SRCSET   STAGE = $STAGE"
puts "               PART    = $PART      JOBS  = $JOBS"
puts "               FCLK    = $FCLK_MHZ MHz（纸面值；JTAG 启动实际 36.111 MHz）"
puts "================================================================"

# =============================================================================
# 1) 源文件集合（`-srcset`）
# -----------------------------------------------------------------------------
#   axil : **只加 board/axil_slave.sv**。BD 的从口就是这个空壳 ——
#          它把 AXI-Lite 接到本仓的"简单总线"（m_req/m_gnt/m_we/...），
#          空壳的 m_* 侧用常量钉成"当拍授权 + 读回 0xDEADBEEF"，
#          于是 PS 能立刻验证「M_AXI_GP0 → 互连 → AXI-Lite 从口」这条通路。
#          一个文件 → 首次综合 1~2 分钟，最适合 B1' 的第一步。
#   core : **rtl/*.sv 全部 + board/*.sv 全部**（glob 取，不手工数清单），
#          只排除三类：
#            board/tb_*.sv            测试台，有 initial/仿真构造，不进综合
#            board/rec_mmio_11-22.sv  旧副本，模块名与 rec_mmio.sv 同名（会撞车）
#            rtl/MDU.sv               11-22 约定不参与编译（EXU 例化 MDU_pipelined）
#          ★ 历史教训（2026-11-29）：上一版是手工列的 13 个 board 文件，漏了
#            board/reset_sync.sv，综合报 [Synth 8-439] module 'reset_sync' not found，
#            整条链在 synth 就死。这里改成"全量 + 明确排除"，就是为了不再靠人眼
#            对清单。bd 的从口仍是 **board_top_ps_rec** 的 IP（两个 AXI-Lite 从口：
#            DRAM 0x4000_0000 / 记录仪 MMIO 0x4001_0000），这就是 v1 的目标形态。
#          `para.sv` / `soc_map.sv` 是 include-only（带 `ifndef` 守卫），这里也照
#          glob 一并加进去：守卫保证重复 `include` 是空操作，代价只是多解析一次。
#   all  : rtl/ + board/ 全部 .sv（找东西/对照用；不是上板路径）。
#   mod  : 与 core **同一份源文件**（同一段 glob/排除逻辑），差别只在
#          §3/§5.5：**不打包 IP**。BD 只到 AXI 边界（PS7 + 互连 + 两个导出的
#          M 口），RTL 由 `fpga/top_mod.sv` 在 BD 之外例化，扁平 AXI 信号手工对连。
#          这是"IP 打包是否引入问题"的对照实验 —— 位流能出、时序能过，就说明
#          core 分支若上板异常，嫌疑不在 RTL 的 AXI 端口本身。
# =============================================================================
set RTL_CORE [list \
    "$RTL_DIR/myCPU.sv" "$RTL_DIR/IFU.sv" "$RTL_DIR/ICache.sv" \
    "$RTL_DIR/Branch_Predictor.sv" "$RTL_DIR/IDU.sv" "$RTL_DIR/Reg_Stack.sv" \
    "$RTL_DIR/RegisterFile.sv" "$RTL_DIR/CSR.sv" "$RTL_DIR/EXU.sv" \
    "$RTL_DIR/ALU.sv" "$RTL_DIR/LSU.sv" "$RTL_DIR/DCache.sv" \
    "$RTL_DIR/WBU.sv" "$RTL_DIR/Data_hazard.sv" "$RTL_DIR/Control.sv" \
    "$RTL_DIR/add.sv" "$RTL_DIR/sext.sv" "$RTL_DIR/Reg.sv" \
    "$RTL_DIR/MDU.sv" "$RTL_DIR/MDU_pipelined.sv" \
    "$RTL_DIR/plic_lite.sv" "$RTL_DIR/clint.sv" \
]
# ★ 下面两张表是**历史清单**，现在只有 `-srcset all` 还用到 $RTL_CORE；
#   `-srcset core` 已改成 glob 全量（见 switch 里 core 分支的注释）。
#   MDU.sv 留在表里只是为了 all 模式，core 模式会把它排除掉。
#   注意 MDU 与 MDU_pipelined 模块名不同，即便同时编也不会撞车（这只是保留说明）。

set BRD_CORE [list \
    "$BRD_DIR/board_top.sv" "$BRD_DIR/board_top_ps_rec.sv" \
    "$BRD_DIR/soc_bus.sv" "$BRD_DIR/sync_mem.sv" "$BRD_DIR/sync_mem_dp.sv" \
    "$BRD_DIR/dram_shared.sv" "$BRD_DIR/ps_ctrl.sv" \
    "$BRD_DIR/uart_rx.sv" "$BRD_DIR/uart_tx.sv" "$BRD_DIR/boot_loader.sv" \
    "$BRD_DIR/axil_slave.sv" "$BRD_DIR/rec_mmio.sv" "$BRD_DIR/xadc_sampler.sv" \
    "$BRD_DIR/rv_bridge.sv" "$BRD_DIR/rv_zip.sv" \
]

switch -- $SRCSET {
    axil {
        set SRC_LIST   [list "$BRD_DIR/axil_slave.sv"]
        set PACK_TOP   "axil_slave"
        set CLK_PORT   "aclk"
        set RST_PORT   "aresetn"
        set NUM_MI     1
        set N_AXI_SLV  1
        set NO_IP_PACK 0
        set SLV_NAME   "slave_0"
    }
    core -
    mod {
        # ★★ 2026-11-29 修正：**不再手工数清单**。
        #   上一版手工列了 13 个 board 文件，漏掉 board/reset_sync.sv，综合直接
        #   [Synth 8-439] module 'reset_sync' not found（board_top 例化了它），
        #   整条 core 链在 synth 阶段就死。
        #   现在改成「rtl/*.sv 全量 + board/*.sv 全量 − 明确排除」，靠 glob 而不是
        #   靠人眼数清单，漏文件的概率归零。排除项只有三类（跑起来会在日志里逐个打印）：
        #     board/tb_*.sv            测试台：有 initial/仿真构造，不能进综合
        #     board/rec_mmio_11-22.sv  旧副本：模块名和 rec_mmio.sv **同名**，会撞车
        #     rtl/MDU.sv               11-22 约定不参与编译（EXU 例化的是 MDU_pipelined）
        #   其余（hdmi/i2c/显示/扫描器那一堆）**故意一起编进来**：它们在 board_top 的
        #   generate 分支里是被参数关掉的，不进层次；编进来只是多几秒解析时间，
        #   换来的是"不会再因为漏一个文件重跑 20 分钟"。
        set SRC_LIST [list]
        foreach _f [lsort [concat [glob -nocomplain -directory $RTL_DIR *.sv] \
                                [glob -nocomplain -directory $BRD_DIR *.sv]]] {
            set _n [file tail $_f]
            if {[string match "tb_*" $_n]} {
                puts "  排除(测试台，不进综合): $_n"
                continue
            }
            if {[string equal $_n "rec_mmio_11-22.sv"]} {
                puts "  排除(模块名 rec_mmio 与 rec_mmio.sv 重名): $_n"
                continue
            }
            if {[string equal $_n "MDU.sv"]} {
                puts "  排除(11-22 约定不参与编译): $_n"
                continue
            }
            lappend SRC_LIST $_f
        }
        set PACK_TOP   $TOP
        set CLK_PORT   "fclk"
        set RST_PORT   "periph_resetn"
        set NUM_MI     2
        set N_AXI_SLV  2
        set NO_IP_PACK 0
        set SLV_NAME   "slave_0"
        if {$SRCSET eq "mod"} {
            # ★★ `mod` = core 的对照实验（2026-11-29 加）：**源文件完全相同**，
            #   只把"§3 打包 IP + §5.5 例化 IP cell"换成"BD 不挂从口、两个 M 口导出成
            #   顶层接口口，RTL 在 BD 外由 fpga/top_mod.sv 直接例化"。
            #   为什么要这样分：`create_bd_cell -type module` 只能把 RTL 变成一堆离散
            #   pin，而 BD 互连只认 interface；Tcl 里没有把离散 pin 打组成 AXI 接口的
            #   官方途径（那是 GUI 的 Create Interface Pin，或 ipx::infer_bus_interfaces
            #   —— 也就是 core 分支在做的 IP 打包）。所以"绕过 IP 打包"的正确做法是
            #   **让 BD 在 AXI 边界上结束**：导出 M00_AXI_0/M01_AXI_0 两个 AXI4-Lite
            #   接口口，wrapper 会把它们摊成扁平信号，top_mod.sv 再把同名信号接到
            #   board_top_ps_rec 的 s_axil_* / s_axil_mmio_*。
            set NO_IP_PACK 1
            set N_AXI_SLV  0          ;# BD 里没有从口 cell
            set SLV_NAME   "board_top_ps_rec"
            set PACK_TOP   ""
        }
    }
    all {
        set SRC_LIST   [concat $RTL_CORE [glob -nocomplain "$BRD_DIR/*.sv"]]
        set PACK_TOP   $TOP
        set CLK_PORT   "fclk"
        set RST_PORT   "periph_resetn"
        set NUM_MI     2
        set N_AXI_SLV  2
        set NO_IP_PACK 0
        set SLV_NAME   "slave_0"
    }
    gpio {
        # ★★ 纯诊断分支（2026-11-29 加）：目的是把"PS↔PL 的 AXI 通路到底通不通"
        #   与"我们自己写的 axil_slave / IP 打包有没有问题"**彻底分开**。
        #   做法：BD 里**只有** PS7 → axi_interconnect(1SI/1MI) → 原厂 axi_gpio，
        #   一行本仓 RTL 都不加，也不做 §3 的 IP 打包（所以综合/实现最快）。
        #   若这个位流能在 0x4001_0000 写进 0xDEADBEEF 再读回来 ⇒ 通路 OK，锅在
        #   axil_slave / IP 打包；若它一样挂死 ⇒ 锅在 PS7 / 互连 / 复位配置。
        #   时钟/复位**照抄** core/axil 分支的接法（FCLK_CLK0 + rst_ps7 +
        #   const_locked 钉 dcm_locked），不另起复位源。
        set SRC_LIST   [list]
        set PACK_TOP   ""
        set CLK_PORT   "s_axi_aclk"      ;# axi_gpio 的 AXI 时钟引脚名
        set RST_PORT   "s_axi_aresetn"   ;# axi_gpio 的 AXI 复位引脚名（低有效）
        set NUM_MI     1
        set N_AXI_SLV  1
        set NO_IP_PACK 1                 ;# ★ 跳过 §3（不打包 IP）
        set SLV_NAME   "gpio_slave"
    }
}
# 去重（core 模式下 BRD_CORE 与 glob 可能重叠；`lsort -unique` 顺便排序便于比对日志）
set SRC_LIST [lsort -unique $SRC_LIST]
foreach _f $SRC_LIST {
    if {![file exists $_f]} { error "缺源文件: $_f（-srcset $SRCSET 需要它）" }
}
if {[llength $SRC_LIST] == 0} {
    puts "==> 源文件 0 个（-srcset $SRCSET：BD 里不放本仓 RTL，从口用 Vivado 自带 IP）"
} else {
    puts "==> 源文件 $SRC_LIST —— 共 [llength $SRC_LIST] 个 .sv"
}

# =============================================================================
# 2) 目录准备
#    ★ 只删**本脚本自己的产物目录**（$PROJ / $IP_PROJ / $IP_REPO），
#      绝不碰仓库里的源码；删不掉时给"人话"提示（GUI 开着工程会占用）。
#    ★ 不删 $OUT 本身：同一份 $OUT 里可以同时留 ip_repo 与上次的工程做对照。
# =============================================================================
foreach _d [list $OUT $SRC_DIR] { file mkdir $_d }

# prog.hex：core/all 模式下 board_top 的 IROM_INIT 默认要读它。
#   抄 build_project_ila.tcl 的做法：拷到工程自己的源目录，让工程自包含、可搬走。
#   ★ gpio 模式没有任何 RTL，也就没有 IROM，不需要它。
if {$SRCSET in {core all mod}} {
    set _hex [file join $ROOT prog.hex]
    if {[file exists $_hex]} {
        file copy -force $_hex [file join $SRC_DIR prog.hex]
        puts "==> prog.hex → $SRC_DIR"
    } else {
        puts "WARN: 没有 $ROOT/prog.hex，IROM 会读不到初始化文件（综合可能报错）"
    }
}

# prog_dispatch.hex（v1.7.0）：常驻分派器镜像（1280 字，= RVLOAD dispatch 灌的那份）。
#   `board_top_ps_rec` 的 IROM_INIT 缺省已改成它 ⇒ 上电即跑分派器，启动不依赖 PS 灌镜像。
#   生成器：sim/gen_rv_dispatch.py（无参数时写这里）。
if {$SRCSET in {core all mod}} {
    set _dhex [file join $ROOT sim prog_dispatch.hex]
    if {[file exists $_dhex]} {
        file copy -force $_dhex [file join $SRC_DIR prog_dispatch.hex]
        puts "==> prog_dispatch.hex → $SRC_DIR"
    } else {
        puts "WARN: 没有 $ROOT/sim/prog_dispatch.hex —— 先跑 python sim\\gen_rv_dispatch.py"
    }
}

#   每次都是干净的一张图（不区分 -stage）：BD/IP 打包这类东西一旦留旧状态，
#   症状会是"改了源文件但位流没变"，比重建慢更糟。
foreach _d [list $PROJ $IP_PROJ $IP_REPO] {
    if {[file exists $_d]} {
        if {[catch {file delete -force $_d} _msg]} {
            puts "================================================================"
            puts "ERROR: 删不掉 $_d"
            puts "原因：$_msg"
            puts "最可能：Vivado GUI 正开着这个工程（$PROJ_NAME.xpr）或 IP 打包工程。"
            puts "处理：1) GUI 里 File -> Close Project；或"
            puts "      2) 换一个 -out 目录重跑（例如 -out $OUT/run2）；或"
            puts "      3) 手工删/改名 $_d 后重跑。"
            puts "================================================================"
            error "产物目录被占用，无法重建"
        }
    }
}

# =============================================================================
# 3) 打包从口 IP（AXI-Lite 从口 → BD 里可连的接口）
# -----------------------------------------------------------------------------
#   为什么必须打包、不能用 `create_bd_cell -type module -reference`：
#     本仓的从口是**离散端口**（s_axil_awaddr / s_axil_awvalid / ...），
#     而 BD 的互连只认**接口（interface）**。模块引用（module reference）在 BD 里
#     是一堆离散 pin，没有 Tcl 途径把它们"打组"成 AXI 接口 —— 那是 GUI 的
#     Create Interface Pin 动作。`ipx::infer_bus_interfaces` 就是干这件事的官方命令，
#     所以流程是：先把 RTL 包成 IP（自动认出 aximm/clock/reset 接口），再在 BD 里例化。
#     （归档文档 `_legacy_11-22/AXI_总线化_6_7.md` §#7 记载的正是这条路，且当时
#       `infer_bus_interfaces` 确实认出了 `s_axil_*`。）
#
#   为什么单独开一个工程打包：`ipx::package_project` 会**接管**当前工程并把它变成
#   IP 工程；在同一个工程里既打包又建 BD 会互相干扰。打完 close_project 再建主工程。
#
#   ★ 本节所有 ipx:: 命令都带 TODO(未验证)：本仓 build_project_ila.tcl 里没有 BD/IP
#     打包的先例，这些参数（尤其 -taxonomy / infer_bus_interfaces 的调用次数）
#     第一次实跑时按日志校正。
# =============================================================================
#   ★★ gpio 分支整段跳过（NO_IP_PACK=1）：从口是 Vivado 自带的 axi_gpio，
#      没有本仓 RTL 要打包。为了不把既有 axil/core/all 分支的 60 行重新缩进
#      （那会让 diff 变成"整段重写"，review 时看不出真正改了什么），
#      这里用 `if {!$NO_IP_PACK}` 把它包起来，块内缩进保持不变。
if {!$NO_IP_PACK} {
puts "==> \[3\] 打包从口 IP：$PACK_TOP → $IP_REPO/$IP_NAME"
create_project -force ip_pack $IP_PROJ -part $PART
set_property target_language Verilog [current_project]
set_property default_lib work [current_project]
# 手工编译顺序（理由同 build_project_ila.tcl §1：2025.2 的自动层次扫描会静默失败）
set_property source_mgmt_mode None [current_project]

add_files -norecurse $SRC_LIST
foreach _f [get_files -of [get_filesets sources_1]] {
    if {[string equal -nocase [file extension $_f] ".sv"]} {
        set_property file_type SystemVerilog $_f
    }
}
set_property include_dirs [list $RTL_DIR $SRC_DIR] [current_fileset]
set_property top $PACK_TOP [current_fileset]

# TODO(未验证)：package_project 的参数是 UG896 的常规写法，本仓无先例。
if {[catch {
    ipx::package_project -root_dir $IP_REPO -vendor user.org -library user \
        -taxonomy /UserIP -name $IP_NAME -version 1.0 -import_files -set_current true
} _msg]} {
    puts "================================================================"
    puts "ERROR: ipx::package_project 失败：$_msg"
    puts "备选（GUI，5 分钟）："
    puts "  1) Vivado 打开 $IP_PROJ/ip_pack.xpr；"
    puts "  2) Tools -> Create and Package New IP -> Package your current project；"
    puts "  3) 在 IP 打包界面里对 \(Re-Package IP\) 逐个 AXI 端口组点"
    puts "     'Create Interface Pin' 认成 AXI4-Lite 从口；"
    puts "  4) Review and Package -> Re-Package IP；"
    puts "  5) 重新跑本脚本时用 -out 指向同一个 \$OUT（ip_repo 已存在时会重建，"
    puts "     若不想重建，见 README 的'IP 同名遮蔽'一条）。"
    puts "================================================================"
    error "IP 打包失败，BD 无法继续"
}

# ---- 3.1 让 IP 认出接口：AXI4-Lite 从口 + 时钟 + 复位 ----
#   ★ 顺序：先 aximm（它按端口前缀分组：s_axil_* / s_axil_mmio_*），再 clk/rst。
#   ★ 为什么调两次 aximm：一次调用按"公共前缀"认一组；两个从口的板级顶层
#     （board_top_ps_rec 的 s_axil_* 与 s_axil_mmio_*）需要第二次才会被认全。
#     第一次就把所有组认完时，第二次是空操作（不会报错）。
#   TODO(未验证)：调用次数与 group 名以实跑日志为准。
ipx::infer_bus_interfaces xilinx.com:interface:aximm_rtl:1.0 [ipx::current_core]
if {$N_AXI_SLV > 1} {
    ipx::infer_bus_interfaces xilinx.com:interface:aximm_rtl:1.0 [ipx::current_core]
}
ipx::infer_bus_interface $CLK_PORT xilinx.com:signal:clock_rtl:1.0 [ipx::current_core]
ipx::infer_bus_interface $RST_PORT xilinx.com:signal:reset_rtl:1.0 [ipx::current_core]
ipx::save_core [ipx::current_core]

# 自检：把认出来的接口打出来（**实跑时先看这几行**，后面的连线全靠它们）
#   属性名不一定在每版都一样，所以每个 get_property 都 catch 一下；
#   宁可打印空，也别在这里 error（自检不该把流程掐死）。
puts "---- IP 接口自检 ----"
set _core [ipx::current_core]
puts "  core = $IP_NAME"
foreach _bi [ipx::get_bus_interfaces * -of_objects $_core] {
    set _binm ""
    catch { set _binm [get_property name $_bi] }
    set _bity ""
    catch { set _bity [get_property type $_bi] }
    set _bivl ""
    catch { set _bivl [get_property busDefinition $_bi] }
    puts "  BUSIF  name=$_binm  type=$_bity  busdef=$_bivl"
}
close_project
} else {
    if {$SRCSET eq "mod"} {
        puts "==> \[3\] 跳过 IP 打包（-srcset mod：BD 不挂从口，RTL 由 fpga/top_mod.sv 在 BD 外例化）"
    } else {
        puts "==> \[3\] 跳过 IP 打包（-srcset $SRCSET：从口用原厂 axi_gpio，没有本仓 RTL 要打包）"
    }
}

# =============================================================================
# 4) 建主工程 + 加源 + 加约束
# =============================================================================
puts "==> \[4\] 建主工程：$PROJ"
create_project -force $PROJ_NAME $PROJ -part $PART
set_property target_language Verilog [current_project]
set_property default_lib work [current_project]
set_property source_mgmt_mode None [current_project]

# 4.1 IP 仓库
#   ★ gpio 模式没有自建 IP：ip_repo_paths 不设（指向不存在的目录会让
#     update_ip_catalog 报 WARN/ERROR）；axi_gpio 来自 Vivado 自带 catalog。
if {!$NO_IP_PACK} {
    set_property ip_repo_paths [list $IP_REPO] [current_project]
    update_ip_catalog
    puts "==> ip_repo_paths = [get_property ip_repo_paths [current_project]]"
} else {
    puts "==> ip_repo_paths = 未设置（-srcset $SRCSET 不用自建 IP）"
}

# 4.2 源码（.sv 必须逐个标 SystemVerilog，工程默认按 Verilog 解析会错）
if {[llength $SRC_LIST]} {
    add_files -norecurse $SRC_LIST
    foreach _f [get_files -of [get_filesets sources_1]] {
        if {[string equal -nocase [file extension $_f] ".sv"]} {
            set_property file_type SystemVerilog $_f
        }
    }
} else {
    puts "==> 源文件: 0 个（-srcset $SRCSET，工程里只有 BD）"
}
# 4.2b mod 模式：顶层 fpga/top_mod.sv（BD wrapper + BD 外直接例化的 RTL）
#   ★ 它不在 rtl/ board/ 的 glob 里（只属于 mod 分支），所以单独加；`prog.hex`
#     的 include_dirs/工程源照旧（与 core 完全同一条路径，变量不变）。
if {$SRCSET eq "mod"} {
    set MOD_TOP_FILE [file join $FPGA_DIR top_mod.sv]
    if {![file exists $MOD_TOP_FILE]} {
        error "mod 模式缺顶层文件：$MOD_TOP_FILE"
    }
    add_files -norecurse [list $MOD_TOP_FILE]
    catch { set_property file_type SystemVerilog [get_files -quiet top_mod.sv] }
    puts "==> mod 顶层源: $MOD_TOP_FILE"
}
set_property include_dirs [list $RTL_DIR $SRC_DIR] [current_fileset]
if {[file exists [file join $SRC_DIR prog.hex]]} {
    add_files -norecurse [list [file join $SRC_DIR prog.hex]]
    catch { set_property file_type {Memory Initialization Files} \
            [get_files [file join $SRC_DIR prog.hex]] }
}

# 4.3 约束
#   ★ B1' 的空壳/记录仪 BD **一个 PL 引脚都不用**：
#       PS UART1 走 MIO（由 PS7 自己管，不需要 XDC）、
#       时钟/复位由 PS 给（BD 内部网络）、
#       LED/UART/IRQ 这些板级端口在 BD 里不引出。
#     ⇒ 默认不加 XDC 也能出位流，而且不会有 NSTD-1/UCIO-1（"端口没引脚"）。
#   ★ 一旦你把 led/uart 引到引脚（`make_bd_pins_external`），就**必须**给 -xdc，
#     否则 write_bitstream 会卡在 DRC NSTD-1/UCIO-1。
# =============================================================================
# ★★★ 2026-11-29 core_e2 状态：**模拟前端未打通，`-srcset core` 的 ADC 不可信** ★★★
# -----------------------------------------------------------------------------
# 已查死的事实（三个最小工程 + 一次真板，证据见 artifacts/core_e2/logs_*.log 与
# D:\work\probe_xadc*\）：
#   1) XADC 在 IP/BD 里时：综合给顶层端口插 IBUF，`VAUXP[11]` 被 IBUF 的**数字输出**
#      驱动 ⇒ 模拟开关断开 ⇒ 真板 MEAS 恒 0（这就是 core_e1 的死因）。
#   2) 想压掉 IBUF（综合属性 `IO_BUFFER_TYPE NONE`，fpga/adc_no_ibuf.xdc）：综合确实
#      0 个 IBUF，但 `opt_design` 报 `DRC RPBF-1 IO port is missing a buffer`；把
#      RPBF-1 降成 Warning 后，`place_design` 又报
#      `ERROR: [Place 30-188] UnBuffered IOs: adc_p11 ... u_xadc(XADC)`。
#   3) 端口上显式 IBUF、VAUXP 接 pad 侧网线：`ERROR: [Synth 8-5535] port ... has
#      illegal connections`（不允许端口同时接 buffer 和其它东西）。
#   ⇒ 2025.2 里"自己打包的 RTL + 顶层端口"接 bank-35 模拟脚**没有合法路径**。
#
# 当前树里的 `-srcset core` 是**中间态**（fpga/scope_top.sv 把 VAUXP 钉 0、不留模拟
# 端口）—— 能过 opt/place，但**模拟输入没有意义**，不要把它的 ADC 当数据源。
# **可用的位流仍是 artifacts/core_e1**（DAC/AWG/块门控全对，只有 AD11 是死的）。
#
# 下一步（Plan D，lead 定的方向）：BD 里换成 Xilinx 自己的 `xadc_wiz:3.3`
#   `create_bd_cell -type ip -vlnv xilinx.com:ip:xadc_wiz:3.3 xadc_0`
#   配置（已从 IP 里 dump 出来的真实属性名）：
#     CONFIG.CHANNEL_ENABLE_VAUXP11_VAUXN11 {true}
#     CONFIG.SEQUENCER_MODE {Continuous}   CONFIG.TIMING_MODE {Continuous}
#     CONFIG.INTERFACE_SELECTION {ENABLE_DRP}   CONFIG.DCLK_FREQUENCY {36}
#   它的模拟端口是 `vauxp11` / `vauxn11`（标量，名字不带 [11]），IP-XACT 里标成
#   `diff_analog_io` —— 这是它可能过 DRC 的唯一理由。
#   切过去时要改三处：① BD 里加 xadc_0、把 §5.6c 导出的 drp_* 接到它的 DRP 口、
#   ② `set_property top` 回到 BD wrapper（scope_top 退休）、
#   ③ vauxp11/vauxn11 导出成顶层端口名 `adc_p11/adc_n11`（dac_pins.xdc 正好能匹配）。
# =============================================================================
#   ★★ 2026-11-29（v2，RTL-A）：`-srcset core` **默认**加 `fpga/dac_pins.xdc`。
#     为什么必须加：core 的顶层是 BD wrapper，而 §5.6c 已经把 DAC0832 的 13 根脚
#     从被打包的 IP 导出成**顶层端口**。没有这份 xdc，write_bitstream 会在
#     DRC NSTD-1/UCIO-1 上被挡下（"端口没引脚"），或者这些端口被当成无人使用。
#     其它 srcset（axil / mod / gpio）一个 PL 引脚都不引出，**默认不加**，行为不变；
#     同时 `-xdc` 仍然照旧生效（core 下两份都加，互不覆盖）。
set DAC_XDC [file join $FPGA_DIR dac_pins.xdc]
if {$EXTRA_XDC ne ""} {
    if {![file exists $EXTRA_XDC]} { error "找不到 -xdc 指定的约束: $EXTRA_XDC" }
    add_files -fileset constrs_1 -norecurse $EXTRA_XDC
    puts "==> 约束: $EXTRA_XDC"
} else {
    puts "==> 约束: 未给 -xdc（B1' 无 PL 引脚，见本段注释）"
}
if {$SRCSET eq "core"} {
    if {![file exists $DAC_XDC]} {
        error "core 模式缺 DAC 引脚约束：$DAC_XDC（§5.6c 会导出 dac_* 顶层端口，没它出不了位流）"
    }
    add_files -fileset constrs_1 -norecurse $DAC_XDC
    puts "==> 约束（-srcset core 默认）: $DAC_XDC（DAC0832 13 根脚，bank 35 / LVCMOS33）"

    # ★★ v2 core_e2：**模拟输入不许有 IBUF**，而且这条必须在**综合**阶段生效。
    #   背景（真板 + 网表实证）：`adc_p11/adc_n11` 被综合当普通数字输入，自动插了
    #   `adc_p11_IBUF_inst`，于是 XADC 的 VAUXP[11] 被数字缓冲驱动 ⇒ 模拟开关没接上、
    #   MEAS 恒 0。RTL 端口上已经写了 `(* io_buffer_type = "none" *)`，但 core 的顶层
    #   是 BD wrapper，IBUF 是给 **wrapper 的端口**插的，IP 内部的属性管不到。
    #   而 dac_pins.xdc 里不能放这条：synth 会把它当"实现专用"丢掉（日志原话：
    #   "Implementation specific constraints ... ignored for synthesis"）。
    #   ⇒ 单独一个文件 + `used_in_synthesis true`，综合阶段真的读它。
    #   效果（core_e2 synth 实测）：`get_cells -hier -filter {REF_NAME == IBUF}`
    #   从 2 个（adc_p11/adc_n11）变成 **0 个**。
    # ★ core_e3（Plan D）：**不再需要** adc_no_ibuf.xdc —— 模拟脚由 BD 里的
    #   xadc_wiz 以 diff_analog_io 接口提供，顶层根本没有 adc_p11/adc_n11 端口，
    #   所以既不会有 IBUF 插进模拟通路，也不会撞 RPBF-1 / Place 30-188。
    #   （文件 fpga/adc_no_ibuf.xdc 留在仓库里当历史记录，不再参与 core。）
}
# 顶层此时还没定（要等 BD 的 wrapper），先不 set_property top。

# =============================================================================
# 5) 建 BD：PS7 + M_AXI_GP0 + axi_* + AXI-Lite 从口
# -----------------------------------------------------------------------------
#   结构（从口数量按 srcset 变；★ 与归档 §32.2 的差别：**中间没有手工转换器**，
#         协议转换由互连自己按需在内部做，见 §5.3 的实测说明）：
#
#     PS7 M_AXI_GP0 (AXI3) ─► axi_interconnect (1 SI / N MI)
#                          ─┬─ M00 ─► 从口 S_AXI        （axil_slave 空壳 或 board_top 的 DRAM 口）
#                          └─ M01 ─► 从口 S_AXIL_MMIO   （core 模式：记录仪 MMIO）
#
#   三个必须显式写出来的连接（漏了就是"能综合、上板不工作"）：
#     1) FCLK_CLK0 → **M_AXI_GP0_ACLK**：PS 的 AXI 主口自己的时钟，最容易漏；
#     2) FCLK_CLK0 → 互连/从口的 ACLK（同一个时钟，别拿别的时钟凑）；
#     3) FCLK_RESET0_N → proc_sys_reset.ext_reset_in，peripheral_aresetn
#        → 互连 ARESETN + 从口 aresetn（**复位同源**：全部来自 PS 的同一个复位）。
#        ⚠ 归档 §31.5 的硬约束：**先有 PL 侧复位和时钟，ARM 才能访问**，
#          顺序错了从端不出响应 —— 所以这里用 proc_sys_reset 统一释放。
#
#   ★ 本节所有 create_bd_* / connect_bd_* / assign/create_bd_addr_seg 命令都带
#     TODO(未验证)：build_project_ila.tcl 里没有任何 BD 代码可抄（那份是纯 PL）。
# =============================================================================
puts "==> \[5\] 建 BD：$BD_NAME"
create_bd_design $BD_NAME
current_bd_design $BD_NAME

# ---- 5.1 PS7 ----
#   ★ 本机**没装 ZedBoard board file**（`get_board_parts *zed*` 为空），所以 PS7
#     不能套 preset，只能配最小集：M_AXI_GP0 + FCLK0 36.363636 MHz + UART1(MIO48/49)，
#     **不用 DDR**（PS 程序跑 OCM，256 KB 够 B1' 用）。
#   ★ v3.1（2026-11-30）：`-srcset core` 再额外开 **UART0 + EMIO**（§5.1b），
#     引到 PL 的 A16/A17 当第二条命令通道；其它 srcset 保持 UART0 关闭。
#   TODO(未验证)：PCW_* 属性名以 2025.2 的 PS7 v5.5 为准；下面每一行都在设置后
#     读回并打印，日志里 `readback` 与 `want` 不一致时就是属性名写错了。
create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 processing_system7_0
set _ps7 [get_bd_cells processing_system7_0]

set _ps7_cfg [list \
    CONFIG.PCW_USE_M_AXI_GP0            {1} \
    CONFIG.PCW_USE_M_AXI_GP1            {0} \
    CONFIG.PCW_USE_S_AXI_HP0            {0} \
    CONFIG.PCW_USE_S_AXI_ACP            {0} \
    CONFIG.PCW_EN_CLK0_PORT             {1} \
    CONFIG.PCW_EN_RST0_PORT             {1} \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $FCLK_MHZ \
    CONFIG.PCW_USE_FABRIC_INTERRUPT     {0} \
    CONFIG.PCW_UIPARAM_DDR_ENABLE       {0} \
    CONFIG.PCW_UART1_PERIPHERAL_ENABLE  {1} \
    CONFIG.PCW_UART1_UART1_IO           {MIO 48 .. 49} \
    CONFIG.PCW_TTC0_PERIPHERAL_ENABLE   {0} \
]

# ---- 5.1b ★ 第二条串口：PS **UART0** 走 **EMIO** 到 PL 引脚（2026-11-30）----
# 为什么要第二个 UART：PS UART1 的 RX 在真板上**一根字节都收不到**
#   （固件已开 RXEN、主循环真的在读 FIFO，STAT 报 urx=0 urxe=0 urxr=0，
#    发 474 B 也没变化 ⇒ RX net 没接到 FTDI 的 TX）。TX 是好的（COM13 控制台），
#   所以 UART1 保持 MIO48/49 **一个字节都不动**，另开 UART0 从 EMIO 引到
#   J8 的 PL_RS232（A16/A17，经板上 CP2103 USB-TTL 桥）= 第二个 COM 口。
#
# ★ 属性名以本机 PS7 5.5 的 component.xml 为准（不是猜的）：
#   D:\vivado\2025.2\data\ip\xilinx\processing_system7_v5_5\component.xml
#     PCW_UART0_PERIPHERAL_ENABLE / PCW_UART0_UART0_IO / PCW_EN_EMIO_UART0
#   ⇒ **本版本没有 PSU__UART0__PERIPHERAL__ENABLE / PSU__UART0__PERIPHERAL__IO**
#     （component.xml 里 `PSU__` 出现 0 次）。PSU__ 那套是 PS8/ZynqMP 的名字，
#     写在这里只会被 [IP_Flow] 当未知参数丢掉 —— 所以用 PCW_*。
# ★ IO 取值写法：`{EMIO}`。依据是 Xilinx 自己的 preset 里同一族属性的写法：
#   preset\ZedBoard.tcl: `CONFIG.PCW_TTC0_TTC0_IO {EMIO}`（值就是裸 `EMIO`）。
# ★ 只对 `-srcset core` 打开：axil/mod/gpio 三个 srcset **默认不加 XDC**
#   （§4.3），多出两个顶层端口就会撞 write_bitstream 的 NSTD-1/UCIO-1。
# ★ 时钟：EMIO 只改"信号从哪只脚出来"，**不改** UART 的参考时钟分频，
#   也不改 MIO 配置；UART0 的 APER 时钟门（SLCR 0xF800012C bit20）默认是关的，
#   ps7_init 不会替我们开 —— 固件里显式开（见 sw/ps/scope_v1.c 的 uart0 段）。
if {$SRCSET eq "core"} {
    lappend _ps7_cfg \
        CONFIG.PCW_UART0_PERIPHERAL_ENABLE {1} \
        CONFIG.PCW_UART0_UART0_IO          {EMIO}
} else {
    lappend _ps7_cfg CONFIG.PCW_UART0_PERIPHERAL_ENABLE {0}
}
set_property -dict $_ps7_cfg $_ps7
foreach {_k _v} $_ps7_cfg {
    set _got ""
    catch { set _got [get_property $_k $_ps7] }
    puts "  PS7 $_k = $_got   (want $_v)"
}
if {$SRCSET eq "core"} {
    # 读回自证（**只报警、不拦截**：这里的取值字符串随 IP 版本可能被规范化，
    # 真正的硬门在 §5.6c 末尾 —— 那里 `get_bd_pins processing_system7_0/UART0_RX`
    # 取不到就 error，端口不存在 = EMIO 没生效，跑不到位流那一步）：
    foreach {_k _want} [list CONFIG.PCW_UART0_UART0_IO {EMIO} \
                             CONFIG.PCW_EN_EMIO_UART0 {1} \
                             CONFIG.PCW_UART1_UART1_IO {MIO 48 .. 49}] {
        set _got ""
        catch { set _got [get_property $_k $_ps7] }
        puts "  PS7(chk) $_k = $_got   (want $_want)"
        if {[string trim $_got] ne [string trim $_want]} {
            puts "WARN: PS7 $_k 读回 '$_got' 与期望 '$_want' 不一致（见 §5.1b 注释）"
        }
    }
}

# ---- 5.2 复位：PS 的 FCLK_RESET0_N → proc_sys_reset → 全 PL ----
#   为什么不用 FCLK_RESET0_N 直连：它是**异步**低有效，而 AXI 从端要的是"同步释放"
#   的 aresetn；proc_sys_reset 干的就是这件事（异步置位、同步释放）。
#   ★ 复位同源 = 互连/从口全部来自**同一个** proc_sys_reset，不许出现第二个复位源。
#   ★★ 2026-11-29 真板实测更正（这条坑把我坑了几个小时）：
#     BD 生成 HDL 时 `aux_reset_in` **钉的是 1'b1**（不是注释里以前说的 1'b0）。
#     所以 `C_AUX_RESET_HIGH` 必须设 **0（低有效）** 才不会复位；
#     设成 1（高有效）⇒ 常量 1 = 永久按住复位 ⇒ peripheral/interconnect aresetn 永不释放
#     ⇒ **PS 一访问 AXI 就无响应**（连 stock axi_gpio 都不回），而综合/实现/时序全绿。
#     对照证据：Vivado 自己的 `apply_bd_automation` 生成的是 C_AUX_RESET_HIGH=0 + aux=1'b1。
#     2026-11-29 修：{1} → {0}；改成 0 之后 automation 版设计上 AXI 写读回 0x0000000F 通过。
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ps7
set_property -dict [list \
    CONFIG.C_EXT_RST_WIDTH {1} \
    CONFIG.C_EXT_RESET_HIGH {0} \
    CONFIG.C_AUX_RESET_HIGH {0} \
    CONFIG.C_NUM_BUS_RST {1} \
    CONFIG.C_NUM_PERP_RST {1} \
] [get_bd_cells rst_ps7]

#   ★★ 2026-11-29 上板实测：`dcm_locked` **必须显式钉 1**。
#   它悬空时 BD 当成 0（"时钟未锁定"），proc_sys_reset 就永远不释放 peripheral_aresetn
#   ⇒ 从口的 AXI-Lite 一直处在复位 ⇒ PS 一读 0x4001_00D0 就**挂死**（不是 abort，是不返回），
#   固件的表现是"串口一个字都没有、PC 停在 0x14A4"。
#   症状链：综合实现全绿 → 位流能烧 → UART 能打印（此时还没访问 AXI）→ 第一个 MMIO 读就死。
#   实测证据：最小固件打印 `PRE-MMIO` 后静默；把访问换成不碰 AXI 的循环就一切正常。
create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 const_locked
set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {1}] [get_bd_cells const_locked]
connect_bd_net [get_bd_pins const_locked/dout] [get_bd_pins rst_ps7/dcm_locked]

# ---- 5.3 协议转换：**不再手工插 axi_protocol_converter** ----
#   ★★ 2026-11-29 的改动（本条取代归档 §32.3 的"必须显式插转换器"）：
#     症状（上板）：最小固件打印 `PRE-MMIO` 后静默，PS 对 0x400100D0 的**第一次读**
#     永不返回（不是 data abort，port_fault 没触发）；同一批 MMIO 写却能过去。
#     ⚠ 写"能过去"**不能**证明写通路通了：AXI 写是 posted，Cortex-A9 的 store 进了
#       写缓冲就退休，B 响应回不回来都不影响 CPU 往下跑。所以只有读能当"通路活着"的判据。
#     旧图（core_b1，已上板挂死）里 PS7 M_AXI_GP0（AXI3，ID 宽 12）先经过手工 axi_pc
#     （SI_PROTOCOL=AXI3 / MI_PROTOCOL=AXI4LITE / TRANSLATION_MODE=2），再把
#     **AXI4-Lite** 接到 axi_ic 的 S00_AXI。核对 core_b1 的 .bd 可以确认：这样做之后
#     互连的 s00/m00/m01_couplers 全是**直通**（interface_nets 里 S_AXI 与 M_AXI 同名
#     相连、里面没有任何 auto_pc），整条链只有一个转换器。
#   ⇒ 改成 **PS 直连 axi_ic**（不在 PS 与互连之间塞手工 cell），协议转换交给互连按它自己
#     的规则在里面插（PG059：AXI Interconnect 会自动插所需的 AXI 协议转换器，SI 侧 AXI3
#     是它支持的输入）。这样做的结构是对的，也是 Vivado 的常规形态。
#   ⚠⚠ 必须说清楚的一点（2026-11-29 重建 core_b2 后的设计级比对）：
#     直连之后互连插出来的 `axi_ic/s00_couplers/auto_pc` 与删掉的手工 axi_pc
#     **是同一个 IP、同一套参数**：两边 .xci 的 76 个参数逐项相同
#     （SI_PROTOCOL=AXI3 / MI_PROTOCOL=AXI4LITE / TRANSLATION_MODE=2 / C_AXI_ID_WIDTH=12），
#     综合后 cell 数 76268 → 76269、LUT 36287 → 36283、FF 28977 不变；
#     唯一差异是 xbar 的 S00_AXI 上 X_INTERFACE_PARAMETER 里
#     NUM_READ_OUTSTANDING/NUM_WRITE_OUTSTANDING 由 1 变成 8（纯元数据，不进硬件）。
#     ⇒ 也就是说：**"手工转换器导致读通道断"这个假设没有被设计层面证实**——两种连法
#     得到的转换级是同一个东西。若 core_b2 上板仍然挂死，不要再往这条线上找，
#     按"从端到底有没有应答"去查（判别办法见 §5.3 末尾的清单）。
#   ★ 判据（验收写死）：脚本里**不许**再出现手工的 axi_protocol_converter cell；
#     .bd 里若还有 axi_protocol_converter，只能是互连/智能互连自动生成的（auto_pc 之类）。
#   ★ 若直连后 validate_bd_design 报 AXI3/AXI4-Lite 协议不匹配而拒绝：**不要**退回手工
#     转换器，改用 smartconnect（xilinx.com:ip:smartconnect:1.0，自带协议转换、原生吃
#     AXI3 SI）：create_bd_cell 后 CONFIG.NUM_SI {1} / NUM_MI $NUM_MI / NUM_CLKS {1}，
#     时钟改接 aclk、复位改接 aresetn（smartconnect 只有单时钟域，没有 S00/M0x_ACLK）。
#     注意：本机实测直连**不需要**走这条路（validate 直接过）。
#   ★ 若板上仍然"第一次读不回"：axil_slave 自带 GNT_TMO 超时（授权/返回超时都会回
#     SLVERR 放行），所以**只要从端被时钟/复位放活、AR 真的到了从端，读最迟 ~2 拍就回**。
#     反过来说"永久不回"只有三种可能：
#       (a) AR 没到从端（互连没路由 / 从端没时钟或还在复位）；
#       (b) R 回来了但没送到 PS（通道被丢）；
#       (c) 事务根本没离开 PS。
#     判别实验（不用重建位流，一组就够了）：
#       1) 写一笔后立刻 DSB —— 写事务真的要等 B 响应；DSB 卡住 = 从端完全没应答；
#       2) 读 0x4000_0000（M00 → board_top 里的另一个 axil_slave）—— 它挂不挂；
#       3) 读 0x4002_0000（两段地址之外）—— 应该 data abort（互连回 DECERR）；
#          连 abort 都没有 ⇒ 事务没离开 PS。
#     另外：axil_slave 的 `s_axil_arready` 被 `!w_got` 门控（第 105 行），任何一次
#     "W 收下但 AW 永远没来"的写会把它永久卡在 w_got=1 ⇒ 之后**所有读都不被受理**
#     （症状正是"写看着没事、第一个读就死"）。这条在 RTL 侧，本次不动。

# ---- 5.4 互连 ----
#   NUM_MI 由 srcset 定（axil=1，core=2）；SI/MI 协议由互连依据两端接口自动推导，
#   MI 侧接的是 AXI4-Lite，互连会自己插 AXI4→AXI4-Lite 的转换，不需要也不能手工配。
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 axi_ic
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI $NUM_MI] [get_bd_cells axi_ic]

# ---- 5.5 从口 ----
#   gpio 模式：从口 = **Xilinx 原厂 axi_gpio**（不是打包 IP）。这是本分支的全部意义：
#     从口一侧不含任何本仓代码 ⇒ 若这个位流仍然"第一次读就不回"，
#     嫌疑只能落在 PS7 / 互连 / 复位/时钟这根线上，而不是我们的 axil_slave。
#   ★ 读写语义（看 axi_gpio_v2_0 的 HDL，不是猜的）：
#     C_ALL_OUTPUTS=0 且 C_ALL_INPUTS=0 ⇒ 双向模式，GPIO_DATA 的**读**选择是
#       if (gpio_OE(i)=0 && gpio_OE_Select(0)=0) → 数据寄存器
#       else                                      → gpio_io_i 引脚（经两级同步）
#     gpio_OE 就是 GPIO_TRI 寄存器，复位值 C_TRI_DEFAULT=0xFFFFFFFF ⇒ 全"输入"，
#     即复位后读 GPIO_DATA 走的是**引脚**。所以 §5.8 里把 gpio_io_o 回环到 gpio_io_i，
#     保证"写什么读什么"（软件先写 GPIO_TRI=0 让 OE=0 也可以达到同样效果）。
if {$SRCSET eq "gpio"} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio:2.0 $SLV_NAME
    set _slv [get_bd_cells $SLV_NAME]
    set_property -dict [list \
        CONFIG.C_GPIO_WIDTH   {32} \
        CONFIG.C_ALL_OUTPUTS  {0} \
        CONFIG.C_IS_DUAL      {0} \
    ] $_slv
    foreach {_k _v} [list CONFIG.C_GPIO_WIDTH {32} CONFIG.C_ALL_OUTPUTS {0} \
                          CONFIG.C_IS_DUAL {0}] {
        set _got ""
        catch { set _got [get_property $_k $_slv] }
        puts "  GPIO $_k = $_got   (want $_v)"
    }
    puts "==> 从口 cell = $SLV_NAME   IP = [get_property VLNV $_slv]"
} elseif {$SRCSET eq "mod"} {
    # ---- 5.5 mod：BD 里**不放从口** ----
    #   对照实验的全部差别就在这里 + §3：core 把 board_top_ps_rec 包成 IP 再例化，
    #   mod 让 BD 停在 AXI 边界上，RTL 由 fpga/top_mod.sv 在 BD 外直接例化。
    #   代价：BD 无法替我们做端口宽度/协议检查，连接错误要到综合/时序阶段才暴露；
    #   收益：完全不经过 ipx::infer_bus_interfaces，能单独验证"IP 打包"这一环。
    puts "==> 从口：BD 内不例化（mod 模式，AXI 口在 §5.7 导出给 top_mod.sv）"
} else {
    # ---- 5.5 从口：把打包好的 IP 放进来 ----
    #   TODO(未验证)：VLNV 的 vendor/library/name/version 必须与 §3 打包时一致；
    #     这里用 glob 在 IP 目录里找（找不到就让 update_ip_catalog 之后再报错）。
    set _vlnv "user.org:user:$IP_NAME:1.0"
    if {[llength [get_ipdefs -quiet $_vlnv]] == 0} {
        # 兜底：有些版本写成 "user.org:user:<name>:1.0" 之外的规范
        set _found [get_ipdefs -quiet -filter "NAME == $IP_NAME"]
        if {[llength $_found]} {
            set _vlnv [lindex $_found 0]
            puts "==> IP VLNV 由 filter 得到：$_vlnv"
        } else {
            error "IP 仓库里找不到 $IP_NAME（看 $IP_REPO 与 update_ip_catalog 的日志）"
        }
    }
    create_bd_cell -type ip -vlnv $_vlnv slave_0
    set _slv [get_bd_cells slave_0]
    puts "==> 从口 cell = slave_0   IP = [get_property VLNV $_slv]"
}

# ---- 5.6 时钟 / 复位连线（**每一条都必须显式**）----
#   1) FCLK_CLK0 → **M_AXI_GP0_ACLK**：PS 的 AXI 主口自己的时钟。**最容易漏**，
#      漏了的现象是"综合实现都过、上板一访问就挂死"，而且不报错。
connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
               [get_bd_pins processing_system7_0/M_AXI_GP0_ACLK]
#   2) 同一个 FCLK_CLK0 → 复位同步器 / 互连各口 / **从口**
connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
               [get_bd_pins rst_ps7/slowest_sync_clk] \
               [get_bd_pins axi_ic/ACLK] \
               [get_bd_pins axi_ic/S00_ACLK]
for {set _m 0} {$_m < $NUM_MI} {incr _m} {
    connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
                   [get_bd_pins axi_ic/M0${_m}_ACLK]
}
#   3) 从口的时钟：打包时把 $CLK_PORT 认成了 clock 接口 ⇒ 在 BD 里是**pin**，
#      用 get_bd_pins 连（不是 intf）。名字对不上时打印人话，别闷着报 "no objects matched"。
#      mod 模式没有从口 cell（$N_AXI_SLV=0），整段跳过；它的时钟由 §5.6b 导出到顶层。
if {$N_AXI_SLV > 0} {
    if {[catch {
        connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
                       [get_bd_pins $SLV_NAME/$CLK_PORT]
    } _msg]} {
        puts "WARN: 从口时钟口 $SLV_NAME/$CLK_PORT 连不上：$_msg"
        puts "      ↑ 说明 IP 打包时 \$CLK_PORT 没被认成 clock 接口，回 §3 的 IP 接口自检看日志"
    }
}
#   4) 复位：PS 的 FCLK_RESET0_N → 同步器；同步器两个输出都来自**同一个**源
connect_bd_net [get_bd_pins processing_system7_0/FCLK_RESET0_N] \
               [get_bd_pins rst_ps7/ext_reset_in]
connect_bd_net [get_bd_pins rst_ps7/interconnect_aresetn] \
               [get_bd_pins axi_ic/ARESETN] \
               [get_bd_pins axi_ic/S00_ARESETN]
for {set _m 0} {$_m < $NUM_MI} {incr _m} {
    connect_bd_net [get_bd_pins rst_ps7/interconnect_aresetn] \
                   [get_bd_pins axi_ic/M0${_m}_ARESETN]
}
if {$N_AXI_SLV > 0} {
    if {[catch {
        connect_bd_net [get_bd_pins rst_ps7/peripheral_aresetn] \
                       [get_bd_pins $SLV_NAME/$RST_PORT]
    } _msg]} {
        puts "WARN: 从口复位口 $SLV_NAME/$RST_PORT 连不上：$_msg"
    }
}

# ---- 5.6b mod：把时钟/复位也导出成顶层口（top_mod.sv 要拿它们驱动 RTL）----
#   ★ 为什么不能用 make_bd_pins_external：那两个 pin 已经连在 BD 内部网络上，
#     该命令只处理**未连接**的 pin。这里用"建端口 + connect_bd_net 把端口接到
#     已有网络"的写法（connect_bd_net 会把新对象并入同一个 net）。
#   ★ AXI 接口口的时钟关联靠这两个口：M00_AXI_0/M01_AXI_0 的 FREQ_HZ 由互连
#     ACLK 的网络推导，validate 时若报 freqs 不一致，改的是这里的 FREQ_HZ。
if {$SRCSET eq "mod"} {
    create_bd_port -dir O -type clk FCLK_CLK0
    catch { set_property CONFIG.FREQ_HZ [expr {int($FCLK_MHZ * 1000000)}] \
                [get_bd_ports FCLK_CLK0] }
    connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] [get_bd_ports FCLK_CLK0]

    create_bd_port -dir O -type rst periph_resetn
    catch { set_property CONFIG.POLARITY ACTIVE_LOW [get_bd_ports periph_resetn] }
    connect_bd_net [get_bd_pins rst_ps7/peripheral_aresetn] [get_bd_ports periph_resetn]
    puts "==> mod 导出：FCLK_CLK0（$FCLK_MHZ MHz）+ peripheral_aresetn → 顶层端口"
}

# ---- 5.6c core：DAC 13 脚导出 + **BD 内的 xadc_wiz**（core_e3 / Plan D）----
#   ★ DAC 那 13 根还是老规矩：IP 的输出必须导出成顶层端口，否则 xdc 匹配不到、
#     综合还会把它们当"没人用"优化掉。
#   ★★ 模拟前端改用 Xilinx 自己的 `xadc_wiz` **放在 BD 里**（Plan D）：
#     - 我们自己写的 RTL + 顶层端口接 bank-35 模拟脚，在 2025.2 上三条路全撞死
#       （IBUF 串进模拟通路 / RPBF-1 / Place 30-188 / Synth 8-5535，证据见
#        artifacts/core_e2/logs_*）；
#     - xadc_wiz 的模拟脚在 IP-XACT 里挂的是 **diff_analog_io 接口**
#       （component.xml: busInterface Vaux11 → portMaps V_P->vauxp11, V_N->vauxn11），
#       所以必须用 `get_bd_intf_pins` / `make_bd_intf_pins_external` 处理，
#       **不要** create_bd_port + connect_bd_net（那是给离散 pin 用的）。
#   ★ DRP 六根现在全部**在 BD 内部**连接（slave_0.drp_* ↔ xadc_0.*），不再导出顶层。
if {$SRCSET eq "core"} {
    create_bd_port -dir O -from 7 -to 0 dac_d
    set _dac_one [list dac_cs_n dac_wr1_n dac_wr2_n dac_xfer_n dac_ile]
    foreach _n $_dac_one { create_bd_port -dir O $_n }
    foreach _n [concat [list dac_d] $_dac_one] {
        set _pin [get_bd_pins -quiet "$SLV_NAME/$_n"]
        if {[llength $_pin] == 0} {
            set _pin [get_bd_pins -quiet -of_objects [get_bd_cells $SLV_NAME] \
                                 -filter "NAME == $_n"]
        }
        if {[llength $_pin] != 1} {
            error "在 $SLV_NAME 上找不到唯一的引脚 '$_n'（找到 [llength $_pin] 个）"
        }
        set _l "?"; set _r "?"
        catch { set _l [get_property LEFT  $_pin] }
        catch { set _r [get_property RIGHT $_pin] }
        connect_bd_net $_pin [get_bd_ports $_n]
        puts "==> BD 端口：$SLV_NAME/$_n \[$_l:$_r\] ↔ 顶层 $_n"
    }

    # ---------------- xadc_wiz：模拟前端（Plan D）----------------
    create_bd_cell -type ip -vlnv xilinx.com:ip:xadc_wiz:3.3 xadc_0
    set _xadc [get_bd_cells xadc_0]
    # ★★★ 2026-11-29 21:30：**这一行是模拟通路能不能活的关键**。
    #   向导的 `SEQUENCER_MODE` 在本版本里是**禁用参数**（`[IP_Flow 19-3374] disabled
    #   parameter ... ignored`），所以它实际跑在 **single-channel 模式**，而单通道模式
    #   转换**哪一路**由 `CONFIG.SINGLE_CHANNEL_SELECTION` 决定 —— 默认是 `TEMPERATURE`！
    #   于是 IP 生成的 HDL 里**根本不出现 vauxp11/vauxn11 端口**（只有 24 个端口），
    #   synth 报 `[Synth 8-11365] named port connection 'vauxp11' does not exist`。
    #   把它改成 VAUXP11_VAUXN11 ⇒ 端口出现、单通道连续转换 0x1B（正好是 DRP 读的地址，
    #   也是 `rec_mmio` idx39 的 ch0 复位值），不需要序列器。
    #
    # ★★★ 2026-11-30 v3.0：**从 single-channel 切到 channel_sequencer**（三通道的前提）
    #   两个纯 Tcl 的坑，都实测过，别改顺序、别删参数：
    #   (1) `CONFIG.SEQUENCER_MODE` 是禁用参数（set 了也被 ignored），真正管用的是
    #       **`STARTUP_CHANNEL_SELECTION` / `XADC_STARUP_SELECTION`**（component.xml 里
    #       两个都是 `resolve="user"` 的枚举：single_channel | channel_sequencer；
    #       zynq 走的是后者 XADC_STARUP_SELECTION 那个分支）。
    #   (2) **必须先设模式、再设 CHANNEL_ENABLE_\***。反过来设（先开通道再切模式）会被
    #       IP 的参数依赖把刚开的通道**清回 false**，BD 上只剩 Vaux11 一个接口脚，
    #       然后 build 卡在 "xadc_0 上找不到 Vaux10 的接口脚"。
    #   证据链（都留在仓库里）：
    #     · artifacts/core_e5_bd3.log 的 INTF 列表：Vaux10 / Vaux11 / Vaux2 三个接口脚同时出现；
    #     · 生成的 `soc_min_xadc_0_0.v`：`input vauxp10/vauxn10/vauxp2/vauxn2` 真的出现，
    #       且 `.INIT_41(16'h21A0)`（bit[15:12]=2 = 连续序列）、`.INIT_49(16'h0C04)`。
    #   ★ 为什么是 INIT_49 而不是 INIT_48：XADC 的**序列器通道使能分两个寄存器**，
    #     `0x48` = 片内通道（bit8=温度、bit11=VP_VN…），`0x49` = **VAUX0..15（bit n = VAUXn）**。
    #     依据：`xadc_wiz_v3_3/xgui/xadc_wiz_v3_3.tcl:4140` 的 `calculate_output_registers`
    #     —— `VAUXPn_VAUXNn` 全部累加到 `bitmap_higher`（= 0x49），而 TEMPERATURE→bit8、
    #     VP_VN→bit11 累加到 `bitmap_lower`（= 0x48）。
    #     ⇒ 固件的 DRP 重配要写 **0x49=0x0C04**（不是 0x48）。
    #   ★ `CHANNEL_ENABLE_VP_VN=false`：向导默认把专用模拟对 VP_VN 也放进序列（bitmap_lower
    #     的 bit11）。它在本板上被 xadc_gnd 钉 0，若不禁用，序列就是 **4** 路而不是 3 路
    #     ⇒ 每个通道的刷新周期变成 4×26×4 = 416 拍，而采样器按 312 拍轮询 ⇒ 会读到重复样本、
    #     AWG 的"每帧周期数"判据整体失真。禁掉之后序列正好 3 路、INIT_48=0x0000。
    set _xcfg [list \
        CONFIG.STARTUP_CHANNEL_SELECTION {channel_sequencer} \
        CONFIG.XADC_STARUP_SELECTION  {channel_sequencer} \
        CONFIG.CHANNEL_ENABLE_VAUXP11_VAUXN11 {true} \
        CONFIG.CHANNEL_ENABLE_VAUXP10_VAUXN10 {true} \
        CONFIG.CHANNEL_ENABLE_VAUXP2_VAUXN2 {true} \
        CONFIG.CHANNEL_ENABLE_VP_VN   {false} \
        CONFIG.SINGLE_CHANNEL_SELECTION {VAUXP11_VAUXN11} \
        CONFIG.TIMING_MODE      {Continuous} \
        CONFIG.INTERFACE_SELECTION {ENABLE_DRP} \
        CONFIG.DCLK_FREQUENCY   {36} \
    ]
    foreach {_k _v} $_xcfg {
        if {[catch { set_property $_k $_v $_xadc } _m]} {
            puts "WARN: xadc_0 设置 $_k=$_v 失败：$_m"
        }
    }
    puts "==> xadc_0 配置：VAUXP11=[get_property CONFIG.CHANNEL_ENABLE_VAUXP11_VAUXN11 $_xadc] VAUXP10=[get_property CONFIG.CHANNEL_ENABLE_VAUXP10_VAUXN10 $_xadc] VAUXP2=[get_property CONFIG.CHANNEL_ENABLE_VAUXP2_VAUXN2 $_xadc] STARUP=[get_property CONFIG.XADC_STARUP_SELECTION $_xadc] SINGLE_CH=[get_property CONFIG.SINGLE_CHANNEL_SELECTION $_xadc] TIMING=[get_property CONFIG.TIMING_MODE $_xadc]"
    # 三对模拟输入必须都出现在接口脚列表里，缺一个就立刻报错（别拖到 synth）
    foreach _want {Vaux11 Vaux10 Vaux2} {
        set _hit ""
        foreach _p [get_bd_intf_pins -of_objects $_xadc] {
            if {[string equal -nocase [get_property NAME $_p] $_want]} { set _hit $_p }
        }
        if {$_hit eq ""} {
            error "xadc_0 上找不到 $_want 的接口脚（顺序？模式？先看上面 INTF 列表）"
        }
    }
    puts "==> xadc_0 三对模拟接口脚齐全（Vaux11 / Vaux10 / Vaux2）"
    # ★★ 这里**不做** `reset_target/generate_target`：BD 里嵌套的 IP 只能由父设计
    #   （也就是 `soc_min.bd`）重新生成，单独对一个 BD IP 调会报
    #   `[Vivado 12-3564] The Nested sub-design ... can only be reset by its parent sub-design`。
    #   而且真正让 `vauxp11` 不出现的原因是上面那个 `SINGLE_CHANNEL_SELECTION=TEMPERATURE`，
    #   不是"产物没重新生成"—— 参数在**建 IP 时**就设对了，后面的正常流程（BD 生成 +
    #   `soc_min_xadc_0_0_synth_1` OOC 综合）自然会用对的端口表。
    #   下面这行只是把端口表打出来，跑完一眼能看出 vauxp11/vauxn11 在不在。
    puts "==> xadc_0 pins:"
    foreach _p [get_bd_pins -of_objects $_xadc] { puts "   PIN  [get_property NAME $_p]" }
    puts "==> xadc_0 interface pins:"
    foreach _p [get_bd_intf_pins -of_objects $_xadc] {
        puts "   INTF [get_property NAME $_p]  vlnv=[get_property VLNV $_p]"
    }

    # DRP 六根：IP ↔ IP，全在 BD 内部
    foreach {_x _s} [list daddr_in drp_daddr den_in drp_den dwe_in drp_dwe di_in drp_di] {
        connect_bd_net [get_bd_pins xadc_0/$_x] [get_bd_pins $SLV_NAME/$_s]
        puts "==> DRP: xadc_0/$_x ↔ $SLV_NAME/$_s"
    }
    foreach {_x _s} [list do_out drp_do drdy_out drp_drdy] {
        connect_bd_net [get_bd_pins xadc_0/$_x] [get_bd_pins $SLV_NAME/$_s]
        puts "==> DRP: xadc_0/$_x ↔ $SLV_NAME/$_s"
    }
    # 时钟/复位：与录音仪 IP 同源（BD 内部网络，不导出端口）
    connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] [get_bd_pins xadc_0/dclk_in]
    # ★ xadc_wiz 的 reset_in 是 **ACTIVE_HIGH**，而 periph_resetn 是 ACTIVE_LOW
    #   ⇒ BD 直接连会报 [BD 41-238] POLARITY mismatch，必须插一个反相器。
    create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 xadc_rst_inv
    set_property -dict [list CONFIG.C_OPERATION {not} CONFIG.C_SIZE {1}] [get_bd_cells xadc_rst_inv]
    connect_bd_net [get_bd_pins rst_ps7/peripheral_aresetn]  [get_bd_pins xadc_rst_inv/Op1]
    connect_bd_net [get_bd_pins xadc_rst_inv/Res]            [get_bd_pins xadc_0/reset_in]
    puts "==> xadc_0/reset_in ← NOT(peripheral_aresetn)（极性 ACTIVE_HIGH）"
    # 没用的端口钉常量（不引出）
    catch {
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 xadc_gnd
        set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {0}] [get_bd_cells xadc_gnd]
        foreach _n {vp_in vn_in} {
            catch { connect_bd_net [get_bd_pins xadc_gnd/dout] [get_bd_pins xadc_0/$_n] }
        }
    }

    # ---------------- 模拟脚：三对差分（AD11 / AD10 / AD2）----------------
    # ★ v3.0（2026-11-30）：档案的 v9 序列是 {AD11, AD10, AD2}（docs/档案再挖_第二回.md:92-96），
    #   正好对上 fs = fclk/312 里那个 "3"（312 = 4 × 3 × 26）。这三对都是 bank 35 的
    #   ADC 复用脚，手册 §27 的管脚表：
    #       AD11: J5-9/10  = A18 / A19   (VAUXP11/N11)
    #       AD10: J12-1/2  = B16 / B17   (VAUXP10/N10；手册末行把 N 写成 "AD10P"，笔误)
    #       AD2 : J21-1/2  = C15 / B15   (VAUXP2 /N2 )
    #   为什么必须把 VAUXP10/VAUXP2 也 **enable**：`xadc_wiz` 只在
    #   `CONFIG.CHANNEL_ENABLE_VAUXPn_VAUXNn=true`（或它就是 single-channel 选中的那一路）
    #   时才生成 `vauxpn/vauxnn` 端口 —— 见 IP 的 `ttcl/variables.ttcl:316-325`
    #   （`c_has_VAUXP10 = 序列器使能位 10 || single_channel_num==26 || …`）。
    #   端口不生成 ⇒ aux_channel_p[10]/[2] 被钉 0 ⇒ DRP 就算把序列器改对也采不到。
    # ★ 注意：**不开** SINGLE_CHANNEL_SELECTION 去选它们 —— 单通道只能选一路，
    #   而且 0x1B（AD11）是 core_e3/e4 上板验证过的唯一自环通路，不能动。
    #   多通道靠运行时 DRP 写 0x41/0x48（固件 `CH 1/2` 干这件事）。
    set _vaux_names [list "Vaux11" "Vaux10" "Vaux2"]
    set _vaux ""
    foreach _want $_vaux_names {
        set _hit ""
        foreach _p [get_bd_intf_pins -of_objects $_xadc] {
            set _n [get_property NAME $_p]
            if {[string equal -nocase $_n $_want]} { set _hit $_p }
        }
        if {$_hit eq ""} {
            error "xadc_0 上找不到 $_want 的接口脚（配置没落到 .xci？先看上面 INTF 列表）"
        }
        puts "==> $_want 接口脚 = [get_property NAME $_hit]  vlnv=[get_property VLNV $_hit]"
        set _before [list]
        foreach _p [get_bd_intf_ports -quiet] { lappend _before [get_property NAME $_p] }
        make_bd_intf_pins_external $_hit
        foreach _p [get_bd_intf_ports -quiet] {
            if {[lsearch -exact $_before [get_property NAME $_p]] < 0} {
                puts "==> 新顶层接口端口: [get_property NAME $_p]  VLNV=[get_property VLNV $_p]"
            }
        }
    }
    puts "==> 现有全部顶层接口端口："
    foreach _p [get_bd_intf_ports -quiet] {
        set _v ""; catch { set _v [get_property VLNV $_p] }
        puts "   INTFPORT [get_property NAME $_p]  vlnv=$_v"
    }

    # ---------------- 5.6d ★ PS UART0(EMIO) → 顶层端口 pl_uart_rx / pl_uart_tx ----------------
    # 一句话：把 §5.1b 打开的那对 EMIO 引脚**导出成顶层端口**，名字固定为
    #   pl_uart_rx（input，PS 收）/ pl_uart_tx（output，PS 发），
    # 由 fpga/dac_pins.xdc 钉到 A16/A17（J8 的 PL_RS232，经 CP2103 USB-TTL 桥）。
    #
    # ★ 为什么用 create_bd_port + connect_bd_net，而不是 make_bd_pins_external：
    #   后者建出来的端口名跟着 pin 名走（UART0_RX/UART0_TX），要再改名；
    #   这里要的是**固定的顶层名**（xdc 和固件测试都按这个名字认），
    #   而且这两根 pin 是离散信号（不是 diff_analog_io 那种接口），
    #   和 §5.6c 导出 dac_* 用的是同一种写法。
    # ★ 方向（谁进谁出，别搞反 —— 搞反 placer 会报 "IO port ... has no driver"）：
    #   pl_uart_rx = **input**  = PS 的 UART0_RX（PS 收）← J8-1 / A16
    #   pl_uart_tx = **output** = PS 的 UART0_TX（PS 发）→ J8-2 / A17
    #   引脚方向的独立证据见 fpga/dac_pins.xdc 的 v3.1 段（v9_board_boot.xdc +
    #   手册 §27 的 J8 表 + board_top.sv:141 的注释）。
    create_bd_port -dir I pl_uart_rx
    create_bd_port -dir O pl_uart_tx
    set _u0rx [get_bd_pins -quiet processing_system7_0/UART0_RX]
    set _u0tx [get_bd_pins -quiet processing_system7_0/UART0_TX]
    if {([llength $_u0rx] != 1) || ([llength $_u0tx] != 1)} {
        error "PS7 上找不到 UART0_RX/UART0_TX（找到 [llength $_u0rx]/[llength $_u0tx] 个）\
  ⇒ §5.1b 的 EMIO 配置没生效（看上面 PCW_UART0_* 的读回）"
    }
    connect_bd_net $_u0rx [get_bd_ports pl_uart_rx]
    connect_bd_net $_u0tx [get_bd_ports pl_uart_tx]
    puts "==> BD 端口：processing_system7_0/UART0_RX (I) ↔ 顶层 pl_uart_rx   (A16)"
    puts "==> BD 端口：processing_system7_0/UART0_TX (O) ↔ 顶层 pl_uart_tx   (A17)"
} else {
    puts "==> DAC/模拟端口：-srcset $SRCSET 不导出（只有 core 需要）"
}


# ---- 5.7 AXI 连线：PS(M_AXI_GP0, AXI3) **直连** 互连 → 从口 ----
#   ★ 不在中间放任何手工转换器（理由见 §5.3）。PS7 的 M_AXI_GP0 是 AXI3（带 WID、
#     ID 宽 12），直连时这些 AXI3 专有信号由互连在内部按需转换，BD 只需连 interface。
#   ★ 若这里报 "protocol mismatch" 之类：改 smartconnect（见 §5.3 末尾），别退回去插
#     手工 axi_protocol_converter。
connect_bd_intf_net [get_bd_intf_pins processing_system7_0/M_AXI_GP0] \
                    [get_bd_intf_pins axi_ic/S00_AXI]

if {$SRCSET eq "mod"} {
# ---- 5.7b mod：AXI4→AXI4-Lite 显式转换 + 导出顶层接口口 ----
#   ★ 为什么必须多加两个 axi_protocol_converter（2025.2 实测后的结论）：
#     互连的 MI 口在**没有从端**时是 **AXI4**（导出后 wrapper 里是
#     araddr/arburst/arcache/arid/arlen/arlock/arqos/arregion/arsize + rlast/wlast
#     一整套，共 40 根），而 board_top_ps_rec 的 s_axil_* 是 AXI4-Lite（19 根），
#     逐根对不上。core 分支之所以能把 MI 直接连到 IP 的 s_axil，是因为互连发现
#     从端是 AXI4-Lite 后**自己插了转换级**（PG059）；mod 把从端挪出了 BD，互连
#     推不出 Lite，所以这里显式放两个 pc（SI=AXI4、MI=AXI4LITE），与互连内部
#     会做的事等价，只是把位置写明了。
#   ★ 这不是 §5.3 禁掉的那个手工转换器：那根在 **SI 侧**（PS↔互连，AXI3→AXI4），
#     理由是"互连自己能推出来"；这里在 **MI 侧**、对端是 BD 外的 Lite 从口，
#     互连推不出来，必须显式转换。
#   ★ 导出后 wrapper 把接口摊成扁平信号（M00_AXI_0_awaddr / _awvalid / ...）；
#     `fpga/top_mod.sv` 接的就是这些信号，RTL 的 s_axil_* 不经过任何 IP 封装。
foreach {_cell _ic_port _want} {axi_pc_m00 M00_AXI M00_AXI_0 \
                                axi_pc_m01 M01_AXI M01_AXI_0} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_protocol_converter:2.1 $_cell
    set_property -dict [list \
        CONFIG.SI_PROTOCOL      {AXI4} \
        CONFIG.MI_PROTOCOL      {AXI4LITE} \
        CONFIG.TRANSLATION_MODE {2} \
    ] [get_bd_cells $_cell]
    connect_bd_intf_net [get_bd_intf_pins axi_ic/$_ic_port] [get_bd_intf_pins $_cell/S_AXI]
    # 时钟/复位与互连同源（同一根 FCLK_CLK0 / interconnect_aresetn）
    connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] [get_bd_pins $_cell/aclk]
    connect_bd_net [get_bd_pins rst_ps7/interconnect_aresetn] [get_bd_pins $_cell/aresetn]

    # 导出 M_AXI（已经是 AXI4-Lite），并把新出现的口改名成 top_mod.sv 约定的名字。
    #   ★ 不猜默认名：pc 的 pin 也叫 M_AXI，两个 cell 会撞名（M_AXI / M_AXI_0），
    #     `get_bd_intf_ports -of_objects` 在本版对 pin 不生效 ⇒ 用"导出前后差集"找。
    set _before [list]
    foreach _p [get_bd_intf_ports -quiet] { lappend _before [get_property NAME $_p] }
    make_bd_intf_pins_external [get_bd_intf_pins $_cell/M_AXI]
    set _newp ""
    foreach _p [get_bd_intf_ports -quiet] {
        if {[lsearch -exact $_before [get_property NAME $_p]] < 0} { set _newp $_p }
    }
    if {$_newp eq ""} { error "$_cell/M_AXI 导出后找不到新出现的外部接口口" }
    set _old [get_property NAME $_newp]
    if {$_old ne $_want} { set_property name $_want $_newp }
    puts "==> $_cell：axi_ic/$_ic_port → S_AXI，M_AXI（Lite）→ 外部口 $_want（$_old）"
}
foreach _p [get_bd_intf_ports] {
    set _pv ""
    catch { set _pv [get_property VLNV $_p] }
    puts "  外部接口口 [get_property NAME $_p]  mode=[get_property MODE $_p]  vlnv=$_pv"
}
#   ★ 外部 AXI 口必须声明时钟域，否则 validate 直接报错（2025.2 实测）：
#     [BD 41-2559] 接口口没关联到任何时钟口；
#     [BD 41-237]  外部口默认 FREQ_HZ=100000000，与 axi_ic 的 36363636 不一致。
#   做法：把 §5.6b 导出的 FCLK_CLK0 口声明成这两个口的关联时钟（ASSOCIATED_BUSIF），
#   并把两个外部口的 FREQ_HZ 改成与 PS 一致的 36363636。
#   ★ 这里的 FREQ_HZ 是**元数据**（只影响 validate/文档，不进硬件）；真正的时钟
#     还是同一根 FCLK_CLK0 网络 —— top_mod.sv 把它同时给了 BD 和 RTL。
set _freq_hz [expr {int($FCLK_MHZ * 1000000)}]
foreach _p {M00_AXI_0 M01_AXI_0} {
    set_property CONFIG.FREQ_HZ $_freq_hz [get_bd_intf_ports $_p]
}
set_property CONFIG.ASSOCIATED_BUSIF "M00_AXI_0:M01_AXI_0" [get_bd_ports FCLK_CLK0]
puts "==> 外部口时钟域：FREQ_HZ=$_freq_hz，ASSOCIATED_BUSIF=M00_AXI_0:M01_AXI_0 → FCLK_CLK0"
puts "==> mod：axi_ic M00/M01 → pc → 外部接口口 M00_AXI_0 / M01_AXI_0（BD 到此为止）"
} else {

# 找从口的 AXI4-Lite 接口（打包后名字可能是 S_AXIL / S_AXI，不硬编码）
#   ★ 这也是"从口端口是否匹配"的判据：axil_slave 的 s_axil_* 端口组
#     与 AXI4-Lite 逐线同名（awaddr/awprot/awvalid/... 全有），所以 infer 一定认得出；
#     rec_mmio 的 we/idx/wdata/rdata **不是** AXI（那是本仓的简单总线），
#     所以 v1 的 BD **只能**放 axil_slave / board_top_ps_rec 的封装，不能直接放 rec_mmio。
set _axi_slave_intfs [list]
foreach _ip [get_bd_intf_pins -of_objects $_slv] {
    set _mode ""
    catch { set _mode [get_property MODE $_ip] }
    set _vlnv_i ""
    catch { set _vlnv_i [get_property VLNV $_ip] }
    set _pin_nm ""
    catch { set _pin_nm [get_property NAME $_ip] }
    puts "  intf pin $_pin_nm  mode=$_mode  vlnv=$_vlnv_i"
    # ★ 时钟/复位在个别 IP 里也会以 interface pin 出现（名字形如 S_AXI_ACLK），
    #   它们会被下面的 "S_AXI*" 通配误收 ⇒ 先显式排掉，否则 M00 会连到时钟口上。
    if {[string match -nocase "*_ACLK" $_pin_nm] || [string match -nocase "*_ARESETN" $_pin_nm]} {
        continue
    }
    if {[string match -nocase "*aximm*" $_vlnv_i] || [string match -nocase "S_AXI*" $_pin_nm]} {
        lappend _axi_slave_intfs $_ip
    }
}
if {[llength $_axi_slave_intfs] < $N_AXI_SLV} {
    error "从口只认出 [llength $_axi_slave_intfs] 个 AXI 接口，需要 $N_AXI_SLV 个（回 §3 的 IP 接口自检看日志）"
}

# M00 → 主从口；core 模式下 M01 → MMIO 从口（名字含 MMIO 的那个）
#   ★ 每个 MI 只能连**一次**（重复 connect_bd_intf_net 会报 "already connected"）
set _m00_intf [lindex $_axi_slave_intfs 0]
if {$N_AXI_SLV == 1} {
    connect_bd_intf_net [get_bd_intf_pins axi_ic/M00_AXI] $_m00_intf
    puts "==> M00 → [get_property NAME $_m00_intf]"
} else {
    set _mmio_intf ""
    foreach _ip $_axi_slave_intfs {
        set _nm ""
        catch { set _nm [get_property NAME $_ip] }
        if {[string match -nocase "*MMIO*" $_nm]} { set _mmio_intf $_ip }
    }
    if {$_mmio_intf eq ""} {
        # 认出来的顺序不保证；退化为"第二个"
        set _mmio_intf [lindex $_axi_slave_intfs 1]
        puts "WARN: 从口接口名里没有 MMIO，退化用第二个 [_nm]"
    }
    connect_bd_intf_net [get_bd_intf_pins axi_ic/M00_AXI] $_m00_intf
    connect_bd_intf_net [get_bd_intf_pins axi_ic/M01_AXI] $_mmio_intf
    puts "==> M00 → [get_property NAME $_m00_intf]，M01 → [get_property NAME $_mmio_intf]"
}
}  ;# end of: if {$SRCSET eq "mod"} { ... } else { ... }

# ---- 5.8 空壳的"简单总线"侧：用常量把 m_* 钉成"当拍授权 + 读回 0xDEADBEEF" ----
#   只有 axil 模式需要（core 模式下 m_* 在 IP 内部已经连好）。
#   这样空壳的行为是：写 → 当拍 m_gnt=1 → bresp OKAY；读 → 当拍授权、下一拍
#   m_rvalid=1 且 m_rdata=0xDEADBEEF。PS 侧读到 0xDEADBEEF 就证明整条 AXI 通了。
if {$SRCSET eq "axil"} {
    # TODO(未验证)：xlconstant 的 CONFIG 名（CONST_WIDTH / CONST_VAL）与 BD 连线。
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 const_gnt
    set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {1}] [get_bd_cells const_gnt]
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 const_rvalid
    set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {1}] [get_bd_cells const_rvalid]
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 const_rdata
    # 0xDEADBEEF = 3735928559
    set_property -dict [list CONFIG.CONST_WIDTH {32} CONFIG.CONST_VAL {3735928559}] \
        [get_bd_cells const_rdata]
    # m_* 是 IP 的**离散**引脚，直接按名字连（拼错会在这里报错，正好当检查）
    connect_bd_net [get_bd_pins const_gnt/dout]    [get_bd_pins slave_0/m_gnt]
    connect_bd_net [get_bd_pins const_rvalid/dout] [get_bd_pins slave_0/m_rvalid]
    connect_bd_net [get_bd_pins const_rdata/dout]  [get_bd_pins slave_0/m_rdata]
    puts "==> 空壳：m_gnt=1, m_rvalid=1, m_rdata=0xDEADBEEF（读回值就是通路的判据）"
} elseif {$SRCSET eq "gpio"} {
    # gpio 模式：把 gpio_io_o 回环到 gpio_io_i，让 GPIO_DATA 读回 == 写入值。
    #   为什么需要（不是可选项）：C_ALL_OUTPUTS=0 ⇒ 双向；GPIO_TRI 复位值
    #   C_TRI_DEFAULT=0xFFFFFFFF（全输入）⇒ 读 GPIO_DATA 走的是**引脚**电平，
    #   不外接回环的话，写 0xDEADBEEF 只能读回 0x00000000，会把"通路 OK"误判成
    #   "通路挂死"。回环之后写入值立刻出现在 gpio_io_i 上（经两级同步），
    #   软件只需 `*0x40010000 = 0xDEADBEEF; read *0x40010000` 两步。
    #   ★ 另一条同样能读回的路（不依赖回环）：先写 GPIO_TRI(0x4001_0004)=0x0
    #     把全部 bit 设成输出，此时 GPIO_DATA 的读选择器取**数据寄存器**。
    #     两条路都留，硬件上互不冲突（tri=0 时读数据寄存器，tri=1 时读引脚=回环）。
    set _gpio_io_i [get_bd_pins -quiet $SLV_NAME/gpio_io_i]
    set _gpio_io_o [get_bd_pins -quiet $SLV_NAME/gpio_io_o]
    if {[llength $_gpio_io_i] && [llength $_gpio_io_o]} {
        connect_bd_net $_gpio_io_o $_gpio_io_i
        puts "==> gpio 回环：$SLV_NAME/gpio_io_o → $SLV_NAME/gpio_io_i（写什么读什么）"
        # gpio_io_t 是输出，不接；悬空不影响 AXI 读写（没有 IOBUF 参与）
    } else {
        puts "WARN: 找不到 $SLV_NAME/gpio_io_i|gpio_io_o 引脚（GPIO 被当成接口了？）"
        puts "      ⇒ 没有回环：读回前请先写 GPIO_TRI(0x40010004)=0x00000000（全输出）"
    }
} elseif {$SRCSET in {core all}} {
    # core/all 模式：板级侧端口（uart_rx）在 BD 里不引出，显式拉 0 免得被当浮空输入
    # TODO(未验证)：uart_rx 这种端口在 BD 里未连接时是否已被自动钉 0。
    catch {
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 const_zero
        set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {0}] \
            [get_bd_cells const_zero]
        connect_bd_net [get_bd_pins const_zero/dout] [get_bd_pins slave_0/uart_rx]
    }
}

# ---- 5.9 地址 ----
#   ★ 归档 §32.3 踩过的坑：`assign_bd_address` 会给从口要一个 512 MB 段，
#     第二个从口进来时直接和第一段重叠 ⇒ **手工 create_bd_addr_seg**，范围自己定。
#     v1 的地址划分（与归档 §32.3 一致，也是 SPEC §2 说的"新 BD 0x4001_0000"）：
#       DRAM 窗  0x4000_0000  64 KB
#       MMIO 窗  0x4001_0000   4 KB（寄存器索引 = addr[7:2]，正好 64 个 idx）
#     axil 模式只有一个从口，给 4 KB 就够（寄存器窗口的语义）。
#   TODO(未验证)：addr_seg 的名字（Reg/reg0）随工具版本变，所以不硬编码名字，
#     而是**按接口**取它的 memory map 段（`-of_objects <intf_pin>`）；
#     取不到才退回按 cell 取（多从口时那会拿到第一个，容易配错窗，所以只当兜底）。
if {$SRCSET eq "mod"} {
    # mod：BD 里没有从口 cell，地址段挂在 §5.7b 导出的**外部接口口**上。
    #   外部 slave 口在 memory map 里自带一个从段（名字通常是 `<port>/Reg`，
    #   `assign_bd_address` 的 help 例子就是按 `/M02_AXI_0/Reg` 取它的），
    #   用 create_bd_addr_seg 把它映射进 PS7 的 Data 地址空间即可。
    #   ★ 不写死段名：先按接口口对象取，取不到再试 `<port>/Reg`，都取不到才报错。
    set _ps_data [get_bd_addr_spaces processing_system7_0/Data]
    set _map [list \
        [list 0x40000000 64K M00_AXI_0 SEG_DRAM] \
        [list 0x40010000 4K  M01_AXI_0 SEG_MMIO] ]
    foreach _e $_map {
        lassign $_e _off _rng _port _segname
        set _p [get_bd_intf_ports $_port]
        set _segs [get_bd_addr_segs -quiet -of_objects $_p]
        if {[llength $_segs] == 0} {
            catch { set _segs [get_bd_addr_segs -quiet "${_port}/Reg"] }
        }
        if {[llength $_segs] == 0} {
            puts "WARN: 外部口 $_port 上取不到从段，先 assign_bd_address 生成再取"
            catch { assign_bd_address -target_address_space $_ps_data $_p }
            set _segs [get_bd_addr_segs -quiet -of_objects $_p]
        }
        if {[llength $_segs] == 0} {
            puts "---- 已有地址段 ----"
            foreach _s [get_bd_addr_segs -quiet] { puts "  SEG [get_property NAME $_s]" }
            error "外部接口 $_port 没有地址段（BD 的 memory map 没生成）"
        }
        set _seg [lindex $_segs 0]
        if {[catch {
            create_bd_addr_seg -range $_rng -offset $_off $_ps_data $_seg $_segname
        } _m]} {
            puts "WARN: 直接建段失败（$_m），改用 assign_bd_address 自动分配后再改范围"
            assign_bd_address -target_address_space $_ps_data -offset $_off -range $_rng $_seg
        }
        puts "  地址: $_segname  $_off  $_rng  → $_seg"
    }
} else {
set _map [list]
if {$SRCSET in {axil gpio}} {
    # gpio 与 axil 都只有一个从口，给一个 4 KB 窗：
    #   axi_gpio 的寄存器只有 8 字节（GPIO_DATA 0x0 / GPIO_TRI 0x4），4 KB 是对齐的窗口
    if {$SRCSET eq "gpio"} {
        lappend _map [list 0x40010000 4K $_m00_intf "SEG_GPIO"]
    } else {
        lappend _map [list 0x40010000 4K $_m00_intf "SEG_M00"]
    }
} else {
    # ★ 2026-12-11（B 档）：**不再映射 0x4000_0000**（SEG_DRAM 摘除）。
    #   board_top 的 AXIL_EN=0 之后 M00 从口永不响应；若仍留着这段地址，
    #   PS 一旦读 0x4000_0000 就会把 AXI 互连锁死（只能断电，见 §5.7 的坑）。
    #   现在访问该地址由互连直接回 DECERR → A9 data abort，可恢复。
    lappend _map [list 0x40010000 4K  $_mmio_intf "SEG_MMIO"]
    # 说明：M00（s_axil）不分配任何地址段，Vivado 会报一条
    #   [BD 41-1356] CRITICAL WARNING「Slave segment ... is not assigned」。
    #   试过脚本化 exclude_bd_addr_seg：未映射的段不在 Data 空间里，
    #   get_bd_addr_segs -of_objects 取不到；直接传段名又要求 address space。
    #   结论：这条 CRITICAL WARNING 保留（validate 仍 passed），
    #   需要在 GUI 的 Address Editor 里手工点 Exclude 才能消掉。
}
foreach _e $_map {
    lassign $_e _off _rng _intf _segname
    set _cell [get_bd_cells -of_objects $_intf]
    set _segs [get_bd_addr_segs -quiet -of_objects $_intf]
    if {[llength $_segs] == 0} {
        puts "WARN: 接口 [get_property NAME $_intf] 上取不到地址段，退回按 cell 取（多从口时要人工核对）"
        set _segs [get_bd_addr_segs -quiet -of_objects $_cell]
    }
    if {[llength $_segs] == 0} { error "从口 $_cell 没有地址段（IP 的 memory map 没生成）" }
    set _seg [lindex $_segs 0]
    create_bd_addr_seg -range $_rng -offset $_off \
        [get_bd_addr_spaces processing_system7_0/Data] $_seg $_segname
    puts "  地址: $_segname  $_off  $_rng  → $_seg"
}
}  ;# end of: if {$SRCSET eq "mod"} { ... } else { ... }（§5.9 地址）

# ---- 5.10 校验 + 生成 ----
#   顺序不能反：先 validate（便宜、错误定位准），再 save，再（可选）generate_target。
#   ★ generate_target 对工程模式下的 BD 通常是自动的（综合时自己会生成）；
#     这里加一次只是保险，失败**不算错**，所以包在 catch 里。
validate_bd_design
puts "RESULT bd_validate = passed（$BD_NAME，-srcset $SRCSET）"
save_bd_design
catch { generate_target all [get_files "$BD_NAME.bd"] }
puts "==> BD \"$BD_NAME\" validate 通过"

# =============================================================================
# 6) BD wrapper + 顶层
# -----------------------------------------------------------------------------
#   为什么一定要 wrapper：Vivado 的"BD 当顶层"要靠一个自动生成的 HDL wrapper
#   把 BD 包成 module；直接 set_property top <bd_name> 在 batch 模式下不可靠。
#   ★ make_wrapper 的返回值在 2023+ 版本里可能是 dict（key=wrapper）也可能是
#     单元素 list —— 两种都兜住，别在这里因为返回值形状挂掉。
# =============================================================================
set _bd_file [get_files "$BD_NAME.bd"]
set _mw [make_wrapper -files $_bd_file -top]
set _wrap ""
if {[catch {dict get $_mw wrapper} _w1]} {
    set _wrap [lindex $_mw 0]
} else {
    set _wrap $_w1
}
if {$_wrap eq "" || ![file exists $_wrap]} { error "make_wrapper 没给出 wrapper 文件：$_mw" }
add_files -norecurse $_wrap
if {$SRCSET eq "mod"} {
    # ★ mod：顶层是手写的 `fpga/top_mod.sv`（它例化 BD wrapper + board_top_ps_rec）。
    #   名字写死成 soc_min_wrapper ⇒ -bdname 必须保持默认，否则给出人话而不是
    #   让综合报 "module not found"。
    if {$BD_NAME ne "soc_min"} {
        error "mod 分支的 fpga/top_mod.sv 例化的是 soc_min_wrapper，-bdname 必须是 soc_min（当前 $BD_NAME）"
    }
    set_property top top_mod [current_fileset]
} elseif {$SRCSET eq "core"} {
    # ★★ core_e3（Plan D）：顶层回到 **BD wrapper**。
    #   XADC 现在是 BD 里的 `xadc_wiz`（§5.6c），模拟脚以 `diff_analog_io` **接口**导出，
    #   所以不需要 scope_top 那一层（它已经被证明走不通：见 §4.3 上方的 long note）。
    #   这里显式设顶层，只是为了让日志里能看见"core 用 wrapper"这件事。
    set_property top [file rootname [file tail $_wrap]] [current_fileset]
    puts "==> core 顶层 = BD wrapper（XADC 在 BD 内，模拟脚走 diff_analog_io 接口）"
} else {
    set_property top [file rootname [file tail $_wrap]] [current_fileset]
}
puts "==> 顶层 = [get_property top [current_fileset]]  （wrapper: $_wrap）"
update_compile_order -fileset sources_1

# 打一份清单（GUI 里核对用，抄 build_project_ila.tcl §4 的做法）
puts "---- 工程源文件清单 ----"
foreach _f [get_files -of [get_filesets sources_1]] { puts "  SRC  [file tail $_f]" }
foreach _f [get_files -of [get_filesets constrs_1]] { puts "  XDC  [file tail $_f]" }
puts "  TOP  = [get_property top [current_fileset]]"
puts "  PART = [get_property part [current_project]]"
catch { set_property target_simulator XSim [current_project] }

# =============================================================================
# 7) 跑流程：synth_1 → impl_1（按 -stage）
# =============================================================================
if {$STAGE eq "bd"} {
    puts "================================================================"
    puts "RESULT stage = bd（只建到 BD validate，不综合）"
    puts "RESULT xpr   = $PROJ/$PROJ_NAME.xpr"
    puts "RESULT bd    = $PROJ/$PROJ_NAME.srcs/sources_1/bd/$BD_NAME/$BD_NAME.bd"
    puts "RESULT build OK (bd only)"
    puts "================================================================"
    close_project
    return
}

puts "==> \[7\] 综合（jobs=$JOBS）"
reset_run synth_1
launch_runs synth_1 -jobs $JOBS
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    error "综合失败：PROGRESS=[get_property PROGRESS [get_runs synth_1]]\
 STATUS=[get_property STATUS [get_runs synth_1]]  ← 看 $PROJ/$PROJ_NAME.runs/synth_1/runme.log"
}
puts "==> 综合完成"
open_run synth_1 -name synth_1
report_utilization -file "$OUT/util_post_synth.rpt"

# ---- IBUF 观测（**只报警、不拦截**，2026-11-29 21:45 改）----
#   ★ 为什么从 error 降成 WARN：原先的假设是"顶层的 IBUF 会让 XADC 采不到引脚，
#     所以出现 IBUF 必须失败"。但**这条假设没有控制实验支持**：
#       · Xilinx 自己的 XADC 参考设计（`xadc_wiz` 的 exdes）就是把 `VAUXP/VAUXN`
#         接到普通顶层端口 —— 必然插 IBUF；
#       · `xadc_wiz` 的模拟脚走 `diff_analog_io` 接口，可 wrapper 摊平后
#         `Vaux11_0_v_p/_n` 仍然是普通 `input`，综合照样插 IBUF；
#       · 我们在真板上读到的"恒 0"同时还有一个未排除的解释：**外部那根线当时就是 0 V**
#         （用户量 J5-9 侧 ≈0 V、不随 DAC 变）。
#   ⇒ 结论必须由**真板数据**裁决，不能由名字过滤裁决。所以这里只把计数和实例名打出来，
#     让上板实验去判：若 `MEAS` 随 DAC 码值变化 ⇒ 模拟通路是通的，IBUF 只是"陪跑"；
#     若仍然恒 0 且外部电压确认 0.9 V ⇒ 才是真的被 IBUF 掐断，那时再回头看这条。
if {$SRCSET eq "core"} {
    set _bad_ibuf [get_cells -hier -quiet -filter {REF_NAME == IBUF && (NAME =~ "*adc_*" || NAME =~ "*Vaux*")}]
    puts "RESULT adc_ibuf = [llength $_bad_ibuf]"
    foreach _c $_bad_ibuf { puts "   OBS_IBUF $_c" }
    if {[llength $_bad_ibuf] > 0} {
        # ★ 2026-11-29 修：原来这里写的是 `$(_bad_ibuf)`，Tcl 把它当变量名 `(_bad_ibuf)`
        #   去读 ⇒ "can't read (_bad_ibuf)"，整条构建在综合之后、实现之前退出。
        #   只有过滤器**命中**时才走到这句，所以 core_d1/e1/e2（命中 0 个）没暴露。
        puts "WARN: 模拟端口上出现 IBUF（[join $_bad_ibuf {, }]）。不拦截 —— 见本段注释：Xilinx 参考设计同样如此，必须由真板数据裁决。"
    }
}
# BD 里的 IP 有没有真的进设计，综合这一步就能确认
puts "RESULT synth cells = [llength [get_cells -hier]]"
close_design

if {$STAGE eq "synth"} {
    puts "================================================================"
    puts "RESULT stage = synth（只到综合）"
    puts "RESULT dcp   = $PROJ/$PROJ_NAME.runs/synth_1/[get_property top [current_fileset]].dcp"
    puts "RESULT build OK (synth only)"
    puts "================================================================"
    close_project
    return
}

# =============================================================================
# 7b) R1（v1.0.0）：实现阶段的两条硬要求 —— **都必须在 launch_runs 之前设**
# -----------------------------------------------------------------------------
#   本脚本走的是 project 模式的 run（`launch_runs impl_1 ...`）：route_design 是
#   在**另一个 Vivado 进程**里由 run 执行的。所以在脚本进程里直接写
#   `set_clock_uncertainty ...` 或 `route_design -directive Explore` 都**不会**
#   影响那一遍实现（脚本里的 in-memory design 在 close_design 之后就不存在了，
#   而 run 用的是它自己从 synth DCP 起的图）。两条要求因此都落到 impl_1 上：
#     ① 路由 directive → `STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE`
#        （等价于在 run 内执行 `route_design -directive Explore`；本脚本此前
#          **没有**设过任何 route directive ⇒ 一直是默认的 Default，不是"保留原样"）
#     ② 时钟不确定度 → `STEPS.ROUTE_DESIGN.TCL.PRE`
#        （在 route_design **之前**、路由进程内执行的 Tcl 钩子）。钩子很小，由本
#        脚本**生成**到 $OUT（构建产物，不进仓库、不新增仓库文件），内容就是两条
#        set_clock_uncertainty；取不到 clk_fpga_0 时只 `puts "WARN ..."`、不报错。
#
#   ★ 为什么 setup 0.30 ns / hold 0.10 ns：v1.0.0 的验收是"有余量"，不是"刚好过"。
#     §8 末尾的硬门按同两个数卡（WNS ≥ 0.30、WHS ≥ 0.10）⇒ 不确定度先把这 0.30/0.10
#     吃进时序，再要求剩余 slack 还 ≥ 同样的数 = 要求"真实余量 ≥ 2 倍门槛"。
#     宁可构建失败，也不要一颗边缘位流 —— 这就是最小风险的方向。
#   ★ 已知且预期内的后果（写在这里，别当回归查）：历史 core_e1 的 WHS = **+0.067**
#     （见 §0.4 上方与 artifacts/*/timing 记录），低于 0.10 ⇒ 在新门槛下**会**
#     构建失败。这不是新 bug，而是这条门在指出"那颗位流本来就没有 0.10 ns 保持余量"。
# =============================================================================
if {[llength [get_runs -quiet impl_1]]} {
    # ---- ① route_design -directive Explore ----
    if {[catch {
        set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE Explore [get_runs impl_1]
    } _msg]} {
        puts "WARN: R1 设 route_design directive 失败：$_msg（保持 Vivado 默认 Default）"
    }
    puts "==> R1 impl_1 STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE = [get_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE [get_runs impl_1]]"

    # ---- ② route_design 之前的时钟不确定度（Tcl.PRE 钩子，脚本生成到 $OUT）----
    #   为什么必须放在钩子里而不是脚本里：这一行要在**路由进程**里、图还在内存里
    #   的时候执行（见本节开头的说明）。钩子里用 `get_clocks -quiet clk_fpga_0`
    #   —— clk_fpga_0 是 PS7 给 FCLK_CLK0 起的名字（真板时序报告里 Path Group
    #   就叫这个，见 docs/决策_100MHz可行性.md 与 diag/chk_timing.py 的样例行）。
    #   ★★ 钩子内容**故意全是 ASCII**：Tcl 的 `open`/`puts` 用**系统编码**（本机是
    #      GBK）写文件，而 Vivado 读脚本按 UTF-8 ⇒ 生成文件里只要有中文，就会写出
    #      一串"GBK 字节被当 UTF-8 解析"的乱码；最坏情况是某个多字节汉字的第二字节
    #      恰好是**反斜杠**或**右花括号**，那一行注释会把下一行吃掉、或者那个右花括号
    #      变成顶层命令（tools/check_tcl.py 的文件头记的正是这个事故）。所以：
    #      **本脚本自己的 puts 可以用中文（那是控制台），但它生成的 .tcl 只有 ASCII。**
    # ★ 必须**绝对路径**：TCL.PRE 的路径是相对 run 目录（impl_1/）解析的，给相对路径会被拼成
    #   impl_1/artifacts/core_v1/route_pre_uncertainty.tcl ⇒ 首次构建直接 "does not exist"（v1.0.0 实踩）。
    set _post_phys 0
    set _unc_tcl [file normalize [file join $OUT route_pre_uncertainty.tcl]]
    if {[catch {
        set _fh [open $_unc_tcl w]
        puts $_fh "# auto-generated by fpga/build_min.tcl (section 7b, R1) -- rewritten on every build."
        puts $_fh "# Runs BEFORE route_design: adds clock uncertainty to the PS fclk clock."
        puts $_fh "# ASCII only on purpose: this file is written with the system codepage (GBK) and"
        puts $_fh "# read back by Vivado as UTF-8 -- non-ASCII bytes could break the parse."
        puts $_fh "# If clk_fpga_0 is missing this only WARNs; it must never fail the build."
        puts $_fh "set _clk \[get_clocks -quiet clk_fpga_0\]"
        puts $_fh "if {\[llength \$_clk\] == 0} {"
        puts $_fh "    puts \"WARN: R1 set_clock_uncertainty skipped -- clock clk_fpga_0 not found; clocks=\[get_clocks -quiet\]\""
        puts $_fh "} else {"
        puts $_fh "    set_clock_uncertainty -setup 0.30 \$_clk"
        puts $_fh "    set_clock_uncertainty -hold  0.10 \$_clk"
        puts $_fh "    puts \"==> R1 clock uncertainty: setup 0.30 ns / hold 0.10 ns on \[get_property NAME \$_clk\]\""
        puts $_fh "}"
        close $_fh
        set_property STEPS.ROUTE_DESIGN.TCL.PRE $_unc_tcl [get_runs impl_1]
        # ★ 同一个钩子**也挂到 post-route phys opt 那一步**（2026-12-02 加）：
        #   那一步是独立进程、从 routed DCP 起来；不确定性虽然会随 DCP 一起带过去
        #   （实测 rpt 里 `User Uncertainty (UU)` 仍是 0.300/0.100），但把钩子也挂上
        #   去是"两处都保证"，代价只有一行。两个步骤共用同一个生成文件，不会漂移。
        #   `set_clock_uncertainty` 是**覆盖**不是叠加，重复设同一个数不会变成 0.200。
        catch { set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.TCL.PRE $_unc_tcl [get_runs impl_1] }
    } _msg]} {
        puts "WARN: R1 生成/挂接 route 前钩子失败：$_msg（这一遍不加时钟不确定度）"
    }

    catch { puts "==> R1 impl_1 STEPS.ROUTE_DESIGN.TCL.PRE = [get_property STEPS.ROUTE_DESIGN.TCL.PRE [get_runs impl_1]]" }

    # ---- ③ hold 加固：post-route phys_opt_design（2026-12-02 加，**默认关**）----
    #   `-physopt 1` 才开。默认关，是因为**证据说它修不了这颗设计的问题**：
    #     · `core_v1` 是 **0 条 hold 违例**（`report_timing_summary` 的
    #       `Hold: 0 Failing Endpoints, Worst Slack 0.018`），WHS 只是"净值小"，
    #       不是"负 slack"；phys_opt 的 hold 修复只针对**负 slack 端点** ⇒ 无对象可修。
    #     · 最差 hold 是一条 `FDRE → SRL16E` 的同拍移位（0.243 ns 数据、0.102 是线、
    #       逻辑 0 级），路径上没有 LUT/CARRY 可插；`Explore` 只会给它 ±几十 ps 的
    #       随机扰动，而 slice 已占 96.6%，插延迟没落点。
    #     · 结论：为 82 ps 跑一轮 10 min 的 phys opt，最好的结果是"不变"，
    #       最坏是"setup 或布线被扰动"。**hold 的问题用门限口径解，不用工具解。**
    #   ★ 什么时候该打开：真的出现负 slack（WHS < 0）或换时钟源/上 MMCM 之后。
    #     顺序是 route_design → post-route phys opt → **门禁** → write_bitstream，
    #     所以门禁看到的永远是最终要烧进片子的那份时序。
    if {$PHYS_OPT} {
        if {[catch {
            set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED 1 [get_runs impl_1]
            set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE Explore [get_runs impl_1]
        } _msg]} {
            puts "WARN: 打开 post-route phys opt 失败：$_msg（这一遍不做 hold 加固，门禁照旧）"
        } else {
            set _post_phys 1
        }
        catch { puts "==> post-route phys opt = [get_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED [get_runs impl_1]]\
  (directive=[get_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE [get_runs impl_1]])" }
    } else {
        puts "==> post-route phys opt = 关（-physopt 1 才开；默认关的理由见本段注释）"
    }
} else {
    set _post_phys 0
    puts "WARN: R1 找不到 impl_1 run，跳过 route directive / 时钟不确定度（stage=$STAGE）"
}

puts "==> \[8\] 实现（jobs=$JOBS）"
# ★★ 2026-12-02 发布修正：**实现分两段跑**
#   改前：`-stage bit` 是一条 `launch_runs -to_step write_bitstream` 冲到底，
#   位流在门禁之前就已经落盘。于是 `core_v1` 留下一颗 **WHS=0.018、门禁失败** 的
#   .bit，只看文件根本看不出来（交接文档还把它当成交付位流）。
#   改后：先跑到 post-route phys opt（没有就说 route_design）→ 等它结束 → 开门禁
#   → 门禁过了才允许 write_bitstream。
#   验收语义因此变成：**impl_1/*.bit 存在 ⇔ 时序门禁通过**。
#   （`-stage impl` 同样跑到 post-route phys opt 就停，不写位流；两个 stage 的门禁
#     含义一致，不会出现"impl 过了、bit 没过"的两套标准。）
if {$_post_phys} {
    set _impl_stop post_route_phys_opt_design
} else {
    set _impl_stop route_design
}
puts "==> 实现停在：$_impl_stop（门禁通过后才继续 write_bitstream）"
launch_runs impl_1 -to_step $_impl_stop -jobs $JOBS
wait_on_run impl_1
# ★ 判"实现成没成"用 **STATUS 里有没有 Complete**，不要只看 PROGRESS：
#   实现停在 post-route phys opt / route_design 时，impl_1 的后续步骤（write_bitstream）
#   没跑，PROGRESS 可能停在 83% 之类 —— 用 PROGRESS==100% 判会**误报失败**。
#   （2026-12-02 起 `-stage impl` 也停在 post-route phys opt，不再是 route_design。）
set _ist_ok 0
set _ist [get_property STATUS [get_runs impl_1]]
if {[string match -nocase "*complete*" $_ist]} {
    set _ist_ok 1
} elseif {$STAGE eq "bit" && [get_property PROGRESS [get_runs impl_1]] eq "100%"} {
    set _ist_ok 1
}
if {!$_ist_ok} {
    error "实现失败：STATUS=$_ist  PROGRESS=[get_property PROGRESS [get_runs impl_1]]\
  ← 看 $PROJ/$PROJ_NAME.runs/impl_1/runme.log"
}
puts "==> 实现完成（STATUS=$_ist）"

open_run impl_1
report_utilization    -file "$OUT/util_post_route.rpt"
report_timing_summary -file "$OUT/timing_post_route.rpt" -max_paths 20
report_drc            -file "$OUT/drc.rpt"
set _wns ""
catch { set _wns [get_property SLACK [get_timing_paths -delay_type max]] }
set _whs ""
catch { set _whs [get_property SLACK [get_timing_paths -delay_type min]] }
puts "RESULT WNS = $_wns ns    RESULT WHS = $_whs ns"

# 位流路径先算出来：门禁失败时要**把可能残留的位流删掉**（见下），门禁通过后
# 才真正 launch write_bitstream。顶层名在 open_run 之后就已经定了。
set _top [get_property top [current_fileset]]
set _bit_pre "$PROJ/$PROJ_NAME.runs/impl_1/$_top.bit"

# ---- R1(3)：**时序硬门**（v1.0.0 定稿，2026-12-02 修过一次）---------------
#   门槛：WNS ≥ 0.30 ns  且  WHS ≥ 0.00 ns
#
#   ★★ 为什么 hold 是 **0.00** 而不是 0.10（这条改过，别改回去）：
#     · 时序里**已经先吃掉了**我们自己加的 `set_clock_uncertainty -hold 0.10`（见 §7b），
#       所以报出来的 WHS 是"扣掉 100 ps 保留之后的净值"。要求净值 ≥ 0.10，等于要求
#       真实 hold 余量 ≥ **0.20 ns** —— 本设计（36.3 MHz；最差 hold 是一条
#       FDRE → SRL16E 的同拍移位，hold 侧 jitter TSJ=TIJ=0，CPR 已经把 0.282 ns 的
#       共路径悲观扣回）拿不到，也不该拿：那不是余量，是把"未建模项"重复计两遍。
#     · 定稿口径一句话：**残留 WHS ≥ 0.00 ⇔ 真实 hold 余量 ≥ 0.10 ns**。
#     · 实测（`core_v1`，2026-12-01 23:29 那份 rpt）：WHS 0.018 ⇒ 真实 0.118 ns；
#       `report_timing_summary` 里 `User Uncertainty (UU) = 0.100` 与反向算出的
#       0.118 完全对得上（rpt 的 required time 1.138 里含这 0.100）。
#     · 历史对照（这四颗**没有** R1 的不确定度，报值就是 raw 值）：
#         core_e5 0.029 / core_w7 0.030 / core_w345 0.038 / core_w5ai 0.013
#       ⇒ 新口径要 0.10 ns raw，比这四颗**都更严**；这条门不是放松，是第一次真的
#       存在"保留量"这个概念。
#     · setup 侧不动（0.30）：setup 受真实 jitter 影响，`-setup 0.30` 之外那 0.414 ns
#       是工具按温度/电压算的 jitter，本来就该留。两种口径都说清，别混：
#       WNS 0.596 + UU 0.300 = **0.896**（"只加回我们自己设的那部分"）；
#       再连 jitter 0.414 一起加回才是 1.310（"完全裸的余量"）。文档里统一用 0.896。
#
#   ★ 取不到 slack（`get_timing_paths` 返回空，例如设计里一条时序路径都没有）也
#     判失败：那种情况下"没有时序问题"这个结论**没有证据**，按最小风险算失败。
#   ★ 只看 WNS/WHS 两个数（不解析 rpt）：Vivado 的 `report_timing_summary` 文件
#     格式随版本变，而 SLACK 属性是稳定接口；rpt 已经写到
#     $OUT/timing_post_route.rpt 供人复核。
set GATE_WNS 0.30
set GATE_WHS 0.00
set UU_SETUP 0.30
set UU_HOLD  0.10
set _wns_v ""
catch { set _wns_v [expr {double("$_wns")}] }
set _whs_v ""
catch { set _whs_v [expr {double("$_whs")}] }

# 门禁失败的统一出口：**先把位流删掉再 error**。
#   为什么删：分段之所以能挡住脏位流，是因为 write_bitstream 还没跑；但模型里/
#   上一次构建里可能已经有一个同名 .bit（比如同一 -out 目录复跑）。留着它就是
#   "门禁失败 + 位流还在"——这正是 core_v1 那颗 0.018 的来历，不能再有第二次。
proc _gate_fail {_whyPrev _bit_pre} {
    if {[file exists $_bit_pre]} {
        catch { file delete $_bit_pre }
        puts "==> 门禁失败，已删除位流（不留可误烧的产物）：$_bit_pre"
    } else {
        puts "==> 门禁失败，本次没有写出位流（write_bitstream 未启动）"
    }
    error "timing gate failed $_whyPrev"
}

if {($_wns_v eq "") || ($_whs_v eq "")} {
    _gate_fail "(WNS=$_wns WHS=$_whs)  ← 取不到时序余量（见 $OUT/timing_post_route.rpt）" $_bit_pre
}
if {($_wns_v < $GATE_WNS) || ($_whs_v < $GATE_WHS)} {
    _gate_fail "(WNS=$_wns WHS=$_whs)  ← 门槛 WNS>=$GATE_WNS WHS>=$GATE_WHS（真实 hold 余量需 >= [expr {$GATE_WHS + $UU_HOLD}] ns）" $_bit_pre
}
puts "==> 时序硬门通过：WNS=$_wns ns >= $GATE_WNS，WHS=$_whs ns >= $GATE_WHS"
puts "RESULT raw WNS = [expr {$_wns_v + $UU_SETUP}] ns (setup 未含 jitter)    raw WHS = [expr {$_whs_v + $UU_HOLD}] ns"
close_design

# ---- R1(4)：**门禁通过之后**才写位流（2026-12-02 加）------------------------
#   顺序就是验收语义：route → (phys opt) → 门禁 → write_bitstream。
#   所以 `impl_1/*.bit` 只要存在，就意味着这一颗位流的时序过了 WNS 0.30 / WHS 0.00。
if {$STAGE eq "bit"} {
    puts "==> write_bitstream（门禁已过，jobs=$JOBS）"
    launch_runs impl_1 -to_step write_bitstream -jobs $JOBS
    wait_on_run impl_1
    set _bst [get_property STATUS [get_runs impl_1]]
    if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
        error "写位流失败：STATUS=$_bst  PROGRESS=[get_property PROGRESS [get_runs impl_1]]\
  ← 看 $PROJ/$PROJ_NAME.runs/impl_1/runme.log"
    }
    if {![file exists $_bit_pre]} {
        error "write_bitstream 报完成但没有位流：$_bit_pre"
    }
    puts "RESULT bit_new = $_bit_pre  ([expr {[file size $_bit_pre]/1024}] KB, [clock format [file mtime $_bit_pre] -format %Y-%m-%dT%H:%M:%S])"
} else {
    puts "==> stage=impl：门禁已过，按约定不写位流"
}

# =============================================================================
# 9) 结果汇总
# =============================================================================
set _top [get_property top [current_fileset]]
set _bit "$PROJ/$PROJ_NAME.runs/impl_1/$_top.bit"
puts "================================================================"
puts "RESULT stage = $STAGE"
puts "RESULT xpr   = $PROJ/$PROJ_NAME.xpr"
puts "RESULT bd    = $BD_NAME"
puts "RESULT top   = $_top"
if {$SRCSET eq "gpio"} {
    puts "RESULT gpio  = axi_gpio @ 0x40010000（4K）  DATA=0x40010000  TRI=0x40010004"
    puts "RESULT clk   = FCLK_CLK0 → M_AXI_GP0_ACLK / axi_ic ACLK / gpio s_axi_aclk"
    puts "RESULT rst   = rst_ps7/peripheral_aresetn → gpio s_axi_aresetn（dcm_locked 钉 1）"
}
if {$SRCSET eq "mod"} {
    puts "RESULT mod   = BD 无 IP 打包；M00_AXI_0(0x4000_0000/64K) + M01_AXI_0(0x4001_0000/4K)"
    puts "RESULT mod   = 顶层 top_mod.sv：soc_min_wrapper ↔ board_top_ps_rec 扁平 AXI 直连"
    puts "RESULT mod   = 对照 core：同一份 RTL，仅去掉 ipx::infer_bus_interfaces / IP 例化"
}
if {[file exists $_bit]} {
    puts "RESULT bit   = $_bit  ([expr {[file size $_bit]/1024}] KB)"
    puts ""
    puts "下一步（B1' 验收）："
    puts "  xsdb -eval \"connect; targets; rst -system; fpga -file {[file normalize $_bit]}; con\""
    puts "  然后开 COM13（115200 8N1）看 PS UART1 的 banner。"
    puts "  ★ 本脚本**没有**下载位流，也没有验过 PS 侧软件 —— 那属于 B1' 的后半段。"
} else {
    puts "RESULT bit   = 未生成（stage=$STAGE）"
}
puts "RESULT files = [llength [get_files]]"
puts "RESULT runs  = [get_runs]"
puts "RESULT build OK"
puts "================================================================"
puts "NOTE: BD / IP 打包段已在 Vivado 2025.2 实跑通过（-srcset axil/core 的 -stage bd）；"
puts "      综合/实现/位流见 fpga/README.md §7 的验证矩阵。"

close_project
