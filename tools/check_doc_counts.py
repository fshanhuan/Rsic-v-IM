#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_doc_counts.py —— 文档里的"计数"必须与真实计数一致，且彼此一致。

为什么需要（v1.4.2 / M.8）：这个仓库的计数漂过四次（门禁 35→37→41→42→43→46），
每次都是"工具涨了、文档没跟"，而且分散在四处（`README.md`、`docs/README.md`、
`docs/门禁清单.md`、最新那份 `docs/交接_vX.Y.Z_*.md`）。人肉核对过一次（42 vs 43、
1,312 vs 1,296 两处笔误），所以把它变成脚本。

判据三条：
  1. **与真值对账**：`--gate N` 时，文档里"门禁 N 项"必须是 N；同理 `--host` / `--board`。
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
}
LABEL = {"gate": "门禁项数", "host": "host ok 数", "board": "上板条数"}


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
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args(argv)
    if a.selftest:
        return selftest()

    paths = current_docs()
    found = scan(paths)
    truth = {"gate": a.gate, "host": a.host, "board": a.board}
    errs, warn, checked = evaluate(found, truth)
    for w in warn:
        print("  warn: " + w)
    for e in errs:
        print("  FAIL: " + e)
    if errs:
        print("== check_doc_counts: FAIL (%d 处对不上，扫了 %d 份文档) ==" % (len(errs), len(paths)))
        return 1
    print("== check_doc_counts: PASS（%d 个量对账，扫了 %d 份文档）==" % (checked, len(paths)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
