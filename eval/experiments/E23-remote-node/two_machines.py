#!/usr/bin/env python3
"""E23 的双机验收：隔离的 Hub 与 Node B 在另一台 Mac 上，Node A 在这台上，经真实的网络直接连接（README.md）。

另一台只需要能用密钥 SSH 登录、装着 macOS 自带的命令；程序从这台拷过去，全部放在它主目录下一个临时目录里，结束后删掉。
核对的逻辑与 run.py 相同，换掉的只有"在哪台机器上起进程"与"怎样断网"：断网是真的关掉另一台的 Wi-Fi（自动恢复）。

  python3 two_machines.py --ssh <主机> --address <另一台的 IP> --hub <amai-hub> --probe <amai-node-probe> [--batches 200] [--out result.json]
  python3 two_machines.py … --soak-minutes 18     只做配对与长时间上传（跨过 15 分钟的令牌有效期）
"""
import argparse, hashlib, json, random, shlex, shutil, signal, socket, sqlite3, subprocess, sys, time
from pathlib import Path

from run import Run


class Remote:
    """另一台 Mac 上的命令与进程。连接会随着断网断开，所以进程一律脱离 SSH 运行，结果写在文件里。"""

    def __init__(self, host, control):
        self.options = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=2",
                        "-o", "ControlMaster=auto", "-o", f"ControlPath={control}", "-o", "ControlPersist=60"]
        self.host = host

    def sh(self, script, input=None, check=True, timeout=60):
        done = subprocess.run(["ssh", *self.options, self.host, script], input=input, capture_output=True, timeout=timeout)
        if check and done.returncode != 0:
            raise RuntimeError(f"remote exited {done.returncode}: {done.stderr.decode()[-400:]}")
        return done

    def text(self, script):
        return self.sh(script).stdout.decode().strip()

    def close(self):
        subprocess.run(["ssh", *self.options, "-O", "exit", self.host], capture_output=True)


class RemoteProcess:
    """够用的 Popen：poll / wait / kill / terminate / communicate。"""

    def __init__(self, remote, root, command):
        self.remote, self.returncode = remote, None
        runner = '"$@" >"$0/out" 2>"$0/err" </dev/null & echo $! >"$0/pid"; wait $!; echo $? >"$0/rc"'
        self.directory, pid = remote.text(
            f'd=$(mktemp -d {root}/run.XXXXXX); (nohup sh -c {shlex.quote(runner)} "$d" {command} >/dev/null 2>&1 &); '
            f'while [ ! -s "$d/pid" ]; do sleep 0.02; done; echo "$d" $(cat "$d/pid")').split()
        self.pid = int(pid)

    def poll(self):
        if self.returncode is None:
            try:
                code = self.remote.sh(f"cat {self.directory}/rc 2>/dev/null", check=False, timeout=15).stdout.strip()
            except subprocess.TimeoutExpired:
                code = b""  # 正在断网
            self.returncode = int(code) if code else None
        return self.returncode

    def wait(self, timeout=60):
        deadline = time.time() + timeout
        while self.poll() is None:
            if time.time() > deadline:
                raise subprocess.TimeoutExpired("remote process", timeout)
            time.sleep(0.1)
        return self.returncode

    def signal(self, name):
        self.remote.sh(f"kill -{name} {self.pid}", check=False)

    def kill(self):
        self.signal("KILL")

    def terminate(self):
        self.signal("TERM")

    def communicate(self, timeout=60):
        self.wait(timeout)
        return tuple(self.remote.sh(f"cat {self.directory}/{f}").stdout.decode() for f in ("out", "err"))


class TwoMachines(Run):
    def __init__(self, args):
        super().__init__(args)
        self.proxies = {}
        self.remote = Remote(args.ssh, self.short / "ssh")
        self.far = self.remote.text('mktemp -d "$HOME/amai-e23.XXXXXX"')
        self.remote.sh(f"mkdir {self.far}/home {self.far}/tmp && : > {self.far}/hub.toml")
        self.programs = {}
        for name, path in (("hub", args.hub), ("probe", args.probe)):
            data = Path(path).read_bytes()
            self.programs[name] = f"{self.far}/amai-{name}"
            self.remote.sh(f"cat > {self.programs[name]} && chmod 700 {self.programs[name]}", input=data, timeout=300)
            if self.remote.text(f"shasum -a 256 {self.programs[name]}").split()[0] != hashlib.sha256(data).hexdigest():
                raise SystemExit("the copied program differs")
        rng = random.Random()
        while True:
            self.port = rng.randrange(20000, 45000)
            if not self.remote.sh(f"/usr/sbin/lsof -nP -iTCP:{self.port}", check=False).stdout:
                break
        self.hub_address = f"{args.address}:{self.port}"
        self.addresses = {t: self.hub_address for t in "AB"}
        self.mirrored = False

    def far_command(self, *command):
        # 环境从空的开始：HOME 在临时目录，凭据用文件，够不到那台机器上的任何 Amai 数据与钥匙串。
        env = [f"HOME={self.far}/home", f"TMPDIR={self.far}/tmp", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "AMAI_HUB_SECRETS=file", "AMAI_HUB_BACKUP_DIR=off"]
        return shlex.join(["/usr/bin/env", "-i", *env, *command])

    def common(self):
        return ["--config", f"{self.far}/hub.toml", "--data-dir", f"{self.far}/hub", "--socket", f"{self.far}/h.sock"]

    def start_hub(self):
        self.mirrored = False
        serve = [self.programs["hub"], "serve", *self.common(), "--listen", self.hub_address, "--memory-generation=off", "--mcp-listen", "off"]
        self.hub = RemoteProcess(self.remote, self.far, self.far_command("/bin/sh", "-c", 'log=$0; exec "$@" >>"$log" 2>&1', f"{self.far}/hub.log", *serve))
        deadline = time.time() + 30
        while time.time() < deadline:
            if self.reachable():
                return
            if self.hub.poll() is not None:
                break
            time.sleep(0.03)
        raise SystemExit("hub did not start:\n" + self.remote.text(f"tail -c 2000 {self.far}/hub.log"))

    def reachable(self, timeout=1):
        try:
            socket.create_connection((self.args.address, self.port), timeout=timeout).close()
            return True
        except OSError:
            return False

    def cli(self, *command):
        done = self.remote.sh(self.far_command(self.programs["hub"], *command, *self.common()), check=False)
        return json.loads(done.stdout) if done.stdout else {"error": done.stderr.decode()}

    def pair(self, directory, invitation, address, name):
        if directory != "B":
            return super().pair(directory, invitation, address, name)
        done = self.remote.sh(self.far_command(self.programs["probe"], "pair", "--dir", f"{self.far}/B", "--address", address, "--name", name),
                              input=json.dumps(invitation).encode(), check=False)
        return subprocess.CompletedProcess([], done.returncode, done.stdout.decode(), done.stderr.decode())

    def node(self, tag, through, *extra, directory=None):
        if tag == "A":
            return super().node(tag, through, *extra, directory=directory)
        p = RemoteProcess(self.remote, self.far, self.far_command(
            self.programs["probe"], "run", "--dir", f"{self.far}/B", "--tag", tag, "--base", str(self.base), "--through", str(through), "--timeout", "60", *extra))
        self.children.append(p)
        return p

    def identity_mode(self, tag):
        return super().identity_mode(tag) if tag == "A" else "0o" + self.remote.text(f"stat -f %Lp {self.far}/B/identity.json")

    def query(self, sql, *parameters):
        """Hub 停着时把它的数据目录整个取回来查；运行时取一份一致的副本。"""
        copy = self.root / "live.sqlite"
        if self.hub.poll() is None:
            self.remote.sh(f"rm -f {self.far}/live.sqlite; sqlite3 -readonly {self.far}/hub/amai.sqlite \".backup '{self.far}/live.sqlite'\"")
            copy.write_bytes(self.remote.sh(f"cat {self.far}/live.sqlite").stdout)
        else:
            self.mirror()
            copy = self.data / "amai.sqlite"
        db = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
        try:
            return db.execute(sql, parameters).fetchall()
        finally:
            db.close()

    def mirror(self):
        if self.mirrored:
            return
        shell = shlex.join(["ssh", *self.remote.options])
        for name in ("hub", "B", "hub.log"):
            subprocess.run(["rsync", "-a", "--delete", "--exclude", "*.sock", "-e", shell, f"{self.args.ssh}:{self.far}/{name}", str(self.root)], check=True, capture_output=True)
        self.mirrored = True

    def count(self, tag):
        return int(self.remote.text(f"sqlite3 -readonly {self.far}/hub/amai.sqlite \"SELECT COUNT(*) FROM capture WHERE device_id = '{self.devices[tag]}'\""))

    def disconnect(self, *tags):
        self.readdress(tags, "127.0.0.1:1")

    def reconnect(self, tag):
        self.readdress([tag], self.hub_address)

    def readdress(self, tags, address):
        """单独让一台连不上：把它（与它的副本）记下的 Hub 地址换成一个没人监听的。真实的断网在 wifi_outage。"""
        for tag in tags:
            if tag == "B":
                self.remote.sh(f"sed -i '' -E 's/(\"address\" *: *\")[^\"]*/\\1{address}/' {self.far}/B/connection.json")
                continue
            for file in self.root.glob(f"{tag}*/connection.json"):
                file.write_text(json.dumps(json.loads(file.read_text()) | {"address": address}))

    def isolation(self, nodes):
        # 从 Hub 一侧看连接：Node 用 Network.framework，它的连接在 lsof 里不一定看得到。先查：A 很快就传完。
        with socket.create_connection((self.args.address, self.port), timeout=5) as probe:
            here = probe.getsockname()[0]
        peers, deadline = "", time.time() + 5
        while f"->{here}:" not in peers and time.time() < deadline and nodes["A"].poll() is None:
            peers = self.remote.sh(f"/usr/sbin/lsof -nP -a -p {self.hub.pid} -iTCP -sTCP:ESTABLISHED -Fn", check=False).stdout.decode()
        listening = self.remote.text(f"/usr/sbin/lsof -nP -a -p {self.hub.pid} -iTCP -sTCP:LISTEN -Fn")
        self.check("Hub 只监听指定的那一个地址", [l for l in listening.splitlines() if l.startswith("n")] == [f"n{self.hub_address}"])
        files = self.remote.text(f"/usr/sbin/lsof -Fn -p {self.hub.pid},{nodes['B'].pid}")
        files += subprocess.run(["lsof", "-Fn", "-p", str(nodes["A"].pid)], capture_output=True, text=True).stdout
        self.check("两台上的测试进程都没有打开 Amai 的正式数据", "Application Support/Amai" not in files and "/.amai" not in files)
        self.check("Hub 看到 A 从这台机器的地址直接连接（没有经过代理）", f"{self.hub_address}->{here}:" in peers)

    # MARK: 双机才有的阶段

    def wifi_outage(self, n):
        """上传途中关掉另一台的 Wi-Fi。恢复由它自己的一个脱离 SSH 的脚本执行，并多次重试。"""
        # 断开短于请求超时（30 秒）时，TCP 会自己接上，不一定有失败的请求：次数只记录，不作为条件。
        off = self.args.outage_seconds
        nodes = self.both(n, "--interval-ms", "250", "--timeout", "240")
        self.remote.sh("(nohup sh -c " + shlex.quote(
            f"sleep 5; /usr/sbin/networksetup -setairportpower {self.args.wifi} off; sleep {off}; "
            f"for i in 1 2 3 4 5 6; do /usr/sbin/networksetup -setairportpower {self.args.wifi} on; sleep 5; done") + " >/dev/null 2>&1 &)")
        started, down, backlog = time.time(), [], 0
        while time.time() - started < off + 150:
            at = time.time()
            if not self.reachable():
                down.append(at)
                db = sqlite3.connect(f"file:{self.root / 'A' / 'outbox' / 'outbox.sqlite'}?mode=ro", uri=True, timeout=5)
                backlog = max(backlog, db.execute("SELECT COUNT(*) FROM record").fetchone()[0])
                db.close()
            elif down and at - down[-1] > 3:
                break
            time.sleep(0.5)
        self.remote.close()
        result = {t: self.finish(p, timeout=300) for t, p in nodes.items()}
        outage = round(down[-1] - down[0], 1) if down else 0
        self.metrics["wifi_outage"] = {"unreachable_seconds": outage, "max_backlog_A": backlog, "nodes": result}
        self.check("Hub 那台的 Wi-Fi 断开一段时间：A 积压、恢复后自动补齐", outage >= off * 0.8 and backlog > 0 and self.count("A") == n and result["A"]["records"] == 0,
                   f"连不上 {outage} 秒，最多积压 {backlog} 条，失败后重试 {result['A']['failures']} 次")
        self.check("与 Hub 同机的 B 在断网期间没有一次失败", self.count("B") == n and result["B"]["failures"] == 0)

    def suspended(self, n):
        """A 的进程停住一段时间再继续（对方看到的与合盖睡眠相似，但不等于真的睡眠）。"""
        nodes = self.both(n, "--interval-ms", "50", "--call-timeout", "10")
        time.sleep(3)
        nodes["A"].send_signal(signal.SIGSTOP)
        at = self.count("A")
        time.sleep(30)
        still = self.count("A")
        nodes["A"].send_signal(signal.SIGCONT)
        result = {t: self.finish(p) for t, p in nodes.items()}
        self.metrics["suspended"] = result
        self.check("A 的进程停住 30 秒再继续：自动接着传完", still - at <= 10 and at < n and all(self.count(t) == n for t in "AB"), f"停住时已送到 {at} 批")

    def soak(self, minutes):
        n = int(minutes * 60)
        login = "SELECT id, last_seen_at FROM device WHERE id != 'local'"
        self.finish(self.node("A", 1)), self.finish(self.node("B", 1))
        nodes = self.both(n, "--interval-ms", "1000", "--timeout", str(n + 300))
        time.sleep(5)
        first = dict(self.query(login))
        result = {t: self.finish(p, timeout=n + 400) for t, p in nodes.items()}
        last = dict(self.query(login))
        self.metrics["soak"] = {"minutes": minutes, "nodes": result, "login": {t: [first[self.devices[t]], last[self.devices[t]]] for t in "AB"}}
        self.check(f"连续上传 {minutes} 分钟，两台都越过令牌有效期并重新登录，没有丢批次", all(self.count(t) == n for t in "AB") and
                   all(first[d] != last[d] for d in self.devices.values()), {t: r["failures"] for t, r in result.items()})
        self.check("期间没有一次上传失败", all(r["failures"] == 0 for r in result.values()), {t: r["last_failure"] for t, r in result.items()})

    def phases(self):
        n, w = self.args.batches, self.args.outage_batches
        if self.args.soak_minutes:
            self.total = int(self.args.soak_minutes * 60)
            return [("配对与身份", self.pairing), ("长时间上传", lambda: self.soak(self.args.soak_minutes))]
        self.total = 5 * n + w
        return [("配对与身份", self.pairing), ("并发上传", lambda: self.concurrent(n)), ("Wi-Fi 断开", lambda: self.wifi_outage(n + w)),
                ("进程停住", lambda: self.suspended(2 * n + w)), ("Hub 崩溃", lambda: self.hub_crash(3 * n + w)),
                ("离线补传", lambda: self.offline(3 * n + w, 4 * n + w)), ("幂等", lambda: self.replay(4 * n + w)),
                ("删除", lambda: self.erase(4 * n + w, 5 * n + w)), ("数据完整性", lambda: self.integrity(5 * n + w)),
                ("吊销", lambda: self.revoke(5 * n + w, 6 * n + w))]

    def clean(self, keep):
        if keep:
            print(f"另一台的数据留在 {self.far}")
        else:
            assert "/amai-e23." in self.far
            self.remote.sh(f"rm -rf {self.far}")
        self.remote.close()
        super().clean(keep)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--ssh", required=True)
    parser.add_argument("--address", required=True)
    parser.add_argument("--hub", required=True)
    parser.add_argument("--probe", required=True)
    parser.add_argument("--wifi", default="en0")
    parser.add_argument("--batches", type=int, default=200)
    parser.add_argument("--outage-batches", type=int, default=400)
    parser.add_argument("--outage-seconds", type=int, default=60)
    parser.add_argument("--soak-minutes", type=float, default=0)
    parser.add_argument("--out")
    parser.add_argument("--keep", action="store_true")
    sys.exit(TwoMachines(parser.parse_args()).run())
