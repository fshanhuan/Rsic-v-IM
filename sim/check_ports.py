#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sim/check_ports.py — 例化端口覆盖检查（防"漏接一根输入，Vivado 不报错"）

为什么需要它（2026-11-29 两次真事）：
  1) 2026-11-19：board_top_ps_rec 的 `xadc_sampler` 例化把 `.en(adc_en)` 漏了，
     板上表现是"一个样本都没有"，查了几个小时；Vivado 只在 synth 里给一条
     `[Synth 8-7071] port 'en' is unconnected` 的 WARNING，位流照样出。
  2) core_d1（2026-11-29）：同一颗例化又漏了 `.blk(adc_blk)` ⇒ 块门控在板上
     从来没生效，而仿真（tb_awg 自己接对了）全绿。grep 不出、编译不报。

所以：**凡是被例化的模块，它的每一个 `input` 都必须被接到某个东西上**。
这个脚本不综合、不仿真，只做这件事：对给定文件里出现的每个例化，把被例化模块的
端口表（从定义它的文件里读）和例化括号里的 `.name(...)` 对一遍，列出：
  · [ERROR] input 端口没接（悬空 ⇒ 综合钉 0，功能静默失效）
  · [WARN]  output 端口没接（一般无害，但值得看一眼是不是漏了）

用法（仓库根目录）：
    python sim/check_ports.py board/*.sv rtl/*.sv
    python sim/check_ports.py --quiet board/board_top_ps_rec.sv board/*.sv   # 只报 ERROR
    python sim/check_ports.py --selftest                                     # 跑自检

退出码：有 ERROR 时 1，否则 0（可直接进 CI / pre-commit）。

局限（明确写出来，别指望它做 Vivado 的活）：
  · 只认 ANSI 风格端口表（`input logic [7:0] foo,`），本仓全部是这种；
  · 只认命名连接（`.foo(bar)`），不认按位置连接；
  · 例化必须写成 `mod u_x ( ... );`（本仓全部是这种）；
  · 不检查位宽（那是 iverilog/Vivado 的事）。
"""

import re
import sys

# -----------------------------------------------------------------------------
# 1) 端口表解析
# -----------------------------------------------------------------------------
_COMMENT_BLOCK = re.compile(r"/\*.*?\*/", re.S)
_COMMENT_LINE = re.compile(r"//[^\n]*")


def strip_comments(text: str) -> str:
    text = _COMMENT_BLOCK.sub(" ", text)
    text = _COMMENT_LINE.sub("", text)
    return text


def _split_top(text: str, sep: str = ","):
    """按顶层分隔符切分（忽略 [] () {} 里面的分隔符）。"""
    out, depth, cur = [], 0, []
    for ch in text:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == sep and depth == 0:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return out


_DIR = ("input", "output", "inout")


def parse_modules(text: str):
    """返回 {模块名: [(方向, 端口名), ...]}"""
    text = strip_comments(text)
    mods = {}
    for m in re.finditer(r"\bmodule\s+([A-Za-z_]\w*)", text):
        name = m.group(1)
        # ★ 跳过参数表 `#( ... )`：否则会把参数当成端口（Reg/CSR/sext 都有参数）
        k = m.end()
        while k < len(text) and text[k].isspace():
            k += 1
        if k < len(text) and text[k] == "#":
            k += 1
            while k < len(text) and text[k] != "(":
                k += 1
            if k >= len(text):
                continue
            depth = 0
            while k < len(text):
                if text[k] == "(":
                    depth += 1
                elif text[k] == ")":
                    depth -= 1
                    if depth == 0:
                        k += 1
                        break
                k += 1
        i = text.find("(", k)
        if i < 0:
            continue
        depth, j = 0, i
        while j < len(text):
            if text[j] == "(":
                depth += 1
            elif text[j] == ")":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        plist = text[i + 1:j]
        ports = []
        # 逐项：可能是 "input logic [7:0] a" / "output logic b" / 只有名字（非 ANSI）
        cur_dir = None
        for item in _split_top(plist):
            item = item.strip()
            if not item:
                continue
            toks = re.findall(r"[A-Za-z_]\w*", item)
            if not toks:
                continue
            for d in _DIR:
                if d in toks:
                    cur_dir = d
                    break
            # 端口名 = 去掉方向/类型关键字后的最后一个标识符
            kw = {"input", "output", "inout", "logic", "wire", "reg", "signed",
                  "unsigned", "bit", "vector", "var", "integer", "byte"}
            names = [t for t in toks if t not in kw]
            if names:
                ports.append((cur_dir or "?", names[-1]))
        if ports:
            mods[name] = ports
    return mods


# -----------------------------------------------------------------------------
# 2) 例化解析
# -----------------------------------------------------------------------------
def parse_instances(text: str, mod_names):
    """返回 [(模块名, 例化名, {连接名...}, 行号), ...]"""
    text_nc = strip_comments(text)
    res = []
    for mod in mod_names:
        # mod [#(...)] inst ( ... );
        pat = re.compile(
            r"(?<![\w.])" + re.escape(mod) +
            r"\s*(?:#\s*\((?:[^()]|\([^()]*\))*\))?\s*([A-Za-z_]\w*)\s*\(")
        for m in pat.finditer(text_nc):
            inst = m.group(1)
            if inst in ("module",):
                continue
            # 该名字后面必须跟 "(" —— 上面已经保证；再排除"函数调用/任务调用"
            depth, j = 0, m.end() - 1
            while j < len(text_nc):
                if text_nc[j] == "(":
                    depth += 1
                elif text_nc[j] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            body = text_nc[m.end():j]
            conns = set(re.findall(r"\.\s*([A-Za-z_]\w*)\s*\(", body))
            if not conns:
                continue          # 按位置连接 / 空括号，跳过
            line = text_nc.count("\n", 0, m.start()) + 1
            res.append((mod, inst, conns, line))
    return res


# -----------------------------------------------------------------------------
# 3) 主流程
# -----------------------------------------------------------------------------
def main(argv):
    files = [a for a in argv if not a.startswith("--")]
    quiet = "--quiet" in argv
    if "--selftest" in argv:
        return selftest()
    if not files:
        print(__doc__)
        return 2

    texts = {}
    for f in files:
        with open(f, "r", encoding="utf-8", errors="replace") as fh:
            texts[f] = fh.read()

    mods = {}
    for f, t in texts.items():
        for name, ports in parse_modules(t).items():
            mods.setdefault(name, ports)

    if not mods:
        print("没有解析到任何模块（文件列表对吗？）")
        return 2

    n_err = n_warn = 0
    for f, t in texts.items():
        for mod, inst, conns, line in parse_instances(t, mods.keys()):
            ports = mods[mod]
            missing_in = [p for d, p in ports if d == "input" and p not in conns]
            missing_out = [p for d, p in ports if d == "output" and p not in conns]
            tag = "%s:%d" % (f, line)
            for p in missing_in:
                print("[ERROR] %s  %s %s : input '%s' 没接（会静默钉 0！）"
                      % (tag, mod, inst, p))
                n_err += 1
            if not quiet:
                for p in missing_out:
                    print("[WARN ] %s  %s %s : output '%s' 悬空（通常无害，确认一下）"
                          % (tag, mod, inst, p))
                    n_warn += 1
            # 例化里出现、模块里没有的连接名（拼错的端口名）
            for c in sorted(conns):
                if c not in [p for _, p in ports]:
                    print("[ERROR] %s  %s %s : 连接 '.%s' 在模块端口表里不存在（拼错？）"
                          % (tag, mod, inst, c))
                    n_err += 1

    print("---- check_ports: %d file(s), %d module(s), %d ERROR, %d WARN ----"
          % (len(files), len(mods), n_err, n_warn))
    return 1 if n_err else 0


# -----------------------------------------------------------------------------
# 4) 自检：用一小段假源码确认"漏 input"真的会被抓出来
# -----------------------------------------------------------------------------
def selftest():
    dut = """
module sub (
    input  logic       a,
    input  logic [7:0] b,
    output logic       c
);
endmodule
"""
    top = """
module top;
    logic a, c;
    logic [7:0] b;
    sub u_ok  ( .a(a), .b(b), .c(c) );      // 全接：不该报错
    sub u_bad ( .a(a), .c(c) );             // 漏 b：必须报 ERROR
    sub u_typo( .a(a), .bb(b), .c(c) );     // 拼错：必须报 ERROR
endmodule
"""
    import tempfile, os
    d = tempfile.mkdtemp()
    p1, p2 = os.path.join(d, "dut.sv"), os.path.join(d, "top.sv")
    open(p1, "w").write(dut)
    open(p2, "w").write(top)
    rc = main([p1, p2, "--quiet"])
    ok = (rc == 1)
    print("== SELFTEST: %s（期望 rc=1 且抓到 u_bad/u_typo）" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
