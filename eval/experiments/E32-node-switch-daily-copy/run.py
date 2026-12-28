#!/usr/bin/env python3
"""E32：在日常数据库的本地副本上演练"换成跨平台 Node 的包、再换回来"时 Hub 这一侧（README.md）。需要用户同意。

  python3 run.py --source <数据根目录，如 ~/Library/Application Support/Amai> --old <正在用的 amai-hub> --new <新包里的 amai-hub>

隔离与清理的做法与 E28 相同，直接用它的：原数据只读，副本上的 Hub 都在沙箱里（没有网络、只能写副本目录、读不到主目录、不能启动别的程序），
记忆生成关闭；只输出数量、耗时、表名与列名；结束时（包括失败）删除副本。
"""
import argparse, importlib.util, os, shutil, signal, sys, tempfile, time, traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("e28", HERE.parent / "E28-daily-copy-rehearsal/run.py")
e28 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(e28)
from_e28 = "Hub check clone connect contents device_changes devices different digest connect_rows missing_images migrations note profile query sandbox_works schema snapshot sound"
Hub, check, clone, connect, contents, device_changes, devices, different, digest, connect_rows, missing_images, migrations, note, profile, query, sandbox_works, schema, snapshot, sound = (
    getattr(e28, name) for name in from_e28.split())

RULES = ("block", "context")  # 规则复检会改的两张表


def levels(db):
    """每个内容块与标题的隐私等级：不看是哪一版规则检测的。"""
    return (digest(connect_rows(db, "SELECT id, privacy_level, own_level FROM block ORDER BY id")),
            digest(connect_rows(db, "SELECT id, app_level, title_level FROM context ORDER BY id")))


def versions(db):
    return {table: dict(query(db, f"SELECT cloud_check, COUNT(*) FROM {table} GROUP BY 1")) for table in RULES}


def ids(db, sql, *args):
    return {r[0] for r in query(db, sql, args)}


def soak(hub, seconds):
    with hub as h:
        time.sleep(seconds)
        alive = h.p.poll() is None
    check(f"连续运行 {seconds} 秒（周期任务跑过一轮），能正常停下", alive and hub.status == 0, f"日志里的警告与错误：{hub.problems() or '无'}")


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
    src = source / "store/amai.sqlite"
    src_before = migrations(src), schema(src)
    (root / "store").mkdir(parents=True)
    begin = time.time()
    snapshot(src, root / "store/amai.sqlite")
    note(f"数据库快照 {time.time() - begin:.1f} 秒，{(root / 'store/amai.sqlite').stat().st_size / 1e9:.2f} GB")
    begin = time.time()
    clone(source / "store/blobs", root / "store/blobs")
    note(f"图像克隆 {time.time() - begin:.1f} 秒")
    for name in ("identity", "mcp-tokens", "local-token", "host-adoption.json", "tombstones.journal"):
        if (source / "store" / name).exists():
            clone(source / "store" / name, root / "store" / name)
    for f in (source / "store/index").rglob("*.sqlite"):
        target = root / "store/index" / f.relative_to(source / "store/index")
        target.parent.mkdir(parents=True, exist_ok=True)
        snapshot(f, target)
    db = root / "store/amai.sqlite"
    top, last = query(db, "SELECT MAX(id) FROM block")[0][0], query(db, "SELECT MAX(wall_time) FROM capture")[0][0]
    count = lambda p: query(p, "SELECT (SELECT COUNT(*) FROM block WHERE id <= ?), (SELECT COUNT(*) FROM capture WHERE wall_time <= ?)", (top, last))
    src_count = count(src)
    check("副本与原库的行数一致（快照时刻之前的内容块与采集）", src_count == count(db), src_count[0])
    check("副本完整性（integrity_check、foreign_key_check）", sound(db))
    bad, total = missing_images(root / "store")
    # 复制图像的这一会儿里，日常实例可能清理了过期的图像。
    check("登记的图像都在副本里、大小相符", bad == 0, f"{total} 张，缺 {bad}")

    old, new = Hub(old_bin, root, work), Hub(new_bin, root, work)
    days = [d for d, in query(db, "SELECT DISTINCT day FROM activity ORDER BY day")]
    days = days[:: max(1, len(days) // 8)]

    print("== 起点：现在的 Hub 打开副本")
    with old as h:
        check("能打开", h.ready, f"启动到就绪 {h.seconds} 秒")
        base_reads = h.reads(days)
        time.sleep(a.settle)
    base, base_schema, base_devices, base_levels = contents(db), schema(db), devices(db), levels(db)
    applied = migrations(db)
    note(f"{len(base)} 张表 {sum(n for n, _ in base.values())} 行；迁移到 {applied[-1]}；规则版本 {versions(db)}")

    print("== 换成新的 Hub")
    with new as h:
        check("直接打开", h.ready, f"启动到就绪 {h.seconds} 秒")
        reads = h.reads(days)
        time.sleep(a.settle)
    # 周期任务（保留期限、图像清理）会照常改动数据，放在逐表比较之后。
    check("没有新的迁移，表结构相同", migrations(db) == applied and schema(db) == base_schema)
    after = contents(db)
    changed = different(base, after)
    check("原有的行逐表相同（规则复检的两张表另外核对）", set(changed) <= set(RULES), changed or "")
    check("复检没有改变任何一处的隐私等级", levels(db) == base_levels, f"规则版本 {versions(db)}")
    check("设备表只有本机名称与最近活跃时间变了", device_changes(base_devices, devices(db)) <= e28.DEVICE_EXPECTED)
    delta = different(base_reads, reads)
    check("经接口读到的结果相同", not delta, f"{len(reads)} 个请求" + (f"，不同：{delta}" if delta else ""))
    check("完整性", sound(db))

    soak(new, a.soak)

    print("== 用一段时间：删除、新增、被强制结束")
    slot = query(db, """SELECT CAST(c.wall_time / 7200 AS INT) AS slot, COUNT(DISTINCT c.id) AS n FROM capture c
                        WHERE EXISTS (SELECT 1 FROM activity a WHERE a.start_time < (CAST(c.wall_time / 7200 AS INT) + 1) * 7200 AND a.end_time > CAST(c.wall_time / 7200 AS INT) * 7200)
                          AND c.wall_time > (SELECT MAX(wall_time) FROM capture) - 20 * 86400 GROUP BY slot ORDER BY n DESC LIMIT 1""")[0][0]
    low, high = slot * 7200, (slot + 1) * 7200
    stamp = lambda s: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(s))
    in_range = lambda: tuple(query(db, f"SELECT COUNT(*) FROM {t} WHERE wall_time >= ? AND wall_time < ?", (low, high))[0][0] for t in ("capture", "observation"))
    blocks, paths, acts, mems = (ids(db, f"SELECT {c} FROM {t}") for c, t in (("id", "block"), ("path", "blob"), ("id", "activity"), ("id", "memory")))
    had = in_range()
    with new as h:
        h.call("MemoryService/CreateMemory", {"category": "work", "text": "E32 written by the new hub", "privacyLevel": "PRIVACY_LEVEL_L1"})
        begin = time.time()
        h.call("ObservationService/EraseRange", {"fromTime": stamp(low), "toTime": stamp(high)})
        note(f"删掉两小时用了 {time.time() - begin:.1f} 秒")
        memory = query(db, "SELECT id FROM memory WHERE status = 'active' AND origin LIKE 'agent:%' ORDER BY id LIMIT 1")[0][0]
        activity = query(db, "SELECT id FROM activity ORDER BY start_time LIMIT 1")[0][0]
        h.call("MemoryService/DeleteMemory", {"id": memory})
        h.call("ActivityService/DeleteActivity", {"id": activity})
        h.p.kill()
    gone = blocks - ids(db, "SELECT id FROM block"), paths - ids(db, "SELECT path FROM blob"), acts - ids(db, "SELECT id FROM activity"), mems - ids(db, "SELECT id FROM memory")
    check("删掉一段两小时的数据、一条记忆与一条活动，随后立刻强制结束", had[0] > 0 and in_range() == (0, 0) and memory in gone[3] and activity in gone[2],
          f"{had[0]} 次采集、{had[1]} 条感知数据；消失 {len(gone[0])} 个内容块、{len(gone[1])} 张图像、{len(gone[2])} 条活动、{len(gone[3])} 条记忆")

    def back():
        """删掉的又出现的数量。"""
        store = root / "store"
        return {"采集与感知数据": sum(in_range()), "内容块": len(gone[0] & ids(db, "SELECT id FROM block")), "图像登记": len(gone[1] & ids(db, "SELECT path FROM blob")),
                "图像文件": sum((store / "blobs" / g).exists() or (store / g).exists() for g in gone[1]),
                "活动": len(gone[2] & ids(db, "SELECT id FROM activity")), "记忆": len(gone[3] & ids(db, "SELECT id FROM memory"))}

    with new as h:
        ready, seconds = h.ready, h.seconds
        time.sleep(a.settle)
    check("强制结束之后能再打开，删掉的没有回来", ready and not any(back().values()) and sound(db), f"{seconds} 秒，{back()}")
    # 新的 Node 送来的内容带着新的规则版本：把最近的一部分标成那样。
    with connect(db, write=True) as c:
        c.execute("UPDATE block SET cloud_check = 'rules-3' WHERE id > (SELECT MAX(id) FROM block) - 20000 AND cloud_check = 'rules-2'")
    with new as h:
        used_reads = h.reads(days)
    used, used_levels, used_devices = contents(db), levels(db), devices(db)
    note(f"规则版本 {versions(db)}")

    print("== 换回现在的 Hub")
    with old as h:
        check("直接打开，不用处理数据库", h.ready, f"启动到就绪 {h.seconds} 秒")
        reads = h.reads(days)
        h.call("MemoryService/CreateMemory", {"category": "work", "text": "E32 written after going back", "privacyLevel": "PRIVACY_LEVEL_L1"})
        time.sleep(a.settle)
    now = contents(db)
    changed = different(used, now)
    check("只多了刚写的那条记忆（规则复检的两张表另外核对）", set(changed) <= {*RULES, "memory", "memory_revision"} and now["memory"][0] == used["memory"][0] + 1, changed)
    check("旧规则重新检测过，隐私等级没有变", levels(db) == used_levels, f"规则版本 {versions(db)}")
    check("设备表只有本机名称与最近活跃时间变了", device_changes(used_devices, devices(db)) <= e28.DEVICE_EXPECTED)
    delta = different(used_reads, reads)
    check("经接口读到的结果与换回之前相同", not delta, delta or "")
    soak(old, a.soak)
    check("删掉的没有回来", not any(back().values()), back())
    check("两边写的记忆都在", len(ids(db, "SELECT id FROM memory WHERE text LIKE 'E32 written %'")) == 2)
    bad, total = missing_images(root / "store")
    check("完整性；登记的图像都在", sound(db) and bad == 0, f"{total} 张，缺 {bad}")

    print("== 再换成新的 Hub")
    with new as h:
        ready, seconds = h.ready, h.seconds
        reads = h.reads(days)
    check("能打开，删掉的没有回来，读到的相同", ready and not any(back().values()) and not different(used_reads, {**reads, "memories": used_reads["memories"]}), f"{seconds} 秒")

    print("== 原数据")
    check("原库的迁移、表结构与行数没有变", (migrations(src), schema(src)) == src_before and count(src) == src_count)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ("--source", "--old", "--new"):
        p.add_argument(name, required=True)
    p.add_argument("--soak", type=int, default=130)
    p.add_argument("--settle", type=int, default=15)
    a = p.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    work = Path(tempfile.mkdtemp(prefix="amai-e32-", dir="/private/tmp"))
    failed = None
    try:
        run(a, work)
    except Exception as e:  # 不打印可能带内容的说明
        failed = f"{type(e).__name__} 第 {[f for f in traceback.extract_tb(e.__traceback__) if f.filename == __file__][-1].lineno} 行"
        if isinstance(e, RuntimeError):
            failed += f" {e}"
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        for p in e28.started:
            if p.poll() is None:
                p.kill()
                p.wait()
        for _ in range(5):
            shutil.rmtree(work, ignore_errors=True)
            if not work.exists():
                break
            time.sleep(1)
        print("== 清理")
        check("副本已删除，没有留下 Hub 进程", not work.exists() and all(p.poll() is not None for p in e28.started))
    if failed:
        print("中断：" + failed)
    print(f"\n{sum(ok for _, ok in e28.checks)}/{len(e28.checks)}")
    sys.exit(0 if not failed and all(ok for _, ok in e28.checks) else 1)
