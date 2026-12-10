#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""
check_ps1.py — `.ps1` 的「BOM + 能被 PowerShell 解析」门禁。

为什么必须有（本仓库 2026-12-07 一天内栽了两次，都是同一类）：
  1. `scripts/board_regress.ps1` 改完之后 **UTF-8 BOM 被工具吃掉**。Windows
     PowerShell 5.1 在没有 BOM 时按 ANSI（本机 cp936）读 .ps1，某个中文字符的
     第二字节恰好是 0x5C/引号之类时会破坏词法，实测报的是
     `Try 语句缺少自己的 Catch 或 Finally 块` —— 而文件里明明有 catch。
  2. `scripts/build_fw.ps1` **一直没 BOM** 且含中文。同样按 ANSI 读时，某对字节
     把**换行吃掉**，下一行代码被并进上一行注释，`$BitTag` 的缺省赋值被静默丢弃，
     构建"成功"、固件却印 `bit=`（空）。**没有任何构建步骤报错。**
  这类事故的共同特征：文件是合法 UTF-8、代码"能跑"，坏的是**解码假设**。
  所以唯一可靠的检查是两条一起做：
    (a) 含 CJK 的 .ps1 必须以 UTF-8 BOM 开头（把"PS 按什么编码读"钉死）；
    (b) 交给 PowerShell 自己解析一遍，语法错（尤其"缺 Catch"这种由编码引发的）
        必须在这里就红，不能等到 `powershell -File` 的调用方那里才炸。

检查范围（`--selftest` 之外）：
  **所有被 git 跟踪的 `*.ps1`**（`git ls-files -z -- '*.ps1'`），不再用目录白名单。
  v1.13.0（M.6）改的：以前只 glob 仓库根 + `scripts/` + `tools/`，于是
  `sim/run_msim.ps1`、`sim/run_mem.ps1`、`sw/build_ps_app.ps1` 这些同样会被
  `powershell -File` 执行的文件从来没进过检查。扫描面 = "git 跟踪的集合" 才
  跟得上仓库形状：新加 .ps1（无论在哪个目录）自动进入检查，删掉的自动退出。
  回退：git 不可用（或树里没有 .git）时退回"整树 glob（跳过 .git/）"，并在
  输出里明说走的是回退路径 —— 不允许静默只扫一半。

两条规则的细节：
  BOM  ：只在文件里出现 CJK 字符（`[\\u3400-\\u4DBF\\u4E00-\\u9FFF]`）时才要求 BOM。
         纯 ASCII 的 .ps1 没有 BOM 是合法的（PS 按什么读都一样），不报。
         报错时给出**首个中文字符所在行号**，方便直接定位。
  语法 ：先按 BOM 判定严格解码（有 BOM 用 utf-8-sig，无 BOM 也按 utf-8 严格解），
         **解不开就是错误**（GBK/UTF-16 之类一律不认，这个仓库的 .ps1 必须是 UTF-8）；
         再把解码后的文本写成"临时文件 + UTF-8 BOM"，让 PowerShell **一定**按 UTF-8
         读它；然后逐文件 `powershell -NoProfile -Command` 调
         `[System.Management.Automation.PSParser]::Tokenize()`，把每一条错误的
         行号 + 消息带回来。一个文件一个进程（60 s 超时），互不影响。
         ★ 为什么绕这一圈写临时文件：如果直接把原文件交给 PS，那"PS 按 ANSI 读"
         这个 bug 本身就会污染解析结果 —— 我们想抓的是"代码语法对不对"，不是
         "PS 解码得对不对"（后者由 BOM 规则单独负责）。临时文件保证测的是前者。

用法：
  python tools/check_ps1.py               # 全部 .ps1，最后一行是判定
  python tools/check_ps1.py --selftest    # 自测：临时目录造 4 个样本，断言 3 红 1 绿

输出（与仓库其他检查器的风格一致）：
  每个文件一行 `OK` / `FAIL`，最后一行
    == check_ps1: PASS (<n> 个 .ps1) ==
    == check_ps1: FAIL (<k> 个问题) ==      # 逐条列在前面，退出码 1

只依赖标准库（subprocess 调 powershell），不需要 pyserial 之类。
"""
import glob
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

BOM = b"\xef\xbb\xbf"
CJK = re.compile(r"[\u3400-\u4DBF\u4E00-\u9FFF]")
PS_TIMEOUT = 60          # 单个文件的解析超时（秒）；spec 定的 60 s
MAX_MESSAGES = 20        # 单文件最多带回多少条 PS 错误，防止输出被刷屏


def _git_candidates():
    """可能的 git 可执行文件，按优先级去重。

    为什么不止 `shutil.which('git')`：本机 PATH 上的 `E:\\Git\\cmd\\git.exe` 在
    **Python 子进程**里会以 0xC0000135（DLL not found）退出（PowerShell 里同一条
    命令却正常），而仓库文档指定的 `D:\\tools\\MinGit\\cmd\\git.exe` 在子进程里能跑。
    所以按"环境变量 -> PATH -> 本仓默认安装"逐个试，第一个能跑通的算数；
    全都不行才回退整树 glob —— 这样 CI（Linux，git 在 PATH）和本机都走同一条
    "git 跟踪集合"路径。
    """
    seen, result = set(), []
    for cand in (os.environ.get("DSH_GIT"), os.environ.get("GIT"),
                 shutil.which("git"), r"D:\tools\MinGit\cmd\git.exe"):
        if not cand:
            continue
        key = cand.lower()
        if key in seen:
            continue
        seen.add(key)
        result.append(cand)
    return result


def _run_git_list(root):
    """`git -C <root> ls-files -z -- '*.ps1'` → 绝对路径列表；一个 git 都跑不通返回 None。

    用 -z + NUL 分隔：中文/空格路径不需要引号约定，直接 split(b'\\0')。
    **不用 `git ls-files` 的默认输出**：它会对非 ASCII 路径加引号转义。
    """
    for git in _git_candidates():
        if not os.path.exists(git):
            continue
        try:
            proc = subprocess.run(
                [git, "-C", root, "ls-files", "-z", "--", "*.ps1"],
                capture_output=True, timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired):
            continue
        if proc.returncode != 0:
            continue
        found = []
        for raw in proc.stdout.split(b"\x00"):
            if not raw:
                continue
            rel = raw.decode("utf-8", errors="surrogateescape")
            found.append(os.path.abspath(os.path.join(root, rel)))
        return found, git
    return None


def _glob_everything(root):
    """回退：整树 glob `**/*.ps1`（跳过 .git/），与旧版"(根+scripts+tools)"不同。"""
    found = []
    for path in glob.glob(os.path.join(root, "**", "*.ps1"), recursive=True):
        full = os.path.abspath(path)
        if ".git" in full.split(os.sep):
            continue
        found.append(full)
    return found


def discover(root):
    """所有被 git 跟踪的 `*.ps1`（回退整树 glob），去重排序。

    返回 (files, mode)，mode 是 "git:<path>" 或 "glob"。
    """
    got = _run_git_list(root)
    used_git = got is not None
    if got is None:
        found = _glob_everything(root)
        mode = "glob"
    else:
        found = got[0]
        mode = "git:" + got[1]
    seen = set()
    filtered = []
    for full in found:
        full = os.path.abspath(full)
        if ".git" in full.split(os.sep):
            continue
        if full in seen:
            continue
        seen.add(full)
        filtered.append(full)
    filtered.sort(key=lambda p: os.path.relpath(p, root).lower())
    return filtered, mode


def read_text(path):
    """严格解码。返回 (text, has_bom) ；解不开抛 UnicodeDecodeError。

    有 BOM 用 utf-8-sig（会把 BOM 吃掉），无 BOM 也按 utf-8 严格解 —— 也就是说
    "无 BOM 的 GBK 文件"在这里直接红，而不是被 utf-8-sig 悄悄放过。
    """
    with open(path, "rb") as handle:
        raw = handle.read()
    return raw.decode("utf-8-sig"), raw.startswith(BOM)


def first_cjk_line(text):
    """首个 CJK 字符的 1-based 行号；没有中文返回 0。"""
    match = CJK.search(text)
    if not match:
        return 0
    return text.count("\n", 0, match.start()) + 1


def ps_quote(value):
    """PowerShell 单引号字符串转义（单引号里 '' 表示一个 '）。"""
    return "'" + value.replace("'", "''") + "'"


def parse_script(tmp_path):
    """交给 powershell -NoProfile -Command 的那一行。

    ★ 注意引号：`'line ' + $_.Token.StartLine + ': ' + $_.Message` 用的是**单个**
    单引号。写成 `''line ''`（双写）PowerShell 会把它当"空字符串 + 裸词"，
    报 `At line:1 char:209` 而根本走不到 Tokenize —— 那样检查器会永远红，
    且红的原因还是它自己。这里用 subprocess 的 argv 传参（不经过 cmd.exe），
    单引号原样到达 PS，已验证。
    """
    return (
        "$e=$null; [void][System.Management.Automation.PSParser]::Tokenize("
        "(Get-Content -Raw -Encoding UTF8 " + ps_quote(tmp_path) + "), [ref]$e); "
        "if($e.Count){ $e | ForEach-Object { 'line ' + $_.Token.StartLine + ': ' + "
        "$_.Message }; exit 1 }"
    )


def check_parse(text, workdir):
    """把解码后的文本写成 UTF-8+BOM 的临时文件，让 PS 解析。返回错误消息列表。"""
    tmp_path = os.path.join(workdir, "candidate.ps1")
    with open(tmp_path, "wb") as handle:
        handle.write(BOM + text.encode("utf-8"))

    powershell = shutil.which("powershell")
    if not powershell:
        return ["找不到 powershell.exe（PATH 里没有）：无法验证 .ps1 能否解析"]
    try:
        proc = subprocess.run(
            [powershell, "-NoProfile", "-Command", parse_script(tmp_path)],
            capture_output=True, text=True, errors="replace", timeout=PS_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return ["PowerShell 解析超时（> %d s）" % PS_TIMEOUT]
    except OSError as exc:
        return ["启动 powershell 失败：%s" % exc]

    if proc.returncode == 0:
        return []

    output = (proc.stdout or "") + (proc.stderr or "")
    messages = [line.strip() for line in output.splitlines() if line.strip()]
    if not messages:
        return ["PowerShell 解析失败（rc=%d，没有任何错误文本）" % proc.returncode]
    if len(messages) > MAX_MESSAGES:
        extra = len(messages) - MAX_MESSAGES
        messages = messages[:MAX_MESSAGES] + ["...（还有 %d 条）" % extra]
    return messages


def check_file(path, root, workdir):
    """返回这个文件的错误列表（空列表 == 通过）。"""
    rel = os.path.relpath(path, root).replace(os.sep, "/")
    problems = []
    try:
        text, has_bom = read_text(path)
    except UnicodeDecodeError as exc:
        bad = exc.object[exc.start:exc.start + 1]
        problems.append(
            "%s: 不是合法 UTF-8（offset %d，字节 0x%02X）：.ps1 必须是 UTF-8"
            % (rel, exc.start, bad[0] if bad else 0))
        return problems

    line = first_cjk_line(text)
    if line and not has_bom:
        problems.append(
            "%s: 缺 UTF-8 BOM（首个中文在第 %d 行）—— PowerShell 5.1 会按 ANSI 读，"
            "非 ASCII 字节可能吃掉换行/引号，代码静默失效" % (rel, line))

    for message in check_parse(text, workdir):
        problems.append("%s: 解析失败：%s" % (rel, message))
    return problems


# --- 自测样本 ---------------------------------------------------------------
# 全部是"合法 UTF-8"，差别只在 BOM 和语法 —— 这样每个样本只会命中一条规则，
# 断言才有意义（否则样本 2 会因为语法也红，测不出 BOM 规则）。
SAMPLE_GOOD = "# 中文注释：这一行只是为了触发 CJK 规则\ntry { $x = 1 } catch { }\nWrite-Output $x\n"
SAMPLE_SYNTAX = "# 中文注释：缺 Catch 的 try（2026-12-07 board_regress 事故的形状）\ntry { $x = 1 }\nWrite-Output $x\n"


def selftest():
    """在 %TEMP% 造 4 个样本，断言前三个红、第四个绿。"""
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    workdir = tempfile.mkdtemp(prefix="check_ps1_selftest_")
    samples_dir = os.path.join(workdir, "samples")
    scratch = os.path.join(workdir, "scratch")
    os.makedirs(samples_dir)
    os.makedirs(scratch)
    try:
        cases = [
            # (说明, 文件名, 内容, 期望通过?, 期望命中的关键词)
            ("正常：中文 + BOM + 语法正确", "ok_cn_with_bom.ps1",
             BOM + SAMPLE_GOOD.encode("utf-8"), True, None),
            ("缺 BOM：中文但无 BOM", "bad_cn_without_bom.ps1",
             SAMPLE_GOOD.encode("utf-8"), False, "缺 UTF-8 BOM"),
            ("语法错：中文 + BOM + try 缺 Catch", "bad_syntax.ps1",
             BOM + SAMPLE_SYNTAX.encode("utf-8"), False, "解析失败"),
            ("正常：纯 ASCII + 无 BOM（BOM 不要求）", "ok_ascii_without_bom.ps1",
             b"# plain ascii only\n$y = 2\nWrite-Output $y\n", True, None),
        ]
        failures = 0
        for index, (label, name, data, expect_pass, keyword) in enumerate(cases, 1):
            path = os.path.join(samples_dir, name)
            with open(path, "wb") as handle:
                handle.write(data)
            problems = check_file(path, samples_dir, scratch)
            passed = not problems
            ok = (passed == expect_pass)
            if expect_pass:
                if not ok:
                    problems = problems + ["（期望通过，实际 %d 个问题）" % len(problems)]
            else:
                joined = " | ".join(problems)
                if not problems:
                    ok = False
                    problems = ["（期望被判错，实际通过了）"]
                elif keyword not in joined:
                    ok = False
                    problems = problems + ["（期望命中 '%s'，实际：%s）" % (keyword, joined)]
                elif keyword == "解析失败" and not any("line " in p for p in problems):
                    # 钉住"带回的是原文件的行号"，而不是临时文件/PS 内部的行号
                    ok = False
                    problems = problems + ["（期望带回 PS 的 'line N:'，实际没有行号）"]
            status = "OK" if ok else "FAIL"
            if not ok:
                failures += 1
            print("  [%d] %-8s %-28s %s" % (index, status, label, name))
            for problem in problems:
                print("        %s" % problem)
        print("")
        if failures:
            print("== check_ps1 selftest: FAIL (%d/%d 个样本判定不符) =="
                  % (failures, len(cases)))
            return 1
        print("== check_ps1 selftest: PASS (%d/%d 个样本判定正确) =="
              % (len(cases), len(cases)))
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    if "--selftest" in argv:
        return selftest()

    root = ROOT
    files, mode = discover(root)
    print("check_ps1: repo %s" % root)
    print("  规则: 含中文必须有 UTF-8 BOM; 每个 .ps1 必须能被 PowerShell 解析")
    if mode == "glob":
        print("  范围: 回退整树 glob（git 不可用）：**/*.ps1")
    else:
        print("  范围: git ls-files -- '*.ps1'（被跟踪的全部 .ps1；%s）" % mode[4:])
    print("")

    if not files:
        print("== check_ps1: FAIL (1 个问题) ==")
        print("  仓库里一个 .ps1 都没找到 —— 扫描规则坏了？")
        return 1

    workdir = tempfile.mkdtemp(prefix="check_ps1_")
    problems = []
    try:
        for path in files:
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            got = check_file(path, root, workdir)
            if got:
                print("  FAIL  %s" % rel)
                for message in got:
                    print("        %s" % message)
                problems.extend(got)
            else:
                print("  OK    %s" % rel)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    print("")
    if problems:
        print("== check_ps1: FAIL (%d 个问题) ==" % len(problems))
        return 1
    print("== check_ps1: PASS (%d 个 .ps1) ==" % len(files))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
