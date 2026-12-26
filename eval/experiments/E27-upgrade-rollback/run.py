#!/usr/bin/env python3
"""E27：从已发布的版本升级到这个分支、再回滚（合成数据，README.md）。

  python3 run.py --old <v0.4.0 的 amai-hub> --new <这个分支的 amai-hub> --fixture <frozen-v0.3-store/amai.sqlite.gz>

全部在 /tmp 下的临时目录里（HOME 也指过去），凭据存文件、不做定时备份、不运行记忆生成、不调用模型。不碰正式安装的数据与进程。
"""
import argparse, contextlib, gzip, json, os, shutil, signal, sqlite3, subprocess, sys, tempfile, time
from pathlib import Path

TRUTH = "INSERT INTO cursor (name, position, updated_at) VALUES ('memory.truth.database', 1797465600, 1797465600) ON CONFLICT(name) DO NOTHING"
CARRY = Path(__file__).resolve().parents[3] / "scripts/switch/carry-restrictions.py"
REVERSE = (Path(__file__).parent / "reverse-0008.sql").read_text()  # 就地撤回迁移 0007、0008
checks = []


def check(name, ok, detail=""):
    checks.append(bool(ok))
    print(("✓ " if ok else "✗ ") + name + (f"  {detail}" if detail != "" else ""), flush=True)


class Hub:
    def __init__(self, binary, root, work):
        self.binary, self.root, self.work = str(binary), Path(root), Path(work)
        self.store, self.db = self.root / "store", self.root / "store/amai.sqlite"
        self.sock = self.work / "h.sock"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("AMAI_HUB_")}
        self.env |= {"HOME": str(self.work / "home"), "AMAI_HUB_SECRETS": "file", "AMAI_HUB_BACKUP_DIR": "off"}

    def cli(self, *args):
        return subprocess.run([self.binary, *args], env=self.env, capture_output=True, text=True)

    def __enter__(self):
        (self.store / "host.json").unlink(missing_ok=True)
        (self.work / "host.toml").touch()
        started = time.time()
        self.log = open(self.work / "serve.log", "w+")
        self.p = subprocess.Popen([self.binary, "serve", "--config", str(self.work / "host.toml"), "--data-dir", str(self.store),
                                   "--socket", str(self.sock), "--listen", "off", "--memory-generation=off"], env=self.env, stderr=self.log, stdout=self.log)
        while time.time() - started < 30 and self.p.poll() is None and not (self.store / "host.json").exists():
            time.sleep(0.02)
        self.ready = self.p.poll() is None and (self.store / "host.json").exists()
        self.seconds = round(time.time() - started, 2)
        return self

    def __exit__(self, *_):
        if self.p.poll() is None:
            self.p.send_signal(signal.SIGTERM)
        self.status = self.p.wait(timeout=30)

    def call(self, method, body):
        out = subprocess.run(["curl", "-s", "--max-time", "10", "--unix-socket", str(self.sock), "-H", "Content-Type: application/json",
                              "-H", "Amai-Protocol-Version: 1", "-H", f"Authorization: Bearer {(self.store / 'local-token').read_text().strip()}",
                              "-d", json.dumps(body), f"http://h/amai.v1.{method}"], capture_output=True, text=True).stdout
        reply = json.loads(out)
        if "code" in reply:
            raise RuntimeError(f"{method}: {reply}")
        return reply

    def observations(self):
        s = self.call("PrivacyService/GetStatistics", {})
        return int(s.get("statistics", s).get("observations", 0))


@contextlib.contextmanager
def writing(db):
    c = sqlite3.connect(db)
    try:
        with c:
            yield c
    finally:
        c.close()


def query(db, sql):
    c = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        return c.execute(sql).fetchall()
    finally:
        c.close()


def contents(db, skip=()):
    """每张普通表：旧版本就有的列的全部行（不看顺序）。"""
    out = {}
    for (name,) in query(db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND sql NOT LIKE '%VIRTUAL%'"):
        if name in skip or "_fts" in name:
            continue
        columns = [c[1] for c in query(db, f"PRAGMA table_info({name})") if not (name in ("tombstone", "mcp_token") and c[1] == "device_id")]
        out[name] = sorted(map(repr, query(db, f"SELECT {','.join(columns)} FROM {name}")))
    return out


def schema(db):
    return {n: " ".join(s.split()) for n, s in query(db, "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE '%_fts%'")}


def different(a, b):
    return sorted(k for k in a.keys() | b.keys() if a.get(k) != b.get(k))


def migrations(db):
    return [v for v, in query(db, "SELECT version FROM host_migration ORDER BY version")]


# Hub 每次启动、退出都会改的表：不算进"数据没有变"。
VOLATILE = {"host_migration", "change_state", "change_log", "cursor", "export_file", "hub_task", "setting", "host_setting", "device"}


def main(a):
    work = Path(tempfile.mkdtemp(prefix="amai-e27-", dir="/tmp"))
    (work / "home").mkdir()
    try:
        root = work / "Amai"
        (root / "store").mkdir(parents=True)
        memory = work / "memory"
        memory.mkdir()
        (root / "config.json").write_text(json.dumps({"memory": {"root": str(memory), "language": "en"}, "extraction": {"modelTag": "synthetic"},
                                                      "memoryGeneration": {"enabled": False, "initialBackfillHours": 12}}))
        old, new = Hub(a.old, root, work), Hub(a.new, root, work)
        old.db.write_bytes(gzip.decompress(Path(a.fixture).read_bytes()))
        with writing(old.db) as c:
            c.execute(TRUTH)

        print("== 起点：v0.4.0 的库")
        r = old.cli("adoption", "run", "--data-dir", str(old.store), "--swift-root", str(root), "--memory-dir", str(memory), "--json")
        check("v0.4.0 接管合成库", r.returncode == 0, "" if r.returncode == 0 else (r.stdout + r.stderr)[-400:])
        with old as h:
            check("v0.4.0 启动", h.ready)
            before_count = h.observations()
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Orchard note from the old version", "privacyLevel": "PRIVACY_LEVEL_L1"})
            for client in ("old-agent", "revoked-agent"):
                h.cli("mcp-token", "issue", "--client", client, "--data-dir", str(old.store), "--socket", str(h.sock))
            # 备用回滚用（"回滚 D"）：升级之后要删、改、调高、收回的东西。
            remember = lambda text: h.call("MemoryService/CreateMemory", {"category": "work", "text": text, "privacyLevel": "PRIVACY_LEVEL_L1"})
            for text in ("Quarry memory to delete", "Lantern memory to edit", "Meadow memory to raise"):
                remember(text)
            for name in ("Juniper Tester", "Rowan Tester"):
                h.call("PeopleService/CreatePerson", {"displayName": name, "privacyLevel": "PRIVACY_LEVEL_L1"})
            h.call("NoteService/CreateNote", {"scope": {"category": "work"}, "body": "Pebble note to delete", "privacyLevel": "PRIVACY_LEVEL_L1"})
            for scope in ("memory:work", "activity"):
                h.call("PrivacyService/SetGrant", {"principal": "external:mcp:old-agent", "scope": scope, "maxLevel": "PRIVACY_LEVEL_L1"})
        check("迁移到 0006", migrations(old.db) == [1, 2, 3, 4, 5, 6], migrations(old.db))
        base, base_schema = contents(old.db, VOLATILE), schema(old.db)
        print(f"  {before_count} 条感知数据，{sum(map(len, base.values()))} 行")
        backup = work / "backup-store"
        shutil.copytree(old.store, backup, ignore=shutil.ignore_patterns("*.sock"))

        print("== 升级")
        with new as h:
            check("新版直接打开", h.ready)
            check("数量不变", h.observations() == before_count, h.observations())
        print(f"  启动到就绪 {new.seconds} 秒")
        check("迁移 0007、0008 已应用", migrations(new.db) == [1, 2, 3, 4, 5, 6, 7, 8])
        check("原有的行逐表相同", not different(base, contents(new.db, VOLATILE)), different(base, contents(new.db, VOLATILE)))
        changed = different(base_schema, schema(new.db))
        check("表结构只多了两列", changed == ["mcp_token", "tombstone"], changed)
        check("完整性", query(new.db, "PRAGMA integrity_check") == [("ok",)] and not query(new.db, "PRAGMA foreign_key_check"))
        with new as h:
            check("再次打开不重做迁移", h.ready and migrations(new.db)[-1] == 8)

        print("== 升级之后用一段时间")
        with new as h:
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Harbor note written after the upgrade", "privacyLevel": "PRIVACY_LEVEL_L1"})
            h.call("ObservationService/EraseRange", {"fromTime": "2026-12-17T00:00:00Z", "toTime": "2026-12-17T01:20:00Z"})
            after_erase = h.observations()
        check("写了一条记忆，删了一段时间", after_erase < before_count, f"{before_count} → {after_erase}")
        # 限于一台设备的删除（ADR-0025）与其他设备的令牌：直接写进库与日志，形状与产品写的相同。
        with writing(new.db) as c:
            seq = c.execute("SELECT MAX(id) FROM tombstone").fetchone()[0] + 1
            first, last = c.execute("SELECT MIN(wall_time), MAX(wall_time) FROM capture").fetchone()
            c.execute("INSERT INTO tombstone (id, start_time, end_time, created_at, device_id) VALUES (?, ?, ?, ?, 'dev-elsewhere')", (seq, first - 1, last + 1, time.time()))
            c.execute("INSERT INTO mcp_token (id, client, token_hash, created_at, device_id) VALUES ('t-elsewhere', 'remote-agent', x'00', ?, 'dev-elsewhere')", (time.time(),))
        journal = new.store / "tombstones.journal"
        with journal.open("a") as f:
            f.write(json.dumps({"seq": seq, "start": first - 1, "end": last + 1, "created_at": time.time(), "device": "dev-elsewhere"}, separators=(",", ":")) + "\n")
        with new as h:
            check("限于另一台设备的删除不影响本机数据", h.observations() == after_erase, h.observations())
        used = work / "used"
        shutil.copytree(new.store, used, ignore=shutil.ignore_patterns("*.sock"))

        def reset(source):
            shutil.rmtree(root / "store")
            shutil.copytree(source, root / "store")

        texts = lambda db: {t for t, in query(db, "SELECT text FROM memory")}
        print("== 只换回旧包")
        frozen = contents(old.db)
        with old as h:
            refused = not h.ready
        check("v0.4.0 拒绝打开", refused, f"退出码 {old.status}")
        check("拒绝时不改动数据库", not different(frozen, contents(old.db)) and migrations(old.db)[-1] == 8)

        print("== 回滚 A：现在文档里的做法（整个换回升级前的 store）")
        reset(backup)
        with old as h:
            check("v0.4.0 启动", h.ready)
            n = h.observations()
        check("【预期的缺陷】升级后删掉的数据又回来了", n == before_count, f"{after_erase} → {n}")
        check("升级后写的记忆不在（另存的库里有）", "Harbor note written after the upgrade" not in texts(old.db))

        print("== 回滚 B：换回升级前的 store，删除日志用升级后的（去掉限于一台设备的行）")
        reset(backup)
        keep = [l for l in (used / "tombstones.journal").read_text().splitlines() if "device" not in json.loads(l)]
        (old.store / "tombstones.journal").write_text("".join(l + "\n" for l in keep))
        with old as h:
            check("v0.4.0 启动", h.ready)
            n = h.observations()
        check("升级后删掉的数据没有回来，其余都在", n == after_erase, n)

        print("== 回滚 B 但不去掉那些行")
        reset(backup)
        shutil.copy(used / "tombstones.journal", old.store / "tombstones.journal")
        with old as h:
            n = h.observations() if h.ready else None
        check("【证明必须去掉】旧版会把它当成全部设备的，多删数据", n is not None and n < after_erase, n)

        print("== 回滚 C：就地撤回两条迁移，保留升级后的数据")
        reset(used)
        r = subprocess.run(["sqlite3", "-bail", str(old.db)], input=REVERSE, text=True, capture_output=True)
        check("撤回成功", r.returncode == 0, r.stderr.strip())
        (old.store / "tombstones.journal").write_text("".join(l + "\n" for l in keep))
        check("表结构与升级前相同", not different(base_schema, schema(old.db)), different(base_schema, schema(old.db)))
        with old as h:
            check("v0.4.0 启动", h.ready)
            check("数量与回滚前相同，删掉的没有回来", h.observations() == after_erase, h.observations())
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Glacier note after the rollback", "privacyLevel": "PRIVACY_LEVEL_L1"})
        check("升级前、升级后、回滚后写的记忆都在", {"Orchard note from the old version", "Harbor note written after the upgrade", "Glacier note after the rollback"} <= texts(old.db))
        check("完整性", query(old.db, "PRAGMA integrity_check") == [("ok",)] and not query(old.db, "PRAGMA foreign_key_check"))
        with new as h:
            check("之后还能再升级", h.ready and h.observations() == after_erase and migrations(new.db)[-1] == 8)

        print("== 回滚 D（备用）：数据库坏了，换回升级前的库；其余文件用升级后的；再补上升级后的删除与限制")
        reset(backup)
        one = lambda db, sql: query(db, sql)[0][0]
        ident = {k: one(new.db, f"SELECT id FROM memory WHERE text LIKE '{k}%'") for k in ("Quarry", "Lantern", "Meadow")}
        person, note = one(new.db, "SELECT id FROM person WHERE display_name = 'Juniper Tester'"), one(new.db, "SELECT id FROM note WHERE body LIKE 'Pebble%'")
        gone_activity, raised_activity = (r[0] for r in query(new.db, "SELECT id FROM activity WHERE privacy_level IS NULL OR privacy_level < 3 ORDER BY id LIMIT 2"))
        with new as h:
            h.call("MemoryService/DeleteMemory", {"id": ident["Quarry"]})
            h.call("MemoryService/UpdateMemory", {"id": ident["Lantern"], "text": "Lantern memory, corrected"})
            h.call("MemoryService/SetMemoryPrivacy", {"id": ident["Meadow"], "level": "PRIVACY_LEVEL_L3"})
            h.call("ActivityService/DeleteActivity", {"id": gone_activity})
            h.call("ActivityService/SetActivityPrivacy", {"id": raised_activity, "level": "PRIVACY_LEVEL_L3"})
            h.call("PeopleService/DeletePerson", {"id": person})
            h.call("NoteService/DeleteNote", {"id": note})
            h.call("PrivacyService/RemoveGrant", {"principal": "external:mcp:old-agent", "scope": "activity"})
            token = one(new.db, "SELECT id FROM mcp_token WHERE client = 'revoked-agent'")
            check("吊销令牌", h.cli("mcp-token", "revoke", "--data-dir", str(new.store), "--socket", str(h.sock), token).returncode == 0)
            h.call("MemoryService/CreateMemory", {"category": "work", "text": "Harbor note written after the upgrade", "privacyLevel": "PRIVACY_LEVEL_L1"})
        shutil.rmtree(used)
        shutil.copytree(new.store, used, ignore=shutil.ignore_patterns("*.sock"))

        def spare():
            reset(used)
            for f in old.store.glob("amai.sqlite*"):
                f.unlink()
            shutil.copy(backup / "amai.sqlite", old.db)
            shutil.rmtree(old.store / "blobs", ignore_errors=True)
            if (backup / "blobs").exists():
                shutil.copytree(backup / "blobs", old.store / "blobs")

        def restrictions():
            return {
                "删掉的记忆": not query(old.db, f"SELECT 1 FROM memory WHERE id = '{ident['Quarry']}'"),
                "删掉的活动": not query(old.db, f"SELECT 1 FROM activity WHERE id = '{gone_activity}'"),
                "删掉的人物": not query(old.db, f"SELECT 1 FROM person WHERE id = '{person}'"),
                "人物的删除记录": bool(query(old.db, "SELECT 1 FROM person_tombstone")),
                "删掉的笔记": not query(old.db, f"SELECT 1 FROM note WHERE id = '{note}'"),
                "改过的记忆": one(old.db, f"SELECT text FROM memory WHERE id = '{ident['Lantern']}'") == "Lantern memory, corrected",
                "调高的记忆": one(old.db, f"SELECT privacy_level FROM memory WHERE id = '{ident['Meadow']}'") == 3,
                "调高的活动": one(old.db, f"SELECT privacy_level FROM activity WHERE id = '{raised_activity}'") == 3,
                "收回的授权": not query(old.db, "SELECT 1 FROM access_grant WHERE principal = 'external:mcp:old-agent' AND scope = 'activity'"),
                "吊销的令牌": one(old.db, "SELECT revoked_at IS NOT NULL FROM mcp_token WHERE client = 'revoked-agent'") == 1,
            }

        def carry(newer, *flags):
            return subprocess.run([sys.executable, str(CARRY), "--newer", str(newer), "--restored", str(old.db), *flags], capture_output=True, text=True)

        saved = (used / "amai.sqlite").read_bytes()
        spare()
        lost = [k for k, ok in restrictions().items() if not ok]
        check("【不补的话】这些全部失效", len(lost) == 10, "、".join(lost))
        before = contents(old.db)
        r = carry(used / "amai.sqlite")
        check("只比较时不写入", r.returncode == 0 and not different(before, contents(old.db)), r.stderr[-300:])
        r = carry(used / "amai.sqlite", "--apply")
        print("\n".join("    " + l.strip() for l in r.stdout.splitlines()))
        lost = [k for k, ok in restrictions().items() if not ok]
        check("补上之后全部保持", r.returncode == 0 and not lost, "、".join(lost) + r.stderr[-300:])
        touched = different(before, contents(old.db))
        kept = {"observation", "capture", "block", "content", "blob", "agent_run", "memory_revision"} & set(touched)
        check("感知数据没有改动", not kept, sorted(kept))
        check("另存的库没有改动", (used / "amai.sqlite").read_bytes() == saved)
        with old as h:
            check("v0.4.0 启动", h.ready)
            found = [h.call("MemoryService/SearchMemories", {"keywords": word}) for word in ("Quarry", "Meadow")]
            check("搜不到删掉的，其余照常", "Quarry" not in json.dumps(found[0]) and "Meadow" in json.dumps(found[1]))
        check("启动之后仍然保持", all(restrictions().values()), [k for k, ok in restrictions().items() if not ok])
        check("完整性", query(old.db, "PRAGMA integrity_check") == [("ok",)] and not query(old.db, "PRAGMA foreign_key_check"))
        r = carry(used / "amai.sqlite")
        check("再比较一次：没有要补的", r.returncode == 0 and all(l.rstrip().endswith("：0") for l in r.stdout.splitlines() if l.startswith("  ")), "" if r.returncode == 0 else r.stdout)

        spare()
        broken = work / "broken.sqlite"
        broken.write_bytes(b"not a database" * 1000)
        r = carry(broken, "--apply")
        check("另存的库读不出来：说明没有核对，并关掉外部访问", r.returncode == 3 and not query(old.db, "SELECT 1 FROM access_grant WHERE principal LIKE 'external:%'"), r.returncode)
    finally:
        if a.keep:
            print("kept", work)
        else:
            shutil.rmtree(work)
    print(f"\n{sum(checks)}/{len(checks)}")
    return 0 if all(checks) else 1


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ("--old", "--new", "--fixture"):
        p.add_argument(name, required=True)
    p.add_argument("--keep", action="store_true")
    sys.exit(main(p.parse_args()))
