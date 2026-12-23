-- 同一信息的等级统一（ADR-0024 决定二）。全部是追加；这条迁移的数据部分在 level_migration.go。
--
-- block.privacy_level / privacy_basis 仍是对外生效的等级，全部读取照旧用它。新增的列：
-- own_level / own_basis：这个块自己得到的等级（模型、本地检测或用户给的）。生效等级由它与对应的块算出，
--   所以匹配规则改变、或对应关系消失时可以重算，不会一直粘住。
-- text_key：规范化后的文字的摘要，识别同一窗口里位置变了的同一句话；太短的文字为 NULL。
-- same_group：同一信息的一组（取组里某个块的 id 作编号，只用于归组）；没有对应的块时为 NULL。
ALTER TABLE block ADD COLUMN own_level INTEGER;
ALTER TABLE block ADD COLUMN own_basis TEXT;
ALTER TABLE block ADD COLUMN text_key INTEGER;
ALTER TABLE block ADD COLUMN same_group INTEGER;
-- 这两列的索引在对应关系写完之后才建（level_migration.go 的 linkBlocks）：几百万行逐行维护索引要慢一倍。

-- 升级时已有的内容块的最大标识。其中没有等级的保持未分类：同一句话在别处已有的等级不传给它们（L4 除外），
-- 读到时按需重新定级（用户 2026-12-24 的决定）。只有一行；新建的库是 0。
CREATE TABLE level_history (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    unrated_through INTEGER NOT NULL
);
INSERT INTO level_history (id, unrated_through) SELECT 1, COALESCE(MAX(id), 0) FROM block;

-- 一个块是另一个块的一部分（一段话与折行后的各行）。mutual：整段不超过分类器一个条目的上限，等级双向取高；
-- 为 0 时等级只从 part 传到 whole。
CREATE TABLE block_part (
    part_id INTEGER NOT NULL REFERENCES block(id) ON DELETE CASCADE,
    whole_id INTEGER NOT NULL REFERENCES block(id) ON DELETE CASCADE,
    mutual INTEGER NOT NULL,
    PRIMARY KEY (part_id, whole_id)
) WITHOUT ROWID;
CREATE INDEX block_part_whole ON block_part(whole_id);

-- 整条引用一条感知数据时，所写的内容能可靠定位到其中几行的，等级只按那几行继承（evidence_scope.go）。
-- 已有的关联一律为 0：保留原来的规则。
ALTER TABLE link ADD COLUMN located INTEGER NOT NULL DEFAULT 0;

-- 人物档案的依据里有失效的定级：依据重新定级之前按未分类处理。活动与记忆用的是保留的列 privacy_floor_unclassified。
ALTER TABLE person ADD COLUMN privacy_stale INTEGER NOT NULL DEFAULT 0;
