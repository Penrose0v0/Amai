#!/usr/bin/env python3
"""E28：在日常数据库的本地副本上演练升级与回滚（README.md）。需要用户同意。

  python3 run.py --source <数据根目录，如 ~/Library/Application Support/Amai> --old <正在用的 amai-hub> --new <要升级到的 amai-hub>

- 原数据只读：数据库用 SQLite 的在线备份取一致的快照，图像用 APFS 克隆。
- 副本上的 Hub 都在沙箱里运行：没有网络（只有副本目录里的 Unix socket），只能写副本目录，读不到用户主目录，不能启动别的程序。
- 只输出数量、耗时、表名与字段名，不输出任何内容。结束时（包括失败）删除副本。
"""
import argparse, concurrent.futures, contextlib, hashlib, json, os, re, shutil, signal, sqlite3, subprocess, sys, tempfile, threading, time
from pathlib import Path

HERE = Path(__file__).parent
REVERSE = (HERE.parent / "E27-upgrade-rollback/reverse-0008.sql").read_text()
# Hub 每次启动、退出都会改的表：不算进"数据没有变"。
VOLATILE = {"host_migration", "change_state", "change_log", "cursor", "export_file"}
# 不参加逐行比较的列：新加的两列，以及 Hub 每次启动、连接时会重写的两列（设备表另外逐列比，见 device_changes）。
IGNORED = {("tombstone", "device_id"), ("mcp_token", "device_id"), ("device", "last_seen_at"), ("device", "name")}
checks = []


started = []  # 启动过的 Hub 进程：无论在哪里中断，删除副本之前都先停掉
output = threading.local()  # 并行的那条路径先攒着输出，最后一起打印


def say(text):
    held = getattr(output, "held", None)
    held.append(text) if held is not None else print(text, flush=True)


def check(name, ok, detail=""):
    checks.append((name, bool(ok)))
    say(("✓ " if ok else "✗ ") + name + (f"  {detail}" if detail != "" else ""))


def note(text):
    say("  " + text)


def clone(source, target):
    subprocess.run(["cp", "-Rcp", str(source), str(target)], check=True, stderr=subprocess.DEVNULL)


@contextlib.contextmanager
def connect(db, write=False):
    c = sqlite3.connect(db if write else f"file:{db}?mode=ro", uri=not write)
    try:
        with c:
            yield c
    finally:
        c.close()


def query(db, sql, args=()):
    with connect(db) as c:
        return c.execute(sql, args).fetchall()


def snapshot(source, target):
    """一致的快照：一步复制完，期间持有一个读事务；不改动来源。"""
    with connect(source) as s, connect(target, write=True) as t:
        s.backup(t, pages=-1)


def digest(rows):
    h, n = hashlib.blake2b(digest_size=16), 0
    for row in rows:
        h.update(repr(row).encode())
        n += 1
    return n, h.hexdigest()


def contents(db, only=None):
    """每张普通表（全文索引的内部表除外）全部行的数量与摘要，只看旧版本就有的列。"""
    out = {}
    with connect(db) as c:
        for (name,) in c.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND sql NOT LIKE '%VIRTUAL%'").fetchall():
            if name in VOLATILE or "_fts" in name or (only and name not in only):
                continue
            info = c.execute(f"PRAGMA table_info({name})").fetchall()
            columns = [i[1] for i in info if (name, i[1]) not in IGNORED]
            key = [i[1] for i in sorted((i for i in info if i[5]), key=lambda i: i[5])] or ["rowid"]
            out[name] = digest(c.execute(f"SELECT {','.join(columns)} FROM {name} ORDER BY {','.join(key)}"))
    return out


def different(a, b):
    return sorted(k for k in a.keys() | b.keys() if a.get(k) != b.get(k))


def devices(db):
    with connect(db) as c:
        rows = c.execute("SELECT * FROM device ORDER BY id")
        names = [d[0] for d in rows.description]
        return {row[names.index("id")]: dict(zip(names, row)) for row in rows}


def device_changes(a, b):
    """设备表里变了的列：(是不是 Hub 本机, 列名)。启动时 Hub 会重新登记本机的名称，连接时更新最近活跃的时间；别的都不该变。"""
    if a.keys() != b.keys():
        return {("设备增减", "")}
    return {("本机" if i == "local" else "其他设备", k) for i in a for k in a[i] if a[i][k] != b[i].get(k)}


DEVICE_EXPECTED = {("本机", "name"), ("本机", "last_seen_at"), ("其他设备", "last_seen_at")}


def schema(db):
    return {n: " ".join(s.split()) for n, s in query(db, "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL")}


def migrations(db):
    return [v for v, in query(db, "SELECT version FROM host_migration ORDER BY version")]


def sound(db):
    return query(db, "PRAGMA integrity_check") == [("ok",)] and not query(db, "PRAGMA foreign_key_check")


def missing_images(store):
    """数据库里登记、但文件不在或大小不符的图像数。"""
    bad = total = 0
    for path, size in query(store / "amai.sqlite", "SELECT path, bytes FROM blob"):
        total += 1
        f = next((p for p in (store / "blobs" / path, store / path) if p.exists()), None)
        bad += f is None or f.stat().st_size != size
    return bad, total


class Hub:
    def __init__(self, binary, root, work):
        self.binary, self.work = str(binary), work
        self.store, self.db, self.sock = root / "store", root / "store/amai.sqlite", root / "h.sock"
        self.env = {"HOME": str(work / "home"), "TMPDIR": str(work / "tmp"), "PATH": "/usr/bin:/bin", "TZ": time.tzname[0] and os.environ.get("TZ", ""),
                    "AMAI_HUB_SECRETS": "file", "AMAI_HUB_BACKUP_DIR": "off"}
        self.env = {k: v for k, v in self.env.items() if v}

    def __enter__(self):
        (self.store / "host.json").unlink(missing_ok=True)
        (self.work / "host.toml").touch()
        self.logfile = self.work / f"serve-{time.time_ns()}.log"
        begin = time.time()
        with self.logfile.open("w") as log:
            self.p = subprocess.Popen(["sandbox-exec", "-f", str(self.work / "profile.sb"), self.binary, "serve", "--config", str(self.work / "host.toml"),
                                       "--data-dir", str(self.store), "--socket", str(self.sock), "--listen", "off", "--mcp-listen", "off",
                                       "--memory-generation=off"], env=self.env, cwd=self.work, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
        started.append(self.p)
        while time.time() - begin < 600 and self.p.poll() is None and not (self.store / "host.json").exists():
            time.sleep(0.01)
        self.ready = self.p.poll() is None and (self.store / "host.json").exists()
        self.seconds = round(time.time() - begin, 2)
        return self

    def __exit__(self, *_):
        if self.p.poll() is None:
            self.p.send_signal(signal.SIGTERM)
        self.status = self.p.wait(timeout=120)

    def problems(self):
        """日志里警告与错误的固定说明（不含内容）及次数。"""
        out = {}
        for line in self.logfile.read_text().splitlines():
            with contextlib.suppress(ValueError):
                e = json.loads(line)
                if e.get("level") in ("WARN", "ERROR"):
                    key = f"{e['level']} {e.get('msg')} {e.get('job', '')} {e.get('category', '')}".strip()
                    out[key] = out.get(key, 0) + 1
        return out

    def call(self, method, body):
        out = subprocess.run(["curl", "-s", "--max-time", "600", "--unix-socket", str(self.sock), "-H", "Content-Type: application/json",
                              "-H", "Amai-Protocol-Version: 1", "-H", f"Authorization: Bearer {(self.store / 'local-token').read_text().strip()}",
                              "-d", json.dumps(body), f"http://h/amai.v1.{method}"], capture_output=True, text=True).stdout
        reply = json.loads(out) if out else {"code": "no_reply"}
        if set(reply) <= {"code", "message", "details"} and "code" in reply:
            raise RuntimeError(f"{method}: {reply['code']}")
        return reply

    def reads(self, days):
        """经接口读一遍：每个请求的结果的摘要。"""
        out = {}
        def add(name, method, body, drop=()):
            r = self.call(method, body)
            for d in drop:
                r.pop(d, None)
            out[name] = hashlib.blake2b(json.dumps(r, sort_keys=True).encode(), digest_size=12).hexdigest()
        add("memories", "MemoryService/SearchMemories", {"pageSize": 500})
        for d in days:
            add(f"day {d}", "ActivityService/ListDayActivities", {"day": d})
            add(f"screen {d}", "ObservationService/SearchObservations", {"fromTime": f"{d}T00:00:00Z", "toTime": f"{d}T23:59:59Z", "pageSize": 200})
        for i, w in enumerate(("会议", "Amai", "the")):
            add(f"search {i}", "ObservationService/SearchObservations", {"keywords": w, "pageSize": 200})
            add(f"activities {i}", "ActivityService/SearchActivities", {"keywords": w, "pageSize": 200})
        return out


def profile(work, binaries):
    return f"""(version 1)
(allow default)
(deny network*)
(allow network* (subpath "{work}"))
(deny file-write*)
(allow file-write* (subpath "{work}") (literal "/dev/null"))
(deny file-read* (subpath "/Users"))
(deny process-exec*)
(allow process-exec* {' '.join(f'(literal "{b}")' for b in binaries)})
"""


def sandbox_works(work, source):
    """同一份规则（只多放行 python）下：连不出去、写不到外面、读不到原数据、起不了别的程序。"""
    python = os.path.realpath(sys.executable)
    p = work / "probe.sb"
    p.write_text((work / "profile.sb").read_text().replace('(deny file-read* (subpath "/Users"))', f'(deny file-read* (subpath "{source}"))')
                 + f'(allow process-exec* (literal "{python}") (subpath "{os.path.dirname(os.path.dirname(python))}"))\n')
    code = f"""
import socket, subprocess, os
def denied(f):
    try: f(); return 0
    except PermissionError: return 1
    except OSError as e: return int(e.errno in (1, 13))
s = socket.socket()
print(denied(lambda: s.connect(('127.0.0.1', 9))), denied(lambda: socket.create_connection(('192.0.2.1', 443), 2)), denied(lambda: open('/tmp/amai-e28-probe', 'w')),
      denied(lambda: os.listdir({str(source)!r})), denied(lambda: subprocess.run(['/usr/bin/true'])))"""
    r = subprocess.run(["sandbox-exec", "-f", str(p), python, "-I", "-c", code], capture_output=True, text=True, cwd=work, env={"PATH": "/usr/bin:/bin", "HOME": str(work)})
    return r.stdout.split() == ["1"] * 5, r.stdout.strip() or f"退出码 {r.returncode}"


def run(a, work):
    source, root = Path(a.source).expanduser().resolve(), work / "Amai"
    for d in ("home", "tmp", "bin"):
        (work / d).mkdir()
    old_bin, new_bin = work / "bin/old", work / "bin/new"
    shutil.copy2(a.old, old_bin), shutil.copy2(a.new, new_bin)
    (work / "profile.sb").write_text(profile(work, (old_bin, new_bin)))

    print("== 取副本")
    ok, detail = sandbox_works(work, source)
    check("沙箱有效：连本机端口、连外网、写到外面、读原数据、启动程序都被拒绝", ok, "" if ok else detail)
    if not ok:
        return
    src_db = source / "store/amai.sqlite"
    src_before = (migrations(src_db), schema(src_db))
    (root / "store").mkdir(parents=True)
    t = time.time()
    snapshot(src_db, root / "store/amai.sqlite")
    note(f"数据库快照 {time.time() - t:.1f} 秒，{(root / 'store/amai.sqlite').stat().st_size / 1e9:.2f} GB")
    t = time.time()
    clone(source / "store/blobs", root / "store/blobs")
    note(f"图像克隆 {time.time() - t:.1f} 秒")
    for name in ("identity", "mcp-tokens", "local-token", "host-adoption.json", "tombstones.journal"):
        if (source / "store" / name).exists():
            clone(source / "store" / name, root / "store" / name)
    for f in (source / "store/index").rglob("*.sqlite"):
        target = root / "store/index" / f.relative_to(source / "store/index")
        target.parent.mkdir(parents=True, exist_ok=True)
        snapshot(f, target)
    db = root / "store/amai.sqlite"

    top, last = query(db, "SELECT MAX(id) FROM block")[0][0], query(db, "SELECT MAX(wall_time) FROM capture")[0][0]
    same = lambda p: (digest(connect_rows(p, "SELECT id, hash, text FROM block WHERE id <= ? ORDER BY id", top)),
                      digest(connect_rows(p, "SELECT id, wall_time FROM capture WHERE wall_time <= ? ORDER BY id", last)),
                      digest(connect_rows(p, "SELECT id, text, status FROM memory ORDER BY id")))
    x, y = same(src_db), same(db)
    check("副本与原库一致（快照时刻之前的内容块、采集、全部记忆逐行相同）", x == y, f"{y[0][0]} 个内容块，{y[1][0]} 次采集，{y[2][0]} 条记忆")
    check("副本完整性（integrity_check、foreign_key_check）", sound(db))
    bad, total = missing_images(root / "store")
    check("登记的图像都在副本里、大小相符", bad == 0, f"{total} 张，缺 {bad}")
    started_from = migrations(db)
    check("起点是迁移 0006", started_from == [1, 2, 3, 4, 5, 6], started_from)

    old, new = Hub(old_bin, root, work), Hub(new_bin, root, work)
    all_days = [d for d, in query(db, "SELECT DISTINCT day FROM activity ORDER BY day")]
    days = all_days[:: max(1, len(all_days) // 8)]

    print("== 起点：现在的版本打开副本")
    with old as h:
        check("现在的版本能打开", h.ready, f"启动到就绪 {h.seconds} 秒")
        base_reads = h.reads(days)
    with old as h:
        note(f"再启动一次 {h.seconds} 秒")
    base, base_schema, base_devices = contents(db), schema(db), devices(db)
    note(f"{len(base)} 张表 {sum(n for n, _ in base.values())} 行")
    backup = work / "backup"
    clone(root / "store", backup)

    def reset(source_dir):
        shutil.rmtree(root / "store")
        clone(source_dir, root / "store")

    print("== 升级")
    times = []
    for i in range(3):
        if i:
            reset(backup)
        with new as h:
            times.append(h.seconds)
            if not h.ready:
                break
    check("新版直接打开并完成迁移", h.ready and migrations(db) == [1, 2, 3, 4, 5, 6, 7, 8], migrations(db))
    with new as h:
        again = h.seconds
        upgraded_reads = h.reads(days)
    note(f"首次启动到就绪（含迁移，3 次）{times} 秒；之后不含迁移 {again} 秒")
    after = contents(db)
    check("原有的行逐表相同", not different(base, after), different(base, after))
    moved = device_changes(base_devices, devices(db))
    check("设备表只有本机名称与最近活跃时间变了", moved <= DEVICE_EXPECTED, sorted(moved))
    changed = different(base_schema, schema(db))
    check("表结构只多了两列", changed == ["mcp_token", "tombstone"], changed)
    check("升级后完整性", sound(db))
    delta = different(base_reads, upgraded_reads)
    check("经接口读到的结果相同", not delta, f"{len(base_reads)} 个请求" + (f"，不同：{delta}" if delta else ""))

    print("== 升级之后用一段时间：删除、新增")
    # 删一段两小时：在有图像、有活动、有记忆来源的日子里取采集最多的一段。
    hours = query(db, """SELECT CAST(c.wall_time / 7200 AS INT) AS slot, COUNT(DISTINCT c.id) AS n FROM capture c
                         WHERE EXISTS (SELECT 1 FROM activity a WHERE a.start_time < (CAST(c.wall_time / 7200 AS INT) + 1) * 7200 AND a.end_time > CAST(c.wall_time / 7200 AS INT) * 7200)
                           AND c.wall_time > (SELECT MAX(wall_time) FROM capture) - 20 * 86400 GROUP BY slot ORDER BY n DESC LIMIT 1""")
    low, high = hours[0][0] * 7200, (hours[0][0] + 1) * 7200
    stamp = lambda s: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(s))
    ids = lambda p, sql, *args: {r[0] for r in query(p, sql, args)}
    in_range = lambda p: (query(p, "SELECT COUNT(*) FROM capture WHERE wall_time >= ? AND wall_time < ?", (low, high))[0][0],
                          query(p, "SELECT COUNT(*) FROM observation WHERE wall_time >= ? AND wall_time < ?", (low, high))[0][0])
    blocks0, paths0 = ids(db, "SELECT id FROM block"), ids(db, "SELECT path FROM blob")
    acts0, mems0 = ids(db, "SELECT id FROM activity"), ids(db, "SELECT id FROM memory")
    had = in_range(db)
    with new as h:
        h.call("MemoryService/CreateMemory", {"category": "work", "text": "E28 written after the upgrade", "privacyLevel": "PRIVACY_LEVEL_L1"})
        t = time.time()
        reply = h.call("ObservationService/EraseRange", {"fromTime": stamp(low), "toTime": stamp(high)})
        erase_seconds = time.time() - t
        victim_memory = query(db, "SELECT id FROM memory WHERE status = 'active' AND origin LIKE 'agent:%' ORDER BY id LIMIT 1")[0][0]
        victim_activity = query(db, "SELECT id FROM activity ORDER BY start_time LIMIT 1")[0][0]
        single = h.call("MemoryService/DeleteMemory", {"id": victim_memory}).get("deleted"), h.call("ActivityService/DeleteActivity", {"id": victim_activity}).get("deleted")
    check("删掉一段两小时的数据", had[0] > 0 and in_range(db) == (0, 0), f"{had[0]} 次采集、{had[1]} 条感知数据，{erase_seconds:.1f} 秒")
    check("另外单独删掉一条记忆、一条活动", single == (True, True))
    gone_blocks, gone_paths = blocks0 - ids(db, "SELECT id FROM block"), paths0 - ids(db, "SELECT path FROM blob")
    gone_acts, gone_mems = acts0 - ids(db, "SELECT id FROM activity"), mems0 - ids(db, "SELECT id FROM memory")
    note(f"因此消失：{len(gone_blocks)} 个内容块、{len(gone_paths)} 张图像、{len(gone_acts)} 条活动、{len(gone_mems)} 条记忆")
    kept_text = ids(db, "SELECT DISTINCT text FROM block")
    gone_text = {t for i, t in query(backup / "amai.sqlite", "SELECT id, text FROM block") if i in gone_blocks and len(t) >= 8} - kept_text
    del kept_text
    note(f"其中 {len(gone_text)} 段文字（8 个字符以上）在别处没有出现过，用来检查是否重新出现")

    # 限于另一台设备的删除与令牌：形状与产品写的相同；回滚必须能去掉它们。
    until = time.time()  # 数据库与日志里要是同一个值，否则启动时会当成日志里另有一条、重放一次
    with connect(db, write=True) as c:
        seq = c.execute("SELECT MAX(id) FROM tombstone").fetchone()[0] + 1
        c.execute("INSERT INTO tombstone (id, start_time, end_time, created_at, device_id) VALUES (?, 0, ?, ?, 'dev-elsewhere')", (seq, until, until))
        c.execute("INSERT INTO mcp_token (id, client, token_hash, created_at, device_id) VALUES ('t-elsewhere', 'remote-agent', x'00', ?, 'dev-elsewhere')", (time.time(),))
    journal = root / "store/tombstones.journal"
    with journal.open("a") as f:
        f.write(json.dumps({"seq": seq, "start": 0, "end": until, "created_at": until, "device": "dev-elsewhere"}, separators=(",", ":")) + "\n")
    captures = query(db, "SELECT COUNT(*) FROM capture")[0][0]
    with new as h:
        t = time.time()
        while time.time() - t < a.soak:
            time.sleep(1)
        alive = h.p.poll() is None
    check(f"新版连续运行 {a.soak} 秒（周期任务跑过一轮），本机数据不受另一台设备的删除影响", alive and query(db, "SELECT COUNT(*) FROM capture")[0][0] == captures)
    note(f"日志里的警告与错误：{new.problems() or '无'}")

    def recovered(store):
        """删掉的东西里又出现的数量：范围内的采集与感知数据、内容块、文字、图像登记、图像文件。"""
        p = store / "amai.sqlite"
        return {"采集": in_range(p)[0], "感知数据": in_range(p)[1], "内容块": len(gone_blocks & ids(p, "SELECT id FROM block")),
                "文字": len(gone_text & ids(p, "SELECT DISTINCT text FROM block")), "图像登记": len(gone_paths & ids(p, "SELECT path FROM blob")),
                "图像文件": sum((store / "blobs" / g).exists() or (store / g).exists() for g in gone_paths)}

    def singles(p):
        return len((gone_acts) & ids(p, "SELECT id FROM activity")), len(gone_mems & ids(p, "SELECT id FROM memory"))

    r = recovered(root / "store")
    check("升级后的库与图像目录里没有删掉的数据", not any(r.values()), r)
    with new as h:
        used_reads = h.reads(days)
    used_state, used_devices = contents(db), devices(db)
    used = work / "used"
    clone(root / "store", used)
    keep = [l for l in journal.read_text().splitlines() if "device" not in json.loads(l)]

    def spare():
        """备用回滚：在另一个目录里、与主路径并行。"""
        output.held = []
        other = work / "spare"
        other.mkdir()
        clone(backup, other / "store")
        (other / "store/tombstones.journal").write_text("".join(l + "\n" for l in keep))
        p = other / "store/amai.sqlite"
        with Hub(old_bin, other, work) as h:
            check("旧版能打开并重放删除", h.ready, f"启动到就绪 {h.seconds} 秒")
            time.sleep(a.soak)
        r = recovered(other / "store")
        check("按时间段删掉的数据没有恢复", not any(r.values()), r)
        acts, mems = singles(p)
        act, mem = victim_activity in ids(p, "SELECT id FROM activity"), victim_memory in ids(p, "SELECT id FROM memory")
        note(f"单独删掉的又出现：活动 {int(act)}/1，记忆 {int(mem)}/1；删时间段时连带删掉的又出现：活动 {acts - act}，记忆 {mems - mem}")
        check("完整性", sound(p))
        return output.held

    pool = concurrent.futures.ThreadPoolExecutor(1)
    spare_run = pool.submit(spare)

    print("== 只换回旧版")
    with old as h:
        refused = not h.ready
    check("旧版拒绝打开", refused, f"退出码 {old.status}")
    check("拒绝时不改动数据", not different(used_state, contents(db)) and migrations(db)[-1] == 8)

    print("== 回滚（文档里的步骤：就地撤回迁移，处理删除日志）")
    t = time.time()
    done = subprocess.run(["sqlite3", "-bail", str(db)], input=REVERSE, text=True, capture_output=True)
    note(f"撤回 {time.time() - t:.2f} 秒")
    check("撤回成功", done.returncode == 0)
    journal.write_text("".join(l + "\n" for l in keep))
    check("表结构与升级前相同", not different(base_schema, schema(db)), different(base_schema, schema(db)))
    with old as h:
        check("旧版能打开", h.ready, f"启动到就绪 {h.seconds} 秒")
        back_reads = h.reads(days)
    state = contents(db)
    delta = different(used_state, state)
    check("除了另一台设备的删除记录与令牌，逐表与回滚前相同", set(delta) <= {"tombstone", "mcp_token"}, delta)
    moved = device_changes(used_devices, devices(db))
    check("设备表只有本机名称与最近活跃时间变了", moved <= DEVICE_EXPECTED, sorted(moved))
    check("经接口读到的结果与回滚前相同", not different(used_reads, back_reads), different(used_reads, back_reads))
    with old as h:
        h.call("MemoryService/CreateMemory", {"category": "work", "text": "E28 written after the rollback", "privacyLevel": "PRIVACY_LEVEL_L1"})
        t = time.time()
        while time.time() - t < a.soak:
            time.sleep(1)
        alive = h.p.poll() is None
    check(f"旧版连续运行 {a.soak} 秒", alive)
    note(f"日志里的警告与错误：{old.problems() or '无'}")
    r = recovered(root / "store")
    check("删掉的数据没有恢复", not any(r.values()) and singles(db) == (0, 0), r)
    check("升级后、回滚后写的记忆都在", len(ids(db, "SELECT id FROM memory WHERE text LIKE 'E28 written after the %'")) == 2)
    check("回滚后完整性", sound(db))
    bad, total = missing_images(root / "store")
    check("登记的图像都在", bad == 0, f"{total} 张，缺 {bad}")
    fts = subprocess.run(["sqlite3", "-bail", str(db)], input="".join(f"INSERT INTO {t}({t}, rank) VALUES('integrity-check', 1);\n" for t in ("block_fts", "activity_fts", "memory_fts", "person_fts")),
                         text=True, capture_output=True)
    check("全文索引与正文一致", fts.returncode == 0, "" if fts.returncode == 0 else f"退出码 {fts.returncode}")
    with new as h:
        again = h.ready, h.seconds
    r = recovered(root / "store")
    check("之后能再升级，删掉的数据仍然没有恢复", again[0] and migrations(db)[-1] == 8 and not any(r.values()) and singles(db) == (0, 0), f"{again[1]} 秒")

    print("== 备用回滚（库坏了才用：换回升级前的 store，删除日志用处理过的那一份）")
    print("\n".join(spare_run.result()))

    print("== 原数据")
    check("原库的迁移与表结构没有变", (migrations(src_db), schema(src_db)) == src_before)
    check("原库的内容没有变（快照时刻之前的内容块与采集；记忆由正在运行的日常实例更新，不比）", same(src_db)[:2] == x[:2])


def connect_rows(p, sql, *args):
    with connect(p) as c:
        yield from c.execute(sql, args)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ("--source", "--old", "--new"):
        p.add_argument(name, required=True)
    p.add_argument("--soak", type=int, default=150)
    a = p.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    work = Path(tempfile.mkdtemp(prefix="amai-e28-", dir="/private/tmp"))
    failed = None
    try:
        run(a, work)
    except Exception as e:  # 不打印可能带内容的说明
        import traceback
        failed = f"{type(e).__name__} 第 {traceback.extract_tb(e.__traceback__)[-1].lineno} 行"
        if isinstance(e, RuntimeError):
            failed += f" {e}"
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        for p in started:
            if p.poll() is None:
                p.kill()
                p.wait()
        for _ in range(5):
            shutil.rmtree(work, ignore_errors=True)
            if not work.exists():
                break
            time.sleep(1)
        print("== 清理")
        check("副本已删除，没有留下 Hub 进程", not work.exists() and all(p.poll() is not None for p in started))
    if failed:
        print("中断：" + failed)
    print(f"\n{sum(ok for _, ok in checks)}/{len(checks)}")
    sys.exit(0 if not failed and all(ok for _, ok in checks) else 1)
