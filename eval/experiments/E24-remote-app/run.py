#!/usr/bin/env python3
"""E24：两台 Mac 上真实的 App 包，这台是 Hub，另一台连接它（README.md）。

  python3 run.py --app <.build/verify/Amai.app> --ssh <主机> --address <这台的地址> [--second-address <同一台的另一个地址>] [--out results.json]

先打包：AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh
      AMAI_VERIFY_BUNDLE_ID=com.amai.app.verify.e24 ./scripts/verify-instance.sh build
（用以前登录过模型来源的标识符会弹钥匙串授权框，停在那里。）

两边都是隔离的变体包（com.amai.app.verify.…：自己的偏好、替身主目录、没有屏幕录制授权），按钮由 `VerifyControl` 来按；数据全部是合成的。
结束时退出两边的 App，删掉它们的数据、偏好与钥匙串条目。
"""
import argparse, json, plistlib, re, shlex, shutil, subprocess, sys, tempfile, time
from pathlib import Path

KEYCHAIN = "Amai Host Client"
BUNDLE = ""  # 由 --app 的 Info.plist 决定


class Machine:
    """一台 Mac 上的隔离 App。`host` 为 None 就是这台。"""

    def __init__(self, name, host, app, control):
        self.name, self.host, self.serial = name, host, 0
        self.ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=3",
                    "-o", "ControlMaster=auto", "-o", f"ControlPath={control}", "-o", "ControlPersist=120", host or ""]
        self.root = self.sh('mktemp -d "$HOME/amai-e24.XXXXXX"')
        # 结束时整个删掉的就是它：不是刚建的临时目录就不往下走。
        if not re.fullmatch(r"/Users/[^/\s]+/amai-e24\.[A-Za-z0-9]{6}", self.root):
            raise SystemExit(f"unexpected temporary directory: {self.root}")
        self.home, self.control = f"{self.root}/home", f"{self.root}/control"
        self.sh(f"mkdir -p {self.home} {self.control}")
        # 每次运行一个新的包：钥匙串条目按签名授权，见 cleanup。
        packed = subprocess.run(["tar", "-C", str(Path(app).parent), "-cf", "-", Path(app).name], capture_output=True, check=True).stdout
        self.sh(f"tar -C {self.root} -xf -", input=packed)
        self.app = f"{self.root}/{Path(app).name}"
        self.sh(f"defaults delete {BUNDLE} 2>/dev/null; defaults write {BUNDLE} verifyControl {self.control};"
                f" defaults write {BUNDLE} amai.onboardingCompleted -bool true")

    def sh(self, script, input=None, check=True, timeout=60):
        command = [*self.ssh, script] if self.host else ["/bin/zsh", "-c", script]
        done = subprocess.run(command, input=input, capture_output=True, timeout=timeout)
        if check and done.returncode != 0:
            raise RuntimeError(f"{self.name}: exited {done.returncode}: {done.stderr.decode()[-400:]}")
        return done.stdout.decode().strip()

    def launch(self):
        self.sh(f"rm -f {self.control}/status.json; /usr/bin/open -n --env CFFIXED_USER_HOME={self.home} {self.app}")

    def status(self):
        text = self.sh(f"cat {self.control}/status.json 2>/dev/null", check=False)
        return json.loads(text) if text else {}

    def do(self, what, timeout=60, **arguments):
        self.serial += 1
        text = json.dumps({"id": self.serial, "do": what, **arguments})
        # 等回复也在那台机器上做，一次往返就够。
        out = self.sh(
            f"rm -f {self.control}/reply.json; cat > {self.control}/c.tmp && mv {self.control}/c.tmp {self.control}/command.json;"
            f" for i in $(seq {timeout * 20}); do [ -s {self.control}/reply.json ] && break; sleep 0.05; done; cat {self.control}/reply.json",
            input=text.encode(), timeout=timeout + 15)
        reply = json.loads(out)
        if reply.get("id") != self.serial or "error" in reply:
            raise RuntimeError(f"{self.name}: {what}: {reply}")
        return reply["result"]

    def wait(self, test, what, timeout=45):
        deadline, last = time.time() + timeout, {}
        while time.time() < deadline:
            try:
                last = self.status()
                if last and test(last):
                    return last
            except (subprocess.TimeoutExpired, json.JSONDecodeError):
                pass
            time.sleep(0.3)
        shown = {k: last.get(k) for k in ("hub", "remote", "joining", "joining_error", "approval", "outbox", "issues", "set_aside", "listen", "network_error", "address_message")}
        raise RuntimeError(f"{self.name}: timed out waiting for {what}: {json.dumps(shown, ensure_ascii=False)}")

    def titles(self, text):
        return sorted(h["title"] for h in self.do("search", text=text))

    def quit(self):
        pid = self.status().get("pid")
        if not pid:
            return
        try:
            self.do("quit")
        except (RuntimeError, json.JSONDecodeError):
            pass
        for _ in range(120):
            if not self.sh(f"ps -p {pid} -o comm= | grep -F {self.root}", check=False):
                return
            time.sleep(0.25)
        raise RuntimeError(f"{self.name}: the app did not quit")

    def mcp(self, client, *calls, defaults=False):
        """像外部 Agent 那样启动包里的 amai-mcp，发几条请求，返回 (回复, stderr)。"""
        frames = [{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "e24", "version": "1"}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"}]
        frames += [{"jsonrpc": "2.0", "id": i + 1, "method": m, "params": p} for i, (m, p) in enumerate(calls)]
        extra = ""
        if defaults:
            # amai-mcp 读正式 App 的偏好域；变体包的在另一个域里，用启动参数传进去。
            for key in ("hostLaunch", "hostRemoteAddress", "hostRemoteFingerprint", "hostRemoteDevice", "hostRemoteName"):
                extra += f" -{key} {shlex.quote(self.sh(f'defaults read {BUNDLE} {key}'))}"
        text = "\n".join(json.dumps(f) for f in frames) + "\n"
        out = self.sh(
            f"(cat; sleep 3) | CFFIXED_USER_HOME={self.home} {self.app}/Contents/MacOS/amai-mcp --client {client}{extra} 2>{self.root}/mcp.err; true",
            input=text.encode(), timeout=60)
        replies = {}
        for line in out.splitlines():
            if line.startswith("{"):
                message = json.loads(line)
                replies[message.get("id")] = message
        return [replies.get(i + 1) for i in range(len(calls))], self.sh(f"cat {self.root}/mcp.err")

    def local_network_prohibited(self):
        """macOS 的「本地网络」权限没有给这个 App（系统日志里的原因，不看连接内容）。"""
        predicate = 'process == "Amai" AND eventMessage CONTAINS "Local network prohibited"'
        found = self.sh(f"/usr/bin/log show --last 2m --style compact --predicate {shlex.quote(predicate)} 2>/dev/null | grep -c 'Local network prohibited'", check=False)
        return found.strip() not in ("", "0")

    def cleanup(self):
        try:
            self.quit()
        finally:
            # 没有正常退出的：只按这次运行自己的目录找。
            self.sh(f"pkill -f {self.root}/Amai.app/Contents/MacOS/; sleep 1", check=False)
            accounts = self.sh(f"cat {self.root}/accounts 2>/dev/null", check=False).splitlines()
            for account in accounts:
                self.sh(f"security delete-generic-password -s {shlex.quote(KEYCHAIN)} -a {shlex.quote(account)} >/dev/null 2>&1", check=False)
            self.sh(f"defaults delete {BUNDLE} 2>/dev/null; rm -rf {shlex.quote(self.root)}", check=False)
            if self.host:
                subprocess.run([*self.ssh[:-1], "-O", "exit", self.host], capture_output=True)

    def remember_account(self, account):
        """这次运行写进钥匙串的条目，结束时只删这些。"""
        self.sh(f"echo {shlex.quote(account)} >> {self.root}/accounts")


class Run:
    def __init__(self, args):
        self.args, self.checks, self.skipped, self.timings, self.started = args, [], [], {}, time.time()
        self.work = Path(tempfile.mkdtemp(prefix="e24", dir="/tmp"))
        self.hub = Machine("hub", None, args.app, self.work / "a")
        self.node = Machine("node", args.ssh, args.app, self.work / "b")
        self.timings["copy_s"] = round(time.time() - self.started, 1)
        self.base = int(time.time()) - 20000
        self.next = 0

    def check(self, name, ok, detail=""):
        self.checks.append({"check": name, "ok": bool(ok), **({"detail": detail} if detail and not ok else {})})
        print(("✓ " if ok else "✗ ") + name + (f"  {detail}" if detail and not ok else ""), flush=True)

    def skip(self, name, why):
        """验证不了的单独列出来，不算通过。"""
        self.skipped.append({"check": name, "why": why})
        print(f"- {name}  未验证：{why}", flush=True)

    def sample(self, machine, tag, first, last, offset=0):
        machine.do("sample", tag=tag, **{"from": first}, to=last, base=self.base + offset)
        return [f"Verify {tag} {n}" for n in range(first, last + 1)]

    def connected(self, s):
        return s.get("remote", {}).get("phase") == "connected"

    def drained(self, s):
        return self.connected(s) and s["outbox"]["records"] == 0

    def fine(self, s):
        """没有连接方面的问题。没有选记忆模型（model）是预期的：这里不调用模型。"""
        return set(s["issues"]) <= {"model"}

    def same(self, titles, expected):
        return sorted(titles) == sorted(expected)

    def request(self):
        """新设备发起请求，等到 Hub 那台弹出确认。"""
        self.node.do("join", address=self.args.address)
        return self.hub.wait(lambda s: s.get("approval", {}).get("state") == "asking", "the approval window")

    def pair(self, wrong=False):
        self.request()
        self.hub.do("approve")
        code = self.hub.wait(lambda s: s.get("approval", {}).get("state") == "code", "the code")["approval"]["code"]
        self.node.wait(lambda s: s["joining"].startswith("code"), "the code field")
        if wrong:
            self.node.do("code", code="0000-0000" if not code.startswith("0000") else "1111-1111")
            s = self.node.wait(lambda s: s["joining_error"], "the wrong-code message")
            self.check("输错验证码：说明还剩几次，可以接着输", s["joining"].startswith("code") and "2" in s["joining_error"], s["joining_error"])
            code = code.lower().replace("-", " ")  # 小写、不带连字符也接受
        self.node.do("code", code=code)
        self.node.wait(lambda s: s["joining"].startswith("done"), "pairing to finish")
        self.hub.wait(lambda s: s.get("approval", {}).get("state") == "finished", "the finished state")
        self.hub.do("dismiss")
        before = self.node.status()["pid"]
        self.node.remember_account(self.node.sh(f"defaults read {BUNDLE} hostRemoteFingerprint"))
        self.node.do("finish")
        return self.node.wait(lambda s: s["pid"] != before and self.connected(s), "the relaunched app to connect", 60)

    # MARK: 各个场景

    def start(self):
        for m in (self.hub, self.node):
            m.launch()
        for m in (self.hub, self.node):
            s = m.wait(lambda s: s["hub"] == "running" and s["devices"] and s["language"], "its own hub")
            self.check(f"{m.name}：App 启动自己的 Hub，默认不接受其他设备", s["listen"] == "" and s["remote"] == {} and self.fine(s), str(s["issues"]))
            socket = f"{m.home}/Library/Application Support/Amai/store/host.sock"
            m.remember_account(socket)
        self.local = self.sample(self.node, "local", 1, 5)
        self.node.wait(lambda s: s["outbox"]["records"] == 0 and s["outbox"]["stored"] == 5, "local records")
        self.hubs_own = self.sample(self.hub, "hub", 1, 20)
        self.hub.wait(lambda s: s["outbox"]["records"] == 0 and s["outbox"]["stored"] == 20, "the hub's records")

    def pairing(self):
        self.node.do("join", address=self.args.address)
        s = self.node.wait(lambda s: s["joining_error"], "the unreachable message")
        self.check("Hub 没有允许其他设备时：新设备连不上，说明原因", s["joining"] == "address", s["joining"])
        self.hub.do("network", on=1, host="")
        s = self.hub.wait(lambda s: s["listen"], "listening")
        self.check("打开「允许其他设备连接」：不重启就开始监听，列出可以输入的地址", self.args.address in s["addresses"], str(len(s["addresses"])))
        asked = self.request()["approval"]["name"]
        self.check("Hub 那台弹出确认，显示新设备的名称", asked == self.node.sh("scutil --get ComputerName"))
        self.hub.do("deny")
        s = self.node.wait(lambda s: s["joining"] == "address" and s["joining_error"], "the denial")
        self.check("不允许：新设备说明被拒绝，没有登记", len(self.hub.status()["devices"]) == 1)
        s = self.pair(wrong=True)
        self.check("允许并输入验证码：配对完成，重新启动后连着 Hub", s["remote"]["name"] == self.hub.sh("scutil --get ComputerName") and self.fine(s), str(s["issues"]))
        self.check("这台不再启动自己的 Hub，主窗口可用", s["hub"] == "idle" and s["main_window"])
        roles = {d["id"]: sorted(d["roles"]) for d in self.hub.wait(lambda s: len(s["devices"]) == 2, "two devices")["devices"]}
        self.check("新设备同时有 owner 与 sensor", roles.get(s["remote"]["device"]) == ["owner", "sensor"], str(roles))

    def reading(self):
        self.check("新设备读到 Hub 上已有的记录", self.same(self.node.titles("walrushub"), self.hubs_own))
        self.check("新设备原来自己的记录没有混进来，也没有上传", self.node.titles("walruslocal") == [] and self.hub.titles("walruslocal") == [])

    def uploading(self):
        from concurrent.futures import ThreadPoolExecutor
        started = time.time()
        with ThreadPoolExecutor(2) as pool:
            a = pool.submit(self.sample, self.hub, "both", 1, 60, 1000)
            b = pool.submit(self.sample, self.node, "air", 1, 60, 1000)
            hub_titles, self.air = a.result(), b.result()
        self.node.wait(self.drained, "uploads")
        self.hub.wait(lambda s: s["outbox"]["records"] == 0, "uploads")
        self.timings["concurrent_upload_s"] = round(time.time() - started, 1)
        for m in (self.hub, self.node):
            self.check(f"两台同时记录：在{'Hub' if m is self.hub else '新设备'}上两边的都在，不重不漏",
                       self.same(m.titles("walrusair"), self.air) and self.same(m.titles("walrusboth"), hub_titles))

    def settings(self):
        # 这里没有 Agent（见 E30）：授权照样写进 Hub，只是没有谁连过来。
        self.hub.do("access", scopes={f"memory:{topic}": 1 for topic in ("general", "work", "goals", "health")})
        self.node.wait(lambda s: s["access"]["scopes"].get("memory:work") == 1, "the first grants")
        self.node.do("access", scopes={"memory:work": 0})
        s = self.hub.wait(lambda s: s["access"]["scopes"].get("memory:work") == 0, "the grant change")
        self.check("在新设备上改助手授权：Hub 那台跟着变，其余不动", s["access"]["scopes"].get("memory:general") == 1, str(s["access"]))
        self.hub.do("access", scopes={"memory:goals": 0})
        self.node.wait(lambda s: s["access"]["scopes"].get("memory:goals") == 0, "the grant change")
        other = "ja" if self.hub.status()["language"] != "ja" else "en"
        self.hub.do("language", language=other)
        s = self.node.wait(lambda s: s["language"] == other, "the language")
        self.check("在 Hub 那台改记忆语言：新设备跟着变", s["settings_error"] == "")

    def mcp(self):
        listing = ("tools/list", {})
        search = lambda text: ("tools/call", {"name": "search_observations", "arguments": {"query": text}})
        binary, store = f"{self.hub.app}/Contents/MacOS/amai-hub", f"{self.hub.home}/Library/Application Support/Amai/store"
        self.hub.sh(f"{binary} settings --mcp on --data-dir {shlex.quote(store)}")
        self.search = search
        for m, client in ((self.hub, "agent-hub"), (self.node, "agent-air")):
            granted = m.do("grant", client=client)
            self.check(f"在{'Hub' if m is self.hub else '新设备'}上给 {client} 授权", granted == {"error": "", "notice": ""}, str(granted))
        # 合成内容没有经过模型分类，不对 Agent 开放：手动给一条设定等级（没有判断过类别，所以授权包含全部记忆类别）。
        hit = self.hub.do("search", text="walrusair")[0]
        (blocked,), _ = self.node.mcp("agent-air", search("walrusair"), defaults=True)
        self.check("没有分类的内容不给远程的 Agent", hit["title"] not in json.dumps(blocked), json.dumps(blocked)[:300])
        self.hub.do("privacy", observation=hit["id"], level=1)
        self.shared = hit["title"]
        for m, client in ((self.hub, "agent-hub"), (self.node, "agent-air")):
            (tools, found), err = m.mcp(client, listing, search("walrusair"), defaults=m is self.node)
            names = [t["name"] for t in (tools or {}).get("result", {}).get("tools", [])]
            self.check(f"{client} 经 amai-mcp 列出工具并搜到内容", len(names) == 6 and self.shared in json.dumps(found), err[-300:] or json.dumps(found)[:300])
        notice = self.node.do("grant", client="agent-hub-2")
        self.check("第二个 Agent 在新设备上授权不影响别的", notice["error"] == "")

    def restarts(self):
        self.hub.do("access", scopes={"memory:health": 0})
        self.hub.quit()
        s = self.node.wait(lambda s: s["remote"]["phase"] == "unreachable", "the hub to be gone", 60)
        self.check("Hub 那台退出：新设备说明连不上", "remote-hub" in s["issues"], str(s["issues"]))
        self.air += self.sample(self.node, "air", 61, 100, 1000)
        self.node.wait(lambda s: s["outbox"]["records"] == 40, "the records to wait in the outbox", 10)  # 状态每半秒写一次
        self.check("这期间照常记录，存在新设备上", self.node.status()["remote"]["phase"] == "unreachable")
        self.hub.launch()
        self.hub.wait(lambda s: s["listen"], "listening again")
        started = time.time()
        self.node.wait(self.drained, "the backlog", 90)
        self.timings["reconnect_after_hub_restart_s"] = round(time.time() - started, 1)
        self.check("Hub 重新打开：自动恢复监听，新设备自动连上并补齐", self.same(self.hub.titles("walrusair"), self.air))
        a, b = (s["access"]["scopes"] for s in (self.hub.wait(lambda s: s["access"]["scopes"], "grants"), self.node.status()))
        self.check("两边重启之后助手授权保持用户设定的样子", a == b and a.get("memory:health") == 0 and a.get("memory:work") == 0, str(a))
        before = self.node.status()["pid"]
        self.node.quit()
        self.node.launch()
        self.node.wait(lambda s: s["pid"] != before and self.connected(s), "the node to come back")
        time.sleep(3)
        results = [m.mcp(c, self.search("walrusair"), defaults=m is self.node)[0][0] for m, c in ((self.hub, "agent-hub"), (self.node, "agent-air"))]
        self.check("两边重启之后两个 Agent 的令牌都还有效", all(self.shared in json.dumps(r) for r in results), json.dumps(results)[:400])

    def offline(self):
        """真的关掉新设备的 Wi-Fi 半分钟，由它自己恢复；这期间继续记录。"""
        interface = self.node.sh("networksetup -listallhardwareports | awk '/Wi-Fi/{getline; print $2}'")
        command = json.dumps({"id": 9999, "do": "sample", "tag": "air", "from": 101, "to": 140, "base": self.base + 1000})
        c = self.node.control
        # caffeinate：断网期间不让它睡着。先确认脚本脱离了 SSH 再断。
        script = (f"sleep 1; networksetup -setairportpower {interface} off; sleep 6; printf %s {shlex.quote(command)} > {c}/c.tmp; mv {c}/c.tmp {c}/command.json;"
                  f" sleep 24; cp {c}/status.json {c}/offline.json; networksetup -setairportpower {interface} on")
        self.node.sh(f"nohup caffeinate -i sh -c {shlex.quote(script)} >/dev/null 2>&1 </dev/null &")
        time.sleep(33)
        self.node.wait(lambda s: True, "ssh to come back", 60)
        offline = json.loads(self.node.sh(f"cat {c}/offline.json"))
        self.check("新设备断网：说明连不上，记录存在本机", offline["remote"]["phase"] == "unreachable" and offline["outbox"]["records"] == 40, str((offline["remote"].get("phase"), offline["outbox"])))
        started = time.time()
        self.node.wait(self.drained, "the backlog", 90)
        self.timings["drained_after_network_back_s"] = round(time.time() - started, 1)
        self.air += [f"Verify air {n}" for n in range(101, 141)]
        self.check("网络恢复：自动连上并补齐，不重不漏", self.same(self.hub.titles("walrusair"), self.air))

    def erasing(self):
        self.node.do("erase", **{"from": self.base + 1000 + 9.5}, to=self.base + 1000 + 20.5)
        gone = {f"Verify air {n}" for n in range(10, 21)}
        self.air = [t for t in self.air if t not in gone]
        time.sleep(1)
        both = self.hub.titles("walrusboth")
        self.check("在新设备上删除一段时间：两台设备在这段时间的记录都删掉，其余保留",
                   self.same(self.hub.titles("walrusair"), self.air) and self.same(both, [f"Verify both {n}" for n in range(1, 61) if not 10 <= n <= 20]))

    def revoking(self):
        old = self.node.status()["remote"]["device"]
        self.hub.do("revoke", device=old)
        s = self.node.wait(lambda s: s["remote"]["phase"] == "needsPairing", "the revocation", 60)
        self.check("在 Hub 上移除新设备：它说明需要重新配对", "remote-hub" in s["issues"])
        self.backlog = self.sample(self.node, "late", 1, 30, 3000)
        time.sleep(2)
        self.check("被移除之后的记录留在它自己那里", self.node.status()["outbox"]["records"] == 30 and self.hub.titles("walruslate") == [])
        (found,), err = self.node.mcp("agent-air", self.search("walrusair"), defaults=True)
        self.check("那台上的 Agent 单独授权，不受影响", self.shared in json.dumps(found), err[-300:])
        s = self.pair()
        self.check("重新配对得到新的身份", s["remote"]["device"] != old)
        s = self.node.wait(lambda s: s["set_aside"], "the set-aside outbox")
        self.check("旧发件箱列出来等用户决定，没有自动上传", s["set_aside"] == [{"records": 30, "same_hub": True}] and self.hub.titles("walruslate") == [], str(s["set_aside"]))
        self.node.do("recover")
        s = self.node.wait(lambda s: self.drained(s) and not s["set_aside"], "the recovery")
        self.check("用户确认恢复：全部补上，不重不漏，删除过的没有回来",
                   self.same(self.hub.titles("walruslate"), self.backlog) and self.same(self.hub.titles("walrusair"), self.air) and s["outbox"]["dead"] == 0, str(s["outbox"]))
        (found,), err = self.node.mcp("agent-air", self.search("walrusair"), defaults=True)
        self.check("重新配对之后 Agent 的令牌仍然有效", self.shared in json.dumps(found), err[-300:])

    def moving(self):
        self.node.do("address", address="127.0.0.1:9")
        s = self.node.wait(lambda s: s["address_message"], "the address message")
        self.check("改成连不上的地址：说明原因，仍连着原来的", s["address_message"] and self.connected(s), s["address_message"])
        if self.args.second_address:
            before = s["pid"]
            started = time.time()
            self.node.do("address", address=self.args.second_address)
            try:
                s = self.node.wait(lambda s: s["pid"] != before and self.connected(s), "the new address", 40)
                self.timings["address_change_s"] = round(time.time() - started, 1)
                self.check("改成 Hub 的另一个地址（局域网）：同一个 Hub，不用重新配对", s["remote"]["address"].startswith(self.args.second_address))
            except RuntimeError as error:
                name = "改成 Hub 的另一个地址（局域网）：同一个 Hub，不用重新配对"
                if self.node.local_network_prohibited():
                    self.skip(name, "新设备没有给 App「本地网络」权限，要在那台 Mac 上点允许")
                else:
                    self.check(name, False, str(error))

    def switching(self):
        s = self.node.status()
        self.node.do("switch", remote=0)
        s = self.node.wait(lambda n: n["pid"] != s["pid"] and n["hub"] == "running" and n["language"], "its own hub", 60)
        self.check("断开、改用自己的记忆：原来的记录都在，没有远程的", self.same(self.node.titles("walruslocal"), self.local) and self.node.titles("walrusair") == [])
        self.node.do("switch", remote=1)
        s = self.node.wait(lambda n: n["pid"] != s["pid"] and self.connected(n), "the remote hub", 60)
        self.check("重新连接：不用再配对", self.same(self.node.titles("walrusair"), self.air))

    def ungranting(self):
        self.hub.do("ungrant", client="agent-air")
        (found,), err = self.node.mcp("agent-air", self.search("walrusair"), defaults=True)
        self.check("在 Hub 上撤销远程 Agent 的授权：它马上读不到", self.shared not in json.dumps(found), json.dumps(found)[:300])
        (found,), err = self.hub.mcp("agent-hub", self.search("walrusair"))
        self.check("另一个 Agent 不受影响", self.shared in json.dumps(found), err[-300:])
        self.hub.do("network", on=0, host="")
        self.hub.wait(lambda s: s["listen"] == "", "the listener to close")
        self.node.do("retry")
        self.node.wait(lambda s: s["remote"]["phase"] == "unreachable", "the closed listener", 60)
        self.check("关掉「允许其他设备连接」：马上断开", True)

    def run(self):
        steps = ["start", "pairing", "reading", "uploading", "settings", "mcp", "restarts", "offline", "erasing", "revoking", "moving", "switching", "ungranting"]
        if self.args.only:
            steps = [s for s in steps if s in self.args.only.split(",")]
        try:
            for step in steps:
                began = time.time()
                print(f"— {step}", flush=True)
                getattr(self, step)()
                self.timings[f"step_{step}_s"] = round(time.time() - began, 1)
        except Exception as error:  # 记下来，照样收尾
            self.check(f"{step} 完成", False, f"{type(error).__name__}: {error}")
        finally:
            if self.args.keep:
                print(f"kept: {self.hub.root} {self.node.root}")
            else:
                for m in (self.hub, self.node):
                    try:
                        m.cleanup()
                    except Exception as error:
                        print(f"cleanup {m.name}: {error}", file=sys.stderr)
                shutil.rmtree(self.work, ignore_errors=True)
        passed = sum(c["ok"] for c in self.checks)
        print(f"{passed}/{len(self.checks)}，{time.time() - self.started:.0f} 秒")
        if self.args.out:
            Path(self.args.out).write_text(json.dumps(
                {"passed": passed, "total": len(self.checks), "seconds": round(time.time() - self.started), "timings": self.timings, "skipped": self.skipped, "checks": self.checks},
                ensure_ascii=False, indent=2) + "\n")
        return passed == len(self.checks)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--ssh", required=True)
    parser.add_argument("--address", required=True)
    parser.add_argument("--second-address")
    parser.add_argument("--only")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--out")
    arguments = parser.parse_args()
    BUNDLE = plistlib.loads((Path(arguments.app) / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
    if not BUNDLE.startswith("com.amai.app.verify"):
        sys.exit("--app 不是隔离验证用的变体包（scripts/verify-instance.sh build）")
    sys.exit(0 if Run(arguments).run() else 1)
