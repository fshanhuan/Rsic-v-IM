#!/usr/bin/env python3
"""
relay.py — EES-331 WiFi 透传 → 网页波形 中继

数据链：
  FPGA -> UART(57600) -> WIFI232-A -> WiFi TCP Server :8899 -> 本脚本(TCP 客户端)
                                                              └─ HTTP + SSE -> 浏览器画波形

用法：
  python relay.py [--host 10.10.100.254] [--port 8899] [--web 8080]

协议（v2，FPGA 端 wifi_top.sv）：
  每行 ASCII："S" + 4 位十六进制（16-bit 正弦样本，无符号中心 0x8000）+ CR LF
"""
import argparse
import http.server
import socketserver
import threading
import queue
import time
import socket
import re


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="10.10.100.254")
    ap.add_argument("--port", type=int, default=8899)
    ap.add_argument("--web", type=int, default=8080)
    args = ap.parse_args()

    q = queue.Queue(maxsize=8192)
    line_re = re.compile(rb"S([0-9A-Fa-f]{4})")

    def tcp_reader():
        while True:
            try:
                print(f"[tcp] connecting {args.host}:{args.port} ...")
                s = socket.create_connection((args.host, args.port), timeout=5)
                print(f"[tcp] connected.")
                buf = b""
                while True:
                    data = s.recv(4096)
                    if not data:
                        print("[tcp] closed by peer")
                        break
                    buf += data
                    while b"\n" in buf or b"\r" in buf:
                        idx = len(buf)
                        for sep in (b"\n", b"\r"):
                            p = buf.find(sep)
                            if p != -1:
                                idx = min(idx, p)
                        line = buf[:idx]
                        buf = buf[idx+1:]
                        if not line:
                            continue
                        m = line_re.search(line)
                        if m:
                            v = int(m.group(1), 16)
                            payload = f"data: {v}\n\n"
                            q.put(payload)
            except Exception as e:
                print(f"[tcp] error: {e}, retry in 2s")
            time.sleep(2)

    class SSEHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path in ("/", "/index.html"):
                body = PAGE.encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif self.path == "/stream":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                try:
                    while True:
                        try:
                            item = q.get(timeout=5)
                        except queue.Empty:
                            self.wfile.write(b": ping\n\n")
                            self.wfile.flush()
                            continue
                        self.wfile.write(item.encode())
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass
            else:
                self.send_response(404)
                self.end_headers()

    threading.Thread(target=tcp_reader, daemon=True).start()
    httpd = socketserver.ThreadingTCPServer(("0.0.0.0", args.web), SSEHandler)
    print(f"[web] http://localhost:{args.web}")
    httpd.serve_forever()


PAGE = """<!doctype html>
<meta charset="utf-8">
<title>EES-331 WiFi 示波器</title>
<style>
  body { margin:0; background:#0d1117; color:#c9d1d9; font-family: ui-monospace, Menlo, Consolas, monospace; }
  header { padding:12px 16px; border-bottom:1px solid #21262d; }
  #status { color:#7ee787; }
  canvas { display:block; margin:12px 16px; background:#010409; border:1px solid #21262d; }
  #info { padding:0 16px; font-size:12px; color:#8b949e; }
</style>
<header>EES-331 记录仪 · WiFi 波形 &nbsp;|&nbsp; 状态: <span id=status>连接中…</span></header>
<canvas id=c width=960 height=360></canvas>
<div id=info>样本值 16-bit（中心 0x8000）· 实时滚动</div>
<script>
  const cv = document.getElementById('c');
  const ctx = cv.getContext('2d');
  const status = document.getElementById('status');
  const W = cv.width, H = cv.height;
  const buf = new Float32Array(W);
  let n = 0;

  const es = new EventSource('/stream');
  es.onopen = () => status.textContent = '已连接';
  es.onerror = () => status.textContent = '连接断开，重试中…';

  function draw() {
    ctx.fillStyle = '#010409'; ctx.fillRect(0,0,W,H);
    // 网格
    ctx.strokeStyle = '#161b22'; ctx.lineWidth = 1;
    for (let gx=0; gx<=W; gx+=120){ ctx.beginPath(); ctx.moveTo(gx,0); ctx.lineTo(gx,H); ctx.stroke(); }
    for (let gy=0; gy<=H; gy+=60){ ctx.beginPath(); ctx.moveTo(0,gy); ctx.lineTo(W,gy); ctx.stroke(); }
    // 中线（0x8000）
    ctx.strokeStyle = '#21262d'; ctx.beginPath(); ctx.moveTo(0,H/2); ctx.lineTo(W,H/2); ctx.stroke();
    // 波形
    ctx.strokeStyle = '#58a6ff'; ctx.lineWidth = 1.6; ctx.beginPath();
    const count = Math.min(n, W);
    for (let i=0;i<count;i++){
      const v = buf[(n-count+i)%W];      // 按到达顺序
      const y = H - (v/65535)*H;
      const x = i;
      if (i===0) ctx.moveTo(x,y); else ctx.lineTo(x,y);
    }
    ctx.stroke();
  }

  es.onmessage = (e) => {
    const v = parseInt(e.data, 10);
    if (isNaN(v)) return;
    buf[n%W] = v; n++;
    draw();
  };
</script>
"""


if __name__ == "__main__":
    main()
