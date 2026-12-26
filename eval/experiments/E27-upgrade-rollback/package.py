#!/usr/bin/env python3
"""E27 的安装包部分：真实的正式包用 scripts/switch/switch-daily.sh 升级、回滚、再升级，每一步都启动 App 看它的状态（合成数据）。

  python3 package.py --old <v0.4.0 的 Amai.app> --new <新的 Amai.app> --fixture <frozen-v0.3-store/amai.sqlite.gz>

安装目录、数据、偏好域与主目录都在 /tmp 下的替身里。启动 App 用的是换了标识符、重新签名的副本（同 scripts/verify-instance.sh）：
正式的标识符会读到日常实例的偏好、授权与钥匙串。App 只开几秒，写下状态就自己退出；不记录屏幕、不运行记忆生成、不调用模型。
"""
import argparse, gzip, json, os, plistlib, shutil, subprocess, sys, tempfile
from pathlib import Path

from run import CARRY, REVERSE, TRUTH, Hub, check, checks, migrations, query, writing

SWITCH = CARRY.parent / "switch-daily.sh"
BUNDLE, DOMAIN = "com.amai.app.verify.e27", "com.amai.switch-e27"


def sh(*args, **kw):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, **kw)


def cdhash(app):
    return next(l for l in sh("codesign", "-dvvv", app).stderr.splitlines() if l.startswith("CDHash="))


def main(a):
    work = Path(tempfile.mkdtemp(prefix="amai-e27p-", dir="/tmp"))
    try:
        home, apps = work / "home", work / "Applications"
        root = home / "Library/Application Support/Amai"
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
            return r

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

        def count():
            with hub() as h:
                return h.observations() if h.ready else None

        first = hub()
        first.db.write_bytes(gzip.decompress(Path(a.fixture).read_bytes()))
        with writing(first.db) as c:
            c.execute(TRUTH)
        r = first.cli("adoption", "run", "--data-dir", str(first.store), "--swift-root", str(root), "--memory-dir", str(memory), "--json")
        check("v0.4.0 接管合成库", r.returncode == 0, r.stderr[-300:])
        s = launch("old")
        check("v0.4.0 的 App 启动", s.get("version") == "0.4.0" and s.get("hub") == "running" and s.get("startupError") == "none", s)
        before = count()

        print("== 升级")
        check("upgrade-preflight", switch("upgrade-preflight", a.new).returncode == 0)
        check("upgrade", switch("upgrade", a.new).returncode == 0)
        backup = next((root.parent / "Amai-backups").glob("pre-upgrade-*"))
        check("装上的包与原包相同，签名有效", cdhash(installed) == cdhash(a.new) and sh("codesign", "--verify", "--strict", "--deep", installed).returncode == 0)
        check("旧包原样留在备份里", cdhash(backup / "replaced-Amai.app") == cdhash(a.old))
        check("备份的校验和", sh("shasum", "-a", "256", "-c", "--quiet", "SHA256SUMS", cwd=backup).returncode == 0)
        check("备份里的库停在升级前", migrations(backup / "support/store/amai.sqlite")[-1] == 6)
        s = launch("new")
        check("0.5.0 的 App 启动并迁移", s.get("version") == "0.5.0" and s.get("hub") == "running" and s.get("startupError") == "none" and migrations(first.db)[-1] == 8, s)
        check("数量不变", count() == before, before)
        with hub() as h:
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Harbor note written after the upgrade", "privacyLevel": "PRIVACY_LEVEL_L1"})
            h.call("ObservationService/EraseRange", {"fromTime": "2026-12-17T00:00:00Z", "toTime": "2026-12-17T01:20:00Z"})
            left = h.observations()

        print("== 回滚")
        check("upgrade-rollback --no-launch", switch("upgrade-rollback", "--no-launch").returncode == 0 and cdhash(installed) == cdhash(a.old))
        s = launch("old-refuses")
        check("只换回旧包：Hub 起不来（App 几秒后还在重试），不动数据库", (s.get("hub") == "restarting" or s.get("hub", "").startswith("failed")) and migrations(first.db)[-1] == 8, s.get("hub"))
        shutil.copytree(first.store, work / "saved", ignore=shutil.ignore_patterns("*.sock"))
        r = subprocess.run(["sqlite3", "-bail", str(first.db)], input=REVERSE, text=True, capture_output=True)
        journal = first.store / "tombstones.journal"
        journal.write_text("".join(l + "\n" for l in journal.read_text().splitlines() if "device" not in json.loads(l)))
        check("撤回迁移", r.returncode == 0 and migrations(first.db)[-1] == 6, r.stderr)
        s = launch("old-again")
        check("v0.4.0 的 App 启动", s.get("version") == "0.4.0" and s.get("hub") == "running" and s.get("startupError") == "none", s)
        check("升级后写的在，删掉的没有回来", count() == left < before and query(first.db, "SELECT COUNT(*) FROM memory WHERE text LIKE 'Harbor%'")[0][0] == 1, f"{before} → {left}")

        print("== 再次升级")
        check("upgrade", switch("upgrade", a.new).returncode == 0)
        s = launch("new-again")
        check("0.5.0 的 App 启动", s.get("version") == "0.5.0" and s.get("hub") == "running" and migrations(first.db)[-1] == 8, s.get("hub"))
        check("数量不变", count() == left)
        check("完整性", query(first.db, "PRAGMA integrity_check") == [("ok",)])
    finally:
        for d in (BUNDLE, DOMAIN):
            sh("defaults", "delete", d)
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
