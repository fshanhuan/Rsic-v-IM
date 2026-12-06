import socket, sys, time
HOST, PORT = "10.10.100.254", 8899
TIMEOUT = float(sys.argv[1]) if len(sys.argv) > 1 else 4.0
try:
    s = socket.create_connection((HOST, PORT), timeout=5)
    s.settimeout(0.5)
    print(f"CONNECTED {HOST}:{PORT}")
    got = b""
    t0 = time.time()
    while time.time() - t0 < TIMEOUT:
        try:
            d = s.recv(4096)
            if not d:
                print("(peer closed)")
                break
            got += d
        except socket.timeout:
            continue
    print(f"RECEIVED {len(got)} bytes in {TIMEOUT}s")
    print("HEX:", got[:256].hex())
    print("ASC:", got[:256].decode('ascii','replace'))
    s.close()
except Exception as e:
    print("FAIL:", e)
