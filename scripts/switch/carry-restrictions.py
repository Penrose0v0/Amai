#!/usr/bin/env python3
"""备用回滚：数据库从升级前的备份换回之后、启动旧版之前，把升级之后收紧过的内容补到恢复的库上（docs/switch-to-host.md「有新迁移时的回滚」）。

升级前的库不知道升级之后做过的事。按时间段的删除有删除日志（tombstones.journal），其余没有，会退回升级前的状态：
单独删掉的记忆、活动、笔记、人物重新出现；手动调高的等级、改过的记忆文字、收回的授权与令牌、关掉的设置失效。
这里拿另存的那份（升级后的库，只读）逐项比较并补上。只改限制得更严的一侧，不带回升级之后新增的内容。

  carry-restrictions.py --newer <另存的 store/amai.sqlite> --restored <恢复的 store/amai.sqlite>            # 只比较，打印数量
  carry-restrictions.py --newer … --restored … --apply                                                    # 写入恢复的库

- Hub 必须停着；--restored 是要写的库，先确认它不是唯一的一份。输出只有数量，没有内容。
- 另存的库坏得读不出某一项时，那一项列为"没有核对"，并去掉全部外部客户端的授权：在界面里逐项核对之后再重新开放。退出码 3。
- 记忆模型自己删掉的不处理（没有这种情形：模型只合并、不删除）。合并与新增的内容留在另存的库里。
- 改过文字的记忆从关键词索引里去掉（索引只能由 Hub 生成）：仍能按类别读到，再编辑一次就能搜到。
"""
import argparse, sqlite3, sys

DERIVED = {"memory": "memory_fts", "activity": "activity_fts", "person": "person_fts"}
TOPICS_BY_USER = 64  # src/hub/internal/store/topics.go


def columns(c, schema, table):
    return [r[1] for r in c.execute(f"PRAGMA {schema}.table_info({table})")]


def deleted(c, kind):
    """升级之后删掉的：在恢复的库里有、在新的库里没有。"""
    gone = f"SELECT id FROM main.{kind} WHERE id NOT IN (SELECT id FROM newer.{kind})"
    n = c.execute(f"SELECT COUNT(*) FROM ({gone})").fetchone()[0]
    c.execute("CREATE TEMP TABLE IF NOT EXISTS gone (kind TEXT, id TEXT, PRIMARY KEY (kind, id))")
    c.execute(f"INSERT INTO gone SELECT '{kind}', id FROM ({gone})")
    if kind in DERIVED:
        c.execute(f"DELETE FROM {DERIVED[kind]} WHERE rowid IN (SELECT seq FROM {kind} WHERE id IN (SELECT id FROM gone WHERE kind = '{kind}'))")
    if kind in ("memory", "activity"):
        c.execute("DELETE FROM link WHERE from_kind = ? AND from_id IN (SELECT id FROM gone WHERE kind = ?)", (kind, kind))
        c.execute("UPDATE link SET state = 'source_deleted' WHERE to_kind = ? AND to_id IN (SELECT id FROM gone WHERE kind = ?)", (kind, kind))
        c.execute("UPDATE person_source SET state = 'source_deleted' WHERE to_kind = ? AND to_id IN (SELECT id FROM gone WHERE kind = ?)", (kind, kind))
    if kind in ("memory", "person"):
        # 合并进已删除那条的，在新的库里也一起删掉了；仍在的（合并关系后来变过）不留悬空的指向。
        c.execute(f"UPDATE {kind} SET status = '{'retired' if kind == 'memory' else 'active'}', merged_into = NULL "
                  f"WHERE merged_into IN (SELECT id FROM gone WHERE kind = '{kind}') AND id NOT IN (SELECT id FROM gone WHERE kind = '{kind}')")
    c.execute(f"DELETE FROM {kind} WHERE id IN (SELECT id FROM gone WHERE kind = '{kind}')")
    if kind == "person":
        c.execute("INSERT OR REPLACE INTO person_tombstone (name_key, deleted_at) SELECT name_key, deleted_at FROM newer.person_tombstone")
    return n


def edited(c, kind, fields):
    where = (f"EXISTS (SELECT 1 FROM newer.{kind} n WHERE n.id = main.{kind}.id AND n.user_edited_at > COALESCE(main.{kind}.user_edited_at, 0))")
    c.execute("DROP TABLE IF EXISTS temp.touched")
    c.execute(f"CREATE TEMP TABLE touched AS SELECT id, seq FROM main.{kind} WHERE {where}")
    c.execute(f"DELETE FROM {DERIVED[kind]} WHERE rowid IN (SELECT seq FROM touched)")
    sets = ", ".join(f"{f} = n.{f}" for f in fields + ["user_edited_at", "updated_at"])
    return c.execute(f"UPDATE main.{kind} SET {sets} FROM newer.{kind} n WHERE n.id = main.{kind}.id AND main.{kind}.id IN (SELECT id FROM touched)").rowcount


def levels(c, kind):
    """派生数据与笔记的等级：用户在升级之后设过的照搬；其余只在新的更严（更高，或退回未分类）时照搬。"""
    has_floor = "privacy_floor" in columns(c, "main", kind)
    n = c.execute(f"""UPDATE main.{kind} SET privacy_level = n.privacy_level, privacy_basis = n.privacy_basis FROM newer.{kind} n
        WHERE n.id = main.{kind}.id AND (n.privacy_level IS NOT main.{kind}.privacy_level OR n.privacy_basis IS NOT main.{kind}.privacy_basis)
          AND (n.privacy_basis = 'user' OR (n.privacy_level IS NULL AND main.{kind}.privacy_level IS NOT NULL)
               OR n.privacy_level > main.{kind}.privacy_level)""").rowcount
    if has_floor:
        c.execute(f"""UPDATE main.{kind} SET privacy_floor = MAX(COALESCE(n.privacy_floor, 0), COALESCE(main.{kind}.privacy_floor, 0)) FROM newer.{kind} n
            WHERE n.id = main.{kind}.id AND n.privacy_floor > COALESCE(main.{kind}.privacy_floor, -1)""")
    if kind == "activity":
        n += c.execute(f"""UPDATE main.activity SET topics = n.topics, topic_parts = n.topic_parts FROM newer.activity n
            WHERE n.id = main.activity.id AND (n.topics & {TOPICS_BY_USER}) != 0 AND n.topics IS NOT main.activity.topics""").rowcount
    return n


def screen_levels(c):
    n = c.execute("""UPDATE main.block SET privacy_level = n.privacy_level, privacy_basis = n.privacy_basis, own_level = n.own_level, own_basis = n.own_basis
        FROM newer.block n WHERE n.id = main.block.id AND n.hash = main.block.hash AND (n.privacy_basis = 'user' OR n.own_basis = 'user')
        AND (n.privacy_level IS NOT main.block.privacy_level OR n.own_level IS NOT main.block.own_level OR n.privacy_basis IS NOT main.block.privacy_basis)""").rowcount
    for part in ("app", "title"):
        n += c.execute(f"""UPDATE main.context SET {part}_level = n.{part}_level, {part}_basis = n.{part}_basis FROM newer.context n
            WHERE n.id = main.context.id AND n.hash = main.context.hash AND n.{part}_basis = 'user'
            AND (n.{part}_level IS NOT main.context.{part}_level OR n.{part}_basis IS NOT main.context.{part}_basis)""").rowcount
    return n


def replace(c, table, keep="1"):
    """授权、令牌与设置：整张换成升级之后的（用户最后的决定），只取旧版也有的列。"""
    cols = ", ".join(columns(c, "main", table))
    differ = c.execute(f"SELECT COUNT(*) FROM (SELECT {cols} FROM main.{table} EXCEPT SELECT {cols} FROM newer.{table})").fetchone()[0]
    c.execute(f"DELETE FROM main.{table}")
    c.execute(f"INSERT INTO main.{table} ({cols}) SELECT {cols} FROM newer.{table} WHERE {keep}")
    return differ


def devices(c):
    return c.execute("""UPDATE main.device SET revoked_at = n.revoked_at FROM newer.device n
        WHERE n.id = main.device.id AND n.revoked_at IS NOT NULL AND main.device.revoked_at IS NULL""").rowcount


STEPS = [
    ("单独删掉的记忆", lambda c: deleted(c, "memory")),
    ("单独删掉的活动", lambda c: deleted(c, "activity")),
    ("删掉的笔记", lambda c: deleted(c, "note")),
    ("删掉的人物", lambda c: deleted(c, "person")),
    ("用户改过的记忆", lambda c: edited(c, "memory", ["text", "section", "attributes"])),
    ("用户改过的活动", lambda c: edited(c, "activity", ["title", "summary", "category"])),
    ("用户改过的人物", lambda c: edited(c, "person", ["display_name", "aliases", "attributes"])),
    ("改过正文的笔记", lambda c: c.execute("UPDATE main.note SET body = n.body, updated_at = n.updated_at FROM newer.note n "
                                     "WHERE n.id = main.note.id AND n.updated_at > main.note.updated_at AND n.body IS NOT main.note.body").rowcount),
    ("更严的记忆等级", lambda c: levels(c, "memory")),
    ("更严的活动等级与类别", lambda c: levels(c, "activity")),
    ("更严的人物等级", lambda c: levels(c, "person")),
    ("更严的笔记等级", lambda c: levels(c, "note")),
    ("手动设过等级的屏幕内容", screen_levels),
    ("去掉的人物与记忆的关联", lambda c: c.execute("UPDATE main.person_memory SET state = 'rejected' FROM newer.person_memory n WHERE n.person_id = main.person_memory.person_id "
                                       "AND n.memory_id = main.person_memory.memory_id AND n.state = 'rejected' AND main.person_memory.state != 'rejected'").rowcount),
    ("改动过的授权", lambda c: replace(c, "access_grant")),
    ("改动过的 MCP 令牌", lambda c: replace(c, "mcp_token", "device_id IS NULL")),
    ("改动过的设置", lambda c: replace(c, "host_settings")),
    ("吊销的设备", devices),
]


def main(a):
    c = sqlite3.connect(f"file:{a.restored}?mode=rw", uri=True, isolation_level=None)
    c.execute("PRAGMA busy_timeout = 0")
    c.execute("PRAGMA secure_delete = ON")
    c.execute("PRAGMA foreign_keys = ON")
    version = c.execute("SELECT MAX(version) FROM host_migration").fetchone()[0]
    if version != 6:
        print(f"✗ 恢复的库在迁移 {version}，不是 v0.4.0 的 6")
        return 2
    unchecked = []
    try:
        c.execute("ATTACH ? AS newer", (f"file:{a.newer}?mode=ro",))
        c.execute("SELECT COUNT(*) FROM newer.sqlite_master").fetchone()
        readable = True
    except sqlite3.DatabaseError:
        readable = False
    c.execute("BEGIN EXCLUSIVE")
    for name, step in STEPS:
        c.execute("SAVEPOINT step")
        try:
            if not readable:
                raise sqlite3.DatabaseError("unreadable")
            print(f"  {name}：{step(c)}")
            c.execute("RELEASE step")
        except sqlite3.DatabaseError as e:
            c.execute("ROLLBACK TO step")
            c.execute("RELEASE step")
            unchecked.append(name)
            print(f"  ✗ {name}：没有核对（{type(e).__name__}）")
    if unchecked:
        n = c.execute("DELETE FROM access_grant WHERE principal LIKE 'external:%'").rowcount
        print(f"  去掉外部客户端的授权 {n} 条：核对完上面标 ✗ 的各项之后，在设置里重新开放")
    bad = c.execute("PRAGMA foreign_key_check").fetchall()
    if bad:
        c.execute("ROLLBACK")
        print(f"✗ 外键检查不通过（{len(bad)} 处），没有写入")
        return 1
    c.execute("COMMIT" if a.apply else "ROLLBACK")
    if a.apply:
        c.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    print("✓ 已写入" if a.apply else "（只比较，没有写入；加 --apply 写入）")
    return 3 if unchecked else 0


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--newer", required=True)
    p.add_argument("--restored", required=True)
    p.add_argument("--apply", action="store_true")
    sys.exit(main(p.parse_args()))
