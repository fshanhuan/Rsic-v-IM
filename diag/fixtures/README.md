# diag/fixtures —— 真板抓包（回归用）

这些文件是 **EES-331 真板上抓下来的原始字节**，不是合成的。它们的作用是
把"上板证据"变成可以离线重放的对象：改判据/改解析之后，不必再上板就能验证
`accept.py` 的结论有没有变。

## real_20261129_150312.{bin,txt}

- 抓取时间/命令：2026-11-29 15:03:12，`python tools/capture.py --cap 8 --cmds "VER,PLCHK,PLCLK,PLCLK TICK 3000,STAT,CAP,FMT 1,ENV 0,NS 1024,PRE 4,STOP,PROD 1"`
- 位流：`artifacts/core_c4/.../soc_min_wrapper.bit`（含 `idx42 PL_CYCCNT`）
- 固件：`sw/build/v1/scope_v1.elf`（fw 0.1.1 / bit b0 / xdc v1）
- 下发的命令（boot-script 窗口 `0x1F000` 预置，PS UART RX 是坏的，见 SPEC H2）：
  `VER, PLCHK, PLCLK, PLCLK TICK 3000, STAT, CAP, FMT 1, ENV 0, NS 1024, PRE 4, STOP, PROD 1`
- `.bin` = 串口上**原始收到的字节**（COM13，115200 8N1），文本与 FMT 1 二进制帧混在一起
- `.txt` = 同一串字节按 utf-8 解码（二进制段是乱码，只为 grep 方便）；
  首行 `# SCAP bytes=… secs=… tbin=… com=… cmds=…` 是**抓取元数据**，
  `secs`/`tbin` 是主机墙钟，`accept.py --transport raw` 用它算真实链路吞吐（#7）

复现门禁结论（不需要板子）：

```
<python> diag\accept.py --transport raw --replay-file diag\fixtures\real_20261129_150312.txt
```

期望 `8 PASS / 111 SKIP / 0 FAIL`（退出码 0）：

| 判据 | 结论 | 证据 |
|---|---|---|
| #0 PLCHK 前置 | PASS | `# PLCHK id=0x53434f50 ver=0x00010001 ok=1 cnt=58650` |
| #3 STAT 实测采样率 | PASS | `fshw=116424` == `fclk=36324338`/312 |
| #7 吞吐 ≥6.5 KB/s | PASS | 11.16 KB/s（`.bin` 二进制段 ÷ 主机墙钟） |
| #8 `PROD 1` 出帧 + CRC | PASS | 16/16 帧 CRC ok、ns=1024 |
| #10 `PRE 4` 返回 4 帧 | PASS | seq 两两不同 |

18 项 SKIP 的原因见 `accept.py` 的 `INLINE` 表（v1 没有 FFT/BODE/MEAS/AWG/软核/报警）。

## real_20261129_153907.{bin,txt}

- 抓取时间：2026-11-29 15:39:07（`python tools/capture.py --cap 10 --cmds "..."`）
- 位流/固件：同上面的 core_c4 + `sw/build/v1/scope_v1.elf`（含 `PLCHK` 的
  `pair=/trig=/tcnt=` 扩展与 `PLCLK TICK` 结账修复）
- 下发命令：`PLCHK, CAP, LVL 2560, TRG 1 R, PLCLK TICK 1000, PLCHK, TRG 0,
  PLCLK TICK 1000, PLCHK, RATE 2, PLCLK TICK 1000, STAT, RATE 1,
  PLCLK TICK 1000, STAT, FMT 1, ENV 0, NS 1024, PRE 4, PROD 1`
- 它比夹具 A 多出来的东西：**触发开/关各一次停留**（`tcnt` 0→980→991）、
  **rate 2 与 rate 1 各一条 `STAT`**、以及尾部的 4+24 帧二进制。

复现（`10 PASS / 109 SKIP / 0 FAIL`，比夹具 A 多 #102/#103 两条 v1 原生判据）：

```
<python> diag\accept.py --transport raw --replay-file diag\fixtures\real_20261129_153907.txt
```

| 判据 | 结论 | 证据 |
|---|---|---|
| #102 触发链路 | PASS | `tcnt` 0→980（1 s，R 沿）→991（关触发后残 +11 ms 量级，≤ 容差） |
| #103 RATE 抽点 | PASS | `fshw` 116424→116424（rate 1→2），`fs` 116425→58212，无 fsbad |

> 夹具 A 里**没有**触发/RATE 段，所以那两条在 A 上是 SKIP —— CI 会对两份夹具
> 分别断言（A: `8 PASS` + ids `0,3,7,8,10`；B: `10 PASS` + ids 追加 `102,103`），
> 这样"新判据悄悄变成 FAIL"会红。

## real_20261129_181716.{bin,txt}

- 抓取时间：2026-11-29 18:17:16（`python tools/capture.py --cap 12`）
- 位流：`core_c4`（尚未含 DAC/AWG——那是另一版）；固件：**v2.0**
- 下发命令：`PLCHK, STAT, MEAS, FFT, LVL 2559 4, CAP, STAT, PRE 4, STAT, LVL 2048, STAT`
- 它专为 **v2.0 的六个新判据** 造的：先空跑一次 STAT（duty=0/pst=0），
  再 `MEAS`/`FFT`，然后把电平调进噪声带（`LVL 2559 4`）并出一帧让 `alm` 触发，
  `PRE 4` 连续出帧把 `duty` 顶到 99%，最后 `LVL 2048` 重装把 `alm` 清回 0。

复现（`9 PASS / 110 SKIP / 0 FAIL`）：

```
<python> diag\accept.py --transport raw --replay-file diag\fixtures\real_20261129_181716.txt
```

| 判据 | 结论 | 证据 |
|---|---|---|
| #5 `STAT` 有 duty=/gap= | PASS | 四行 STAT 的 `duty=0/0/99/99`、`gap=0/0/1/1` |
| #9 连续出帧占空比 ≥50% | PASS | `PRE 4` 期间 `duty=99` |
| #16 越界触发报警 | PASS | `lvl=2559` 后 `alm=1 almn=3654` |
| #17 报警可关闭 | PASS | `LVL 2048` 重装后 `alm=0 almn=0` |
| #18 安全态计数（粘滞） | PASS | `pst` 0→2→6→6（单调不减，重装也清不掉） |
| #101 `cnt64l == cnt` | PASS | 四行 STAT 全部逐位相等 |

> 这份夹具**不能**用来判 #7/#8/#10（没有二进制帧：全程 FMT 0 CSV 且没有 `PROD 1`），
> 那三条由夹具 A/B 覆盖。三份夹具各自覆盖不同能力，这是故意的。

## 换一份抓包要注意

1. `.bin` 与 `.txt` 必须**同名**（`accept.py` 用 `.txt` 找 `.bin`，或直接用 `.bin`）。
2. 没有 `# SCAP` 首行的抓包仍然可以判 #0/#3/#8/#10，但 #7 会 SKIP（没有主机时基）。
3. 串口抓包**会丢开头**：读取线程在 `con` 之前就开启（`tools/capture.py` 的做法），
   否则 banner 与最先几条命令会丢。

## real_20261129_222209.{bin,txt}

- 位流：artifacts/core_e3/soc_min_wrapper.bit（XADC Wizard + AWG + DAC，**AD11 第一次采到真波形**）
- 命令：VER,PLCHK,CH 0,PLCLK, + DAC 0/255/128 三点定标 + AWG 29106/1000/2000 tri 各跟
  MEAS,PRE 4 + BODE 12 + PROD 2/STAT/PROD 0/STAT
- 结论：**16 PASS / 103 SKIP / 0 FAIL**。新增 #2 #11 #12 #13 #14。
- 注意：#15 在这份抓包里是 **SKIP**（BODE 峰峰值全程 3174…3191，平坦）——
  我们的环路没有模拟低通，档案那 14 倍滚降的前提不存在。

## real_20261129_221837.{bin,txt}

- 同样的位流，命令以 LVL 1600,TRG 1 R,PROD 2 结束（PROD 2 是**触发门控**，没有 TRG 1 R 就不出帧）
- 结论：**3 PASS / 116 SKIP / 0 FAIL**，#21「PROD 2 帧里有真实数据」点亮。
- 这份抓包 173 KB / 约 84 帧，全是块门控下的一帧一块。

## real_20261129_222851.{bin,txt}

第一份把**整条报警生命周期**录进同一串字节的抓包：`alm=1` 报警 → `LVL` 重装清掉 →
之后再报一次。它的价值就是让 #17 第一次有真板证据。

- 位流：`artifacts/core_e3/soc_min_wrapper.bit`（XADC Wizard + AWG + DAC0832）
- 固件：`sw/build/v1/scope_v1.elf`；354828 B，抓包墙钟 46.3 s（`secs=46.284`，其中
  二进制段 `tbin=15.44` s），#7 的 11.06 KB/s 是二进制段字节 ÷ `tbin`
- 下发命令（首行 `# SCAP` 里就是这一串，`|` 分隔）：
  `VER, PLCHK, CH 0, PLCLK, FMT 1, ENV 0, NS 1024, RATE 1, AWG 1000 128 128 tri,
  PLCLK TICK 300, MEAS, STAT, AWG 0, DAC 128, PLCLK TICK 50, MEAS, PLCLK TICK 50,
  LVL 1770, MEAS, STAT, DAC 0, PLCLK TICK 50, MEAS, AWG 1000 128 128 tri, LVL 1600,
  PLCLK TICK 100, MEAS, RATE 2, PLCLK TICK 1000, STAT, RATE 1, PLCLK TICK 1000, STAT,
  PLCHK, TRG 1 R, PLCLK TICK 1000, PLCHK, TRG 0, PLCLK TICK 1000, PLCHK, PRE 8,
  STAT, STAT, PROD 2, PLCLK TICK 200, STAT, PROD 0, PLCLK TICK 200, STAT, PROD 1`
- 命令要点：
  - `RATE 2` 与 `RATE 1` 各跟一条 `STAT`（#103 的对照：`fshw` 116424 不动，`fs` 116425 → 58212）
  - `TRG 1 R` 停一秒再 `TRG 0`（#102：`tcnt` 0 → 1002 → 1013，关触发后残 +11，≤ 容差）
  - `PRE 8` 连续出帧把 `duty` 顶到 79%（#9），收尾的 `PROD 1` 出 16 帧、CRC 全对（#8）
  - `PROD 2` 段之后两条 `STAT` 看得到 `blk=` 影子 1 → 0（#2）
  - `pst` 1 → 3 → 5 → 5 → 13（单调不减，重装也清不掉，#18）
- 分数：**15 PASS / 104 SKIP / 0 FAIL**。本夹具新点亮 #17；同一次抓包里
  #8 #9 #16 #18 #102 #103 也都 PASS（#2 #3 #5 #7 #101 早先已被前几份夹具点亮）。
- **报警是窗口检测**（这份抓包的真正价值）：固件的越界条件是
  `code > lvl + margin` 或 `code < lvl - margin`（`sw/ps/scope_v1.c` 的
  `alm_frame_scan`，margin 缺省 64 码）。同一条波形在 `lvl=2048` 时整段低于下界
  （`alm=1 almn=1024`），`LVL 1770` 把窗口挪到波形上就清掉了（`alm=0 almn=0`），
  `lvl=1600` 时整段高于上界又报（`alm=1 almn=1013`）。所以「把阈值抬高来关报警」
  是错的 —— 那只是把越界方向从上翻到下，样本仍旧全部落在窗外。唯一的清法是
  `LVL` 重装（固件顺手写一次 ALM_CTL.clr）。#17 的判据形状因此是
  `alm=1 -> 一次 LVL 重装 -> 之后某行 alm=0`，而不是「清掉之后再也不能报警」。

## real_20261129_235014.{bin,txt}

- 位流：`artifacts/core_e4/soc_min_wrapper.bit`（软核桥）
- 命令：`VER,PLCHK,PLCLK,STAT,FEATX,RVLOAD,STAT,FEATX,NS 1024,AWG 29106 128 128 tri,MEAS,PRE 4,STAT`
- 结论：**12 PASS / 107 SKIP / 0 FAIL**，点亮 #1 #19 #20 #22。
- 关键行：`STAT ... rv=0x53434f50 plseq=95 featver=0x46540000`，然后
  `RVLOAD words=145 cnt=145 featver=0x46540001 magic=0x53434f50 hann=1`，
  再 `STAT ... plseq=366 featver=0x46540001` —— 新程序真的在跑。

## real_20261130_003117.{bin,txt}

- 位流：同 `core_e4`；固件是**含陈旧帧修复**的那一版（commit `0e86f57`）。
- 命令：三档 `AWG 29106 / 1000 / 2000`，每档 `PLCLK TICK 300` + `PRE 4`，**全程没有 `MEAS` 冲管**。
- 结论：**11 PASS / 108 SKIP / 0 FAIL**，点亮 #10 #11 #12 #13 #101。
- 它的意义：同样的脚本在修复前会有**一帧是上一种状态的平线**（10 PASS + 1 FAIL）；
  现在 12 帧全是新状态 => 这是 `fifo_flush_stale()` 的**上板回归证据**，门禁第 22 项钉着它。
