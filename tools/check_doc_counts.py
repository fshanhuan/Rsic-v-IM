#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_doc_counts.py —— 文档里的"计数"必须与真实计数一致，且彼此一致。

为什么需要（v1.4.2 / M.8）：这个仓库的计数漂过四次（门禁 35→37→41→42→43→46），
每次都是"工具涨了、文档没跟"，而且分散在四处（`README.md`、`docs/README.md`、
`docs/门禁清单.md`、最新那份 `docs/交接_vX.Y.Z_*.md`）。人肉核对过一次（42 vs 43、
1,312 vs 1,296 两处笔误），所以把它变成脚本。

## v1.13.0（M.5）扩了两个量：TB 套数与命令条数（产品 / 全量两种口径）。
  这两个量的**真值不写死**，运行时从源码/脚本算：
    * TB 套数  = `scripts/offline_gate.ps1` 里 `Invoke-Sim`/`Start-SimAsync` 的
                 `-Name` 个数（当前 17：16 个串行 + `tb_rv_deep_prog` 后台并行）；
    * 全量命令 = `sw/ps/scope_v1.c` 的 `CMDS[]` 表行数（当前 21）；
    * 产品命令 = 同一张表在 `scripts/build_fw.ps1 -ProdMin` 推导出的宏集合下
                 预处理后的行数（当前 18）——宏隐含规则（RVLOAD⇒FEATX、
                 AWG⇒BODE）现读 `sw/ps/scope_v1.h`。
  对账失败（文档之间不一致，或文档里没有真值）才是 FAIL；量算不出来只警告。
  `offline_gate.ps1` 的调用参数**没变**（只传 `--gate`），新量默认自动算。

判据三条：
  1. **与真值对账**：`--gate N` 时，文档里"门禁 N 项"必须是 N；同理 `--host` / `--board`。
     `--tb` / `--cmds-product` / `--cmds-full` 可显式覆盖，缺省（0）= 自动从源码算。
  2. **跨文档一致**：同一个量在不同文档里必须是同一个数（历史文档不在扫描范围内，
     所以不会把"v1.4.1 时是 43"当成矛盾）。
  3. **"没找到"只警告不失败**：措辞可能改，脚本不该因为少一句话就拦门禁；
     但**找到了又不一致**是硬失败（那才是漂移）。

扫描范围（**故意只含"当前态"文档**）：`README.md`、`docs/README.md`、
`docs/门禁清单.md`、`docs/位流与构建清单.md`、`docs/交接_vX.Y.Z_*.md` 里**版本号最大**的那一份。
`CHANGELOG.md`、`docs/上板记录_v1.md` 与旧交接是历史，不扫。

用法：
    python tools/check_doc_counts.py --gate 46          # 门禁里就这么调
    python tools/check_doc_counts.py --gate 46 --host 484 --board 25
    python tools/check_doc_counts.py                    # 只查 TB / 命令条数（真值自动算）
    python tools/check_doc_counts.py --selftest
退出码：0 = 对得上（或没找到可判的句子）；1 = 至少有**一个**找到了却对不上的计数。
"""

import argparse
import glob
import io
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

# 量 → (说明, 正则列表)。正则必须**只**匹配"当前态"的说法。
PATTERNS = {
    "gate": [
        r"门禁\s*\*\*?(\d+)\s*项",          # 门禁 **46 项**
        r"门禁\s*(\d+)\s*项",
        r"offline_gate[^\n]{0,20}?\*\*(\d+)\s*项",
        r"\*\*(\d+)\s*项\s*PASS\*\*",        # **46 项 PASS**
    ],
    "host": [
        r"host\s*自测\s*\*\*(\d+)\s*ok",     # host 自测 **484 ok
        r"宿主自测\s*\*\*(\d+)\s*ok",
        r"\*\*(\d+)\s*ok\s*/\s*0\s*fail\*\*",
    ],
    "board": [
        r"上板(?:回归)?\s*(?:默认\s*)?\*\*(\d+)\s*条",   # 上板回归 默认 25 条
        r"PASS\s*\((\d+)\s*checks\)",
        r"\*\*(\d+)\s*条判据\*\*",
    ],
    # ★ v1.13.0（M.5）：TB 套数。真值 = offline_gate.ps1 里 Invoke-Sim/Start-SimAsync
    #   的 -Name 个数（当前 16 + 1 个后台并行 = 17），不是写死的数字。
    "tb": [
        r"门禁里的\s*(\d+)\s*套",           # 门禁里的 17 套
        r"门禁里\s*(\d+)\s*套",             # 门禁里 17 套（docs/README 的写法）
        r"(\d+)\s*套\s*TB\s*\+",            # 17 套 TB + 30 项 python/其它
    ],
    # ★ v1.13.0（M.5）：命令条数两种口径。真值从 sw/ps/scope_v1.c 的 CMDS[] 行数
    #   + 预处理器条件算（全量 21 / 产品 18），产品宏集合从 scripts/build_fw.ps1
    #   的 -ProdMin 块推导。正则只认"带口径定语"的句子（见下方注释），
    #   避免把"上板回归 21 条""产品门槛 13 条"这类同数字的其它量误算进来。
    "cmds_product": [
        r"产品命令(?:表)?\s*\*\*?(\d+)\s*条",          # 产品命令 18 条 / 产品命令表 18 条
        r"产品固件\s*[^\n。；]{0,4}?(\d+)\s*条",       # 产品固件只有 18 条 / 产品固件（18 条）
        r"产品构建只\s*\*\*?(\d+)\s*条",                # 产品构建只 18 条
        r"\|\s*\*\*(\d+)\s*条\*\*\s*（`RVLOAD`",       # 位流清单身份表：| **18 条**（`RVLOAD`/...
        r"\|\s*命令表\s*\|\s*\*\*?(\d+)\s*条",          # 交接文档的 | 命令表 | **18 条** | 21 条 |
    ],
    "cmds_full": [
        r"CMDS\[\][^\n。；]{0,20}?(\d+)\s*条",         # CMDS[] 顺序共 **21 条**
        # 注意：**不要**用泛化的 `(\d+)\s*条命令` —— README 的"## 快速开始（5 条命令）"
        # 和 "**18 条命令**"（产品口径）都会被它误算成全量条数。
        r"全量[^\n。；]{0,300}?(\d+)\s*条",            # 全量设备固件…21 条（含身份表长行）
        r"仍是全\s*\*\*?(\d+)\s*条",                    # 仍是全 **21 条**
        r"(\d+)\s*条全量",                              # 21 条全量
        r"\|\s*(\d+)\s*条\s*\|\s*\*\*只用于",          # 位流清单身份表：| 21 条 | **只用于...
    ],
}
LABEL = {"gate": "门禁项数", "host": "host ok 数", "board": "上板条数",
         "tb": "TB 套数", "cmds_product": "产品命令条数", "cmds_full": "全量命令条数"}


def current_docs():
    """当前态文档清单：README + docs 索引 + 门禁清单 + 位流清单 + **最新**那份交接。"""
    docs = ["README.md", os.path.join("docs", "README.md"),
            os.path.join("docs", "门禁清单.md"),
            os.path.join("docs", "位流与构建清单.md")]
    cands = []
    for p in glob.glob(os.path.join(ROOT, "docs", "交接_v*.md")):
        m = re.search(r"v(\d+)\.(\d+)\.(\d+)", os.path.basename(p))
        if m:
            cands.append((tuple(int(x) for x in m.groups()), p))
    if cands:
        cands.sort()
        newest = cands[-1][1]
        docs.append(os.path.relpath(newest, ROOT))
    return [d for d in docs if os.path.exists(os.path.join(ROOT, d))]


def _read(rel):
    try:
        return io.open(os.path.join(ROOT, rel), encoding="utf-8").read()
    except OSError:
        return None


# --- v1.13.0（M.5）：两个新量的"真值"都从源码/脚本算，不写死 ---------------------

def tb_truth():
    """门禁 TB 套数：`scripts/offline_gate.ps1` 里 Invoke-Sim/Start-SimAsync 的
    `-Name '...'` 个数（去重）。`tb_rv_deep_prog` 走 Start-SimAsync 后台并行，
    所以两个函数都要数 —— 只数 Invoke-Sim 会得到 16（少一套）。

    返回 (n, names)；脚本读不到/一个都没匹配时返回 (0, [])，调用方只警告。
    """
    text = _read(os.path.join("scripts", "offline_gate.ps1"))
    if not text:
        return 0, []
    names = re.findall(r"(?:Invoke-Sim|Start-SimAsync)\s+-Name\s+'([^']+)'", text)
    uniq = []
    for name in names:
        if name not in uniq:
            uniq.append(name)
    return len(uniq), uniq


def _eval_cond(expr, defines):
    """把 `defined(X) && !defined(Y)` 这类简单条件求值（只用于本仓库的宏开关）。"""
    py = re.sub(r"defined\s*\(\s*(\w+)\s*\)",
                lambda m: "True" if m.group(1) in defines else "False", expr)
    py = py.replace("&&", " and ").replace("||", " or ").replace("!", " not ")
    try:
        return bool(eval(py, {"__builtins__": {}}, {}))  # noqa: S307 —— 输入是仓库里的宏条件
    except Exception:
        return False


def _header_implications(defines):
    """套用 `sw/ps/scope_v1.h` 里的宏隐含规则（当前两条）：

      SCOPE_NO_RVLOAD ⇒ SCOPE_NO_FEATX  （FEATX 只服务 RVLOAD 载入的镜像）
      SCOPE_NO_AWG    ⇒ SCOPE_NO_BODE   （BODE 的每个频点都要先 AWG）

    规则文本从 header 现读，格式是紧挨着的 `#if <条件>` + `#define <宏>`；
    如果以后 headers 写法变了，这里会自然匹配不到（产品/全量条数就对不上 → 门禁红），
    这比把规则硬编码在检查器里更容易发现"宏关系改了但检查器没跟"。
    """
    header = _read(os.path.join("sw", "ps", "scope_v1.h"))
    if not header:
        return set(defines)
    out = set(defines)
    for _ in range(4):  # 传递闭包；当前最多两级
        changed = False
        for m in re.finditer(r"#if\s+([^\n]*defined\s*\(\s*SCOPE_NO_\w+[^\n]*)\n"
                             r"\s*#define\s+(SCOPE_NO_\w+)", header):
            cond, macro = m.group(1), m.group(2)
            if macro not in out and _eval_cond(cond, out):
                out.add(macro)
                changed = True
        if not changed:
            break
    return out


def _prodmin_defines():
    """从 `scripts/build_fw.ps1` 的 `if ($ProdMin) { ... }` 块推导产品构建宏集合。

    只认两种写法：块内 `$NoXxx = $true`（再映射成 SCOPE_NO_XXX）和块内显式
    `$verDefs += '-DSCOPE_NO_XXX'`。**不解析整个 PowerShell**：这两个块是
    "产品构建定义哪些宏"的唯一事实来源，格式一旦变（或某个开关不再被 -ProdMin
    带上）这里就会少算/多算，文档条数对账会立刻红 —— 这正是要抓的漂移。
    """
    text = _read(os.path.join("scripts", "build_fw.ps1"))
    if not text:
        return None
    var2macro = {
        "$NoRvz": "SCOPE_NO_RVZ",
        "$NoRvload": "SCOPE_NO_RVLOAD",
        "$NoBode": "SCOPE_NO_BODE",
        "$NoAwg": "SCOPE_NO_AWG",
        "$NoFeatx": "SCOPE_NO_FEATX",
        "$NoRvzip": "SCOPE_RVZIP_EN",
    }
    defines = set()
    for m in re.finditer(r"if\s*\(\s*\$ProdMin\s*\)\s*\{", text):
        start = m.end()
        depth, i = 1, start
        while i < len(text) and depth:
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
            i += 1
        body = text[start:i - 1]
        for var, macro in var2macro.items():
            if re.search(re.escape(var) + r"\s*=\s*\$true", body):
                defines.add(macro)
        for mm in re.finditer(r"'-DSCOPE_NO_(\w+)'", body):
            defines.add("SCOPE_NO_" + mm.group(1))
    return _header_implications(defines)


def _cmds_block():
    """`sw/ps/scope_v1.c` 里 CMDS[] 的表体（`= {` 到行首 `};` 之间）。"""
    text = _read(os.path.join("sw", "ps", "scope_v1.c"))
    if not text:
        return None
    m = re.search(r"static const struct cmd CMDS\[\]\s*=\s*\{", text)
    if not m:
        return None
    end = text.find("\n};", m.end())
    if end < 0:
        return None
    return text[m.end():end]


def _count_cmds(defines, block):
    """按给定的宏集合（一个"构建配置"）数 CMDS[] 里编进去的命令行数。

    只实现 CMDS 表里实际用到的三种预处理行（#ifndef / #if defined(...) / #else），
    嵌套层数随 `#endif` 栈自适应；正常情况每个受保护命令就是一层 #ifndef。
    """
    frames = []  # [(parent_active, taken, current_active)]
    count = 0
    for line in block.splitlines():
        s = line.strip()
        parent = frames[-1][2] if frames else True
        if s.startswith("#ifndef "):
            cond = s.split(None, 1)[1].strip() not in defines
            frames.append([parent, cond, parent and cond])
            continue
        if s.startswith("#ifdef "):
            cond = s.split(None, 1)[1].strip() in defines
            frames.append([parent, cond, parent and cond])
            continue
        if s.startswith("#if "):
            cond = _eval_cond(s[4:], defines)
            frames.append([parent, cond, parent and cond])
            continue
        if s.startswith("#else"):
            parent, _taken, _cur = frames[-1]
            frames[-1][2] = parent and not _taken
            frames[-1][1] = True
            continue
        if s.startswith("#endif"):
            if frames:
                frames.pop()
            continue
        if (frames[-1][2] if frames else True) and re.match(r'\{\s*"[A-Z0-9_]+"', s):
            count += 1
    return count


def cmds_truth():
    """命令条数真值：{"cmds_full": 21, "cmds_product": 18}（或空 dict = 算不出来）。"""
    block = _cmds_block()
    product_defines = _prodmin_defines()
    if block is None or product_defines is None:
        return {}
    full = _count_cmds(set(), block)
    product = _count_cmds(product_defines, block)
    if not full or not product:
        return {}
    return {"cmds_full": full, "cmds_product": product}



def scan(paths):
    """返回 {量: [(文件, 行号, 数字)]}。同一行只取第一个匹配（避免一句里两个数）。"""
    found = {k: [] for k in PATTERNS}
    for rel in paths:
        p = os.path.join(ROOT, rel)
        try:
            text = io.open(p, encoding="utf-8").read()
        except OSError:
            continue
        for ln, line in enumerate(text.splitlines(), 1):
            for kind, pats in PATTERNS.items():
                for pat in pats:
                    m = re.search(pat, line)
                    if m:
                        found[kind].append((rel, ln, int(m.group(1))))
                        break
    return found


def evaluate(found, truth):
    errs, warn, checked = [], [], 0
    for kind, hits in found.items():
        vals = {}
        for rel, ln, n in hits:
            vals.setdefault(n, []).append("%s:%d" % (rel, ln))
        if not hits:
            warn.append("%s：文档里没找到可判的句子（措辞可能改了）" % LABEL[kind])
            continue
        checked += 1
        if len(vals) > 1:
            desc = "；".join("%d @ %s" % (n, ", ".join(v[:2])) for n, v in sorted(vals.items()))
            errs.append("%s：**文档之间不一致** —— %s" % (LABEL[kind], desc))
        want = truth.get(kind, 0)
        if want:
            if want not in vals:
                errs.append("%s：真实是 %d，但文档里没有 %d（找到 %s）"
                            % (LABEL[kind], want, want, sorted(vals)))
    return errs, warn, checked


def selftest():
    ok = 0
    bad = 0
    # 1：一致且等于真值
    f = {"gate": [("a.md", 1, 46), ("b.md", 2, 46)], "host": [("a.md", 3, 484)], "board": []}
    e, w, c = evaluate(f, {"gate": 46, "host": 484})
    if not e and len(w) == 1:
        ok += 1
    else:
        bad += 1
        print("  selftest 1 FAIL:", e, w)
    # 2：文档之间不一致 ⇒ 硬失败
    f = {"gate": [("a.md", 1, 46), ("b.md", 2, 43)], "host": [], "board": []}
    e, w, c = evaluate(f, {})
    if e and "不一致" in e[0]:
        ok += 1
    else:
        bad += 1
        print("  selftest 2 FAIL:", e)
    # 3：与真值不符 ⇒ 硬失败
    f = {"gate": [("a.md", 1, 43)], "host": [], "board": []}
    e, w, c = evaluate(f, {"gate": 46})
    if e and "真实是 46" in e[0]:
        ok += 1
    else:
        bad += 1
        print("  selftest 3 FAIL:", e)
    # 4：v1.13.0（M.5）新量：TB / 命令两种口径，一致且等于真值 ⇒ 不红
    f = {"tb": [("a.md", 1, 17)],
         "cmds_product": [("a.md", 2, 18), ("b.md", 4, 18)],
         "cmds_full": [("a.md", 3, 21), ("b.md", 5, 21)]}
    e, w, c = evaluate(f, {"tb": 17, "cmds_product": 18, "cmds_full": 21})
    if not e and not w and c == 3:
        ok += 1
    else:
        bad += 1
        print("  selftest 4 FAIL:", e, w, c)
    # 5：产品命令条数漂了（文档 19 vs 真值 18）⇒ 硬失败
    f = {"tb": [], "cmds_product": [("a.md", 1, 19)], "cmds_full": []}
    e, w, c = evaluate(f, {"cmds_product": 18})
    if e and "产品命令条数" in e[0]:
        ok += 1
    else:
        bad += 1
        print("  selftest 5 FAIL:", e)
    # 6：TB 套数跨文档不一致 ⇒ 硬失败
    f = {"tb": [("a.md", 1, 17), ("b.md", 2, 16)], "cmds_product": [], "cmds_full": []}
    e, w, c = evaluate(f, {"tb": 17})
    if e and "不一致" in e[0]:
        ok += 1
    else:
        bad += 1
        print("  selftest 6 FAIL:", e)
    # 7：新量的"真值提取器"在本仓上真的能算出数（防正则/预处理器实现整体失效）
    tb_n, tb_names = tb_truth()
    cmds = cmds_truth()
    if tb_n >= 1 and tb_names and cmds.get("cmds_full", 0) >= cmds.get("cmds_product", 0) > 0:
        ok += 1
    else:
        bad += 1
        print("  selftest 7 FAIL:", tb_n, tb_names[:3], cmds)
    print("== check_doc_counts selftest: %s (%d/%d) ==" % ("PASS" if bad == 0 else "FAIL", ok, ok + bad))
    return 0 if bad == 0 else 1


def main(argv=None):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    ap = argparse.ArgumentParser()
    ap.add_argument("--gate", type=int, default=0)
    ap.add_argument("--host", type=int, default=0)
    ap.add_argument("--board", type=int, default=0)
    # v1.13.0（M.5）：三个新量的真值缺省自动算；显式传值只用于跨版本复跑/自测。
    ap.add_argument("--tb", type=int, default=0,
                    help="TB 套数真值；0（缺省）= 从 scripts/offline_gate.ps1 自动数")
    ap.add_argument("--cmds-product", type=int, default=0,
                    help="产品命令条数真值；0（缺省）= 从 CMDS[] + build_fw.ps1 -ProdMin 自动算")
    ap.add_argument("--cmds-full", type=int, default=0,
                    help="全量命令条数真值；0（缺省）= 从 CMDS[] 自动算")
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args(argv)
    if a.selftest:
        return selftest()

    paths = current_docs()
    found = scan(paths)

    # 新量的真值：先看显式覆盖，再自动算（算不出来 = 0，只警告不失败）。
    warns = []
    tb_auto, _names = tb_truth()
    tb = a.tb or tb_auto
    if not tb:
        warns.append("TB 套数：真值算不出来（scripts/offline_gate.ps1 里没匹配到 "
                     "Invoke-Sim/Start-SimAsync -Name），本次只做文档间一致性检查")
    cmds_auto = cmds_truth()
    if not cmds_auto and not (a.cmds_product and a.cmds_full):
        warns.append("命令条数：真值算不出来（sw/ps/scope_v1.c 的 CMDS[] 或 "
                     "scripts/build_fw.ps1 的 -ProdMin 块读不到），本次只做文档间一致性检查")
    truth = {"gate": a.gate, "host": a.host, "board": a.board, "tb": tb,
             "cmds_product": a.cmds_product or cmds_auto.get("cmds_product", 0),
             "cmds_full": a.cmds_full or cmds_auto.get("cmds_full", 0)}

    errs, eval_warns, checked = evaluate(found, truth)
    warns.extend(eval_warns)
    for w in warns:
        print("  warn: " + w)
    for e in errs:
        print("  FAIL: " + e)
    if errs:
        print("== check_doc_counts: FAIL (%d 处对不上，扫了 %d 份文档) ==" % (len(errs), len(paths)))
        return 1
    print("== check_doc_counts: PASS（%d 个量对账，扫了 %d 份文档）==" % (checked, len(paths)))
    if tb and cmds_auto:
        print("   真值: 门禁 %d / host %d / 上板 %d / TB %d 套 / 命令 产品 %d、全量 %d"
              % (a.gate, a.host, a.board, truth["tb"],
                 truth["cmds_product"], truth["cmds_full"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
