#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# diag/reset_state.py -- 8 条状态复位（门禁每套之前必须跑的那一套）
"""状态复位：门禁的"清残留"

来源：`01_现状与不变量_重建.md` §1「★ 门禁自带状态复位」原文——
  `STOP / PROD 0 / DDS OFF / DACW 0 / AWG OFF / LVL 2048 / TRG 0 / EDGE R`
历史理由（同文）：`t_batch1` 会留下 `LVL`/`TRG`/`WID`，`t_m3` 会把 `DACW` 留在硬件正弦上，
下一套踩在残留上（典型表现 `T11 span=88`、`mwid=0`，看着像触发坏了）。

两个 profile（v1 共 16 条命令，SPEC §3）：
  * `legacy` —— 档案原样的 8 条，一个不删（默认，用来复现历史门禁）。
  * `v1`     —— 把 v1 已删掉的命令做等价替换；没有等价物的显式跳过并给出原因。
    `DDS OFF`  v1 无 `DDS` 命令 ⇒ 跳过（v1 的 `DAC` 写入由固件先清 idx51，H4）
    `DACW 0`   v1 无 `DACW` 波形参数命令 ⇒ 用 `DAC 0` 把软件 DAC 归零（波形侧由 `AWG OFF` 关）

回应判定：`# OK ...` 与 `# ACK ...` 都算确认（历史日志 `_diag/logs/t_batch1_reset.log` 里
`DDS OFF` 回的是 `# ACK DDS OFF`，当时只认 `# OK` 所以被记成 FAIL；重建后的清单里
8 条复位是 PASS，说明后来接受了 `# ACK`）。`# ERR ...` 一律判失败。

用法：
  <python> diag\\reset_state.py --dry
  <python> diag\\reset_state.py --dry --profile legacy
  <python> diag\\reset_state.py --transport fake --profile v1
  <python> diag\\reset_state.py --transport serial --port COM13
  <python> diag\\reset_state.py COM13          # 位置参数 = 串口
退出码：0 = 全部确认；1 = 有命令失败；2 = 传输/参数错误。
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass, field

# 三个 profile 常量，accept.py 会用同一个字符串
PROFILE_V1 = "v1"
PROFILE_LEGACY = "legacy"


@dataclass(frozen=True)
class ResetCommand:
    label: str          # 档案里的写法（打印用）
    legacy: str         # legacy profile 实际发送的命令
    v1: str             # v1 profile 实际发送的命令；None = v1 没有等价物，显式跳过
    reason: str = ""    # 跳过/替换的原因（必须能说服人）


RESET_COMMANDS = (
    ResetCommand("STOP", "STOP", "STOP"),
    ResetCommand("PROD 0", "PROD 0", "PROD 0"),
    ResetCommand("DDS OFF", "DDS OFF", None,
                 "v1 无 DDS 命令（SPEC §3 命令集）；v1 的 DAC 写入由固件先清 idx51（H4），不需要这个开关"),
    ResetCommand("DACW 0", "DACW 0", "DAC 0",
                 "v1 无 DACW 波形参数命令；用 DAC 0 把软件 DAC 归零，波形侧由 AWG OFF 关闭"),
    ResetCommand("AWG OFF", "AWG OFF", None,
                 "v1 的 `AWG` 未实现（sw/ps/scope_v1.c:fn_awg 直接返回 ERR_NOT_IMPL），"
                 "没有波形发生器可关；输出电平由 `DAC 0` 归零"),
    ResetCommand("LVL 2048", "LVL 2048", "LVL 2048"),
    ResetCommand("TRG 0", "TRG 0", "TRG 0"),
    ResetCommand("EDGE R", "EDGE R", "EDGE R"),
)

_ACK_RE = re.compile(r"^#\s*(OK|ACK)\b", re.IGNORECASE)
_ERR_RE = re.compile(r"^#\s*(ERR|FAIL)\b", re.IGNORECASE)

LABEL_WIDTH = 9


@dataclass
class Step:
    label: str
    command: str
    reply: str = ""
    status: str = "ok"          # ok | fail | skip
    reason: str = ""

    @property
    def ok(self):
        return self.status == "ok"

    @property
    def skipped(self):
        return self.status == "skip"


@dataclass
class Result:
    profile: str
    steps: list = field(default_factory=list)
    dry: bool = False

    @property
    def executed(self):
        return sum(1 for s in self.steps if s.status in ("ok", "fail"))

    @property
    def skipped(self):
        return sum(1 for s in self.steps if s.status == "skip")

    @property
    def failures(self):
        return [s for s in self.steps if s.status == "fail"]

    @property
    def ok(self):
        return not self.failures

    def summary(self):
        """一行结论：`# RESET ok (8 commands)` / `# RESET FAIL (DDS OFF)`。"""
        n = len(self.steps)
        if self.dry:
            return "# RESET dry-run (%d commands)" % n
        if not self.ok:
            return "# RESET FAIL (%s)" % ", ".join(s.label for s in self.failures)
        if self.executed == 0 and self.skipped:
            return "# RESET skip（%d 条全部未下发：%s）" % (
                n, self.steps[0].reason if self.steps else "")
        if self.skipped:
            return "# RESET ok (%d commands: %d executed / %d skipped)" % (
                n, self.executed, self.skipped)
        return "# RESET ok (%d commands)" % n

    def format(self, profile_label=None):
        lines = []
        for step in self.steps:
            mark = {"ok": "ok", "fail": "FAIL", "skip": "skip"}[step.status]
            if step.status == "skip":
                lines.append("  [%-4s] %-*s (跳过) %s"
                             % (mark, LABEL_WIDTH, step.label, step.reason))
            elif step.command != step.label:
                lines.append("  [%-4s] %-*s %s   <- %s" % (mark, LABEL_WIDTH, step.label,
                                                          step.reply, step.command))
            else:
                lines.append("  [%-4s] %-*s %s" % (mark, LABEL_WIDTH, step.label, step.reply))
        lines.append(self.summary())
        return "\n".join(lines)


def _command_for(cmd, profile):
    if profile == PROFILE_LEGACY:
        return cmd.legacy
    return cmd.v1


def perform(transport, profile=PROFILE_V1, dry=False, quiet=False, out=None):
    """执行（或 dry 打印）8 条复位。可被 accept.py 直接 import 调用。

    transport 需要 `.send(cmd) -> str`；fake/serial/jtag 都满足。
    """
    out = out if out is not None else sys.stdout
    if profile not in (PROFILE_V1, PROFILE_LEGACY):
        raise ValueError("未知 profile %r（只有 v1 / legacy）" % profile)
    result = Result(profile=profile, dry=dry)

    # 离线回放（--transport replay/raw）**发不出**任何命令：它只能把日志里已有的
    # 回复读出来。这时候把 8 条复位记成 FAIL 是在冤枉板子 —— 抓包时命令是由
    # boot-script 窗口一次性预置的，根本没有"逐条下发"这回事。诚实的记法是
    # 整组 skip 并写明原因，让上层看到"这一组没有复位证据"。
    if not getattr(transport, "can_send", True):
        for cmd in RESET_COMMANDS:
            result.steps.append(Step(cmd.label, "", status="skip",
                                     reason="离线回放传输不能下发命令（抓包时命令是 boot-script 预置的）"))
        if not quiet:
            print(result.format(), file=out)
        return result

    for cmd in RESET_COMMANDS:
        command = _command_for(cmd, profile)
        if command is None:
            result.steps.append(Step(cmd.label, "", status="skip", reason=cmd.reason))
            continue
        if dry:
            note = "" if command == cmd.label else "   <- %s" % command
            result.steps.append(Step(cmd.label, command, reply="(dry)%s" % note, status="ok"))
            continue
        try:
            reply = transport.send(command)
        except Exception as exc:  # 传输层的错也要落成一行，别让整套门禁炸掉
            result.steps.append(Step(cmd.label, command, reply="<传输错误> %s" % exc, status="fail"))
            continue
        reply = (reply or "").strip()
        if _ERR_RE.match(reply) or not (_ACK_RE.match(reply)):
            result.steps.append(Step(cmd.label, command, reply=reply, status="fail"))
        else:
            result.steps.append(Step(cmd.label, command, reply=reply, status="ok"))
    if not quiet:
        print(result.format(), file=out)
    return result


def _print_dry(profile):
    result = perform(None, profile=profile, dry=True, quiet=True)
    print("# RESET plan  (profile=%s, %d commands)" % (profile, len(RESET_COMMANDS)))
    for step in result.steps:
        if step.status == "skip":
            print("  [skip] %-*s (跳过) %s" % (LABEL_WIDTH, step.label, step.reason))
        elif step.command != step.label:
            print("  [dry]  %-*s -> %-10s (替代：%s)" % (LABEL_WIDTH, step.label, step.command,
                                                        _label_legacy(step.label)))
        else:
            print("  [dry]  %-*s -> %s" % (LABEL_WIDTH, step.label, step.command))
    print(result.summary())
    print("")
    print("# 两个 profile 对照（v1 只保留 SPEC §3 的 16 条命令）")
    print("  #  %-10s %-12s %-12s %s" % ("label", "legacy", "v1", "note"))
    for cmd in RESET_COMMANDS:
        mapping = cmd.v1 if cmd.v1 is not None else "(跳过)"
        note = cmd.reason if cmd.reason else ""
        print("  #  %-10s %-12s %-12s %s" % (cmd.label, cmd.legacy, mapping, note))
    print("")
    print("# 未发送任何命令（--dry）")


def _label_legacy(label):
    for cmd in RESET_COMMANDS:
        if cmd.label == label:
            return cmd.legacy
    return ""


def _utf8_stdio():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


class _RecordingTransport:
    """selftest 用：记录发出去的每个字节，按表回答。"""

    def __init__(self, replies=None, default="# OK"):
        self.sent = []
        self.replies = replies or {}
        self.default = default

    def send(self, cmd):
        self.sent.append(cmd)
        return self.replies.get(cmd, self.default)

    def close(self):
        pass


def selftest():
    """验证复位逻辑本身（无硬件、无 transport 依赖），退出码 0/1。"""
    _utf8_stdio()
    print("== reset_state.py selftest：8 条命令、两个 profile、回应判定 ==")
    ok = True

    def check(name, condition, detail=""):
        nonlocal ok
        if condition:
            print("  [ok]   %s" % name)
        else:
            ok = False
            print("  [FAIL] %s%s" % (name, ("  <- " + detail) if detail else ""))

    archive = ["STOP", "PROD 0", "DDS OFF", "DACW 0", "AWG OFF", "LVL 2048", "TRG 0", "EDGE R"]
    check("8 条命令齐全", len(RESET_COMMANDS) == 8, str(len(RESET_COMMANDS)))
    check("顺序与档案一致", [c.label for c in RESET_COMMANDS] == archive,
          str([c.label for c in RESET_COMMANDS]))
    check("legacy 命令逐字等于档案", [c.legacy for c in RESET_COMMANDS] == archive,
          str([c.legacy for c in RESET_COMMANDS]))
    check("每条 v1 映射要么是命令、要么有跳过原因",
          all(c.v1 is not None or c.reason.strip() for c in RESET_COMMANDS))

    # legacy：8 条原样发出去
    rec = _RecordingTransport()
    legacy = perform(rec, profile=PROFILE_LEGACY, quiet=True)
    check("legacy 真的发了 8 条", rec.sent == archive, str(rec.sent))
    check("legacy 全 OK 时判 PASS", legacy.ok, legacy.summary())
    check("legacy 的汇总行是 '# RESET ok (8 commands)'",
          legacy.summary() == "# RESET ok (8 commands)", legacy.summary())

    # v1：DDS OFF / AWG OFF 跳过、DACW 0 换成 DAC 0
    rec = _RecordingTransport()
    v1res = perform(rec, profile=PROFILE_V1, quiet=True)
    check("v1 只发 6 条（DDS OFF / AWG OFF 跳过）", len(rec.sent) == 6, str(rec.sent))
    check("v1 用 DAC 0 替代 DACW 0", "DAC 0" in rec.sent and "DACW 0" not in rec.sent, str(rec.sent))
    check("v1 不再发 v1 固件会拒绝的 DDS/AWG 命令",
          not any(c.startswith(("DDS", "AWG")) for c in rec.sent), str(rec.sent))
    check("v1 跳过项带原因", any(s.skipped and s.reason for s in v1res.steps))
    check("v1 跳过 2 条（DDS OFF / AWG OFF）", v1res.skipped == 2, str(v1res.skipped))
    check("v1 全 OK 时判 PASS", v1res.ok, v1res.summary())

    # 回应判定：OK / ACK 通过，ERR 失败，空回复失败
    for reply, want in (("# OK STOP", True), ("# ACK DDS OFF", True),
                        ("# OK LVL", True), ("# ERR 2 unknown_cmd DDS", False),
                        ("", False), ("OK STOP", False)):
        res = perform(_RecordingTransport(default=reply), profile=PROFILE_V1, quiet=True)
        check("回应 %-28r ⇒ %s" % (reply, "PASS" if want else "FAIL"), res.ok == want, res.summary())

    # 失败时报具体命令
    res = perform(_RecordingTransport(replies={"DDS OFF": "# ERR 2 unknown"}), profile=PROFILE_LEGACY,
                  quiet=True)
    check("失败时汇总点名具体命令", not res.ok and "DDS OFF" in res.summary(), res.summary())

    # --dry 不发任何字节
    dry = perform(None, profile=PROFILE_LEGACY, dry=True, quiet=True)
    check("--dry 不发命令也能出结果", dry.dry and dry.ok)
    check("--dry 的汇总行是 '# RESET dry-run (8 commands)'",
          dry.summary() == "# RESET dry-run (8 commands)", dry.summary())

    print("")
    print("== reset_state selftest: %s ==" % ("PASS" if ok else "FAIL —— 复位逻辑有 bug"))
    return 0 if ok else 1


def main(argv=None):
    _utf8_stdio()
    parser = argparse.ArgumentParser(
        prog="reset_state.py",
        description="8 条状态复位（STOP / PROD 0 / DDS OFF / DACW 0 / AWG OFF / LVL 2048 / TRG 0 / EDGE R）")
    parser.add_argument("--transport", choices=("fake", "serial", "jtag"), default=None,
                        help="传输（默认 fake）")
    parser.add_argument("--port", default=None, help="串口（如 COM13）")
    parser.add_argument("port_positional", nargs="?", default=None, help="位置参数 = 串口")
    parser.add_argument("--profile", choices=(PROFILE_V1, PROFILE_LEGACY), default=PROFILE_LEGACY,
                        help="legacy（默认，档案原样 8 条）/ v1（跳过 v1 没有的命令）")
    parser.add_argument("--dry", action="store_true", help="只打印命令，不发送")
    parser.add_argument("--selftest", action="store_true", help="无硬件验证复位逻辑本身")
    args = parser.parse_args(argv)

    if args.selftest:
        return selftest()
    if args.dry:
        _print_dry(args.profile)
        return 0

    port = args.port or args.port_positional
    kind = args.transport or ("serial" if port else "fake")
    try:  # 传输层住在 accept.py，这里延迟 import（避免模块级开串口，SPEC §5）
        import accept as accept_mod
        transport = accept_mod.get_transport(kind, port)
    except Exception as exc:
        print("错误：%s" % exc, file=sys.stderr)
        return 2
    try:
        result = perform(transport, profile=args.profile)
    finally:
        transport.close()
    return 0 if result.ok else 1


if __name__ == "__main__":
    sys.exit(main())
