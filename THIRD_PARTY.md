# THIRD_PARTY —— 第三方组件与参考来源清单

> 本仓库 vendor 了 4 处第三方代码（见 §0）。Windows 上位机的打包依赖见 §2。
> 4 处 vendored 代码逐文件保留了上游版权头/许可声明；它们的许可都在 Apache-2.0 兼容范围内
> （MIT 两处、Xilinx MIT 一处、EEMBC CoreMark 一处 —— 后者带**商标与"不得改结果"条款**，
> 见 §0 第 1 行）。若再引入真实代码，必须同时更新本表、在文件头加 SPDX 标识、并按下文
> 「GPL 影响」一节评估许可兼容性。

- 更新日期：2026-12-01（v1.0.0：补 vendored 表，推翻旧的"未 vendor 任何代码"）
- 仓库基线：11-22 快照重建（v0.1.0-rebuild）
- 许可分层：`rtl/ board/ fpga/ sw/` = Apache-2.0，`tools/ diag/ scripts/` = MIT，`docs/` = CC BY 4.0

---

## 0. **vendored 代码**（真的把源码放进了本仓库）

| 目录 | 上游项目 | 许可 | 声明/义务 |
|---|---|---|---|
| `sw/coremark/` | [EEMBC CoreMark](https://github.com/eembc/coremark) | **EEMBC CoreMark License**（类 BSD，含**商标条款**） | 保留上游版权头；**不得改 CoreMark 源码/编译参数后仍报 "CoreMark 分数"**；使用 "CoreMark" 名称/分数需遵守 EEMBC 的商标与报告规则（本仓库只把它当 CPU 基准**内部**跑，不对外发布分数）。详见目录内 `README.md`/文件头 |
| `sw/freertos/` | [FreeRTOS-Kernel](https://github.com/FreeRTOS/FreeRTOS-Kernel) | **MIT**（`sw/freertos/VERSION.txt` 记版本） | 保留 MIT 版权与许可声明；`kernel/`、`include/`、`port/`、`memmang/` 为上游原样拷贝 |
| `sw/ps/sdps/` | [Xilinx embeddedsw](https://github.com/Xilinx/embeddedsw)（`XilinxProcessorIPLib/drivers/sdps`） | **MIT**（Xilinx 版，文件头为 Xilinx MIT 声明） | 保留 Xilinx 版权头；仅为 SD 卡驱动留档（v1 不走 SD 启动，见 `docs/决策_启动路径.md`） |
| `sim/wavedrom/vendor/` | [WaveDrom](https://github.com/wavedrom/wavedrom)（`gui/`、`plugin/`） | **MIT** | 保留 MIT 版权声明；只用于离线画时序图，不参与 RTL/固件构建 |

> 维护规则：这 4 个目录**不许**被 `tools/sync_trees.py` 之类的脚本改写或删除；
> 升级上游版本时同步改本表（版本号写进 `VERSION.txt` 或文件头）。
> 除此之外的 `sw/`、`rtl/`、`board/` 源码都是本项目原创（Apache-2.0）。

---

## 1. 参考来源（**未拷贝代码**）

| 组件名 | 来源 URL | 许可 | 是否 vendored 代码 |
|---|---|---|---|
| Xilinx embeddedsw（standalone BSP / 驱动，**除 `sdps` 外的部分**） | https://github.com/Xilinx/embeddedsw | MIT（仓库内另有少量 Apache-2.0/BSD 文件，逐文件见其 `LICENSE.md`） | **否**（`sdps` 那一份**是**，见 §0）。仅查阅 UART/GPIO/OCM 的寄存器操作顺序与初始化次序，未拷贝其他源文件或头文件。 |
| letter-shell（嵌入式命令行） | https://github.com/mocisrc/letter-shell | MIT | **否**。仅参考「命令表 = {名字, 参数个数, 帮助, 回调} + 单行解析」的组织方式；本仓库的命令表为自己写的 `struct` 表，未复制其代码或命令字符串。 |
| Serial Studio（串口上位机） | https://github.com/Serial-Studio/Serial-Studio | GPL-3.0（上游另提供商业授权，双许可） | **否**。仅参考 CSV/帧的字段顺序与「串口 → 绘图」的交互流程。本项目只输出文本/CSV/二进制帧，不链接、不包含其任何代码。 |
| Scopy（Analog Devices 仪器上位机） | https://github.com/analogdevicesinc/scopy | GPL-3.0 | **否**。仅参考示波器面板的布局与控件取舍（时基、触发、通道、测量项分区），未使用其代码、图标或 Qt 资源。 |
| OpenHantek / OpenHantek6022 | https://github.com/OpenHantek/OpenHantek6022 | GPL-3.0 | **否**。仅参考低端 USB 示波器的时基/触发呈现方式与「采样率分频」的用户心智模型。 |
| Red Pitaya | https://github.com/RedPitaya/RedPitaya | 逐文件不同（BSD-3-Clause / GPL 等混合；GitHub 识别为 NOASSERTION，以各文件头为准） | **否**。仅参考整体架构：板卡负责采集/触发/预处理，PC 负责显示与导出。本项目的模块划分是独立设计，未借用其 RTL 或 API。 |

> 表中的许可版本按参考时点的上游仓库记录；引用时请以各仓库根目录的
> `LICENSE` 文件为准。

---

## 2. 构建期 / 运行期依赖（**通过包管理器安装，不 vendored**）

| 组件名 | 来源 URL | 许可 | 是否 vendored 代码 |
|---|---|---|---|
| Python 3.9+ | https://www.python.org/ | PSF-2.0 | 否（本机/CI 安装） |
| pyserial | https://github.com/pyserial/pyserial | BSD-3-Clause | 否（`pip install pyserial`） |
| Icarus Verilog（仅仿真自检） | https://github.com/steveicarus/iverilog | GPL-2.0 | 否（独立可执行程序，只做语法/仿真检查） |
| 7-Zip（备份脚本调用） | https://www.7-zip.org/ | LGPL-2.1（含 unRAR 限制条款） | 否（外部 exe，脚本只调用命令行） |
| AMD/Xilinx Vivado（生成位流） | https://www.xilinx.com/ | 商业 EULA（非开源） | 否（工具链，不随仓库分发） |

Windows 上位机安装包包含 Python、pySerial、PySide6-Essentials 与 shiboken6（Qt 6.8.3）、
pyqtgraph、NumPy、colorama 和 PyInstaller 启动器。运行库随应用程序安装，各自的
许可文本和 Qt 对应源码地址见随包分发的 `licenses/` 及
[`tools/windows/ThirdParty.txt`](tools/windows/ThirdParty.txt)。Inno Setup 和简体中文消息文件用于构建安装向导。

---

## 3. 生成物：位流（.bit）

`*.bit` 及其中内嵌的 PS7 配置、Xilinx IP 由 Vivado 生成，**受 AMD/Xilinx EULA
约束，不属于 Apache-2.0 的授权范围**。详见 `NOTICE` 第 2 节。默认不入库
（见 `.gitignore`）；如需随 Release 分发，请在发行说明中单独声明其许可。

---

## 4. GPL 影响分析（为什么「仅参考」是安全的）

1. **未复制、未链接、未合并**（§0 那 4 处 vendored 代码除外，它们全是 MIT/EEMBC，
   与 GPL 无关）。GPL-3.0 的义务在「分发受版权保护的代码或其衍生作品」时触发。
   本仓库与上表中的 GPL 项目之间不存在代码级派生关系，因此不需要整体 GPL 化。
2. **协议格式/交互设计不是代码**。CSV 字段顺序、命令语义、面板分区属于
   功能与接口层面，各项目之间长期互相参考，不构成侵权。
3. **进程/链路边界清晰**。即使 PC 端将来同时运行 Serial Studio 与本项目的
   工具，两者只通过串口字节流通信（arm's length），不共享地址空间、不链接
   库，属于独立程序的聚合。
4. **如果真要拷贝 GPL 代码**（例如直接搬 OpenHantek 的时基算法）：
   - 受影响的最小单元必须整体改为 GPL-3.0，并在文件头写
     `SPDX-License-Identifier: GPL-3.0-or-later`；
   - 不能与 Apache-2.0 的 `sw/`、`rtl/` 混在同一可执行体里而不改变其许可；
   - 建议优先「独立进程 + 串口/文件接口」的隔离方式，而不是改许可。
5. **专利/商标**：参考设计与本项目自研实现均未使用第三方商标作为产品名；
   AMD/Xilinx 名称仅用于说明目标器件与工具链。

---

## 5. 维护规则

- 新增任何外部代码（哪怕 20 行）→ 必须：加 SPDX 头 + 在本表新增一行 +
  `NOTICE` 第 3 节同步（如适用）。
- 新增仅作参考的项目 → 只在本表第 1 节加一行，注明「仅参考」。
- 每个 Release 前由维护者核对本表与实际文件树一致（PR 检查项之一，见
  `CONTRIBUTING.md`）。
