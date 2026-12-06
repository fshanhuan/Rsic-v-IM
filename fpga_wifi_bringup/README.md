# EES-331 WiFi 透传 · 网页示波器（从零）

> ✅ **已跑通（2026-12-06）**：FPGA → UART(57600) → **AB17** → WIFI232-A → WiFi(TCP:8899)
> → `relay.py` → 网页 `http://localhost:8080`，实时滚动正弦波形。正确引脚 **AB17**、波特 **57600**。

HDMI 那条路在 ADV7511 上卡住后，改走**板上现成的 WiFi 透传**：FPGA 通过 UART 把
数据发给 USR-WIFI232-A 模块，模块经 WiFi（TCP Server）送到电脑，电脑上一个 Python
中继转成网页实时显示。

## 硬件（EES-331 手册 §25 "PL----WIFI"）

| 信号 | FPGA 脚 | 方向 | 说明 |
| --- | --- | --- | --- |
| `wf_tx` | **AB17** | FPGA→模块 | 接模块 RX（FPGA 发送） |
| `wf_rx` | **AA17** | 模块→FPGA | 接模块 TX（暂未用） |
| `wf_reset` | **U19** | FPGA→模块 | 低有效，本版置高 |
| RTS/CTS | AA16 / AB16 | — | 未用 |

模块是**有人物联网 USR-WIFI232-A**（UART↔WiFi 透传）。出厂默认：

- UART **57600 8N1**
- 网络 **TCP Server，端口 8899**
- AP 模式，SSID `WIFI232`（无密码），模块 IP `10.10.100.254`
- Web 配置页 `http://10.10.100.254`（admin / admin）

> 若模块被改过，按 USR 文档恢复出厂：进 Web 或 AT `AT+RELD`，或拉 Reload 脚 1 s。

## 数据链

```
FPGA(100MHz) → uart_tx(57600) → AB17 → WIFI232-A → WiFi AP "WIFI232" → PC
                                                            └─ relay.py(TCP+HTTP/SSE) → 浏览器
```

载荷（v2 波形）：每行 `S` + 4 位十六进制（16-bit 正弦样本，DDS 8-bit 相位累加 + 256 点正弦表，无符号中心 0x8000）+ CR LF，约 468 样本/秒（~5Hz 正弦）。

## 构建与烧板

```powershell
& 'D:\vivado\2025.2\Vivado\bin\vivado.bat' -mode batch -notrace `
    -source 'D:\fpga_wifi_bringup\build_wifi.tcl' `
    -log 'D:\fpga_wifi_bringup\build_wifi.log'

# 烧板（纯 PL）
xsdb
connect
targets -set -filter {name =~ "xc7z020*"}
fpga -file D:/fpga_wifi_bringup/wifi_proj/wifi_proj.runs/impl_1/wifi_top.bit
```

烧完后板上 LED0 按行频闪、LED7 心跳。就算没连 WiFi，FPGA 也一直在发。

## 电脑侧

1. 电脑 WiFi 连上 `WIFI232`（无密码）。
2. 跑中继：

```powershell
python D:\fpga_wifi_bringup\pc\relay.py
```

3. 浏览器打开 `http://localhost:8080`，应看到蓝色正弦波在网格上滚动。

## 验证判据

| 现象 | 结论 |
| --- | --- |
| 网页滚动正弦、样本值在 0x0300~0xFD00 间连续变化 | 整条链路通了 ✅ |
| 控制台乱码 | baud 不匹配（试 9600 / 115200） |
| 连不上 10.10.100.254:8899 | 电脑没连 `WIFI232`，或模块被改过 |
| 网页无数据但 TCP 有 | 换浏览器 / 检查 SSE |

## 下一步

- 把 DDS 正弦换成真采样数据（XADC / DAC0832 回灌），网页改多通道/游标；
- 二进制帧 + 更高 baud（115200）提吞吐。
