#!/usr/bin/env python3
"""E26：远程 Node 上的真实屏幕采集、局域网连接、睡眠唤醒与整机重启（README.md）。

  python3 run.py setup   --app <包> --stage <Stage.app> --ssh <主机> --address <这台的地址>
  python3 run.py permission [--address <局域网地址>] | capture | lan --address <局域网地址> | sleep | before-reboot | after-reboot | cleanup

分成几步，中间要有人在那台 Mac 上操作（授权、合盖、登录）；各步之间的状态记在 --state 里。

真实采集只录舞台窗口：那台 Mac 上其余的应用全部写进隔离实例的排除名单，开始前回读确认，结束后在 Hub 上核对出现过的应用；
有别的就停止采集并把两边的数据全部删掉。Hub 这台从不开始采集。
"""
import argparse, importlib.util, json, plistlib, re, shlex, shutil, sqlite3, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("e24", HERE.parent / "E24-remote-app/run.py")
e24 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(e24)
STAGE_ID = "com.amai.verify.stage"
PAGE = 12  # 每页秒数：比采集间隔（10 秒）长，每一页才都应当被录到
SUPPORT = "Library/Application Support/Amai"


def machine(name, saved):
    m = object.__new__(e24.Machine)
    m.__dict__.update(saved)
    m.name = name
    return m


class Session:
    def __init__(self, path):
        self.path = Path(path)
        self.data = json.loads(self.path.read_text()) if self.path.exists() else {"checks": [], "notes": {}}
        if "hub" in self.data:
            e24.BUNDLE = self.data["bundle"]
            self.hub, self.node = machine("hub", self.data["hub"]), machine("node", self.data["node"])
            self.stage = f"{self.node.root}/Stage.app"

    def save(self):
        for name in ("hub", "node"):
            if hasattr(self, name):
                self.data[name] = dict(vars(getattr(self, name)))
        self.path.write_text(json.dumps(self.data, ensure_ascii=False, indent=1))

    def check(self, name, ok, detail=""):
        self.data["checks"].append({"check": name, "ok": bool(ok), **({"detail": str(detail)} if detail != "" else {})})
        print(("✓ " if ok else "✗ ") + name + (f"  {detail}" if detail != "" else ""), flush=True)

    def note(self, key, value):
        self.data["notes"][key] = value
        print(f"  {key}: {value}", flush=True)

    # MARK: Hub 上的数据

    def query(self, sql, *arguments):
        db = sqlite3.connect(f"file:{self.hub.home}/{SUPPORT}/store/amai.sqlite?mode=ro", uri=True)
        try:
            return db.execute(sql, arguments).fetchall()
        finally:
            db.close()

    def captured(self, since=0):
        """[(墙钟, 收到的时间, 设备, 应用, 标题, 文字, 有没有图)]，只看不是本机的。"""
        rows = self.query("""
            select c.wall_time, c.received_at, c.device_id, x.bundle_id, x.window_title,
                   (select group_concat(b.text, ' ') from content_block cb join block b on b.id = cb.block_id
                     where cb.content_id in (o.text_content_id, o.ax_content_id)), o.image_blob_id is not null
            from capture c join observation o on o.capture_id = c.id join context x on x.id = o.context_id
            where c.device_id != 'local' and c.wall_time > ? order by c.wall_time""", since)
        # lan 与 before-reboot 写入的合成样例借用了「备忘录」的标识，不是录到的
        return [r for r in rows if not (r[3] == "com.apple.Notes" and re.fullmatch(r"Verify (lan|boot) \d+", r[4] or ""))]

    def only_stage(self):
        seen = {r[3] for r in self.captured()}
        if seen - {STAGE_ID}:
            self.node.do("record", on=0)
            self.check("只录到舞台窗口", False, f"{len(seen - {STAGE_ID})} other apps: stopped; run cleanup")
            raise SystemExit(2)

    # MARK: 那台 Mac

    def start_stage(self, seconds):
        log = f"{self.node.root}/stage-{int(time.time())}.log"  # 每次一个：舞台从头写文件
        self.node.sh(f"touch {log}; pkill -f {self.stage}/ ; /usr/bin/open -n {self.stage} --args {seconds} {log}", check=False)

    def stop_stage(self):
        self.node.sh(f"pkill -f {self.stage}/Contents/MacOS/Stage; true", check=False)

    def pages(self, since):
        rows = [line.split() for line in self.node.sh(f"cat {self.node.root}/stage-*.log").splitlines()]
        return sorted((float(a), int(b)) for a, b in rows if float(a) >= since)

    def exclusions_in_place(self):
        config = json.loads(self.node.sh(f"cat {shlex.quote(f'{self.node.home}/{SUPPORT}/config.json')}"))
        ids = set(config["exclusions"]["bundleIds"])
        return len(ids) > 100 and STAGE_ID not in ids and "com.apple.finder" in ids and "com.apple.Safari" in ids

    # MARK: 各步

    def setup(self, args):
        e24.BUNDLE = plistlib.loads((Path(args.app) / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
        assert e24.BUNDLE.startswith("com.amai.app.verify.")
        self.data["bundle"] = e24.BUNDLE
        control = Path(self.path.parent) / "ssh"
        control.mkdir(exist_ok=True)
        self.hub = e24.Machine("hub", None, args.app, "/tmp/e26a")
        self.node = e24.Machine("node", args.ssh, args.app, "/tmp/e26b")
        self.save()
        packed = subprocess.run(["tar", "-C", str(Path(args.stage).parent), "-cf", "-", "Stage.app"], capture_output=True, check=True).stdout
        self.node.sh(f"tar -C {self.node.root} -xf -", input=packed)
        self.stage = f"{self.node.root}/Stage.app"
        # 全部已安装的应用与系统组件，加上正在运行的：除舞台之外一律排除。
        found = self.node.sh(
            "{ mdfind 'kMDItemContentType == com.apple.application-bundle';"
            " find /Applications /System/Applications /System/Library/CoreServices ~/Applications -maxdepth 4 -name '*.app' 2>/dev/null; } | sort -u |"
            " while read -r a; do /usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' \"$a/Contents/Info.plist\" 2>/dev/null; done;"
            " lsappinfo list | sed -n 's/.*bundleID=\"\\([^\"]*\\)\".*/\\1/p'", timeout=120)
        ids = sorted(set(found.split()) - {STAGE_ID, e24.BUNDLE})
        config = {"exclusions": {"bundleIds": ids, "appNames": [], "defaultsRevision": 99, "windowRules": [], "excludePrivateBrowsing": True}}
        self.node.sh(f"mkdir -p {shlex.quote(f'{self.node.home}/{SUPPORT}')}; cat > {shlex.quote(f'{self.node.home}/{SUPPORT}/config.json')}",
                     input=json.dumps(config).encode())
        self.note("excluded_apps", len(ids))
        for m in (self.hub, self.node):  # 没有环境变量时（登录时由 macOS 打开）也只用自己的替身主目录
            m.sh(f"defaults write {e24.BUNDLE} verifyHome {m.home}")
        r = object.__new__(e24.Run)
        r.args, r.hub, r.node, r.checks, r.skipped = args, self.hub, self.node, [], []
        for m in (self.hub, self.node):
            m.launch()
        for m in (self.hub, self.node):
            m.wait(lambda s: s["hub"] == "running" and s["devices"], "its own hub")
            m.remember_account(f"{m.home}/{SUPPORT}/store/host.sock")
        self.hub.do("network", on=1, host="")
        self.hub.wait(lambda s: s["listen"], "listening")
        r.pair()
        self.data["address"] = args.address
        self.check("配对完成，远程 Node 连着 Hub", True)
        self.check("排除名单在配置里（舞台之外的应用全部排除）", self.exclusions_in_place())

    def permission(self, args):
        """在那台 Mac 上弹出系统的屏幕录制授权；给了局域网地址时再连一次它，让系统问「本地网络」。先告诉用户再运行。"""
        self.node.do("permission")
        if args.address:
            self.node.do("address", address=args.address)
        self.note("screen_recording", self.node.status()["screen_recording"])

    def restart_node(self):
        before = self.node.status().get("pid")
        self.node.quit()
        self.node.launch()
        return self.node.wait(lambda s: s["pid"] != before and s["remote"].get("phase") == "connected", "the node to reconnect", 60)

    def record(self):
        if not self.exclusions_in_place():
            raise SystemExit("exclusions missing: not recording")
        self.node.do("record", on=1)

    def verify_pages(self, since, until, what):
        """舞台翻过的每一页（显示时间落在 [since, until]）都应当在 Hub 上，文字与页号一致。"""
        self.only_stage()
        rows = [r for r in self.captured(since) if r[0] <= until + 1]
        blank = [r for r in rows if not r[4]]  # 每次采集另有一行代表整屏，不含标题与文字
        rows = [r for r in rows if r[4]]
        turns = self.pages(0)
        # 只要求完整显示在区间里的页
        shown = {n for (t, n), (end, _) in zip(turns, turns[1:]) if t >= since and end <= until}
        got, wrong, stale = {}, 0, 0
        for wall, received, device, _, title, text, image in rows:
            n = int(title.rsplit(" ", 1)[1])
            got.setdefault(n, []).append((wall, received, image))
            wrong += f"page{n}" not in (text or "").replace(" ", "") or f"{n * 137 + 1000}" not in (text or "")
            # 录到的必须是那一刻显示的页（翻页前后两秒内两页都算对）
            stale += n not in {p for (t, p), (end, _) in zip(turns, [*turns[1:], (wall + 99, 0)]) if t - 2 <= wall <= end + 2}
        delay = sorted(r[1] - r[0] for r in rows)
        self.check(f"{what}：舞台的每一页都在 Hub 上", shown <= set(got), f"{len(shown & set(got))}/{len(shown)} 页，{len(rows)} 条")
        self.check(f"{what}：文字与页号一致", rows and wrong == 0, f"{len(rows) - wrong}/{len(rows)}")
        self.check(f"{what}：录到的是那一刻显示的页", rows and stale == 0, f"{len(rows) - stale}/{len(rows)}")
        self.check(f"{what}：整屏那一行不含文字", not any(r[5] for r in blank), len(blank))
        self.check(f"{what}：设备标识都是远程 Node", {r[2] for r in rows} == {self.node.status()["remote"]["device"]})
        if delay:
            self.note(f"{what} 到达延迟 中位/最大（秒）", [round(delay[len(delay) // 2], 1), round(delay[-1], 1)])
            self.note(f"{what} 有图像的条数", sum(1 for r in rows if r[6]))
        return got

    def capture(self, args):
        s = self.restart_node()
        self.check("屏幕录制权限已授予", s["screen_recording"])
        if not s["screen_recording"]:
            return
        self.start_stage(PAGE)
        self.node.sh("nohup caffeinate -d -t 180 >/dev/null 2>&1 </dev/null &")
        time.sleep(3)
        self.record()
        started = time.time()
        self.node.wait(lambda s: s["capture"].get("state") == "running", "recording")
        time.sleep(10)
        self.only_stage()  # 早一点看：有别的应用马上停
        time.sleep(70)
        ended = time.time() - 8
        self.node.do("record", on=0)
        self.stop_stage()
        self.node.wait(lambda s: s["outbox"]["records"] == 0, "uploads")
        self.verify_pages(started + 4, ended, "真实采集")

    def lan(self, args):
        before = self.node.status()
        self.node.do("address", address=args.address)
        try:
            s = self.node.wait(lambda s: s["pid"] != before["pid"] and s["remote"].get("phase") == "connected", "the LAN address", 45)
        except RuntimeError as error:
            self.check("改用局域网地址", False, "Local network prohibited" if self.node.local_network_prohibited() else error)
            return
        self.check("改用局域网地址：不用重新配对，连上了", s["remote"]["address"].startswith(args.address))
        base = int(time.time()) - 5000
        self.node.do("sample", tag="lan", **{"from": 1}, to=60, base=base)
        started = time.time()
        self.node.wait(lambda s: s["outbox"]["records"] == 0, "uploads")
        self.note("局域网上传 60 条（秒）", round(time.time() - started, 1))
        self.check("经局域网上传：不重不漏", self.hub.titles("walruslan") == sorted(f"Verify lan {n}" for n in range(1, 61)))

    def sleep(self, args):
        """睡眠前一直在录；睡下去、由人唤醒解锁之后，应当自己恢复录制与上传。"""
        self.start_stage(PAGE)
        self.node.sh("nohup caffeinate -d -t 60 >/dev/null 2>&1 </dev/null &")
        self.record()
        time.sleep(30)
        self.only_stage()
        before, slept = self.node.status()["pid"], time.time()
        self.node.sh("pmset sleepnow", check=False, timeout=20)
        print("已让那台 Mac 睡眠；一分钟之后唤醒并解锁", flush=True)
        time.sleep(20)
        gone = subprocess.run([*self.node.ssh, "true"], capture_output=True, timeout=30).returncode != 0
        self.check("那台 Mac 睡着了（SSH 不通）", gone)
        deadline = time.time() + args.timeout
        while time.time() < deadline and subprocess.run([*self.node.ssh, "true"], capture_output=True).returncode != 0:
            time.sleep(1)
        woke = time.time()
        s = self.node.wait(lambda s: s["pid"] == before and s["remote"].get("phase") == "connected", "the connection", 120)
        self.note("唤醒到重新连上（秒，从 SSH 恢复算起）", round(time.time() - woke, 1))
        self.node.sh("nohup caffeinate -d -t 120 >/dev/null 2>&1 </dev/null &")
        self.node.wait(lambda s: s["capture"].get("state") == "running" and not s["capture"]["blocked"], "recording to resume (unlocked)", args.timeout)
        resumed = time.time()
        time.sleep(45)
        until = time.time() - 8
        self.node.do("record", on=0)
        self.stop_stage()
        self.node.wait(lambda s: s["outbox"]["records"] == 0, "uploads")
        self.check("唤醒解锁之后自动恢复录制，不用操作 App", True)
        asleep = [r for r in self.captured(slept + 5) if r[0] < woke - 5]
        self.check("睡眠与锁屏期间没有录制", not asleep, len(asleep))
        self.verify_pages(resumed + 10, until, "唤醒之后")

    def before_reboot(self, args):
        """重启前：打开「登录时自动打开」，正在录制，并且有没传完的数据（先关掉 Hub 的监听）。"""
        login = self.node.do("login-item", on=1)
        self.check("「登录时自动打开」登记成功", login["state"] == "on", login)
        self.start_stage(PAGE)
        self.node.sh("nohup caffeinate -d -t 120 >/dev/null 2>&1 </dev/null &")
        self.hub.do("network", on=0, host="")
        self.node.wait(lambda s: s["remote"].get("phase") == "unreachable", "the hub to be unreachable", 60)
        self.data["reboot"] = {"since": time.time() + 4, "base": int(time.time()) - 9000}
        self.record()
        time.sleep(40)
        self.node.do("sample", tag="boot", **{"from": 1}, to=20, base=self.data["reboot"]["base"])
        self.data["reboot"]["until"] = time.time() - 8
        s = self.node.wait(lambda s: s["outbox"]["records"] >= 20, "the backlog")
        self.data["reboot"]["boot"] = self.node.sh("sysctl -n kern.boottime")
        self.check("重启之前：在录制，Hub 连不上，数据在发件箱里", s["capture"]["state"] == "running", f"{s['outbox']['records']} 条")
        print("现在可以在那台 Mac 上重新启动并登录", flush=True)

    def after_reboot(self, args):
        r = self.data["reboot"]
        self.check("那台 Mac 确实重启过", self.node.sh("sysctl -n kern.boottime") != r["boot"])
        running = self.node.sh(f"pgrep -f {self.node.root}/Amai.app/Contents/MacOS/Amai | wc -l").strip()
        self.check("登录之后 App 自动打开，只有一个", running == "1", running)
        if running != "0":
            age = self.node.sh(f"ps -o etime= -p $(pgrep -f {self.node.root}/Amai.app/Contents/MacOS/Amai | head -1)")
            self.note("App 已运行 / 系统已启动", f"{age.strip()} / {self.node.sh('uptime').split(',')[0].strip()}")
        self.hub.do("network", on=1, host="")
        self.hub.wait(lambda s: s["listen"], "listening")
        self.start_stage(PAGE)
        self.node.sh("nohup caffeinate -d -t 120 >/dev/null 2>&1 </dev/null &")
        opened = time.time()
        if running == "0":
            if not self.exclusions_in_place():
                raise SystemExit("exclusions missing: not launching")
            self.node.launch()
        self.node.wait(lambda s: s["remote"].get("phase") == "connected" and s["outbox"]["records"] == 0, "the backlog", 90)
        self.note("Hub 恢复监听之后补齐（秒，约）", round(time.time() - opened, 1))
        s = self.node.wait(lambda s: s["capture"].get("state") == "running", "recording to resume")
        self.check("打开之后自动恢复录制与连接，不用再配对或授权", s["screen_recording"])
        self.check("重启前存在发件箱里的合成数据补齐，不重不漏", self.hub.titles("walrusboot") == sorted(f"Verify boot {n}" for n in range(1, 21)))
        self.verify_pages(r["since"], r["until"], "重启前离线录的")
        resumed = time.time()
        time.sleep(40)
        until = time.time() - 8
        self.node.do("record", on=0)
        self.stop_stage()
        self.node.wait(lambda s: s["outbox"]["records"] == 0, "uploads")
        self.verify_pages(resumed + 8, until, "重启之后")

    def cleanup(self, args):
        self.stop_stage()
        try:
            self.node.do("login-item", on=0)
        except Exception as error:  # App 不在了：打开一次再撤，不留下登录项
            print(f"login item: {error}", flush=True)
        for m in (self.node, self.hub):
            m.cleanup()
        self.node.sh(f"tccutil reset ScreenCapture {e24.BUNDLE}; true", check=False)
        print("cleaned")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("step", choices=["setup", "permission", "capture", "lan", "sleep", "before-reboot", "after-reboot", "cleanup"])
    parser.add_argument("--state", required=True)
    parser.add_argument("--app")
    parser.add_argument("--stage")
    parser.add_argument("--ssh")
    parser.add_argument("--address")
    parser.add_argument("--timeout", type=int, default=600)
    a = parser.parse_args()
    session = Session(a.state)
    try:
        getattr(session, a.step.replace("-", "_"))(a)
    finally:
        session.save()
