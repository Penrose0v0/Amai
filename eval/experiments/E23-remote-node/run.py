#!/usr/bin/env python3
"""E23：两个独立的 Node 进程经 TLS 连接同一个隔离的 Hub（README.md）。

Hub 与 Node 是真实的进程；每个 Node 经自己的 TCP 代理连接（代理只转发密文，可以断线、停住、丢掉响应）。
全部数据是合成的，写在临时目录里；不读不写日常实例的目录与钥匙串，不调用任何模型。只用标准库。

  python3 run.py --hub <amai-hub> --probe <amai-node-probe> [--probe <另一个实现>] [--batches 120] [--out result.json] [--keep]

给了两个 --probe 时，同一个数据目录每启动一次换一个实现：核对一个版本留下的身份、发件箱与删除记录能由另一个接着用。
"""
import argparse, hashlib, json, os, random, shutil, signal, socket, sqlite3, ssl, struct, subprocess, sys, tempfile, threading, time
from pathlib import Path

MARKERS = [b"walrus", b"ANTHROPIC", b"Authorization", b"Bearer ", b"amai.v1."]
SECRET = "sk-ant-api03-ProbeProbeProbeProbe0123456789abcdefghij"


class Proxy:
    """到 Hub 的 TCP 转发。mode：pass | down（连上就断）| stall（不转发，连接不断）| mute（请求照送，响应丢掉）。"""

    def __init__(self, target):
        self.target, self.mode, self.conns, self.lock = target, "pass", set(), threading.Lock()
        self.bytes, self.leaks, self.cuts = 0, 0, 0
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(client,), daemon=True).start()

    @staticmethod
    def _reset(s):
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        s.close()

    def _serve(self, client):
        if self.mode == "down":
            return self._reset(client)
        try:
            hub = socket.create_connection(("127.0.0.1", self.target), timeout=5)
            hub.settimeout(None)
        except OSError:
            return self._reset(client)
        pair = (client, hub)
        with self.lock:
            self.conns.add(pair)
        for source, sink, up in ((client, hub, True), (hub, client, False)):
            threading.Thread(target=self._pump, args=(source, sink, up, pair), daemon=True).start()

    def _pump(self, source, sink, up, pair):
        try:
            while data := source.recv(65536):
                self.bytes += len(data)
                self.leaks += sum(m in data for m in MARKERS)
                while self.mode == "stall":
                    time.sleep(0.02)
                if self.mode == "mute" and not up:
                    continue
                sink.sendall(data)
        except OSError:
            pass
        self._drop(pair)

    def _drop(self, pair):
        with self.lock:
            self.conns.discard(pair)
        for s in pair:
            self._reset(s)

    def cut(self):
        with self.lock:
            pairs = list(self.conns)
        self.cuts += len(pairs)
        for pair in pairs:
            self._drop(pair)


class Run:
    def __init__(self, args):
        self.args, self.checks, self.metrics = args, [], {}
        self.probes = args.probe if isinstance(args.probe, list) else [args.probe]
        self.launches = {}
        self.root = Path(tempfile.mkdtemp(prefix="amai-e23-"))
        self.short = Path(tempfile.mkdtemp(prefix="amai-e23-", dir="/tmp"))
        self.data, self.home, self.sock = self.root / "hub", self.root / "home", self.short / "h.sock"
        self.home.mkdir()
        (self.root / "hub.toml").write_text("")
        with socket.create_server(("127.0.0.1", 0)) as s:
            self.port = s.getsockname()[1]
        self.hub_address = f"127.0.0.1:{self.port}"
        keep = {k: v for k, v in os.environ.items() if k in ("PATH", "TMPDIR", "TZ", "LANG")}
        # HOME 换到临时目录、凭据用文件：测试进程够不到日常实例的数据与钥匙串。
        self.env = keep | {"HOME": str(self.home), "AMAI_HUB_SECRETS": "file", "AMAI_HUB_BACKUP_DIR": "off"}
        self.hub, self.children = None, []
        self.base = int(time.time()) - 2 * 86400
        self.proxies = {t: Proxy(self.port) for t in "AB"}
        self.addresses = {t: f"127.0.0.1:{p.port}" for t, p in self.proxies.items()}

    def check(self, name, ok, detail=""):
        self.checks.append({"check": name, "ok": bool(ok), "detail": str(detail)})
        print(f"  {'✓' if ok else '✗'} {name}{f'（{detail}）' if detail != '' else ''}", flush=True)

    def probe(self, directory=""):
        """这一次用哪个实现。两台设备从不同的一个开始。"""
        turn = self.launches.get(directory, int(directory.startswith("B")))
        self.launches[directory] = turn + 1
        return self.probes[turn % len(self.probes)]

    def common(self):
        return ["--config", str(self.root / "hub.toml"), "--data-dir", str(self.data), "--socket", str(self.sock)]

    def start_hub(self):
        log = open(self.root / "hub.log", "ab")
        self.hub = subprocess.Popen(
            [self.args.hub, "serve", *self.common(), "--listen", f"127.0.0.1:{self.port}", "--memory-generation=off",
             "--mcp-listen", "off", "--exit-with-parent"], env=self.env, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        deadline = time.time() + 30
        while time.time() < deadline:
            if self.hub.poll() is not None:
                break
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
                return
            except OSError:
                time.sleep(0.03)
        raise SystemExit("hub did not start:\n" + (self.root / "hub.log").read_text()[-2000:])

    def kill_hub(self):
        self.hub.kill()
        self.hub.wait()

    def cli(self, *command):
        done = subprocess.run([self.args.hub, *command, *self.common()], env=self.env, capture_output=True, text=True)
        return json.loads(done.stdout) if done.stdout else {"error": done.stderr}

    def invite(self):
        return self.cli("pair", "--roles", "sensor", "--json")

    def pair(self, directory, invitation, address, name):
        return subprocess.run(
            [self.probe(directory), "pair", "--dir", str(self.root / directory), "--address", address, "--name", name, "--call-timeout", "5"],
            input=json.dumps(invitation), env=self.env, capture_output=True, text=True)

    def node(self, tag, through, *extra, directory=None):
        p = subprocess.Popen(
            [self.probe(directory or tag), "run", "--dir", str(self.root / (directory or tag)), "--tag", tag, "--base", str(self.base),
             "--through", str(through), "--timeout", "60", *extra], env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.children.append(p)
        return p

    @staticmethod
    def finish(p, timeout=90):
        out, err = p.communicate(timeout=timeout)
        if p.returncode != 0:
            raise RuntimeError(f"node exited {p.returncode}: {err} {out}")
        return json.loads(out.strip().splitlines()[-1])

    def query(self, sql, *parameters):
        db = sqlite3.connect(f"file:{self.data / 'amai.sqlite'}?mode=ro", uri=True)
        try:
            return db.execute(sql, parameters).fetchall()
        finally:
            db.close()

    def count(self, tag):
        return self.query("SELECT COUNT(*) FROM capture WHERE device_id = ?", self.devices[tag])[0][0]

    def disconnect(self, *tags):
        for tag in tags:
            self.proxies[tag].mode = "down"
            self.proxies[tag].cut()

    def reconnect(self, tag):
        self.proxies[tag].mode = "pass"

    def isolation(self, nodes):
        listening = subprocess.run(["lsof", "-nP", "-a", "-p", str(self.hub.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], capture_output=True, text=True).stdout
        self.check("Hub 只监听回环地址", listening.count("\nn") == 1 and f"n127.0.0.1:{self.port}" in listening)
        files = subprocess.run(["lsof", "-Fn", "-p", ",".join(str(p.pid) for p in [self.hub, *nodes.values()])], capture_output=True, text=True).stdout
        self.check("测试进程没有打开日常实例的文件", "Application Support/Amai" not in files and "/.amai" not in files)

    def identity_mode(self, tag):
        return oct((self.root / tag / "identity.json").stat().st_mode & 0o777)

    # MARK: 阶段

    def pairing(self):
        self.devices = {}
        # 冒充的 Hub：自己的证书，等着看有没有应用数据送来。
        key, cert = self.root / "mitm-key.pem", self.root / "mitm-cert.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "1",
                        "-subj", "/CN=amai-hub", "-keyout", key, "-out", cert], check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        listener, got = socket.create_server(("127.0.0.1", 0)), []

        def impostor():
            while True:
                raw, _ = listener.accept()
                try:
                    with context.wrap_socket(raw, server_side=True) as s:
                        got.append(s.recv(4096))
                except OSError:
                    got.append(b"")
        threading.Thread(target=impostor, daemon=True).start()

        first = self.invite()
        refused = self.pair("mitm", first, f"127.0.0.1:{listener.getsockname()[1]}", "mitm")
        # Swift 版与 Rust 版的说法不同，都是"证书不是配对时的那张"。
        mismatch = any(words in refused.stderr for words in ("指纹", "another certificate"))
        self.check("冒充的 Hub（另一张证书）被拒绝，没有收到任何应用数据", refused.returncode != 0 and mismatch and not any(got),
                   refused.stderr.strip())
        for tag, invitation in (("A", first), ("B", self.invite())):
            done = self.pair(tag, invitation, self.addresses[tag], f"node-{tag}")
            if done.returncode != 0:
                raise RuntimeError(done.stderr)
            self.devices[tag] = json.loads(done.stdout)["device_id"]
            self.metrics.setdefault("clock_offset_seconds", {})[tag] = json.loads(done.stdout)["clock_offset_seconds"]
        self.check("两个 Node 各自配对，设备身份不同", len(set(self.devices.values())) == 2, self.devices)
        again = self.pair("reuse", first, self.hub_address, "reuse")
        self.check("用过的配对码不能再用", again.returncode != 0 and "permission_denied" in again.stderr)
        rows = self.query("SELECT id, roles, length(public_key) FROM device WHERE id != 'local'")
        self.check("Hub 只登记了这两台设备，角色只有 sensor", sorted(rows) == sorted((d, "sensor", 65) for d in self.devices.values()))
        modes = {self.identity_mode(t) for t in "AB"}
        self.check("设备私钥文件只有本人可读", modes == {"0o600"})

    def both(self, through, *extra):
        return {t: self.node(t, through, *extra) for t in "AB"}

    def concurrent(self, n):
        started = time.time()
        nodes = self.both(n, "--interval-ms", "0")
        self.isolation(nodes)
        result = {t: self.finish(p) for t, p in nodes.items()}
        elapsed = time.time() - started
        self.metrics["concurrent"] = {"batches": 2 * n, "seconds": round(elapsed, 2), "nodes": result}
        self.check("并发上传全部到达", all(self.count(t) == n for t in "AB"), f"2×{n} 批，{elapsed:.1f} 秒")

    def interruptions(self, n):
        nodes = self.both(n, "--interval-ms", "25", "--call-timeout", "2")
        rng = random.Random(23)
        while any(p.poll() is None for p in nodes.values()) and self.proxies["A"].cuts < 12:
            time.sleep(rng.uniform(0.1, 0.3))
            # 单数次只断开已有的连接（客户端立即重连）；双数次断开之后一段时间也连不上（上传失败，退避重试）。
            if self.proxies["A"].cuts % 2:
                self.proxies["A"].mode = "down"
            self.proxies["A"].cut()
            time.sleep(0.15)
            self.proxies["A"].mode = "pass"
        self.proxies["B"].mode = "stall"
        time.sleep(3)
        self.proxies["B"].mode = "pass"
        result = {t: self.finish(p) for t, p in nodes.items()}
        self.metrics["interruptions"] = {"cuts": self.proxies["A"].cuts, "nodes": result}
        self.check("反复断线（A）与网络停住 3 秒（B）之后自动恢复", all(self.count(t) == n for t in "AB") and all(r["failures"] > 0 for r in result.values()),
                   f"A 断 {self.proxies['A'].cuts} 次；上传失败后重试 A {result['A']['failures']} 次、B {result['B']['failures']} 次")

    def lost_responses(self, n):
        nodes = self.both(n, "--interval-ms", "25", "--call-timeout", "2")
        for _ in range(10):
            time.sleep(0.15)
            for p in self.proxies.values():
                p.mode = "mute"
            time.sleep(0.12)
            for p in self.proxies.values():
                p.cut()
                p.mode = "pass"
        result = {t: self.finish(p) for t, p in nodes.items()}
        self.metrics["lost_responses"] = result
        self.check("Hub 已保存但响应丢失：重发后判为重复，不多不少", all(self.count(t) == n for t in "AB") and sum(r["duplicates"] for r in result.values()) > 0,
                   f"重复 A {result['A']['duplicates']}、B {result['B']['duplicates']}")

    def hub_crash(self, n):
        nodes = self.both(n, "--interval-ms", "25", "--call-timeout", "2")
        for _ in range(3):
            time.sleep(0.7)
            self.kill_hub()
            time.sleep(0.3)
            self.start_hub()
        result = {t: self.finish(p) for t, p in nodes.items()}
        self.metrics["hub_crash"] = result
        self.check("Hub 在上传途中被 kill -9 三次，重启后两台设备用原来的身份续传", all(self.count(t) == n for t in "AB") and all(r["failures"] > 0 for r in result.values()))

    def offline(self, before, n):
        self.disconnect("A", "B")
        b = self.node("B", n, "--interval-ms", "5", "--no-wait")
        kills = 0
        for _ in range(3):
            a = self.node("A", n, "--interval-ms", "15", "--no-wait")
            time.sleep(0.5)
            if a.poll() is None:
                a.kill()
                kills += 1
            a.wait()
        a = self.node("A", n, "--interval-ms", "0", "--no-wait")
        waiting = {"A": self.finish(a)["records"], "B": self.finish(b)["records"]}
        self.check("离线期间照常写进发件箱，Hub 没有新数据", all(waiting[t] >= n - before and self.count(t) == before for t in "AB"), f"积压 {waiting}")
        self.check("产生数据途中 Node 被 kill -9，发件箱没有损坏", kills > 0 and not any(self.root.glob("A/outbox.unreadable-*")), f"{kills} 次")
        # 上传之前的发件箱留两份，之后重放。
        for copy in ("A-copy", "A-new-stream", "A-before-erase"):
            shutil.copytree(self.root / "A", self.root / copy)
        self.reconnect("B")
        self.finish(self.node("B", n))
        self.check("一台恢复、另一台仍离线：互不影响", self.count("B") == n and self.count("A") == before)
        self.reconnect("A")
        late = self.finish(self.node("A", n))
        self.metrics["offline"] = {"waiting": waiting, "node_kills": kills, "backfill_A": late}
        self.check("晚恢复的一台补传全部积压", self.count("A") == n and late["records"] == 0)

    def snapshot(self):
        """记录的内容（不含发件流：换新流重放时本来就会多一个流）。"""
        tables = ["capture", "observation", "context", "block", "content", "content_block", "blob", "gap", "ingest_stream_arrival"]
        return hashlib.sha256(repr({t: self.query(f"SELECT * FROM {t} ORDER BY 1, 2") for t in tables}).encode()).hexdigest()

    def replay(self, n):
        # 一、同一个流（设备从备份恢复了旧的发件箱）：第一批的回复带着连续确认水位，其余的不必再发。
        before = self.snapshot()
        same = self.finish(self.node("A", n, directory="A-copy"))
        self.check("旧发件箱在原来的流上重放：判为重复，按水位清空，数据库逐行不变",
                   same["stored"] == 0 and same["duplicates"] > 0 and same["records"] == 0 and self.snapshot() == before, f"重发 {same['duplicates']} 条后清空")
        # 二、换一个新的流：没有水位可依据，每一条都要靠批次标识判重。
        waiting = self.new_stream("A-new-stream", "mac-replayed")
        new = self.finish(self.node("A", n, directory="A-new-stream"))
        self.metrics["replay"] = {"same_stream": same, "new_stream": new}
        self.check("旧发件箱在新的流上重放：每一条都按批次标识判为重复，数据库逐行不变",
                   new["stored"] == 0 and new["duplicates"] >= waiting and self.snapshot() == before, f"{new['duplicates']}/{waiting} 条")

    def new_stream(self, directory, stream):
        """把一份停着的发件箱换到新的流上，返回待发的记录数。"""
        db = sqlite3.connect(self.root / directory / "outbox" / "outbox.sqlite")
        waiting = db.execute("SELECT COUNT(*) FROM record").fetchone()[0]
        db.execute("UPDATE meta SET value = ? WHERE key = 'stream_id'", (stream,))
        # 新流的序号从 1 开始连续（发件箱里现在的序号接在之前的后面）。
        first = db.execute("SELECT MIN(seq) FROM record").fetchone()[0]
        db.execute("PRAGMA defer_foreign_keys = ON")
        for table in ("record_blob", "record"):
            for (seq,) in db.execute(f"SELECT DISTINCT seq FROM {table} ORDER BY seq").fetchall():
                db.execute(f"UPDATE {table} SET seq = ?{', last_seq = ?' if table == 'record' else ''} WHERE seq = ?",
                           (seq - first + 1, *([seq - first + 1] if table == "record" else []), seq))
        db.commit()
        db.close()
        return waiting

    def erase(self, before, n):
        """A 离线时删除自己的一段时间：一半已经在 Hub 上，一半还在发件箱里。B 同一时间段的数据不动。"""
        half = (n - before) // 2
        self.erased = range(before - half + 1, before + half + 1)
        self.disconnect("A")
        self.finish(self.node("A", n, "--interval-ms", "0", "--no-wait"))
        state = json.loads(subprocess.run(
            [self.probe("A"), "erase", "--dir", str(self.root / "A"), "--from", str(self.base + self.erased[0] - 0.5), "--to", str(self.base + self.erased[-1] + 0.5)],
            env=self.env, capture_output=True, text=True, check=True).stdout)
        self.finish(self.node("B", n))
        self.check("A 离线删除自己的一段时间：记为待执行，Hub 上还没有变化；B 照常上传",
                   state["pending_erases"] == 1 and self.count("A") == before and self.count("B") == n)
        self.kill_hub()
        self.start_hub()
        self.reconnect("A")
        done = self.finish(self.node("A", n))
        inside = "SELECT COUNT(*) FROM capture WHERE device_id = ? AND wall_time BETWEEN ? AND ?"
        window = (self.base + self.erased[0], self.base + self.erased[-1])
        left = {t: self.query(inside, self.devices[t], *window)[0][0] for t in "AB"}
        self.check("恢复之后先在 Hub 上删除再补传：A 这段时间一条不剩，其余补齐，上传没有停住",
                   done["hub_erases"] == 1 and done["pending_erases"] == 0 and done["records"] == 0 and left["A"] == 0 and self.count("A") == n - len(self.erased),
                   f"删除 {len(self.erased)} 批，其中 {half} 批已在 Hub 上")
        self.check("B 同一时间段的数据一条不少，也没有收到这条墓碑", left["B"] == len(self.erased) and self.count("B") == n and
                   self.query("SELECT device_id FROM tombstone") == [(self.devices["A"],)] and
                   self.query("SELECT tombstone_acked FROM device WHERE id = ?", self.devices["B"]) == [(0,)])
        # 删除之前的发件箱（设备从备份恢复）换到新的流上重放：Hub 上已经没有这些批次可以判重，只能靠墓碑挡住。
        self.new_stream("A-before-erase", "mac-replayed-after-erase")
        captures = "SELECT id FROM capture ORDER BY id"
        rows = self.query(captures)
        replayed = self.finish(self.node("A", before, directory="A-before-erase"))
        self.metrics["erase"] = {"after_offline": done, "replay_of_erased": replayed}
        self.check("删除之前的发件箱重放：被删的数据没有重新出现", replayed["stored"] == 0 and replayed["records"] == 0 and self.query(captures) == rows,
                   f"重复 {replayed['duplicates']}，被墓碑挡住 {replayed['dropped_by_tombstone']}")

    def integrity(self, n):
        doctor = self.cli("doctor", "--json")
        self.check("Hub 的完整性检查没有问题", doctor.get("integrity_problems") == [], doctor.get("integrity_problems", doctor))
        self.hub.terminate()
        self.check("Hub 正常退出", self.hub.wait(timeout=30) == 0)
        self.check("SQLite 完整性与外键", self.query("PRAGMA integrity_check") == [("ok",)] and not self.query("PRAGMA foreign_key_check"))
        captures = {r[0].upper(): r[1:] for r in self.query("SELECT id, device_id, wall_time FROM capture")}
        observations = {r[0].upper(): r[1:] for r in self.query(
            """SELECT o.id, o.capture_id, o.device_id, c.window_title, o.text_content_id, o.image_state, b.path
               FROM observation o JOIN context c ON c.id = o.context_id LEFT JOIN blob b ON b.id = o.image_blob_id""")}
        texts = {}
        for content, text in self.query("SELECT cb.content_id, b.text FROM content_block cb JOIN block b ON b.id = cb.block_id ORDER BY cb.content_id, cb.ordinal"):
            texts.setdefault(content, []).append(text)
        blobs = {p.relative_to(self.data).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in self.data.rglob("*") if p.is_file() and "blobs" in p.parts}
        by_name = {k.split("blobs/", 1)[1]: v for k, v in blobs.items()}
        wrong, gone, kept, expected_batches, expected_surfaces, images = [], set(), set(), 0, 0, 0
        for tag in "AB":
            sealed = {}
            for line in (self.root / tag / "images.jsonl").read_text().splitlines():
                entry = json.loads(line)
                sealed.setdefault(entry["surface"], set()).add(entry["sha256"])
            out = subprocess.run([self.probe(), "expect", "--tag", tag, "--base", str(self.base), "--through", str(n)], env=self.env, capture_output=True, text=True, check=True).stdout
            for number, batch in enumerate(map(json.loads, out.splitlines()), 1):
                if tag == "A" and number in self.erased:
                    if batch["batch"] in captures or any(s["id"] in observations for s in batch["surfaces"]):
                        wrong.append(("erased batch is back", batch["batch"]))
                    gone.update(*(sealed.get(s["id"], set()) for s in batch["surfaces"]))
                    continue
                kept.update(*(sealed.get(s["id"], set()) for s in batch["surfaces"]))
                expected_batches += 1
                if captures.get(batch["batch"]) != (self.devices[tag], batch["wall_time"]):
                    wrong.append(("batch", tag, batch["batch"], captures.get(batch["batch"])))
                for surface in batch["surfaces"]:
                    expected_surfaces += 1
                    row = observations.get(surface["id"])
                    if row is None:
                        wrong.append(("missing surface", tag, surface["id"]))
                        continue
                    capture, device, title, content, state, path = row
                    got = texts.get(content, [])
                    same = len(got) == len(surface["lines"]) and all(SECRET not in g if SECRET in e else g == e for g, e in zip(got, surface["lines"]))
                    if capture.upper() != batch["batch"] or device != self.devices[tag] or title != surface["title"] or not same:
                        wrong.append(("content", tag, surface["id"], row, got))
                    if surface["image"]:
                        images += 1
                        actual = by_name.get(path.split("blobs/", 1)[-1]) if path else None
                        if actual not in sealed[surface["id"]]:
                            wrong.append(("image", tag, surface["id"], state, path))
        self.check("每一批、每个窗口恰好一份，设备、时间、标题、文字都对", not wrong and len(captures) == expected_batches and len(observations) == expected_surfaces,
                   wrong[:3] or f"{expected_batches} 批、{expected_surfaces} 个窗口")
        self.check("每张图像的字节与设备封装的一致", images > 0 and not any(w[0] == "image" for w in wrong), f"{images} 张")
        # 合成的画面会重复（两台共有的、种子取模后相同的）：只查没有别的批次在用的。
        only = gone - kept
        leftover = only & set(blobs.values())
        erased_text = [m for m in self.erased if self.query("SELECT 1 FROM block WHERE text = ?", f"only on node A: walrus {m}")]
        self.check("被删批次独有的文字与图像文件都不在了", only and not leftover and not erased_text, leftover or erased_text[:3] or f"{len(only)} 张")
        shared = self.query("SELECT COUNT(*), COUNT(DISTINCT text) FROM block WHERE text LIKE 'shared page %'")[0]
        self.check("两台设备相同的文字只存一份", shared == (n // 4, n // 4), shared)
        for tag in "AB":
            state = json.loads(subprocess.run([self.probe(tag), "status", "--dir", str(self.root / tag)], env=self.env, capture_output=True, text=True, check=True).stdout)
            streams = self.query("SELECT id, acked_seq FROM ingest_stream WHERE device_id = ? AND id NOT LIKE 'mac-replayed%'", self.devices[tag])
            self.check(f"{tag} 的确认水位等于最后一个序号，发件箱空，没有死信与缺口{'（用户删除的除外）' if tag == 'A' else ''}",
                       streams == [(state["stream_id"], state["last_seq"])] and not (state["records"] or state["blobs"] or state["dead_letters"] or (state["gaps"] and tag != "A")),
                       f"序号 {state['last_seq']}")
        self.check("没有悬着的乱序区间；缺口只有 A 的用户删除", self.query("SELECT COUNT(*) FROM ingest_stream_arrival") == [(0,)] and
                   set(self.query("SELECT DISTINCT device_id, reason FROM gap")) <= {(self.devices["A"], "erased")})
        raw = [p for p in self.root.rglob("*") if p.is_file() and SECRET.encode() in p.read_bytes()]
        self.check("假凭据没有出现在发件箱、数据库与日志里", not raw, raw)
        log = (self.root / "hub.log").read_bytes()
        self.check("Hub 日志没有屏幕内容", b"walrus" not in log and b"shared page" not in log)
        if self.proxies:
            self.check("线路上没有明文", sum(p.leaks for p in self.proxies.values()) == 0, f"检查 {sum(p.bytes for p in self.proxies.values()) / 1e6:.1f} MB")

    def revoke(self, before, n):
        """上传途中吊销 A：它停在已送到的地方，B 照常传完；Hub 重启之后仍然如此。"""
        self.start_hub()
        first = self.count("A")  # A 删除过一段，比产生的少
        nodes = self.both(n, "--interval-ms", "25", "--timeout", "10")
        deadline = time.time() + 10
        while self.count("A") < first + (n - before) // 4 and time.time() < deadline:
            time.sleep(0.02)
        revoked = self.cli("devices", "revoke", self.devices["A"], "--json")
        at = self.count("A")
        b = self.finish(nodes["B"])
        out, err = nodes["A"].communicate(timeout=30)
        a = json.loads(out.strip().splitlines()[-1])
        self.metrics["revoke"] = {"A": a, "B": b}
        self.check("上传途中吊销 A：立即停止，没有送到的留在它自己的发件箱里", revoked.get("revoked_at") and nodes["A"].returncode == 1 and
                   first < at < first + n - before and self.count("A") == at and a["records"] > 0 and a["dead_letters"] == 0 and "unauthenticated" in a["last_failure"],
                   f"已送到 {at - first} 批，剩 {a['records']} 批；{a['last_failure']}")
        self.check("B 不受影响，全部传完", self.count("B") == n and b["records"] == 0 and b["failures"] == 0)
        self.kill_hub()
        self.start_hub()
        again = self.node("A", n, "--interval-ms", "0", "--timeout", "2")
        again.communicate(timeout=30)
        self.finish(self.node("B", n + 5))
        listed = {d["id"]: "revoked_at" in d for d in self.cli("devices", "list", "--json")}
        self.check("Hub 重启之后 A 仍然被拒绝，它已上报的数据保留；B 重新登录并继续上传",
                   again.returncode == 1 and self.count("A") == at and self.count("B") == n + 5 and
                   listed == {"local": False, self.devices["A"]: True, self.devices["B"]: False})
        paired = self.pair("A2", self.invite(), self.hub_address, "node-A2")
        self.check("同一台机器用新的配对码重新配对，得到新的身份", paired.returncode == 0 and json.loads(paired.stdout)["device_id"] not in self.devices.values())

    def phases(self):
        n = self.args.batches
        self.total = 6 * n
        return [("配对与身份", self.pairing), ("并发上传", lambda: self.concurrent(n)), ("断线重连", lambda: self.interruptions(2 * n)),
                ("响应丢失", lambda: self.lost_responses(3 * n)), ("Hub 崩溃", lambda: self.hub_crash(4 * n)),
                ("离线补传", lambda: self.offline(4 * n, 5 * n)), ("幂等", lambda: self.replay(5 * n)),
                ("删除", lambda: self.erase(5 * n, 6 * n)), ("数据完整性", lambda: self.integrity(6 * n)),
                ("吊销", lambda: self.revoke(6 * n, 7 * n))]

    def clean(self, keep):
        if keep:
            print(f"数据留在 {self.root}")
        else:
            shutil.rmtree(self.root)
        shutil.rmtree(self.short)

    def run(self):
        phases = self.phases()
        started, failure = time.time(), None
        try:
            self.start_hub()
            for name, phase in phases:
                at = time.time()
                print(f"→ {name}", flush=True)
                phase()
                self.metrics.setdefault("phase_seconds", {})[name] = round(time.time() - at, 1)
        except Exception as error:  # 后面的阶段依赖前面的：停在这里，如实记为失败。
            failure = repr(error)
            self.check(f"阶段没有做完：{name}", False, failure)
        finally:
            for p in [*self.children, self.hub]:
                if p and p.poll() is None:
                    p.kill()
                    p.wait()
        passed = all(c["ok"] for c in self.checks)
        result = {"passed": passed, "seconds": round(time.time() - started, 1), "batches_per_node": self.total, "checks": self.checks, "metrics": self.metrics}
        if self.args.out:
            Path(self.args.out).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
        print(f"{'通过' if passed else '失败'}：{sum(c['ok'] for c in self.checks)}/{len(self.checks)}，{result['seconds']} 秒")
        self.clean(self.args.keep or not passed)
        return 0 if passed else 1


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--hub", required=True)
    parser.add_argument("--probe", required=True, action="append", help="可以给两次：同一个目录每启动一次换一个实现")
    parser.add_argument("--batches", type=int, default=120)
    parser.add_argument("--out")
    parser.add_argument("--keep", action="store_true")
    sys.exit(Run(parser.parse_args()).run())
