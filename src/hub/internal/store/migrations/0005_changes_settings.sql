-- 全局变更序号与 Host 的设置（阶段 4，docs/host-client-architecture.md §5.3、§5.7）。
-- 全部是追加：新表与新触发器，不改变已有表。Swift 时代写下的行不需要改动。

-- 变更序号：每次写入在同一个事务里推进 seq（由下面的触发器完成，写入方不需要知道它）。
-- floor：更早的变更可能已经从日志里清掉；游标早于 floor 的读者要整体重读。
CREATE TABLE change_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    seq INTEGER NOT NULL,
    floor INTEGER NOT NULL
);

INSERT INTO change_state (id, seq, floor) VALUES (1, 0, 0);

-- 变更日志：只有实体的种类与标识，不含内容。同一实体只保留最后一次变更（触发器先删后插：
-- 触发器里 INSERT 的冲突处理会被外层语句的冲突处理覆盖，不能依赖 OR REPLACE）。
-- deleted：最后一次变更是删除。
CREATE TABLE change_log (
    kind TEXT NOT NULL,
    entity_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    deleted INTEGER NOT NULL,
    PRIMARY KEY (kind, entity_id)
) WITHOUT ROWID;

CREATE INDEX change_log_seq ON change_log(seq);

-- 容量上限：只保留最近 10000 个序号以内的变更。每 256 个序号清理一次。
CREATE TRIGGER change_log_prune AFTER INSERT ON change_log
WHEN NEW.seq % 256 = 0 BEGIN
    UPDATE change_state SET floor = MAX(floor, NEW.seq - 10000) WHERE id = 1;
    DELETE FROM change_log WHERE seq <= NEW.seq - 10000;
END;

-- Host 的设置：一份 JSON 文档与单调递增的版本号。不含任何密钥。
CREATE TABLE host_settings (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    version INTEGER NOT NULL,
    document TEXT NOT NULL,
    updated_at REAL
);

INSERT INTO host_settings (id, version, document, updated_at) VALUES (1, 0, '{}', NULL);

-- 各实体的变更。标识的写法见 changes.go 的 ChangeKind。
CREATE TRIGGER change_observation_insert AFTER INSERT ON observation BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'observation' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('observation', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_observation_update AFTER UPDATE ON observation BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'observation' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('observation', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_observation_delete AFTER DELETE ON observation BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'observation' AND entity_id = OLD.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('observation', OLD.id, (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_activity_insert AFTER INSERT ON activity BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'activity' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('activity', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_activity_update AFTER UPDATE ON activity BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'activity' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('activity', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_activity_delete AFTER DELETE ON activity BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'activity' AND entity_id = OLD.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('activity', OLD.id, (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_memory_insert AFTER INSERT ON memory BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'memory' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('memory', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_memory_update AFTER UPDATE ON memory BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'memory' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('memory', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_memory_delete AFTER DELETE ON memory BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'memory' AND entity_id = OLD.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('memory', OLD.id, (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_note_insert AFTER INSERT ON note BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'note' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('note', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_note_update AFTER UPDATE ON note BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'note' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('note', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_note_delete AFTER DELETE ON note BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'note' AND entity_id = OLD.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('note', OLD.id, (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_person_insert AFTER INSERT ON person BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_update AFTER UPDATE ON person BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_delete AFTER DELETE ON person BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person' AND entity_id = OLD.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person', OLD.id, (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_block_privacy AFTER UPDATE OF privacy_level, privacy_basis ON block BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'observation_privacy' AND entity_id = '';
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('observation_privacy', '', (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_context_privacy AFTER UPDATE OF app_level, app_basis, title_level, title_basis ON context BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'observation_privacy' AND entity_id = '';
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('observation_privacy', '', (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_memory_insert AFTER INSERT ON person_memory BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person_link' AND entity_id = NEW.person_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person_link', NEW.person_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_source_insert AFTER INSERT ON person_source BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'evidence' AND entity_id = 'person:' || NEW.person_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('evidence', 'person:' || NEW.person_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_link_insert AFTER INSERT ON link BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'evidence' AND entity_id = NEW.from_kind || ':' || NEW.from_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('evidence', NEW.from_kind || ':' || NEW.from_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_access_grant_insert AFTER INSERT ON access_grant BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'grant' AND entity_id = NEW.principal || '|' || NEW.scope;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('grant', NEW.principal || '|' || NEW.scope, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_memory_update AFTER UPDATE ON person_memory BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person_link' AND entity_id = NEW.person_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person_link', NEW.person_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_source_update AFTER UPDATE ON person_source BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'evidence' AND entity_id = 'person:' || NEW.person_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('evidence', 'person:' || NEW.person_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_link_update AFTER UPDATE ON link BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'evidence' AND entity_id = NEW.from_kind || ':' || NEW.from_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('evidence', NEW.from_kind || ':' || NEW.from_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_access_grant_update AFTER UPDATE ON access_grant BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'grant' AND entity_id = NEW.principal || '|' || NEW.scope;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('grant', NEW.principal || '|' || NEW.scope, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_memory_delete AFTER DELETE ON person_memory BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person_link' AND entity_id = OLD.person_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person_link', OLD.person_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_source_delete AFTER DELETE ON person_source BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'evidence' AND entity_id = 'person:' || OLD.person_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('evidence', 'person:' || OLD.person_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_link_delete AFTER DELETE ON link BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'evidence' AND entity_id = OLD.from_kind || ':' || OLD.from_id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('evidence', OLD.from_kind || ':' || OLD.from_id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_access_grant_delete AFTER DELETE ON access_grant BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'grant' AND entity_id = OLD.principal || '|' || OLD.scope;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('grant', OLD.principal || '|' || OLD.scope, (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_person_merge_insert AFTER INSERT ON person_merge BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person_merge' AND entity_id = CAST(NEW.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person_merge', CAST(NEW.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_merge_update AFTER UPDATE ON person_merge BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person_merge' AND entity_id = CAST(NEW.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person_merge', CAST(NEW.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_person_merge_delete AFTER DELETE ON person_merge BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'person_merge' AND entity_id = CAST(OLD.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('person_merge', CAST(OLD.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_gap_insert AFTER INSERT ON gap BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'gap' AND entity_id = CAST(NEW.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('gap', CAST(NEW.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_gap_update AFTER UPDATE ON gap BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'gap' AND entity_id = CAST(NEW.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('gap', CAST(NEW.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_gap_delete AFTER DELETE ON gap BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'gap' AND entity_id = CAST(OLD.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('gap', CAST(OLD.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 1);
END;

CREATE TRIGGER change_tombstone_insert AFTER INSERT ON tombstone BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'tombstone' AND entity_id = CAST(NEW.id AS TEXT);
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('tombstone', CAST(NEW.id AS TEXT), (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_device_insert AFTER INSERT ON device BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'device' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('device', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_device_update AFTER UPDATE OF name, platform, roles, key_fingerprint, revoked_at, tombstone_acked ON device BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'device' AND entity_id = NEW.id;
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('device', NEW.id, (SELECT seq FROM change_state WHERE id = 1), 0);
END;

CREATE TRIGGER change_settings_update AFTER UPDATE ON host_settings BEGIN
    UPDATE change_state SET seq = seq + 1 WHERE id = 1;
    DELETE FROM change_log WHERE kind = 'settings' AND entity_id = '';
    INSERT INTO change_log (kind, entity_id, seq, deleted)
        VALUES ('settings', '', (SELECT seq FROM change_state WHERE id = 1), 0);
END;
