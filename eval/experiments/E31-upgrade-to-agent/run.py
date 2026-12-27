#!/usr/bin/env python3
"""E31：日常实例从 0.5.0（内置助手）升级到助手由 Amai Agent 驱动的版本，退回，再升级（合成数据，README.md）。

  python3 run.py --old <0.5.0 的 Amai.app> --new <新的 Amai.app> --fixture <frozen-v0.3-store/amai.sqlite.gz>

两个都是真实的正式包，用 scripts/switch/switch-daily.sh 换。安装目录、数据、偏好域与主目录都在 /tmp 下的替身里；启动 App 用的是换了标识符、
重新签名的副本（正式的标识符会读到日常实例的偏好、授权与钥匙串），只开几秒，不记录屏幕、不调用模型。做法与 E27 相同。
"""
import argparse, gzip, json, os, plistlib, shutil, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "E27-upgrade-rollback"))
from run import TRUTH, VOLATILE, Hub, check, checks, contents, different, migrations, query, schema, writing  # noqa: E402

SWITCH = HERE.parents[2] / "scripts/switch/switch-daily.sh"
REVERSE = (HERE / "reverse-0009.sql").read_text()
BUNDLE, DOMAIN = "com.amai.app.verify.e31", "com.amai.switch-e31"
# 内置助手的一段旧对话（0.5.0 的 index/assistant.sqlite 的格式；对话属于一台设备，"local" 是本机令牌的身份），与它的模型选择。
CHAT = """
INSERT INTO sessions VALUES ('local/s-1', 'Orchard question', 1797465600, 1797465660);
INSERT INTO messages VALUES ('m-1', 'local/s-1', 'user', 'Where is the orchard?', '[]', 1797465600);
INSERT INTO messages VALUES ('m-2', 'local/s-1', 'assistant', 'Behind the harbor.', '[]', 1797465660);
"""
ASSISTANT = {"model": {"source": "MODEL_SOURCE_CLAUDE_CODE", "claudeCodeModel": "sonnet"}, "cloudAcknowledged": True, "screenUserInput": True}


def sh(*args, **kw):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, **kw)


def cdhash(app):
    return next(l for l in sh("codesign", "-dvvv", app).stderr.splitlines() if l.startswith("CDHash="))


def main(a):
    work = Path(tempfile.mkdtemp(prefix="amai-e31-", dir="/tmp"))
    home, apps = work / "home", work / "Applications"
    root = home / "Library/Application Support/Amai"
    try:
        memory = work / "memory"
        for d in (root / "store", apps, memory):
            d.mkdir(parents=True)
        installed = apps / "Amai.app"
        sh("ditto", a.old, installed)
        (root / "config.json").write_text(json.dumps({"memory": {"root": str(memory), "language": "en"}, "extraction": {"modelTag": "synthetic"},
                                                      "memoryGeneration": {"enabled": False, "initialBackfillHours": 12}}))
        for d in (BUNDLE, DOMAIN):
            sh("defaults", "delete", d)
        sh("defaults", "write", BUNDLE, "amai.onboardingCompleted", "-bool", "true")

        def hub():
            return Hub(installed / "Contents/MacOS/amai-hub", root, work)

        def switch(step, *args):
            r = sh("/bin/bash", SWITCH, step, *args, "--yes", "--apps-dir", apps, "--support", root, "--domain", DOMAIN, "--home", home, "--claude-bin", "/usr/bin/true")
            if r.returncode:
                print(r.stdout[-1500:], r.stderr[-800:])
            return r.returncode == 0

        def launch(name):
            """已安装的包换个标识符启动，返回它写下的状态。"""
            copy, out = work / "run/Amai.app", work / f"report-{name}"
            shutil.rmtree(copy, ignore_errors=True)
            sh("ditto", installed, copy)
            info = copy / "Contents/Info.plist"
            p = plistlib.loads(info.read_bytes())
            p["CFBundleIdentifier"] = BUNDLE
            info.write_bytes(plistlib.dumps(p))
            sh("codesign", "--force", "--sign", "-", copy / "Contents/MacOS/amai-mcp")
            sh("codesign", "--force", "--sign", "-", copy)
            env = {k: v for k, v in os.environ.items() if not k.startswith("AMAI_")} | {"CFFIXED_USER_HOME": str(home)}
            try:
                sh(copy / "Contents/MacOS/Amai", "--verify-report", out, env=env, timeout=90)
            except subprocess.TimeoutExpired:
                return {"hub": "timeout"}
            words = " ".join((out / "report.txt").read_text().splitlines()).split()
            return dict(w.split("=", 1) for w in words if "=" in w)

        def running(state):
            return state.get("hub") == "running" and state.get("startupError") == "none"

        def conversations(h):
            sessions = h.call("AssistantService/ListAssistantSessions", {}).get("sessions", [])
            return [(s["title"], [m["text"] for m in h.call("AssistantService/GetAssistantTranscript", {"sessionId": s["id"]})["messages"]]) for s in sessions]

        print("== 起点：0.5.0")
        first = hub()
        db, chats = first.db, first.store / "index/assistant.sqlite"
        db.write_bytes(gzip.decompress(Path(a.fixture).read_bytes()))
        with writing(db) as c:
            c.execute(TRUTH)
        r = first.cli("adoption", "run", "--data-dir", str(first.store), "--swift-root", str(root), "--memory-dir", str(memory), "--json")
        check("0.5.0 接管合成库", r.returncode == 0, r.stderr[-300:])
        state = launch("old")
        check("0.5.0 的 App 启动", running(state), state)
        with hub() as h:
            version = h.call("SettingsService/GetSettings", {}).get("version", 0)
            h.call("SettingsService/UpdateSettings", {"settings": {"assistant": ASSISTANT}, "updateMask": "assistant", "expectedVersion": version})
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Orchard note from the old version", "privacyLevel": "PRIVACY_LEVEL_L1"})
            # 0.5.0 每次启动都换掉没有本机文件的令牌（新版不会）：留着文件，后面才好逐行比较。
            h.cli("mcp-token", "issue", "--client", "amai-agent-air", "--out", str(h.store / "mcp-tokens/amai-agent-air.token"), "--data-dir", str(h.store), "--socket", str(h.sock))
            for principal, scope in (("external:mcp:amai-agent-air", "memory:work"), ("assistant", "memory:work"), ("assistant", "activity")):
                h.call("PrivacyService/SetGrant", {"principal": principal, "scope": scope, "maxLevel": "PRIVACY_LEVEL_L1"})
            before = h.observations()
        with writing(chats) as c:
            c.executescript(CHAT)
        with hub() as h:
            talked = conversations(h)
            chosen = h.call("SettingsService/GetSettings", {})["settings"]["assistant"]
        check("有一段旧对话，助手选好了模型", len(talked) == 1 and len(talked[0][1]) == 2 and chosen["model"]["claudeCodeModel"] == "sonnet", (talked, chosen))
        check("迁移到 0008", migrations(db)[-1] == 8)
        base, base_schema = contents(db, VOLATILE), schema(db)

        print("== 升级")
        check("upgrade-preflight", switch("upgrade-preflight", a.new))
        check("upgrade", switch("upgrade", a.new))
        backup = next((root.parent / "Amai-backups").glob("pre-upgrade-*"))
        check("装上的包与原包相同，签名有效", cdhash(installed) == cdhash(a.new) and sh("codesign", "--verify", "--strict", "--deep", installed).returncode == 0)
        check("旧包原样留在备份里", cdhash(backup / "replaced-Amai.app") == cdhash(a.old))
        check("备份的校验和", sh("shasum", "-a", "256", "-c", "--quiet", "SHA256SUMS", cwd=backup).returncode == 0)
        state = launch("new")
        check("新的 App 启动并迁移", running(state) and migrations(db)[-1] == 9, state)
        changed = different(base, contents(db, VOLATILE | {"device_grant"}))
        check("原有的行逐表相同（含记忆、令牌与授权）", not changed, changed)
        changed = different(base_schema, schema(db))
        check("表结构只多了 device_grant", {c for c in changed if "device_grant" not in c} == set(), changed)
        check("完整性", query(db, "PRAGMA integrity_check") == [("ok",)] and not query(db, "PRAGMA foreign_key_check"))
        device = query(db, "SELECT id FROM device WHERE revoked_at IS NULL ORDER BY created_at DESC LIMIT 1")[0][0]
        with hub() as h:
            check("旧对话读得到", conversations(h) == talked)
            check("没有人自动得到操作设备的权限", not h.call("DeviceControlService/GetDeviceControl", {}).get("grants"))
            h.call("DeviceControlService/SetDeviceGrant", {"grant": {"principal": "external:mcp:amai-agent-air", "deviceId": device,
                                                                      "capability": "DEVICE_CAPABILITY_COMMAND", "mode": "DEVICE_GRANT_MODE_ASK"}})
            settings = h.call("SettingsService/GetSettings", {})
            h.call("SettingsService/UpdateSettings", {"settings": {"assistant": {"screenUserInput": False}}, "updateMask": "assistant", "expectedVersion": settings["version"]})
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Harbor note written after the upgrade", "privacyLevel": "PRIVACY_LEVEL_L1"})
            h.call("ObservationService/EraseRange", {"fromTime": "2026-12-17T00:00:00Z", "toTime": "2026-12-17T01:20:00Z"})
            left = h.observations()
        check("升级之后用了一段时间：授权、改设置、写记忆、删一段时间", left < before and len(query(db, "SELECT 1 FROM device_grant")) == 1, f"{before} → {left}")
        used = contents(db, VOLATILE | {"device_grant"})

        print("== 退回 0.5.0")
        check("upgrade-rollback --no-launch", switch("upgrade-rollback", "--no-launch") and cdhash(installed) == cdhash(a.old))
        state = launch("old-refuses")
        check("只换回旧包：Hub 起不来，不动数据库", not running(state) and migrations(db)[-1] == 9 and used == contents(db, VOLATILE | {"device_grant"}), state.get("hub"))
        r = subprocess.run(["sqlite3", "-bail", str(db)], input=REVERSE, text=True, capture_output=True)
        check("撤回迁移：表结构与升级前相同", r.returncode == 0 and migrations(db)[-1] == 8 and not different(base_schema, schema(db)), r.stderr or different(base_schema, schema(db)))
        state = launch("old-again")
        check("0.5.0 的 App 启动", running(state), state)
        with hub() as h:
            now = contents(db, VOLATILE)
            check("升级后写的在，删掉的没有回来", h.observations() == left and used == now, {t: (used.get(t), now.get(t)) for t in different(used, now)})
            check("旧对话还在", conversations(h) == talked)
            back = h.call("SettingsService/GetSettings", {})["settings"]["assistant"]
        check("内置助手原来选的模型还在，新版改的设置也在", back.get("model") == chosen["model"] and back.get("cloudAcknowledged") and not back.get("screenUserInput"), back)
        check("完整性", query(db, "PRAGMA integrity_check") == [("ok",)] and not query(db, "PRAGMA foreign_key_check"))

        print("== 再次升级")
        check("upgrade", switch("upgrade", a.new))
        state = launch("new-again")
        check("新的 App 启动并迁移", running(state) and migrations(db)[-1] == 9, state.get("hub"))
        now = contents(db, VOLATILE | {"device_grant"})
        check("数据不变；操作设备要重新授权", used == now and not query(db, "SELECT 1 FROM device_grant"), different(used, now))
    finally:
        for d in (BUNDLE, DOMAIN):
            sh("defaults", "delete", d)
        sh("security", "delete-generic-password", "-s", "Amai Host Client", "-a", root / "store/host.sock")
        if a.keep:
            print("kept", work)
        else:
            shutil.rmtree(work)
    print(f"\n{sum(checks)}/{len(checks)}")
    return 0 if all(checks) else 1


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ("--old", "--new", "--fixture"):
        p.add_argument(name, required=True, type=lambda s: str(Path(s).resolve()))
    p.add_argument("--keep", action="store_true")
    sys.exit(main(p.parse_args()))
