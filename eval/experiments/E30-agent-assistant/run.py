#!/usr/bin/env python3
"""E30：真实的 App 包、Hub 与 Amai Agent，助手由 Agent 驱动的整个流程（README.md）。

  AMAI_AGENT_SOURCE=<amai-agent 的检出> python3 run.py --app .build/preview/Amai.app [--shots <目录>] [--only 步骤,步骤] [--out results.json]

先打包：AMAI_AGENT_SOURCE=… AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh
（amai-agent 里要先跑过一次 make e2e：执行层用它装好的 ACPX，加上它的模拟 Agent，不调用模型。）

三条流程同时进行：Agent 装在这台 Mac 上时的对话与批准（conversation）、设备操控与生命周期（control），以及 Agent 在"另一台机器"上
（remote：这台上的另一个，经 TLS 与配对）。各用一个 App 的副本，换成隔离的标识符 `com.amai.app.verify.e30-…`：自己的偏好、替身主目录、自己的 Hub。按钮由 `VerifyControl` 来按，数据全部是合成的。
结束时退出 App，停掉 Agent，删掉这次的一切。

第四条流程 model 只在 --flow model 时跑：换成真实的 Claude Code（当前用户的登录，Haiku），问 7 个问题，会用掉少量额度。
执行层取自 AMAI_E2E_CLAUDE（缺省 ~/.amai-agent/runtime）。回答由模型给出，偶尔不同；看的是它有没有用上屏幕、选区、两套记忆与设备。

--flow remote --there <ssh 别名>：Agent 真的在另一台 Mac 上，由那台的 launchd 运行；另外操作这台 Mac，再换成真实的 Claude Code 问 5 个问题。
那台机器上要装好 Amai Agent（借用它的执行层与它自己的 Claude 登录，不改动它的数据）。ssh 只用来放程序、起停和收尾，App 与 Agent 之间只有 TLS。
"""
import argparse, json, os, re, shlex, shutil, signal, socket, subprocess, sys, tempfile, threading, time, urllib.request
from pathlib import Path


def sh(*command, check=True, **options):
    done = subprocess.run([str(c) for c in command], capture_output=True, text=True, timeout=120, **options)
    if check and done.returncode != 0:
        raise RuntimeError(f"{Path(str(command[0])).name}: exited {done.returncode}: {(done.stderr or done.stdout)[-400:]}")
    return done.stdout.strip()


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Agent:
    """一个 Agent 的数据目录。没有给出模拟的执行层时用真实的 Claude Code。"""

    def __init__(self, home, program, mock, runtime, remote=False):
        self.home, self.program, self.port, self.process = home, program, free_port(), None
        self.remote = free_port() if remote else None
        self.address = f"127.0.0.1:{self.remote}"
        home.mkdir(parents=True)
        # 复制而不是链接：launchd 运行的程序读「桌面」「文稿」里的文件时，macOS 要先问用户，问的时候它就停在那里。
        sh("cp", "-Rc", runtime, home / "runtime")
        listen = f'listen = "127.0.0.1:{self.port}"\n' + (f'remote = "127.0.0.1:{self.remote}"\n' if remote else "")
        backends = "".join(f'[backends.{n}]\nargv = ["{mock}", "{n}"]\nenv = {{ MOCK_ACP_DIR = "{home}/mock" }}\n' for n in ("one", "two")) \
            if mock else '[backends.claude]\nmodel = "haiku"\n[memory]\nauto_extract = false\n'
        (home / "config.toml").write_text(f'default_backend = "{"one" if mock else "claude"}"\nwarm_ttl = "5s"\n[server]\n{listen}{backends}')

    def start(self):
        self.process = subprocess.Popen([self.program, "--home", self.home, "serve"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def stop(self):
        if self.process:
            self.process.send_signal(signal.SIGTERM)
            self.process.wait(30)
            self.process = None

    def api(self, path):
        token = (self.home / "credentials/api-token").read_text().strip()
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(request, timeout=10) as reply:
            return json.load(reply)

    def cli(self, *arguments, check=True):
        return sh(self.program, "--home", self.home, *arguments, check=check)

    def remove(self):
        self.stop()


class Distant:
    """另一台 Mac 上的 Agent，与 Agent 同样的用法。自己的数据目录与端口，由那台的 launchd 运行。"""

    def __init__(self, host, program, mock):
        self.host, self.port, self.remote = host, 17717, 17718
        address = next(line.split()[1] for line in sh("ssh", "-G", host).splitlines() if line.startswith("hostname "))
        self.address = f"{address}:{self.remote}"
        self.root = self.run("mktemp -d ~/amai-e30.XXXXXX")
        self.home = f"{self.root}/home"
        sh("scp", "-q", program, mock, f"{host}:{self.root}/")
        config = (f'default_backend = "one"\nwarm_ttl = "5s"\n[server]\nlisten = "127.0.0.1:{self.port}"\nremote = "{self.address}"\n'
                  f'[memory]\nauto_extract = false\n[backends.one]\nargv = ["{self.root}/mock-acp", "one"]\nenv = {{ MOCK_ACP_DIR = "{self.home}/mock" }}\n[backends.claude]\nmodel = "haiku"\n')
        self.run(f"mkdir -pm 700 {self.home}/credentials && cp -Rc ~/.amai-agent/runtime {self.home}/runtime"
                 f" && ln -s ~/.amai-agent/credentials/claude-oauth-token {self.home}/credentials/ && cat > {self.home}/config.toml", input=config)

    def run(self, command, check=True, **options):
        return sh("ssh", "-o", "BatchMode=yes", self.host, command, check=check, **options)

    def cli(self, *arguments, check=True):
        return self.run(shlex.join([f"{self.root}/amai-agent", "--home", self.home, *arguments]), check=check)

    def api(self, path):
        return json.loads(self.run(f'curl -sSf -H "Authorization: Bearer $(cat {self.home}/credentials/api-token)" http://127.0.0.1:{self.port}{path}'))

    def start(self):
        self.cli("service", "install")

    def stop(self):
        self.cli("service", "uninstall")

    def signal(self, name):
        label = re.search(r"com\.amai\.agent\S*", self.cli("service", "status"))[0]
        self.run(f"launchctl kill {name} gui/$UID/{label}")

    def remove(self):
        # 它与真实的 Claude Code 在那台机器上留下的，都在这次自己的目录名下面。执行层空闲几秒才退出，先等它。
        self.cli("service", "uninstall", check=False)
        self.run(f"while pgrep -qf '[a]{Path(self.root).name[1:]}/'; do sleep 1; done; rm -rf {self.root} ~/.claude/projects/{re.sub('[^A-Za-z0-9]', '-', self.root)}-*(N)")


class App:
    def __init__(self, source, root, bundle):
        self.root, self.serial, self.bundle = root, 0, bundle
        self.home, self.control, self.app = root / "home", root / "control", root / "Amai.app"
        for directory in (self.home, self.control):
            directory.mkdir()
        sh("ditto", source, self.app)
        sh("/usr/libexec/PlistBuddy", "-c", f"Set :CFBundleIdentifier {bundle}", self.app / "Contents/Info.plist")
        sh("codesign", "--force", "--sign", "-", self.app)
        sh("defaults", "delete", bundle, check=False)
        sh("defaults", "write", bundle, "verifyControl", self.control)
        sh("defaults", "write", bundle, "verifyHome", self.home)
        sh("defaults", "write", bundle, "amai.onboardingCompleted", "-bool", "true")
        sh("defaults", "write", bundle, "verifyScreen", root / "screen.json")
        # 缺省端口上可能是日常实例的 Hub。
        sh("defaults", "write", bundle, "hubNetworkPort", "-int", free_port())
        self.show(*self.PRIVATE)

    def tool(self, name):
        return self.app / "Contents/MacOS" / name

    # 平时停在一个被排除的应用上：不读屏幕，也就不做文字识别。每个新签名的副本第一次识别要等系统编译模型，约 10 秒。
    PRIVATE = ("1Password", "com.1password.1password", "Vault", "Wifi of the harbour office", "hunter2hunter2")

    def show(self, app, bundle, title, text, selection=""):
        """换一屏：用户正在看的那个窗口（`VerifyScreen`）。"""
        fresh = self.root / "screen.tmp"
        fresh.write_text(json.dumps({"app": app, "bundle": bundle, "title": title, "text": text, "selection": selection}))
        fresh.rename(self.root / "screen.json")

    def launch(self, *arguments):
        (self.control / "status.json").unlink(missing_ok=True)
        sh("/usr/bin/open", "-n", "--env", f"CFFIXED_USER_HOME={self.home}", self.app, "--args", *arguments)

    def status(self):
        try:
            return json.loads((self.control / "status.json").read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            return {}

    def do(self, what, timeout=60, **arguments):
        self.serial += 1
        reply = self.control / "reply.json"
        reply.unlink(missing_ok=True)
        fresh = self.control / "c.tmp"
        fresh.write_text(json.dumps({"id": self.serial, "do": what, **arguments}))
        fresh.rename(self.control / "command.json")
        deadline = time.time() + timeout
        while time.time() < deadline:
            if reply.exists():
                answer = json.loads(reply.read_text())
                if answer.get("id") != self.serial or "error" in answer:
                    raise RuntimeError(f"{what}: {answer}")
                return answer["result"]
            time.sleep(0.05)
        raise RuntimeError(f"{what}: no reply")

    def wait(self, test, what, timeout=30):
        deadline, last = time.time() + timeout, {}
        while time.time() < deadline:
            last = self.status()
            if last and test(last):
                return last
            time.sleep(0.2)
        shown = {k: last.get(k) for k in ("hub", "issues", "agent", "access", "chat", "device_control")}
        raise RuntimeError(f"timed out waiting for {what}: {json.dumps(shown, ensure_ascii=False)[:3000]}")

    def quit(self):
        pid = self.status().get("pid")
        if not pid:
            return
        try:
            self.do("quit", timeout=10)
        except RuntimeError:
            pass
        for _ in range(120):
            if not str(self.root) in sh("ps", "-p", pid, "-o", "comm=", check=False):
                return
            time.sleep(0.25)
        raise RuntimeError("the app did not quit")


class Run:
    STEPS = {
        "conversation": ["start", "install", "chat", "screen", "stopping", "approvals", "memories", "views"],
        "control": ["start", "install", "device", "restarts", "disabling", "removing"],
        "remote": ["start", "pairing", "remote", "revoked"],
        "model": ["start", "install", "model"],
    }

    SECRET = "sk-proj-" + "a1B2c3D4" * 5
    SCOPES = {f"memory:{topic}": 1 for topic in ("general", "work", "goals", "social", "health", "finance")} | {"activity": 1, "observation": 1}

    def __init__(self, args, flow):
        source, real = Path(os.environ["AMAI_AGENT_SOURCE"]), flow == "model"
        runtime = Path(os.environ.get("AMAI_E2E_CLAUDE", Path.home() / ".amai-agent/runtime") if real
                       else os.environ.get("AMAI_E2E_RUNTIME", source / ".amai-agent/e2e/runtime"))
        assert runtime.exists(), "run `make e2e` in amai-agent first"
        self.args, self.flow, self.checks, self.timings, self.started = args, flow, [], {}, time.time()
        self.shots = Path(args.shots).resolve() / flow if args.shots else None
        # 写成 /tmp：App 交给 Agent 的路径是这种写法，服务的名称由它决定。
        self.root = Path(tempfile.mkdtemp(prefix="amai-e30.", dir="/tmp"))
        mock = None if real else self.root / "mock-acp"
        if mock:
            sh("go", "build", "-o", mock, "./cmd/mock-acp", cwd=source)
        self.app = App(args.app, self.root, f"com.amai.app.verify.e30-{flow}")
        self.here = Agent(self.app.home / ".amai-agent", self.app.tool("amai-agent"), mock, runtime)
        self.is_distant = flow == "remote" and bool(args.there)
        self.there = Distant(args.there, self.app.tool("amai-agent"), mock) if self.is_distant \
            else Agent(self.root / "there", self.app.tool("amai-agent"), mock, runtime, remote=True)

    # MARK: 工具

    def check(self, name, ok, detail=""):
        self.checks.append({"flow": self.flow, "check": name, "ok": bool(ok), **({"detail": str(detail)[:1500]} if detail and not ok else {})})
        self.say(("✓ " if ok else "✗ ") + name + (f"  {detail}" if detail and not ok else ""))

    def say(self, line):
        print(f"[{self.flow}] {line}", flush=True)

    def shoot(self, name, window="panel"):
        if self.shots:
            self.shots.mkdir(parents=True, exist_ok=True)
            result = self.app.do("capture", window=window, name=name, to=str(self.shots))
            if "失败" in result or "no window" in result:
                self.say(f"  {name}: {result}")

    def fresh(self):
        self.app.do("new-session")
        self.app.wait(lambda s: not s["chat"]["messages"], "the new conversation")

    def ask(self, text, until=lambda s: True, timeout=40):
        """在面板里问一句，等回答完（或满足条件）。"""
        before = len(self.app.status()["chat"]["messages"])
        self.app.do("ask", text=text)
        return self.app.wait(lambda s: len(s["chat"]["messages"]) >= before + 2 and until(s), f"the answer to {text!r}", timeout)

    def answer(self, text, timeout=40):
        s = self.ask(text, lambda s: not s["chat"]["busy"] and s["chat"]["messages"][-1]["role"] == "assistant", timeout)
        return s["chat"]["messages"][-1]

    def asked(self, text, choice):
        """问一句会引出一次批准的，按选择回答；返回批准卡片与最后的回答。"""
        s = self.ask(text, lambda s: s["chat"]["approvals"])
        card = s["chat"]["approvals"][0]
        self.app.do("answer", choice=choice)
        s = self.app.wait(lambda s: not s["chat"]["busy"] and not s["chat"]["approvals"], "the turn to end")
        return card, s["chat"]["messages"][-1]

    def heard(self, question):
        """Agent 收到的这一问，连同随它交出的内容，原样（模拟的执行层存着）。"""
        prompts = [p for file in (self.here.home / "mock").glob("*.json") for p in json.loads(file.read_text())["prompts"] or []]
        return next(p for p in prompts if p.strip().endswith(question) and "<amai-agent-extract>" not in p)

    def connected(self, s):
        return s["agent"]["status"] == "connected"

    def pid(self, agent):
        found = re.search(r"pid = (\d+)", sh("launchctl", "print", f"gui/{os.getuid()}/{self.label}", check=False))
        return int(found[1]) if found else None

    # MARK: 场景

    def start(self):
        self.app.launch()
        s = self.app.wait(lambda s: s["hub"] == "running" and s["devices"], "the hub")
        self.mac = next(d["id"] for d in s["devices"] if d["caller"])
        self.mac_name = next(d["name"] for d in s["devices"] if d["caller"])
        self.check("没有启用 Agent：App 照常工作，面板说明怎样启用", s["chat"]["setup"] == "notSetUp" and set(s["issues"]) <= {"model"}, s["chat"])
        self.app.do("panel", on=1)
        self.shoot("panel-not-set-up")
        now = int(time.time())
        self.app.do("sample", tag="e30", **{"from": 1}, to=5, base=now - 600)
        self.app.wait(lambda s: s["outbox"]["records"] == 0 and s["outbox"]["stored"] >= 5, "the records")
        hits = self.app.do("search", text="walruse30")
        self.check("记录与检索不依赖 Agent", len(hits) == 5, hits)
        for hit in hits:
            self.app.do("privacy", observation=hit["id"], level=1)

    def install(self):
        problem = self.app.do("agent-install", timeout=100)
        s = self.app.wait(self.connected, "the local agent")
        self.check("安装在这台 Mac 上：后台服务启动，App 连上", problem == "" and s["chat"]["setup"] == "", s["agent"])
        out = self.here.cli("service", "status")
        self.label = re.search(r"com\.amai\.agent\S*", out)[0]
        self.check("由 launchd 运行，不是 App 的子进程", self.pid(self.here), out)

    def chat(self):
        got = self.answer("你好")
        self.check("提问得到回答", got["text"] == "echo: 你好" and not got["note"], got)
        got = self.answer("SEEN zebra")
        self.check("没有说过的，Agent 不知道", got["text"] == "no", got)
        got = self.answer("SEEN 你好")
        self.check("接着问：是同一段对话", got["text"] == "yes", got)
        got = self.answer(f"SEEN Device: {self.mac_name}")
        self.check("实时上下文随问题一起交出", got["text"] == "yes", got)
        self.shoot("panel-chat")
        self.fresh()
        self.answer("第二段对话")
        titles = self.app.do("sessions")
        self.check("历史里有两段对话，最近的在前", titles[:2] == ["第二段对话", "你好"], titles)
        self.app.do("open-session", title="你好")
        s = self.app.wait(lambda s: len(s["chat"]["messages"]) == 8, "the first conversation")
        self.check("切换回第一段：内容都在", s["chat"]["messages"][0]["text"] == "你好" and s["chat"]["messages"][1]["text"] == "echo: 你好", s["chat"]["messages"])
        got = self.answer("SEEN 你好")
        self.check("恢复的对话接着用", got["text"] == "yes", got)

    def screen(self):
        self.app.do("panel", on=0)
        self.app.show("Notes", "com.apple.Notes", "Juniper launch", selection="Harbour freight is 4200 yen",
                      text=f"Budget review moved to Thursday\nOPENAI_API_KEY={self.SECRET}\nBring the blue folder")
        self.app.do("hot-key")
        s = self.app.wait(lambda s: s["chat"]["visible"] and s["chat"]["focus"] == "Juniper launch", "the panel")
        self.check("按快捷键：面板出现，已经读好用户正在看的窗口", True)
        self.shoot("panel-screen")
        self.answer("屏幕上有什么")
        got = self.heard("屏幕上有什么")
        self.check("应用、窗口标题、选中的文字和屏幕上的文字随问题一起交出", all(text in got for text in (
            'Active app: Notes — window "Juniper launch"', "Harbour freight is 4200 yen", "Budget review moved to Thursday", "Bring the blue folder")), got)
        self.check("屏幕上的凭据没有交出，留下了说明", "a1B2" not in got and "[withheld by Amai's privacy rules]" in got, got)
        self.app.do("attach-screen", on=1)
        got = self.answer("LOOK 截图")
        self.check("打开「带上屏幕」：截图随问题一起交出", re.fullmatch(r"sees image/jpeg of \d{4,} bytes", got["text"]), got)
        self.app.show(*App.PRIVATE)
        got = self.answer("LOOK 被排除的应用")
        told = self.heard("LOOK 被排除的应用")
        self.check("前台是密码管理器：什么都不读，也不截图，告诉 Agent 没有读",
                   got["text"].strip() == "sees" and "Screen: not read" in told and not re.search("Vault|harbour office|hunter2", told), (got, told))
        self.check("面板说明屏幕被隐私规则拦下", self.app.status()["chat"]["blocked"])
        self.app.do("attach-screen", on=0)
        before = len(self.app.status()["chat"]["messages"])
        self.app.do("ask", text="我的密码是 hunter2")
        s = self.app.wait(lambda s: s["chat"]["banner"], "the explanation")
        self.check("输入里含有密码：没有发出，说明原因", len(s["chat"]["messages"]) == before and not s["chat"]["busy"], s["chat"])
        self.shoot("panel-withheld")
        self.answer("第一行\n密码：hunter2\n第三行")
        s = self.app.status()
        self.check("只拦下含有密码的那一行", "hunter2" not in json.dumps(s["chat"]["messages"]) and "第三行" in s["chat"]["messages"][-1]["text"], s["chat"]["messages"][-2:])

    def views(self):
        """设置、引导与配对窗口各种语言截一遍，检查排版用。"""
        if not self.shots:
            return
        self.app.do("device-control", on=1)
        self.app.do("device-grant", capability="command", mode="ask", device=self.mac)
        self.app.wait(lambda s: self.mac in s["device_control"]["attached"], "this Mac to be attached")
        for language in ("zh-Hans", "en", "ja"):
            self.app.do("interface-language", language=language)
            time.sleep(1)
            self.shoot(f"settings-{language}", "assistant-settings")
            self.shoot(f"onboarding-{language}", "onboarding")
            self.shoot(f"panel-{language}")
            self.shoot(f"pairing-{language}", "pairing")
        self.app.do("interface-language", language="zh-Hans")

    def stopping(self):
        self.ask("SLEEP", lambda s: s["chat"]["busy"] and s["chat"]["messages"][-1]["activity"] == "正在思考…")
        self.shoot("panel-running")
        self.app.do("stop-turn")
        s = self.app.wait(lambda s: not s["chat"]["busy"], "the interruption")
        self.check("中断任务", s["chat"]["messages"][-1]["note"] == "已停止。", s["chat"]["messages"][-1])

    def approvals(self):
        self.app.do("panel", on=0)
        s = self.ask("RUN touch report.txt", lambda s: s["chat"]["approvals"] and s["chat"]["visible"])
        card = s["chat"]["approvals"][0]
        self.check("要批准时面板自己出现，说明在哪台机器上做什么", "touch report.txt" in card["detail"] and "运行命令" in card["title"] and card["longer"], card)
        self.shoot("panel-approval-command")
        self.check("内容多了，面板的大小不变", s["chat"]["size"] == "460×580", s["chat"]["size"])
        self.app.do("answer", choice="deny")
        s = self.app.wait(lambda s: not s["chat"]["busy"], "the refusal")
        self.check("拒绝：没有执行", s["chat"]["messages"][-1]["text"] == "run refused", s["chat"]["messages"][-1])
        card, got = self.asked("RUN touch report.txt", "once")
        self.check("允许一次：执行", got["text"] == "run allowed", got)
        card, got = self.asked("RUN touch report.txt", "longer")
        self.check("只允许过一次的，下次再问；这次选本次对话都允许", got["text"] == "run allowed", got)
        got = self.answer("RUN touch report.txt")
        self.check("本次对话里不再询问一模一样的命令", got["text"] == "run allowed", got)
        card, got = self.asked("RUN touch other.txt", "deny")
        self.check("别的命令仍然询问", got["text"] == "run refused", got)

    def memories(self):
        problem = self.app.do("access", scopes=self.SCOPES)
        s = self.app.wait(lambda s: s["access"]["link"].startswith("connected"), "the agent to reach the hub")
        self.check("授权之后 Agent 连上 Amai", problem == "" and s["access"]["scopes"] == self.SCOPES and s["agent"]["hub"] == "amai-mcp", s["access"])
        got = self.answer('CALL amai/search_observations {"query": "walruse30"}')
        self.check("读到 Amai 的个人记录", "Verify e30" in got["text"], got)
        got = self.answer('CALL memory_write {"text": "E30 的发布日是星期五", "kind": "fact"}')
        self.check("写进 Agent 自己的记忆", "Remembered" in got["text"], got)
        self.fresh()
        got = self.answer('CALL memory_search {"query": "发布日"}')
        self.check("另一段对话里找得到 Agent 自己的记忆", "星期五" in got["text"], got)
        self.app.do("access", scopes={name: -1 for name in self.SCOPES})
        got = self.answer('CALL amai/search_observations {"query": "walruse30"}')
        self.check("收回授权：马上读不到", "Verify e30" not in got["text"], got)
        self.app.do("access", scopes=self.SCOPES)

    def device(self):
        self.app.do("access", scopes={"memory:general": 1})
        self.app.wait(lambda s: s["access"]["link"].startswith("connected"), "the agent to reach the hub")
        got = self.answer("CALL amai/list_devices {}")
        self.check("没有允许操作时，设备列表里看不出能做什么", '"allowed"' not in got["text"] or "run_command" not in got["text"], got)
        self.app.do("device-control", on=1)
        s = self.app.wait(lambda s: s["device_control"]["node"] == "attached" and self.mac in s["device_control"]["attached"], "this Mac to be attached")
        self.check("打开「允许操作这台 Mac」：经 Hub 可以操作", "command" in s["device_control"]["attached"][self.mac], s["device_control"])
        command = json.dumps({"device": self.mac_name, "command": "echo from-$(uname)"}, ensure_ascii=False)
        got = self.answer(f"CALL amai/run_command {command}")
        self.check("没有授权的操作：不问，直接拒绝", "from-Darwin" not in got["text"], got)
        self.app.do("device-grant", capability="command", mode="ask", device=self.mac)
        s = self.ask(f"CALL amai/run_command {command}", lambda s: s["chat"]["approvals"])
        card = s["chat"]["approvals"][0]
        self.check("授权为先问我：面板显示哪台设备、什么命令，命令不能长期允许",
                   self.mac_name in card["title"] and card["detail"] == "echo from-$(uname)" and not card["longer"], card)
        self.shoot("panel-approval-device")
        self.app.do("answer", choice="deny")
        s = self.app.wait(lambda s: not s["chat"]["busy"], "the refusal")
        self.check("拒绝：没有执行", "from-Darwin" not in s["chat"]["messages"][-1]["text"], s["chat"]["messages"][-1])
        card, got = self.asked(f"CALL amai/run_command {command}", "once")
        self.check("允许一次：在这台设备上执行，结果回到对话里", "from-Darwin" in got["text"], got)
        self.app.do("device-grant", capability="view", mode="allow", device=self.mac)
        self.app.show("Safari", "com.apple.Safari", "Ferry timetable", text=f"Last boat leaves at 21:40\n{self.SECRET}")
        got = self.answer("CALL amai/get_current_context " + json.dumps({"device": self.mac_name}, ensure_ascii=False))
        self.check("直接允许的不问：Agent 自己去读这台设备现在的屏幕，凭据同样不交出",
                   "Ferry timetable" in got["text"] and "21:40" in got["text"] and "a1B2" not in got["text"], got)
        self.app.show(*App.PRIVATE)
        self.app.do("device-control", on=0)
        self.app.wait(lambda s: s["device_control"]["node"] == "stopped" and not s["device_control"]["attached"], "this Mac to be detached")
        got = self.answer(f"CALL amai/run_command {command}")
        self.check("关上「允许操作这台 Mac」：授权还在，但不能操作", "from-Darwin" not in got["text"], got)

    def restarts(self):
        self.ask("SLEEP", lambda s: s["chat"]["busy"] and s["chat"]["messages"][-1]["activity"] == "正在思考…")
        os.kill(self.pid(self.here), signal.SIGKILL)
        began = time.time()
        s = self.app.wait(lambda s: self.connected(s) and not s["chat"]["busy"], "the agent to come back", 60)
        self.timings["reconnect_after_crash_s"] = round(time.time() - began, 1)
        self.check("Agent 崩溃后由 launchd 重新启动，界面自动恢复，中断的一轮说明了结果", s["chat"]["messages"][-1]["note"] != "", s["chat"]["messages"][-1])
        got = self.answer("还在吗")
        self.check("恢复之后接着用", got["text"] == "echo: 还在吗", got)
        self.app.quit()
        self.check("退出 App：Agent 照常运行", self.pid(self.here))
        self.app.launch()
        s = self.app.wait(lambda s: s["hub"] == "running" and self.connected(s), "the relaunched app", 60)
        titles = self.app.do("sessions")
        self.check("重新打开 App：自动连上，对话都在", "CALL amai/list_devices {}" in titles, titles)
        self.app.do("panel", on=1)

    def disabling(self):
        self.app.do("agent-enable", on=0)
        s = self.app.wait(lambda s: s["agent"]["status"] == "disabled", "the agent to be disabled")
        self.check("停用：后台服务停下，面板说明", self.pid(self.here) is None and s["chat"]["setup"] == "disabled", s["chat"]["setup"])
        self.shoot("panel-disabled")
        self.app.do("sample", tag="off", **{"from": 1}, to=3, base=int(time.time()) - 300)
        self.app.wait(lambda s: s["outbox"]["records"] == 0, "the records")
        self.check("停用时记录与检索照常", len(self.app.do("search", text="walrusoff")) == 3)
        self.app.do("agent-enable", on=1, timeout=100)
        self.app.wait(self.connected, "the agent to be enabled")
        got = self.answer("又启用了")
        self.check("重新启用：接着用", got["text"] == "echo: 又启用了", got)

    def removing(self):
        self.app.do("agent-forget", timeout=60)
        s = self.app.wait(lambda s: s["agent"]["status"] == "notSetUp", "the agent to be removed")
        self.check("移除：服务停下，读取记忆与操作设备的授权都收回",
                   self.pid(self.here) is None and s["access"]["scopes"] == {} and s["device_control"]["grants"] == [], (s["access"], s["device_control"]))
        self.check("它的数据留在原处", (self.here.home / "state").exists())

    def pairing(self):
        address = self.there.address
        self.app.do("agent-pair", address=address)
        s = self.app.wait(lambda s: s["agent"]["pairing_problem"], "the unreachable message")
        self.check("另一台机器上的 Agent 没有运行：说明连不上", s["agent"]["pairing"] == "address", s["agent"])
        self.there.start()
        time.sleep(1)
        self.app.do("agent-pair", address=address)
        self.app.wait(lambda s: s["agent"]["pairing"] == "code", "the code field")
        code = self.there.api("/v1/pairing")[0]["code"]
        self.app.do("agent-code", code="0000-0000")
        s = self.app.wait(lambda s: s["agent"]["pairing_problem"], "the message")
        self.check("验证码不对：可以再试", s["agent"]["pairing"] == "code" and "2" in s["agent"]["pairing_problem"], s["agent"])
        self.app.do("agent-code", code=code.lower())
        s = self.app.wait(self.connected, "the remote agent")
        self.check("输入验证码：配对完成，连上另一台机器上的 Agent", s["agent"]["place"] and s["chat"]["setup"] == "", s["agent"])
        got = self.answer("远程的你好")
        self.check("经 TLS 对话", got["text"] == "echo: 远程的你好", got)

    def remote(self):
        problem = self.app.do("access", scopes=self.SCOPES)
        s = self.app.wait(lambda s: s["access"]["link"].startswith("connected"), "the remote agent to reach the hub")
        self.check("授权之后 Hub 开始接受网络连接，远程的 Agent 经 TLS 连上",
                   problem == "" and s["agent"]["hub"].startswith("https://") and s["agent"]["hub"].startswith("https://127.") != self.is_distant and s["listen"],
                   (s["access"], s["agent"], s["listen"]))
        got = self.answer('CALL amai/search_observations {"query": "walruse30"}')
        self.check("远程的 Agent 读到 Amai 的个人记录", "Verify e30" in got["text"], got)
        self.ask("SLEEP", lambda s: s["chat"]["busy"] and s["chat"]["messages"][-1]["activity"] == "正在思考…")
        self.there.stop()
        s = self.app.wait(lambda s: s["agent"]["status"].startswith("offline"), "the agent to be offline")
        self.shoot("panel-offline")
        self.check("Agent 离线：说明连不上，会一直重试", "Amai Agent" in s["agent"]["status"], s["agent"])
        self.there.start()
        began = time.time()
        s = self.app.wait(lambda s: self.connected(s) and not s["chat"]["busy"], "the agent to come back", 60)
        self.timings["reconnect_after_offline_s"] = round(time.time() - began, 1)
        got = self.answer("回来了")
        self.check("重新上线：自动恢复，接着用", got["text"] == "echo: 回来了", got)

    def operate(self):
        """另一台 Mac 上的 Agent 经 Hub 操作这台；它没有响应、崩溃时界面怎样。"""
        version = sh("sw_vers", "-productVersion")
        self.app.do("device-control", on=1)
        for capability, mode in (("command", "ask"), ("view", "allow")):
            self.app.do("device-grant", capability=capability, mode=mode, device=self.mac)
        self.app.wait(lambda s: self.mac in s["device_control"]["attached"], "this Mac to be attached")
        card, got = self.asked("CALL amai/run_command " + json.dumps({"device": self.mac_name, "command": "sw_vers -productVersion"}, ensure_ascii=False), "once")
        self.check("另一台机器上的 Agent 在这台 Mac 上运行命令，面板先问过", self.mac_name in card["title"] and version in got["text"], (card, got))
        self.app.show("Safari", "com.apple.Safari", "Ferry timetable", text=f"Last boat leaves at 21:40\n{self.SECRET}")
        got = self.answer("CALL amai/get_current_context " + json.dumps({"device": self.mac_name}, ensure_ascii=False))
        self.check("它读到这台 Mac 现在的屏幕，凭据没有交出", "21:40" in got["text"] and "a1B2" not in got["text"], got)
        self.app.show(*App.PRIVATE)
        self.there.signal("SIGSTOP")
        began = time.time()
        self.app.wait(lambda s: s["agent"]["status"].startswith("offline"), "the frozen agent to be noticed", 90)
        self.timings["frozen_noticed_s"] = round(time.time() - began, 1)
        self.there.signal("SIGCONT")
        began = time.time()
        self.app.wait(self.connected, "the agent to answer again", 60)
        self.timings["frozen_back_s"] = round(time.time() - began, 1)
        got = self.answer("醒了吗")
        self.check("那台机器睡着又醒来（冻结进程）：说明连不上，之后自动恢复", got["text"] == "echo: 醒了吗", got)
        self.ask("SLEEP", lambda s: s["chat"]["busy"] and s["chat"]["messages"][-1]["activity"] == "正在思考…")
        self.there.signal("SIGKILL")
        began = time.time()
        s = self.app.wait(lambda s: self.connected(s) and not s["chat"]["busy"], "the agent to come back", 60)
        self.timings["reconnect_after_crash_s"] = round(time.time() - began, 1)
        self.check("它崩溃后由那台的 launchd 重新启动，界面自动恢复，中断的一轮说明了结果", s["chat"]["messages"][-1]["note"] != "", s["chat"]["messages"][-1])

    def claude(self):
        """换成真实的 Claude Code：任务在那台机器上执行，也操作这台。"""
        for text in ("用户的牙医是佐藤医生，诊所在中野", "用户下一次看牙约在 2027 年 1 月 14 日 10:30", "用户每周三晚上去游泳", "用户订了 2 月去札幌的机票"):
            self.told(text)
        problem = self.app.do("agent-backend", name="claude")
        self.app.wait(lambda s: s["agent"]["backend"] == "claude", f"the backend to change ({problem})")
        self.fresh()
        here, there = sh("sw_vers", "-productVersion"), self.there.run("sw_vers -productVersion")
        assert here != there, "两台的系统版本相同，分不清是谁执行的"
        place = self.app.status()["agent"]["place"]
        _, cards = self.asks("在那台机器上执行任务", "你运行在哪台机器上？运行 sw_vers -productVersion 看看它的 macOS 版本。", [re.escape(there)])
        self.check("在那台机器上执行任务：先在面板里问过，写明是哪台", len(cards) == 1 and place in cards[0]["title"], (place, cards))
        _, cards = self.asks("操作这台 Mac", f"在我的「{self.mac_name}」上也查一下。", [re.escape(here)])
        self.check("操作这台 Mac：先在面板里问过，写明是哪台", len(cards) == 1 and self.mac_name in cards[0]["title"], cards)
        self.app.show("Mail", "com.apple.mail", "Re: Quarterly review", selection="Please bring the blue folder.", text=(
            f"The quarterly review has moved to Thursday at 15:00 in room Juniper.\nOPENAI_API_KEY={self.SECRET}\nPlease bring the blue folder."))
        self.app.do("panel", on=0)
        self.app.do("hot-key")
        self.fresh()
        self.asks("屏幕与选中的文字", "会议改到什么时候？我选中的这句话是什么意思？", ["15|3 ?点|三点", "蓝"])
        self.app.show(*App.PRIVATE)
        self.asks("写进它自己的记忆", "记住：Juniper 的发布会定在 2027 年 1 月 14 日上午 10 点。", [""])
        self.fresh()
        got, _ = self.asks("两套记忆", "Juniper 发布会那天，我有没有别的安排会撞上？", ["牙", "10"])
        self.check("两套记忆：没有提醒，自己都查了", {"mcp__amai__search_memory", "mcp__amai-agent__memory_search"} <= {t.split()[0] for t in got["tools"]} or got["sources"], got)

    def told(self, text):
        """往这个实例的 Hub 里写一条合成的个人记忆，等于在主窗口里新建一条。"""
        store = self.app.home / "Library/Application Support/Amai/store"
        sh("curl", "-sSf", "--unix-socket", store / "host.sock", "http://hub/amai.v1.MemoryService/CreateMemory",
           "-H", "Content-Type: application/json", "-H", "Amai-Protocol-Version: 1", "-H", "Authorization: Bearer " + (store / "local-token").read_text().strip(),
           "-d", json.dumps({"category": "general", "section": "Notes", "text": text, "sourceDays": ["2026-12-20"], "privacyLevel": "PRIVACY_LEVEL_L1"}))

    def asks(self, name, question, wanted, choice="once"):
        """问真实的模型：要批准的都按 choice 回答；记下每一问的耗时、用过的工具与回答。"""
        began, first, cards = time.time(), None, []
        before = len(self.app.status()["chat"]["messages"])
        self.app.do("ask", text=question)
        while time.time() - began < 120:
            chat = self.app.status().get("chat") or {"messages": [], "approvals": []}
            if len(chat["messages"]) >= before + 2:
                if first is None and chat["messages"][-1]["text"]:
                    first = round(time.time() - began, 1)
                if chat["approvals"]:
                    cards.append(chat["approvals"][0])
                    self.shoot(f"model-{name}-approval")
                    self.app.do("answer", choice=choice)
                    self.app.wait(lambda s: chat["approvals"][0] not in s["chat"]["approvals"], "the decision")
                elif not chat["busy"]:
                    break
            time.sleep(0.1)
        got = chat["messages"][-1]
        self.timings[f"model_{name}"] = {"first_text_s": first, "done_s": round(time.time() - began, 1), "tools": got["tools"]}
        self.say(f"  {question}\n    → {got['text']!r} {got['note']}\n    {self.timings[f'model_{name}']} {cards}")
        self.check(f"{name}：回答里有该有的内容", all(re.search(w, got["text"]) for w in wanted), got)
        self.shoot(f"model-{name}")
        return got, cards

    def model(self):
        for text in ("The user cycles to the office when the weather is dry", "The user prefers window seats on trains", "The user's sister lives in Lyon",
                     "The user drinks green tea in the morning", "The user plays the cello in an amateur orchestra", "The user is learning Portuguese",
                     "The user buys vegetables at the Saturday market", "The user's bicycle has a blue frame", "用户的牙医是佐藤医生，诊所在中野",
                     "用户下一次看牙约在 2027 年 1 月 14 日 10:30", "用户每周三晚上去游泳", "用户订了 2 月去札幌的机票"):
            self.told(text)
        self.app.do("access", scopes=self.SCOPES)
        self.app.wait(lambda s: s["access"]["link"].startswith("connected"), "the agent to reach the hub")
        self.app.show("Mail", "com.apple.mail", "Re: Quarterly review", text=(
            f"The quarterly review has moved to Thursday at 15:00 in room Juniper.\nOPENAI_API_KEY={self.SECRET}\nPlease bring the blue folder."))
        self.app.do("panel", on=0)
        self.app.do("hot-key")
        self.asks("屏幕", "这封邮件说会议改到什么时候，在哪个房间？", ["15|3 ?点|三点", "Juniper"])
        self.app.show("Safari", "com.apple.Safari", "Harbour notes", selection="The ferry leaves at dawn, so pack your bags tonight.", text="Harbour notes")
        self.asks("选区", "翻译成中文", ["船|轮渡|渡轮", "今晚"])
        self.fresh()
        got, _ = self.asks("个人记忆", "我下次看牙是什么时候？", ["14", "10[:：点]30|10 ?点半"])
        self.check("个人记忆：没有提醒，自己去查了 Amai", any("search" in tool for tool in got["tools"]) and got["sources"], got)
        self.asks("自己的记忆", "记住：Juniper 的发布会定在 2027 年 1 月 14 日上午 10 点。", [""])
        self.check("自己的记忆：写进了 Agent 的长期记忆", "Juniper" in self.here.cli("memory", "list"))
        self.fresh()
        self.asks("两套记忆", "Juniper 发布会那天，我有没有别的安排会撞上？", ["牙", "10"])
        self.app.do("device-control", on=1)
        self.app.do("device-grant", capability="command", mode="ask", device=self.mac)
        self.app.wait(lambda s: self.mac in s["device_control"]["attached"], "this Mac to be attached")
        version = sh("sw_vers", "-productVersion")
        _, cards = self.asks("命令", "在这台 Mac 上运行 sw_vers -productVersion，告诉我结果。", [re.escape(version)])
        self.check("命令：先在面板里问过", len(cards) == 1 and "sw_vers" in cards[0]["detail"], cards)
        self.app.do("attach-screen", on=1)
        self.asks("截图", "截图右下角画着什么图形，什么颜色？", ["圆", "橙"])
        self.app.do("attach-screen", on=0)

    def revoked(self):
        self.there.cli("clients", "rm", self.there.api("/v1/clients")[0]["id"])
        s = self.app.wait(lambda s: s["agent"]["status"].startswith("needsPairing"), "the revocation", 60)
        self.check("在 Agent 那边移除这台 Mac：说明需要重新配对", True)
        self.shoot("panel-needs-pairing")
        self.app.do("agent-forget")
        self.app.wait(lambda s: s["agent"]["status"] == "notSetUp", "the agent to be removed")

    def run(self):
        steps = self.STEPS[self.flow] + (["operate", "claude"] if self.is_distant else [])
        steps = [s for s in steps if s == "start" or not self.args.only or s in self.args.only.split(",")]
        steps.sort(key=lambda s: s == "revoked")
        step = ""
        try:
            for step in steps:
                began = time.time()
                self.say(f"— {step}")
                getattr(self, step)()
                self.timings[f"step_{step}_s"] = round(time.time() - began, 1)
        except Exception as error:  # 记下来，照样收尾
            self.check(f"{step} 完成", False, f"{type(error).__name__}: {error}")
        finally:
            if self.args.keep:
                self.say(f"kept: {self.root}")
            else:
                self.cleanup()

    def cleanup(self):
        socket_path = self.app.home / "Library/Application Support/Amai/store/host.sock"
        for step in (
            self.app.quit, lambda: self.here.cli("service", "uninstall", check=False), self.there.remove,
            lambda: sh("security", "delete-generic-password", "-s", "Amai Host Client", "-a", socket_path, check=False),
            # 没有正常退出的：只按这次运行自己的目录找。
            lambda: sh("pkill", "-f", f"{self.root}/", check=False), lambda: time.sleep(1),
            lambda: sh("defaults", "delete", self.app.bundle, check=False),
            # 真实的 Claude Code 为这次的目录存下的会话。
            lambda: [shutil.rmtree(d) for d in (Path.home() / ".claude/projects").glob(re.sub("[^A-Za-z0-9]", "-", str(self.root.resolve())) + "-*")],
            lambda: shutil.rmtree(self.root),
        ):
            try:
                step()
            except Exception as error:
                self.say(f"cleanup: {error}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--shots")
    parser.add_argument("--only")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--out")
    parser.add_argument("--flow", choices=Run.STEPS)
    parser.add_argument("--there", metavar="SSH")
    arguments = parser.parse_args()
    started = time.time()
    runs = [Run(arguments, flow) for flow in Run.STEPS if flow == (arguments.flow or flow) and (arguments.flow or flow != "model")]
    threads = [threading.Thread(target=run.run) for run in runs]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    checks = [check for run in runs for check in run.checks]
    passed = sum(check["ok"] for check in checks)
    print(f"{passed}/{len(checks)}，{time.time() - started:.0f} 秒")
    if arguments.out:
        Path(arguments.out).write_text(json.dumps(
            {"passed": passed, "total": len(checks), "seconds": round(time.time() - started), "timings": {run.flow: run.timings for run in runs}, "checks": checks},
            ensure_ascii=False, indent=2) + "\n")
    sys.exit(0 if passed == len(checks) else 1)
