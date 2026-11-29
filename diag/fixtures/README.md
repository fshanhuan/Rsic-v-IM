# diag/fixtures —— 真板抓包（回归用）

这些文件是 **EES-331 真板上抓下来的原始字节**，不是合成的。它们的作用是
把"上板证据"变成可以离线重放的对象：改判据/改解析之后，不必再上板就能验证
`accept.py` 的结论有没有变。

## real_20261129_150312.{bin,txt}

- 抓取时间：2026-11-29 15:03:12（`D:\work\probe\fl2.py --cap 8`）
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

期望 `8 PASS / 109 SKIP / 0 FAIL`（退出码 0）：

| 判据 | 结论 | 证据 |
|---|---|---|
| #0 PLCHK 前置 | PASS | `# PLCHK id=0x53434f50 ver=0x00010001 ok=1 cnt=58650` |
| #3 STAT 实测采样率 | PASS | `fshw=116424` == `fclk=36324338`/312 |
| #7 吞吐 ≥6.5 KB/s | PASS | 11.16 KB/s（`.bin` 二进制段 ÷ 主机墙钟） |
| #8 `PROD 1` 出帧 + CRC | PASS | 16/16 帧 CRC ok、ns=1024 |
| #10 `PRE 4` 返回 4 帧 | PASS | seq 两两不同 |

18 项 SKIP 的原因见 `accept.py` 的 `INLINE` 表（v1 没有 FFT/BODE/MEAS/AWG/软核/报警）。

## 换一份抓包要注意

1. `.bin` 与 `.txt` 必须**同名**（`accept.py` 用 `.txt` 找 `.bin`，或直接用 `.bin`）。
2. 没有 `# SCAP` 首行的抓包仍然可以判 #0/#3/#8/#10，但 #7 会 SKIP（没有主机时基）。
3. 串口抓包**会丢开头**：读取线程在 `con` 之前就开启（`fl2.py` 的做法），
   否则 banner 与最先几条命令会丢。
