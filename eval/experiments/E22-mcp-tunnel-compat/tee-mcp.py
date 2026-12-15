#!/usr/bin/env python3 -I
# 记录 stdio 上的每一行 JSON-RPC（两个方向），然后原样转发给真实的 MCP 子进程。只用于复现与诊断。
import os, subprocess, sys, threading, time
log = open(os.environ["AMAI_MCP_TRACE"], "a", buffering=1)
child = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
lock = threading.Lock()
def record(direction, line):
    with lock:
        log.write(f"{time.time():.6f} {direction} {line.decode('utf-8', 'replace').rstrip()}\n")
def downstream():
    for line in sys.stdin.buffer:
        record("tunnel->amai", line)
        child.stdin.write(line); child.stdin.flush()
    child.stdin.close()
threading.Thread(target=downstream, daemon=True).start()
for line in child.stdout:
    record("amai->tunnel", line)
    sys.stdout.buffer.write(line); sys.stdout.buffer.flush()
sys.exit(child.wait())
