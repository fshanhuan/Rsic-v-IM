# SPDX-License-Identifier: MIT
"""Exercise the desktop controls with offscreen Qt and a fragmented device stream."""

import math
import os
from pathlib import Path
import random
import sys
import tempfile
import unittest
from unittest.mock import patch

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
if os.name == "nt":
    os.environ.setdefault("QT_QPA_FONTDIR", str(Path(os.environ.get("WINDIR", "C:/Windows")) / "Fonts"))

import protocol
import scope_instrument as instrument
import scope_board_boot as boot
import scope_serial as scope


class Device(scope.Transport):
    baud = 115200

    def __init__(self):
        self.buffer = bytearray()
        self.commands = []
        self.n = 256
        self.fs = 116424
        self.fmt = 2
        self.ch = 0
        self.seq = 0
        self.running = False
        self.pre = 2
        self.samples = []
        self.timeout_trigger = False
        self.corrupt_envelope = False
        self.closed = False

    def text(self, text):
        self.buffer.extend((text + "\n").encode("ascii"))

    def wave(self, values, flags=0):
        encoding = "pack12" if flags & protocol.FLAG_PACK12 else "raw"
        self.buffer.extend(protocol.encode_frame(values, seq=self.seq, ch=self.ch,
                                                 flags=flags, encoding=encoding))
        self.seq += 1

    def send(self, cmd, *args):
        self.commands.append((cmd, *args))
        if cmd == "VER":
            self.text("# VER fw=1.13.0 bit=core_v19")
        elif cmd == "PLCHK":
            self.text("# PLCHK id=0x53434F50 ok=1")
        elif cmd == "STAT":
            self.text(f"# STAT fs={self.fs} fclk=36324288 ns={self.n} ch=0 trg=0 lvl=2048 period=312")
        elif cmd == "PRE":
            self.pre = args[0]
            for _ in range(self.pre):
                self.wave([2030] * self.n, protocol.FLAG_PACK12)
        elif cmd == "CAP":
            if self.fmt == 4:
                if self.timeout_trigger:
                    self.text("# ERR 503 deep_timeout (no done)")
                    return True
                self.samples = [i % 4051 for i in range((self.pre + 1) * 1024)]
                for i in range(0, len(self.samples), 1024):
                    self.wave(self.samples[i:i + 1024])
                mode = "t" if args else "f"
                self.text(f"# DEEP n={len(self.samples)} frames={self.pre+1} trig=712 mode={mode}")
            elif self.fmt == 6:
                group = len(self.samples) // 1024
                pairs = []
                for i in range(0, len(self.samples), group):
                    bucket = self.samples[i:i + group]
                    pairs.extend((min(bucket), max(bucket)))
                if self.corrupt_envelope:
                    pairs[0] += 1
                self.wave(pairs[:1024], protocol.FLAG_ENV)
                self.wave(pairs[1024:], protocol.FLAG_ENV)
                self.text(f"# DEEP_ENV n={len(self.samples)} buckets=1024 groups={group}")
            else:
                self.wave([2048] * self.n, protocol.FLAG_PACK12)
        elif cmd == "RATE":
            self.fs = 116424 // args[0]
            self.text(f"# OK RATE {args[0]} fs={self.fs} period=312")
        else:
            if cmd == "NS":
                self.n = args[0]
            elif cmd == "CH":
                self.ch = args[0]
            elif cmd == "FMT":
                self.fmt = args[0]
            elif cmd in ("STOP", "PROD"):
                self.running = cmd == "PROD"
            self.text("# OK " + " ".join(map(str, (cmd, *args))))
        return True

    def read(self, _=0):
        if not self.buffer and self.running:
            self.wave([2048] * self.n, protocol.FLAG_PACK12)
        data = bytes(self.buffer[:1531])
        del self.buffer[:1531]
        return data

    def close(self):
        self.closed = True


class InstrumentTests(unittest.TestCase):
    def test_frequency(self):
        sine = [round(2048 + 19 * math.sin(2 * math.pi * i / 115)) for i in range(850)]
        self.assertAlmostEqual(instrument.estimate_frequency(sine, 115000), 1000, places=0)
        rng = random.Random(27)
        noise = [rng.randrange(2039, 2059) for _ in range(1024)]
        self.assertEqual(instrument.estimate_frequency(noise, 115000), 0)
        shifted = sine[15:] + sine[:15]
        self.assertAlmostEqual(instrument.periodic_alignment(shifted[:800], 115000)[1], 100)

    def drive(self, args, scenario, board=None, transport=None):
        pg, QtCore, QtGui, QtWidgets = scope._load_qt()
        app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
        errors = []
        timer = QtCore.QTimer()
        flow = None

        def visible_window():
            return next(w for w in app.topLevelWidgets()
                        if isinstance(w, QtWidgets.QMainWindow) and w.isVisible())

        def exercise():
            nonlocal flow
            try:
                window = visible_window()
                if flow is None:
                    flow = scenario(window)
                next(flow)
            except StopIteration:
                timer.stop()
                window.close()
            except BaseException as exc:
                errors.append(exc)
                timer.stop()
                app.exit(1)

        def timed_out():
            if timer.isActive():
                win = visible_window()
                errors.append(TimeoutError(f"desktop scenario stalled: {win.notice.text()}\n"
                                           f"{win.log.toPlainText()[-2500:]}"))
                app.exit(1)

        timer.timeout.connect(exercise)
        timer.start(35)
        timeout = QtCore.QTimer(singleShot=True)
        timeout.timeout.connect(timed_out)
        timeout.start(18000)
        args.desktop = True
        if board:
            with patch.object(scope, "make_source", return_value=board), patch.object(scope, "make_transport", return_value=transport or board):
                instrument.run_instrument(args, pg, QtCore, QtGui, QtWidgets)
        else:
            instrument.run_instrument(args, pg, QtCore, QtGui, QtWidgets)
        timeout.stop()
        if errors:
            raise errors[0]

    def test_board_workflow(self):
        board = Device()
        with tempfile.TemporaryDirectory() as temp:
            def scenario(win):
                while not win.board_ready:
                    yield
                self.assertEqual([c[0] for c in board.commands], ["VER", "PLCHK", "STAT"])
                win.run_button.click()
                while win.workflow or win.frame is None:
                    yield
                self.assertTrue(win.running)
                checkpoint = len(board.commands)
                win.timebase.setCurrentIndex(win.timebase.findData(.002))
                while win.workflow:
                    yield
                self.assertEqual([c[0] for c in board.commands[checkpoint:]], ["STOP", "RATE", "NS", "PROD"])
                win.run_button.click()
                while win.workflow:
                    yield
                last_frame = win.frame
                yield
                self.assertIs(win.frame, last_frame)
                win.frame_button.click()
                while win.workflow:
                    yield
                self.assertIsNot(win.frame, last_frame)
                win.pages.setCurrentIndex(1)
                win.deep_trigger_button.click()
                while win.workflow:
                    yield
                self.assertEqual(win.record.samples, board.samples)
                self.assertEqual(win.record.trigger_index, 2048)
                self.assertEqual(win.record.envelope_source, "RISC-V")
                self.assertIn("1,024 / 1,024", win.notice.text())
                check = protocol.StreamDecoder().feed(win.record.raw)
                self.assertEqual(sum(event["type"] == "frame" for event in check), 5)
                original = win.record
                with patch.object(win, "output_folder", return_value=Path(temp)):
                    win.save_record_button.click()
                self.assertEqual(len(list(Path(temp).iterdir())), 5)
                board.timeout_trigger = True
                win.deep_trigger_button.click()
                while win.workflow:
                    yield
                self.assertIs(win.record, original)
                self.assertIn("触发超时", win.notice.text())
                board.timeout_trigger = False
                board.corrupt_envelope = True
                win.deep_force_button.click()
                while win.workflow:
                    yield
                self.assertIn("原始样点不一致", win.notice.text())
                self.assertIsNone(win.record.trigger_index)
                self.assertEqual(win.record.maximum, [])

            self.drive(scope.parse_args([]), scenario, board)
            self.assertTrue(board.closed)
            capture = Path(temp) / "capture.bin"

            def replay_scenario(win):
                while win.running:
                    yield
                self.assertEqual(win.record.trigger_index, 2048)
                self.assertEqual(len(win.record.minimum), 1024)
                self.assertEqual(win.pages.currentIndex(), 1)

            args = scope.parse_args([])
            args.replay_path = str(capture)
            self.drive(args, replay_scenario)

    def test_simulated_controls(self):
        def scenario(win):
            while win.frame is None:
                yield
            win.run_button.click()
            held = win.frame
            yield
            self.assertIs(win.frame, held)
            win.sync_display.setChecked(True)
            self.assertGreater(win.display_origin, 0)
            self.assertLess(win.curve.xData[0], 0)
            self.assertEqual(win.frame["values"], held["values"])
            win.sync_display.setChecked(False)
            self.assertEqual(win.curve.xData[0], 0)
            win.timebase.setCurrentIndex(win.timebase.findData(.002))
            win.frame_button.click()
            self.assertIsNot(win.frame, held)
            win.pages.setCurrentIndex(1)
            win.depth.setCurrentIndex(win.depth.findData(131072))
            win.deep_trigger_button.click()
            while win.record is None:
                yield
            self.assertEqual(len(win.record.samples), 131072)
            self.assertEqual(win.record.trigger_index, 130048)
            self.assertEqual(len(win.record.minimum), 1024)
            self.assertEqual(win.record.envelope_source, "模拟数据")

        self.drive(scope.parse_args(["--sim"]), scenario)

    def test_auto_boot_paths(self):
        class MailboxDevice(scope.MailboxTransport):
            def __init__(self, device):
                super().__init__(mb_line=0x1000, mb_len=0x1040, mb_req=0x1044)
                self.device = device

            def send(self, cmd, *args):
                if not self.ready:
                    raise AssertionError("firmware command sent without a mailbox address")
                return self.device.send(cmd, *args)

        for state in (True, False, RuntimeError("JTAG 未找到板卡")):
            with self.subTest(configured=state):
                board = Device()
                mailbox = MailboxDevice(board)
                args = scope.parse_args([])
                args.auto_boot, args.boot_dir, args.xsdb = True, "release", "xsdb.bat"

                def download(*_):
                    self.assertFalse(mailbox.ready)
                    self.assertEqual(board.commands, [])
                    board.text("# MB line=0x2000 len=0x2040 req=0x2044")

                def scenario(win):
                    if isinstance(state, Exception):
                        while "无法确认" not in win.connection_label.text():
                            yield
                        self.assertIn(str(state), win.notice.text())
                        self.assertEqual(board.commands, [])
                    else:
                        while not win.board_ready:
                            yield
                        self.assertEqual([c[0] for c in board.commands], ["VER", "PLCHK", "STAT"])
                        self.assertEqual(mailbox._addr[0], 0x1000 if state else 0x2000)

                with patch.object(boot, "pl_configured", return_value=state,
                                  side_effect=state if isinstance(state, Exception) else None), \
                     patch.object(boot, "download_release", side_effect=download) as flash:
                    self.drive(args, scenario, board, mailbox)
                    self.assertEqual(flash.call_count, int(state is False))

    def test_jtag_status_and_download_script(self):
        with tempfile.TemporaryDirectory() as folder:
            release = Path(folder)
            xsdb = release / "xsdb.bat"
            (release / "vivado.bat").touch()
            with patch.object(boot, "run_tcl", return_value="EES331_PL_DONE=1\n"):
                self.assertTrue(boot.pl_configured(xsdb))
            with patch.object(boot, "run_tcl", return_value="EES331_PL_DONE=0\n"):
                self.assertFalse(boot.pl_configured(xsdb))
            with patch.object(boot, "run_tcl", return_value="unknown\n"):
                with self.assertRaises(RuntimeError):
                    boot.pl_configured(xsdb)
            with self.assertRaises(ValueError):
                boot.download_release(xsdb, folder)
            for name in ("soc_min_wrapper.bit", "scope_v1.elf", "ps7_init.tcl"):
                (release / name).write_bytes(b"test")
            with patch.object(boot, "run_tcl", return_value="board_flash: done\n") as run:
                boot.download_release(xsdb, folder)
                script = run.call_args.args[1]
                self.assertLess(script.index("Expected exactly one"), script.index("rst -system\n"))
                self.assertLess(script.index("fpga -file $bit_file"), script.index("ps7_post_config\n"))
                self.assertLess(script.index("ps7_post_config\n"), script.index("dow $elf_file"))

    def test_run_tcl_captures_output_and_times_out(self):
        # 坑 #27：run_tcl 不能用 TemporaryDirectory + cwd=临时目录 + stdout=PIPE
        # （hw_server 继承 cwd/stdout ⇒ 清理报 WinError 32、超时后等不到 EOF）。
        text = boot.run_tcl(sys.executable, "print('EES331_PL_DONE=1')",
                            ("-c", "import sys; print('EES331_PL_DONE=1')"), 20)
        self.assertIn("EES331_PL_DONE=1", text)
        with self.assertRaises(RuntimeError) as raised:
            boot.run_tcl(sys.executable, "print('never')",
                         ("-c", "import time; time.sleep(30)"), 1.5)
        self.assertIn("超过", str(raised.exception))
        error = None
        try:
            boot.run_tcl(sys.executable, "print('x')",
                         ("-c", "import sys; print('EES331_ERROR=boom'); sys.exit(1)"), 20)
        except RuntimeError as exc:
            error = str(exc)
        self.assertIsNotNone(error)
        self.assertIn("boom", error)


if __name__ == "__main__":
    scope.force_utf8_stdio()
    unittest.main()
