# 无屏 RISC-V 示波器：补齐与验证报告

本分支补齐 `project_src/board_top_rec.sv`、`build_project_rec.tcl` 和 `v9_board_rec.xdc`，增加 `board/recorder_core.sv`、RISC-V 自检固件、测试及复现脚本。目标为 EES-331 / xc7z020clg484-1，Vivado 2022.2，CPU 50MHz、像素域40MHz。

数字自检链路：已知方波 → DRP握手 → XADC采样FIFO → 真实RISC-V/MMIO → 800列帧缓冲 → 换帧 → 800×600渲染及片内像素/时序检查 → LED判据。修复读存储输出寄存器的仿真行为，避免Icarus初始化事件导致未知值；保留原有CPU乘法延迟。

## 验证证据

| 检查 | 结果 | 记录 |
|---|---|---|
| 触发、测量、采样FIFO、显示、视频时序5项模块测试 | PASS | `baseline/tb_*.log` |
| 原恢复版真实CPU端到端仿真 | 两帧1600点PASS | `baseline/tb_scope_system.log` |
| 错误样本与无ADC响应故障注入 | 正确检测错误码2/1 | `baseline/fault_*.log` |
| 优化后同步/异步复位行为 | PASS | `optimized/reset_modes.log` |
| 优化后真实CPU端到端仿真 | 两帧1600点PASS | `optimized/tb_scope_system.log` |
| 优化后布线DRC | 0错误，15警告 | `optimized/drc.rpt` |
| 建立/保持时序 | WNS +0.241ns / WHS +0.034ns；失败端点0 | `optimized/timing_summary.rpt` |
| 启动包离线检查 | 头校验、3分区边界/目标通过 | `optimized/boot_verify.txt` |

原37条DRC中，20条BRAM异步控制、1条报告上限、1条无负载调试网警告消除；保留7条DPIP-1、4条DPOP-1及4条DPOP-2性能建议。未关闭规则。资源与范围限制见[优化说明](../../docs/示波器_DRC警告优化.md)。baseline代表优化前证据，故障注入未在优化版重复，不能混称为全部重新执行。

发布前从新克隆仓库再次执行复位及上述5项模块测试，6项均通过，日志位于`publish_checks/`。`optimized/source_manifest.json`记录原已验证构建输入的字节哈希；Git会统一换行，发布时另清理了`recorder_core.sv`行尾空格，构建Tcl首行注释及脚本路径配置，硬件逻辑和固件内容保持一致。未重复耗时的整机仿真及Vivado构建，采用上次留存的对应输入与报告。

## 复现仿真

安装Python 3和Icarus Verilog。在仓库根目录运行：

```powershell
python scope_run_checks.py
python scope_run_fault_checks.py
```

可单独运行 `python scope_run_checks.py tb_reset_modes`。工具从PATH查找，或通过`IVERILOG`/`VVP`环境变量指定；Windows默认回退到`C:\iverilog\bin`。整机测试实际运行较慢，约需十余分钟。新日志位于`checks/`，不会覆盖本报告留存证据。

仓库包含已验证的两份hex初始化文件，无需先编译软件即可仿真。修改固件后，在安装RISC-V GCC/binutils的Linux或WSL中运行 `bash build_firmware.sh`，再执行仿真。

## 复现硬件构建

Vivado在中文路径曾出现异常，Windows下先复制到新的英文目录：

```powershell
.\prepare_scope_stage.ps1 -BuildRoot D:\scope_rebuild
Set-Location D:\scope_rebuild
& 'D:\Xilinx\Vivado\2022.2\bin\vivado.bat' -mode batch -source build_project_rec.tcl
```

调整Vivado安装路径。输出位流、XSA、DRC、时序及资源报告位于`artifacts/`。脚本对负建立/保持余量拒绝验收。PS用于SD启动，RISC-V程序封装在PL初始化存储器中。

TF启动包需使用与XSA对应的ARM FSBL和ARM交接程序，由`tools/pack_boot.ps1`打包，再用`tools/verify_boot_image.py`离线检查。ARM引导文件、BOOT.BIN、位流和XSA本次不加入源码提交；本地已生成包SHA256为`4590F483C5AF2797B08BCC7AEE4AFEB3322BE593AB49D5739E9868F383F291B2`。该哈希属于已留存构建，重新构建可能因时间字段变化而不同。

## 实板范围与限制

本版尚未在用户板上验证。断电后替换TF根目录BOOT.BIN，沿用已验证的SD启动拨码，SW0选择内部数字自检，再冷上电；已可启动的FAT32卡无需重新格式化。预期LED1～5常亮、LED7灭、LED0/6闪烁。

当前顶层没有驱动HDMI、LCD或DAC。数字自检通过不能证明外部XADC模拟精度、带宽、屏幕接口或稳定触发显示；当前未实现预触发/后触发定位。原`recorder.c`应用的自动量程和文本层不在本次端到端验证范围。详细操作和历史构建位置见[无屏验证说明](../../docs/示波器_补齐与无屏验证.md)，其中盘符为作者本机记录。
