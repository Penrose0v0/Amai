package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/rivo/uniseg"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 人物档案、人物与记忆的关联、档案的来源证据（ADR-0016，不变式 50–52）。对应 AmaiDatabase+People.swift。
//
// 几条贯穿始终的规则：
//   - **不按名字去重**：CreatePerson 总是新建一份档案。同名可以是不同的人；是不是同一个人由写入方判断，
//     合并要用户确认（person_merge.go）。
//   - **访问**：人物档案归在社交分区的授权下（memory:social），自己有隐私等级；
//     关联的记忆仍按各自分区的授权与等级过滤——能读到档案不等于能读到它关联的每一条记忆。
//   - **用户修改保护**：用户创建或修改过的档案，非用户不能改写或删除；用户解除的关联，非用户不能重新建立；
//     用户建立的关联，非用户不能解除。
//   - **合并不搬数据**：被并入的档案（status = merged）连同它名下的关联与来源原样留着，读取时并在保留的那份上。
//     撤销合并只需要把状态改回来。

// personScope 是人物档案所在的访问范围。
var personScope = domain.ScopeMemory("social")

const (
	maxPersonNameLength      = 120
	maxPersonAliases         = 20
	maxPersonAttributes      = 20
	maxPersonAttributeKey    = 40
	maxPersonAttributeLength = 400
)

const personColumns = `seq, id, display_name, aliases, attributes, status, merged_into, origin, user_edited_at,
	privacy_level, privacy_basis, privacy_floor, privacy_stale, created_at, updated_at`

type personRow struct {
	seq                 int64
	id, displayName     string
	aliases, attributes string
	status              string
	mergedInto          sql.NullString
	origin              string
	userEditedAt        sql.NullFloat64
	level               sql.NullInt64
	basis               sql.NullString
	floor               sql.NullInt64
	// stale：依据里有失效的定级（level_migration.go），依据重新定级之前按未分类处理。
	stale                bool
	createdAt, updatedAt float64
}

func scanPerson(row rowScanner) (personRow, error) {
	var p personRow
	err := row.Scan(&p.seq, &p.id, &p.displayName, &p.aliases, &p.attributes, &p.status, &p.mergedInto, &p.origin,
		&p.userEditedAt, &p.level, &p.basis, &p.floor, &p.stale, &p.createdAt, &p.updatedAt)
	return p, err
}

func scanPersonRows(rows *sql.Rows) (personRow, error) { return scanPerson(rows) }

func (p personRow) inherited() bool {
	return p.basis.Valid && p.basis.String == string(domain.BasisInherited)
}

// protectionReason：为什么这份档案受用户修改保护；不受保护时为空。
func (p personRow) protectionReason() string {
	switch {
	case p.origin == "user":
		return "was created by the user"
	case p.userEditedAt.Valid:
		return "was edited by the user"
	default:
		return ""
	}
}

// MARK: 创建

// CreatePerson 新建一份人物档案，连同它的来源证据与最初关联的记忆，在一个事务里完成。**不查重**：同名的档案可以并存。
//
// 用户删除过同名的档案时，非用户的新建被拒绝（domain.ErrUserProtected，不变式 51）；用户自己新建则清掉那条记录。
// 名称墓碑的检查与写入在同一个写事务里。
func (s *Store) CreatePerson(
	ctx context.Context, person PersonWrite, sources []EvidenceTarget, memories []string, author domain.WriteAuthor, now time.Time,
) (PersonRecord, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return PersonRecord{}, err
	}
	if err := validateDerivedPrivacy(person.Privacy, author); err != nil {
		return PersonRecord{}, err
	}
	name, err := validatedPersonName(person.DisplayName)
	if err != nil {
		return PersonRecord{}, err
	}
	aliases, err := validatedPersonAliases(person.Aliases, name)
	if err != nil {
		return PersonRecord{}, err
	}
	attributes, err := validatedPersonAttributes(person.Attributes)
	if err != nil {
		return PersonRecord{}, err
	}
	encodedAliases, err := encodeStrings(aliases)
	if err != nil {
		return PersonRecord{}, err
	}
	encodedAttributes, err := encodeStringMap(attributes)
	if err != nil {
		return PersonRecord{}, err
	}
	id, err := newUUID()
	if err != nil {
		return PersonRecord{}, err
	}
	timestamp := toUnix(now)
	var record PersonRecord
	err = s.write(ctx, func(tx *sql.Tx) error {
		if author.IsUser() {
			for _, n := range append([]string{name}, aliases...) {
				if _, err := tx.Exec("DELETE FROM person_tombstone WHERE name_key = ?", personTombstoneKey(n)); err != nil {
					return err
				}
			}
		} else {
			tombstoned, err := existsRow(tx, "SELECT 1 FROM person_tombstone WHERE name_key = ?", personTombstoneKey(name))
			if err != nil {
				return err
			}
			if tombstoned {
				return domain.UserProtected("", "the user deleted the profile with this name; it cannot be created again")
			}
		}
		if _, err := tx.Exec(
			`INSERT INTO person (id, display_name, aliases, attributes, status, origin, created_at, updated_at)
			 VALUES (?, ?, ?, ?, 'active', ?, ?, ?)`,
			id, name, encodedAliases, encodedAttributes, author.StorageValue(), timestamp, timestamp,
		); err != nil {
			return err
		}
		if err := s.fail("person.after-insert"); err != nil {
			return err
		}
		if _, err := insertPersonSources(tx, sources, id, author, timestamp); err != nil {
			return err
		}
		for _, memory := range memories {
			if _, err := linkPersonMemory(tx, id, memory, author, timestamp); err != nil {
				return err
			}
			// 新建时给出的记忆同时是这份档案的依据：它的等级之后变高，档案跟着变高。
			if err := insertPersonMemorySource(tx, memory, id, author, timestamp); err != nil {
				return err
			}
		}
		if person.Privacy.fixed != nil {
			if _, err := tx.Exec("UPDATE person SET privacy_level = ?, privacy_basis = ? WHERE id = ?",
				levelArg(person.Privacy.fixed.Level), person.Privacy.fixed.Basis.StorageValue(), id); err != nil {
				return err
			}
		} else {
			if _, err := tx.Exec("UPDATE person SET privacy_basis = 'inherited', privacy_floor = ? WHERE id = ?",
				levelArg(person.Privacy.floor.Level), id); err != nil {
				return err
			}
			if err := recalculatePersonPrivacy(tx, id); err != nil {
				return err
			}
		}
		if err := reindexPerson(tx, id); err != nil {
			return err
		}
		found, ok, err := personRecordResolving(tx, id)
		if err != nil {
			return err
		}
		if !ok {
			return domain.NotFound("person", id)
		}
		record = found
		return nil
	})
	if err != nil {
		return PersonRecord{}, err
	}
	return record, nil
}

// MARK: 修改

// UpdatePerson 修改名称、别名或属性，并可同时补充来源证据。修改前的档案写入 person_revision。返回内容是否有变化。
//
// 用户创建或修改过的档案，非用户不能改写（domain.ErrUserProtected）；只补充来源不受此限。
func (s *Store) UpdatePerson(
	ctx context.Context, id string, change PersonChange, sources []EvidenceTarget, author domain.WriteAuthor, now time.Time,
) (bool, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return false, err
	}
	if err := validateDeclaredFloor(change.Floor); err != nil {
		return false, err
	}
	timestamp := toUnix(now)
	contentChanged := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		row, err := writablePerson(tx, id)
		if err != nil {
			return err
		}
		id := row.id
		oldName := row.displayName
		oldAliases := decodeStrings(row.aliases)
		oldAttributes := decodeStringMap(row.attributes)
		name := oldName
		if change.DisplayName != nil {
			name, err = validatedPersonName(*change.DisplayName)
			if err != nil {
				return err
			}
		}
		// 改了显示名称而没有给别名：旧名称留作别名，按旧名称仍然找得到这个人。
		aliasInput := append([]string{}, oldAliases...)
		if change.Aliases != nil {
			aliasInput = append([]string{}, change.Aliases...)
		} else if PersonNameKey(name) != PersonNameKey(oldName) {
			aliasInput = append(aliasInput, oldName)
		}
		attributeInput := map[string]string{}
		if change.Attributes != nil {
			attributeInput, err = validatedPersonAttributes(change.Attributes)
			if err != nil {
				return err
			}
		} else {
			for k, v := range oldAttributes {
				attributeInput[k] = v
			}
		}

		// 整份替换（界面的编辑器）给出的是合并之后看到的别名与属性。其中由并入的旧档案带来的部分留在旧档案自己的行里，
		// 不抄进这一行——否则撤销合并之后它们还留在这份档案上；被去掉的从旧档案里一并去掉。
		// 旧档案的名称始终是别名：要去掉它只能撤销合并。
		type memberUpdate struct {
			id                  string
			aliases, attributes string
		}
		var memberUpdates []memberUpdate
		if change.Aliases != nil || change.Attributes != nil {
			family, err := personFamilyRows(tx, id)
			if err != nil {
				return err
			}
			if len(family) > 1 {
				keptAliasKeys := map[string]bool{}
				for _, alias := range change.Aliases {
					keptAliasKeys[PersonNameKey(alias)] = true
				}
				inheritedAliasKeys := map[string]bool{}
				inheritedAttributes := map[string]string{}
				for _, member := range family[1:] {
					originalAliases := decodeStrings(member.aliases)
					originalAttributes := decodeStringMap(member.attributes)
					memberAliases := originalAliases
					memberAttributes := make(map[string]string, len(originalAttributes))
					for k, v := range originalAttributes {
						memberAttributes[k] = v
					}
					inheritedAliasKeys[PersonNameKey(member.displayName)] = true
					if change.Aliases != nil {
						memberAliases = []string{}
						for _, alias := range originalAliases {
							if keptAliasKeys[PersonNameKey(alias)] {
								memberAliases = append(memberAliases, alias)
							}
						}
					}
					for _, alias := range memberAliases {
						inheritedAliasKeys[PersonNameKey(alias)] = true
					}
					if change.Attributes != nil {
						for key, value := range originalAttributes {
							if _, own := oldAttributes[key]; own {
								continue
							}
							if _, kept := attributeInput[key]; !kept {
								delete(memberAttributes, key)
							} else if _, known := inheritedAttributes[key]; !known {
								inheritedAttributes[key] = value
							}
						}
					}
					// 按解码后的值比较：同样的内容不因 JSON 的写法不同而算作变化。
					if !sameStrings(memberAliases, originalAliases) || !sameStringMap(memberAttributes, originalAttributes) {
						encodedAliases, err := encodeStrings(memberAliases)
						if err != nil {
							return err
						}
						encodedAttributes, err := encodeStringMap(memberAttributes)
						if err != nil {
							return err
						}
						memberUpdates = append(memberUpdates, memberUpdate{member.id, encodedAliases, encodedAttributes})
					}
				}
				if change.Aliases != nil {
					kept := aliasInput[:0]
					for _, alias := range aliasInput {
						if !inheritedAliasKeys[PersonNameKey(alias)] {
							kept = append(kept, alias)
						}
					}
					aliasInput = kept
				}
				for key, value := range inheritedAttributes {
					if current, ok := attributeInput[key]; ok && current == value {
						delete(attributeInput, key)
					}
				}
			}
		}

		aliases, err := validatedPersonAliases(append(aliasInput, change.AddAliases...), name)
		if err != nil {
			return err
		}
		for _, key := range sortedMapKeys(change.MergeAttributes) {
			attributeInput[lowercased(strings.TrimSpace(key))] = change.MergeAttributes[key]
		}
		attributes, err := validatedPersonAttributes(attributeInput)
		if err != nil {
			return err
		}
		contentChanged = name != oldName || !sameStrings(aliases, oldAliases) || !sameStringMap(attributes, oldAttributes) ||
			len(memberUpdates) > 0
		if contentChanged {
			if reason := row.protectionReason(); !author.IsUser() && reason != "" {
				return domain.UserProtected(id, "person "+id+" "+reason+" and cannot be rewritten")
			}
			if _, err := tx.Exec(
				`INSERT INTO person_revision (person_id, display_name, aliases, attributes, changed_by, changed_at)
				 VALUES (?, ?, ?, ?, ?, ?)`,
				id, oldName, row.aliases, row.attributes, author.StorageValue(), timestamp,
			); err != nil {
				return err
			}
			encodedAliases, err := encodeStrings(aliases)
			if err != nil {
				return err
			}
			encodedAttributes, err := encodeStringMap(attributes)
			if err != nil {
				return err
			}
			if err := s.fail("person.update-after-revision"); err != nil {
				return err
			}
			if _, err := tx.Exec(
				"UPDATE person SET display_name = ?, aliases = ?, attributes = ?, updated_at = ? WHERE id = ?",
				name, encodedAliases, encodedAttributes, timestamp, id,
			); err != nil {
				return err
			}
			if author.IsUser() {
				if _, err := tx.Exec("UPDATE person SET user_edited_at = ? WHERE id = ?", timestamp, id); err != nil {
					return err
				}
			}
			for _, member := range memberUpdates {
				if _, err := tx.Exec("UPDATE person SET aliases = ?, attributes = ? WHERE id = ?", member.aliases, member.attributes, member.id); err != nil {
					return err
				}
			}
			if err := reindexPerson(tx, id); err != nil {
				return err
			}
		}
		added, err := insertPersonSources(tx, sources, id, author, timestamp)
		if err != nil {
			return err
		}
		if contentChanged && !author.IsUser() {
			return raisePersonFloor(tx, id, change.Floor)
		}
		if added > 0 {
			return recalculatePersonPrivacy(tx, id)
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return contentChanged, nil
}

func sortedMapKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// AddPersonSources 给档案补充来源证据。任何写入者都可以。返回新增的条数。
func (s *Store) AddPersonSources(ctx context.Context, id string, sources []EvidenceTarget, author domain.WriteAuthor, now time.Time) (int, error) {
	if err := validateAuthor(author); err != nil {
		return 0, err
	}
	if len(sources) == 0 {
		return 0, nil
	}
	added := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		row, err := writablePerson(tx, id)
		if err != nil {
			return err
		}
		added, err = insertPersonSources(tx, sources, row.id, author, toUnix(now))
		if err != nil {
			return err
		}
		if added > 0 {
			return recalculatePersonPrivacy(tx, row.id)
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return added, nil
}

// SetPersonPrivacy 是用户手动设定一份档案的等级（L0–L4）。之后不随来源变化；此前记下的下限被取代。
func (s *Store) SetPersonPrivacy(ctx context.Context, id string, level domain.PrivacyLevel) error {
	if !level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		row, err := writablePerson(tx, id)
		if err != nil {
			return err
		}
		_, err = tx.Exec("UPDATE person SET privacy_level = ?, privacy_basis = 'user', privacy_floor = NULL WHERE id = ?", int(level), row.id)
		return err
	})
}

// MARK: 删除

// DeletePerson 删除一份人物档案：档案、历史、来源、它与记忆的关联，以及此前并入它的旧档案。**关联的记忆本身不动。**
// 用户删除时记下它的名称（只存哈希），之后非用户不能再用这些名称新建档案。
// 受用户修改保护的不能由非用户删除。不存在时返回 false。
func (s *Store) DeletePerson(ctx context.Context, id string, author domain.WriteAuthor, now time.Time) (bool, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return false, err
	}
	deleted := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		deleted = false
		row, ok, err := personRowResolving(tx, id)
		if err != nil || !ok {
			return err
		}
		id := row.id
		if reason := row.protectionReason(); !author.IsUser() && reason != "" {
			return domain.UserProtected(id, "person "+id+" "+reason+" and cannot be deleted")
		}
		if author.IsUser() {
			family, err := personFamilyRows(tx, id)
			if err != nil {
				return err
			}
			keys := map[string]bool{}
			for _, member := range family {
				keys[personTombstoneKey(member.displayName)] = true
				for _, alias := range decodeStrings(member.aliases) {
					keys[personTombstoneKey(alias)] = true
				}
			}
			for _, key := range sortedKeys(keys) {
				if _, err := tx.Exec("INSERT OR REPLACE INTO person_tombstone (name_key, deleted_at) VALUES (?, ?)", key, toUnix(now)); err != nil {
					return err
				}
			}
		}
		if err := s.fail("person.delete-after-tombstones"); err != nil {
			return err
		}
		if err := deletePersonRows(tx, id); err != nil {
			return err
		}
		deleted = true
		return nil
	})
	if err != nil {
		return false, err
	}
	if deleted {
		if err := s.scrubDerivedContent(ctx, "person_fts"); err != nil {
			return true, err
		}
	}
	return deleted, nil
}

// deletePersonRows 删除一份档案与并入它的旧档案（一条语句：merged_into 的外键在语句结束时检查）。
// 历史、关联、来源、合并记录随行级联删除。
func deletePersonRows(tx *sql.Tx, id string) error {
	family, err := personFamilyRows(tx, id)
	if err != nil || len(family) == 0 {
		return err
	}
	ids := make([]string, len(family))
	for i, member := range family {
		ids[i] = member.id
		if _, err := tx.Exec("DELETE FROM person_fts WHERE rowid = ?", member.seq); err != nil {
			return err
		}
	}
	_, err = tx.Exec("DELETE FROM person WHERE id IN ("+placeholders(len(ids))+")", anySlice(ids)...)
	return err
}

// MARK: 关联记忆

// LinkPersonMemory 把一条记忆关联到一个人。记忆被合并掉时关联落在保留的那条上。
//
// 用户解除过这条关联时，非用户的关联被拒绝（domain.ErrUserProtected，不变式 52）；用户自己可以重新关联。
func (s *Store) LinkPersonMemory(ctx context.Context, personID, memoryID string, author domain.WriteAuthor, now time.Time) (PersonLinkOutcome, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return 0, err
	}
	var outcome PersonLinkOutcome
	err := s.write(ctx, func(tx *sql.Tx) error {
		var err error
		outcome, err = linkPersonMemory(tx, personID, memoryID, author, toUnix(now))
		return err
	})
	if err != nil {
		return 0, err
	}
	return outcome, nil
}

func linkPersonMemory(tx *sql.Tx, personID, memoryID string, author domain.WriteAuthor, timestamp float64) (PersonLinkOutcome, error) {
	personRow, err := writablePerson(tx, personID)
	if err != nil {
		return 0, err
	}
	person := personRow.id
	memoryRow, ok, err := memoryRowResolving(tx, memoryID)
	if err != nil {
		return 0, err
	}
	if !ok {
		return 0, domain.NotFound("memory", memoryID)
	}
	memory := memoryRow.id
	family, err := personFamilyIDs(tx, person)
	if err != nil {
		return 0, err
	}
	scope := "memory_id = ? AND person_id IN (" + placeholders(len(family)) + ")"
	args := append([]any{memory}, anySlice(family)...)
	states, err := queryStrings(tx, "SELECT state FROM person_memory WHERE "+scope, args...)
	if err != nil {
		return 0, err
	}
	rejected, linked := false, false
	for _, state := range states {
		rejected = rejected || state == "rejected"
		linked = linked || state == "linked"
	}
	if rejected && !author.IsUser() {
		return 0, domain.UserProtected(person,
			"the user removed the association between person "+person+" and memory "+memory+"; it cannot be linked again")
	}
	if !rejected && linked {
		return PersonAlreadyLinked, nil
	}
	// 用户重新关联：旧档案名下"已解除"的行一并清掉，只留保留的那份名下的一行。
	if _, err := tx.Exec("DELETE FROM person_memory WHERE "+scope, args...); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(
		"INSERT INTO person_memory (person_id, memory_id, state, created_by, created_at) VALUES (?, ?, 'linked', ?, ?)",
		person, memory, author.StorageValue(), timestamp,
	); err != nil {
		return 0, err
	}
	return PersonLinked, nil
}

// UnlinkPersonMemory 解除一条记忆与一个人的关联。返回是否有关联被解除。
//
// 用户解除的关联会被记住（state = rejected），非用户不能再建立；用户建立的关联，非用户不能解除（不变式 52）。
func (s *Store) UnlinkPersonMemory(ctx context.Context, personID, memoryID string, author domain.WriteAuthor, now time.Time) (bool, error) {
	if err := validateMemoryAuthor(author); err != nil {
		return false, err
	}
	unlinked := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		unlinked = false
		personRow, err := writablePerson(tx, personID)
		if err != nil {
			return err
		}
		person := personRow.id
		memory := memoryID
		if row, ok, err := memoryRowResolving(tx, memoryID); err != nil {
			return err
		} else if ok {
			memory = row.id
		}
		family, err := personFamilyIDs(tx, person)
		if err != nil {
			return err
		}
		scope := "memory_id = ? AND person_id IN (" + placeholders(len(family)) + ")"
		args := append([]any{memory}, anySlice(family)...)
		creators, err := queryStrings(tx, "SELECT created_by FROM person_memory WHERE "+scope+" AND state = 'linked'", args...)
		if err != nil {
			return err
		}
		if len(creators) == 0 {
			return nil
		}
		if author.IsUser() {
			if _, err := tx.Exec("DELETE FROM person_memory WHERE "+scope, args...); err != nil {
				return err
			}
			if err := s.fail("person.unlink-after-delete"); err != nil {
				return err
			}
			if _, err := tx.Exec(
				"INSERT INTO person_memory (person_id, memory_id, state, created_by, created_at) VALUES (?, ?, 'rejected', 'user', ?)",
				person, memory, toUnix(now),
			); err != nil {
				return err
			}
		} else {
			for _, creator := range creators {
				if creator == "user" {
					return domain.UserProtected(person,
						"the user linked memory "+memory+" to person "+person+"; the association cannot be removed")
				}
			}
			if _, err := tx.Exec("DELETE FROM person_memory WHERE "+scope+" AND state = 'linked'", args...); err != nil {
				return err
			}
		}
		unlinked = true
		return nil
	})
	if err != nil {
		return false, err
	}
	return unlinked, nil
}

// MARK: 读取

// Person 读取一份档案。传入被并入的旧标识时返回保留的那份（返回的 ID 与传入的不同，即是它的去向）。
// 不存在、或访问主体看不到它时返回 nil；没有社交分区的授权时返回 domain.ErrAccessDenied。
func (s *Store) Person(ctx context.Context, principal domain.Principal, id string) (*PersonRecord, error) {
	var out *PersonRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, personScope)
		if err != nil {
			return err
		}
		record, ok, err := personRecordResolving(tx, id)
		if err != nil || !ok || !vis.allowsLevel(record.PrivacyLevel) {
			return err
		}
		out = &record
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// SearchPeople 检索人物：按名称、别名与属性里的词；不带关键词时列出全部，最近有变化的在前。只返回有效的档案。
func (s *Store) SearchPeople(ctx context.Context, principal domain.Principal, query PersonQuery) ([]PersonRecord, error) {
	searchable := query.Limit > 0
	expression, hasExpression := "", false
	if keywords := strings.TrimSpace(query.Keywords); keywords != "" {
		expression, hasExpression = FullTextExpression(keywords, query.Match)
		if !hasExpression {
			searchable = false
		}
	}
	var out []PersonRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, personScope)
		if err != nil || !searchable {
			return err
		}
		// 等级在读取时按来源此刻的等级算出（effectivePersonLevel），所以先取出全部匹配的档案，再按访问主体过滤与分页。
		var ids []string
		if hasExpression {
			ids, err = queryStrings(tx,
				`SELECT p.id FROM person_fts JOIN person p ON p.seq = person_fts.rowid
				 WHERE p.status = 'active' AND person_fts MATCH ? ORDER BY person_fts.rank, p.seq`, expression)
		} else {
			ids, err = queryStrings(tx, "SELECT id FROM person WHERE status = 'active' ORDER BY updated_at DESC, seq DESC")
		}
		if err != nil {
			return err
		}
		skip := max(0, query.Offset)
		for _, id := range ids {
			record, ok, err := personRecordResolving(tx, id)
			if err != nil {
				return err
			}
			if !ok || !vis.allowsLevel(record.PrivacyLevel) {
				continue
			}
			if skip > 0 {
				skip--
				continue
			}
			out = append(out, record)
			if len(out) == query.Limit {
				break
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// PeopleNamed 返回与给出的名称同名（或同别名）的有效档案。只用来提示"可能是同一个人"，不代表就是同一个人。
func (s *Store) PeopleNamed(ctx context.Context, principal domain.Principal, names []string) ([]PersonRecord, error) {
	keys := map[string]bool{}
	for _, name := range names {
		if key := PersonNameKey(name); key != "" {
			keys[key] = true
		}
	}
	// 与 Swift 的顺序相同：没有可比较的名称时在判定授权之前返回。
	if len(keys) == 0 {
		return nil, nil
	}
	var out []PersonRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, personScope)
		if err != nil {
			return err
		}
		ids, err := queryStrings(tx, "SELECT id FROM person WHERE status = 'active' ORDER BY seq")
		if err != nil {
			return err
		}
		for _, id := range ids {
			record, ok, err := personRecordResolving(tx, id)
			if err != nil {
				return err
			}
			if !ok || !vis.allowsLevel(record.PrivacyLevel) {
				continue
			}
			for _, name := range record.Names() {
				if keys[PersonNameKey(name)] {
					out = append(out, record)
					break
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// PeopleOverview 是人物列表：每份有效的档案，连同访问主体看得到的关联记忆的数量与最近变化的时间。
// 最近有关联记忆变化的在前；没有关联记忆的按档案自己的修改时间。
func (s *Store) PeopleOverview(ctx context.Context, principal domain.Principal) ([]PersonOverview, error) {
	var overviews []PersonOverview
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, personScope)
		if err != nil {
			return err
		}
		memoryVisibility, err := memoryVisibilities(tx, principal, memoryCategories, false)
		if err != nil {
			return err
		}
		ids, err := queryStrings(tx, "SELECT id FROM person WHERE status = 'active' ORDER BY seq")
		if err != nil {
			return err
		}
		for _, id := range ids {
			record, ok, err := personRecordResolving(tx, id)
			if err != nil {
				return err
			}
			if !ok || !vis.allowsLevel(record.PrivacyLevel) {
				continue
			}
			memories, err := linkedMemoryRows(tx, id)
			if err != nil {
				return err
			}
			overview := PersonOverview{Person: record}
			latest := 0.0
			for _, memory := range memories {
				categoryVisibility, granted := memoryVisibility[memory.category]
				if memory.status != string(MemoryActive) || !granted || !categoryVisibility.allows(memory.level, sql.NullInt64{}) {
					continue
				}
				if overview.MemoryCount == 0 || memory.updatedAt > latest {
					latest = memory.updatedAt
				}
				overview.MemoryCount++
			}
			if overview.MemoryCount > 0 {
				at := fromUnix(latest)
				overview.LastMemoryAt = &at
			}
			overviews = append(overviews, overview)
		}
		recency := func(o PersonOverview) time.Time {
			if o.LastMemoryAt != nil {
				return *o.LastMemoryAt
			}
			return o.Person.UpdatedAt
		}
		sort.SliceStable(overviews, func(i, j int) bool {
			a, b := recency(overviews[i]), recency(overviews[j])
			if !a.Equal(b) {
				return a.After(b)
			}
			return overviews[i].Person.ID > overviews[j].Person.ID
		})
		return nil
	})
	if err != nil {
		return nil, err
	}
	return overviews, nil
}

// MemoriesOfPerson 返回一个人关联的记忆（有效的与已撤下的），最近有变化的在前。只返回访问主体在各分区里看得到的。
// 档案不存在或看不到时 found 为 false。
func (s *Store) MemoriesOfPerson(ctx context.Context, principal domain.Principal, id string) (memories []MemoryRecord, found bool, err error) {
	err = s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, personScope)
		if err != nil {
			return err
		}
		record, ok, err := personRecordResolving(tx, id)
		if err != nil || !ok || !vis.allowsLevel(record.PrivacyLevel) {
			return err
		}
		memoryVisibility, err := memoryVisibilities(tx, principal, memoryCategories, false)
		if err != nil {
			return err
		}
		rows, err := linkedMemoryRows(tx, record.ID)
		if err != nil {
			return err
		}
		memories = []MemoryRecord{}
		for _, row := range rows {
			if categoryVisibility, granted := memoryVisibility[row.category]; granted && categoryVisibility.allows(row.level, sql.NullInt64{}) {
				memories = append(memories, row.record())
			}
		}
		sortMemoriesByRecency(memories)
		found = true
		return nil
	})
	if err != nil {
		return nil, false, err
	}
	return memories, found, nil
}

// PeopleLinkedTo 返回若干条记忆各自关联的人物（访问主体看得到的）。没有关联的记忆不在结果里。
func (s *Store) PeopleLinkedTo(ctx context.Context, principal domain.Principal, memoryIDs []string) (map[string][]PersonRecord, error) {
	result := map[string][]PersonRecord{}
	if len(memoryIDs) == 0 {
		return result, nil
	}
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, granted, err := visibilityIfGranted(tx, principal, personScope)
		if err != nil || !granted {
			return err
		}
		memoryVisibility, err := memoryVisibilities(tx, principal, memoryCategories, false)
		if err != nil {
			return err
		}
		type cached struct {
			record PersonRecord
			ok     bool
		}
		cache := map[string]cached{}
		for _, memoryID := range memoryIDs {
			// 读不到这条记忆的主体，也不能知道它关联了谁。
			memory, ok, err := memoryRowResolving(tx, memoryID)
			if err != nil {
				return err
			}
			if !ok {
				continue
			}
			if categoryVisibility, granted := memoryVisibility[memory.category]; !granted || !categoryVisibility.allows(memory.level, sql.NullInt64{}) {
				continue
			}
			owners, err := effectiveOwners(tx, memory.id)
			if err != nil {
				return err
			}
			for _, owner := range owners {
				entry, known := cache[owner]
				if !known {
					entry.record, entry.ok, err = personRecordResolving(tx, owner)
					if err != nil {
						return err
					}
					cache[owner] = entry
				}
				if entry.ok && vis.allowsLevel(entry.record.PrivacyLevel) {
					result[memoryID] = append(result[memoryID], entry.record)
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// PersonLinks 返回每条有关联的记忆关联到哪些人（标识）。界面用它把"尚未关联人物"的记忆分出来。只有用户本人可读。
func (s *Store) PersonLinks(ctx context.Context, principal domain.Principal) (map[string][]string, error) {
	if err := requireOwner(principal, "person_memory"); err != nil {
		return nil, err
	}
	result := map[string][]string{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		memoryIDs, err := queryStrings(tx, "SELECT DISTINCT memory_id FROM person_memory WHERE state = 'linked'")
		if err != nil {
			return err
		}
		for _, memoryID := range memoryIDs {
			owners, err := effectiveOwners(tx, memoryID)
			if err != nil {
				return err
			}
			if len(owners) > 0 {
				result[memoryID] = owners
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// PersonSources 返回档案的来源证据（含并入它的旧档案的），新的在前。证据的标识与状态可能透露用户删过什么，只有用户本人可读。
// 以记忆为依据的来源（to_kind = memory）不在结果里（与 Swift 相同：它不是证据终点）。
func (s *Store) PersonSources(ctx context.Context, principal domain.Principal, id string) ([]EvidenceLink, error) {
	if err := requireOwner(principal, "person_source"); err != nil {
		return nil, err
	}
	out := []EvidenceLink{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		row, ok, err := personRowResolving(tx, id)
		if err != nil || !ok {
			return err
		}
		family, err := personFamilyIDs(tx, row.id)
		if err != nil {
			return err
		}
		sources, err := queryRows(tx, func(rows *sql.Rows) (linkRow, error) {
			var r linkRow
			err := rows.Scan(&r.toKind, &r.toID, &r.state, &r.createdBy, &r.createdAt)
			return r, err
		},
			`SELECT to_kind, to_id, state, created_by, created_at FROM person_source
			 WHERE person_id IN (`+placeholders(len(family))+`) ORDER BY created_at DESC, to_kind, to_id`, anySlice(family)...)
		if err != nil {
			return err
		}
		seen := map[EvidenceTarget]bool{}
		for _, source := range sources {
			target, ok := ParseEvidenceTarget(source.toKind, source.toID)
			if !ok || seen[target] {
				continue
			}
			seen[target] = true
			state, ok := parseLinkState(source.state)
			if !ok {
				state = LinkValid
			}
			out = append(out, EvidenceLink{
				Target: target, Role: LinkKey, State: state, CreatedBy: source.createdBy, CreatedAt: fromUnix(source.createdAt),
			})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// PersonRevisions 返回档案的历史版本，从旧到新。只有用户本人可读。
func (s *Store) PersonRevisions(ctx context.Context, principal domain.Principal, id string) ([]PersonRevision, error) {
	if err := requireOwner(principal, "person_revision"); err != nil {
		return nil, err
	}
	out := []PersonRevision{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		row, ok, err := personRowResolving(tx, id)
		if err != nil || !ok {
			return err
		}
		out, err = queryRows(tx, func(rows *sql.Rows) (PersonRevision, error) {
			r := PersonRevision{PersonID: row.id}
			var aliases, attributes string
			var changedAt float64
			err := rows.Scan(&r.DisplayName, &aliases, &attributes, &r.ChangedBy, &changedAt)
			r.Aliases, r.Attributes, r.ChangedAt = decodeStrings(aliases), decodeStringMap(attributes), fromUnix(changedAt)
			return r, err
		}, "SELECT display_name, aliases, attributes, changed_by, changed_at FROM person_revision WHERE person_id = ? ORDER BY id", row.id)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// MARK: 内部：行与档案

// personRowResolving 按标识取一份档案；被并入的换成保留的那份。标识按 UUID 规范化（大小写不敏感）。
func personRowResolving(q querier, raw string) (personRow, bool, error) {
	row, err := scanPerson(q.QueryRow("SELECT "+personColumns+" FROM person WHERE id = ?", canonicalOrRaw(raw)))
	if errors.Is(err, sql.ErrNoRows) {
		return row, false, nil
	}
	if err != nil {
		return row, false, err
	}
	for hops := 0; row.mergedInto.Valid && hops < 8; hops++ {
		next, err := scanPerson(q.QueryRow("SELECT "+personColumns+" FROM person WHERE id = ?", row.mergedInto.String))
		if errors.Is(err, sql.ErrNoRows) {
			return row, false, nil
		}
		if err != nil {
			return row, false, err
		}
		row = next
	}
	return row, true, nil
}

// writablePerson：要修改的档案必须存在，且没有被并入别的档案（说明里给出去向）。
func writablePerson(q querier, raw string) (personRow, error) {
	id := canonicalOrRaw(raw)
	row, err := scanPerson(q.QueryRow("SELECT "+personColumns+" FROM person WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return row, domain.NotFound("person", raw)
	}
	if err != nil {
		return row, err
	}
	if row.mergedInto.Valid {
		return row, domain.InvalidWrite("person " + id + " was merged into " + row.mergedInto.String)
	}
	return row, nil
}

// personFamilyRows：一份档案与并入它的旧档案（合并时已经压平，只有一层）。保留的那份在最前。
func personFamilyRows(q querier, id string) ([]personRow, error) {
	return queryRows(q, scanPersonRows,
		"SELECT "+personColumns+" FROM person WHERE id = ? OR merged_into = ? ORDER BY (id = ?) DESC, seq", id, id, id)
}

func personFamilyIDs(q querier, id string) ([]string, error) {
	return queryStringsQ(q, "SELECT id FROM person WHERE id = ? OR merged_into = ? ORDER BY (id = ?) DESC, seq", id, id, id)
}

// linkedMemoryRows：一个人名下有效关联的记忆行（含旧档案名下的；被用户解除的不算）。
func linkedMemoryRows(q querier, id string) ([]memoryRow, error) {
	family, err := personFamilyIDs(q, id)
	if err != nil {
		return nil, err
	}
	in := placeholders(len(family))
	return queryRows(q, scanMemoryRows,
		`SELECT `+memorySelect+` FROM memory m WHERE m.status != 'merged' AND m.id IN (
		     SELECT memory_id FROM person_memory WHERE state = 'linked' AND person_id IN (`+in+`)
		     EXCEPT
		     SELECT memory_id FROM person_memory WHERE state = 'rejected' AND person_id IN (`+in+`)
		 )`, append(anySlice(family), anySlice(family)...)...)
}

// effectiveOwners：一条记忆关联到的人（保留的档案的标识），按关联的先后。被用户解除的不算。
func effectiveOwners(q querier, memoryID string) ([]string, error) {
	type ownerRow struct {
		owner, state string
	}
	rows, err := queryRows(q, func(rows *sql.Rows) (ownerRow, error) {
		var r ownerRow
		err := rows.Scan(&r.owner, &r.state)
		return r, err
	},
		`SELECT COALESCE(p.merged_into, p.id) AS owner, pm.state FROM person_memory pm JOIN person p ON p.id = pm.person_id
		 WHERE pm.memory_id = ? ORDER BY pm.created_at, pm.person_id`, memoryID)
	if err != nil {
		return nil, err
	}
	rejected := map[string]bool{}
	for _, row := range rows {
		if row.state == "rejected" {
			rejected[row.owner] = true
		}
	}
	seen := map[string]bool{}
	var owners []string
	for _, row := range rows {
		if rejected[row.owner] || seen[row.owner] {
			continue
		}
		seen[row.owner] = true
		owners = append(owners, row.owner)
	}
	return owners, nil
}

// personRecordResolving：一份档案的完整记录：名称取保留的那份，别名与属性并上旧档案的。
func personRecordResolving(q querier, raw string) (PersonRecord, bool, error) {
	row, ok, err := personRowResolving(q, raw)
	if err != nil || !ok {
		return PersonRecord{}, false, err
	}
	family, err := personFamilyRows(q, row.id)
	if err != nil {
		return PersonRecord{}, false, err
	}
	level, err := effectivePersonLevel(q, row, family)
	if err != nil {
		return PersonRecord{}, false, err
	}
	aliases := decodeStrings(row.aliases)
	attributes := decodeStringMap(row.attributes)
	mergedIDs := []string{}
	for _, member := range family {
		if member.id == row.id {
			continue
		}
		mergedIDs = append(mergedIDs, member.id)
		aliases = append(aliases, member.displayName)
		aliases = append(aliases, decodeStrings(member.aliases)...)
		for key, value := range decodeStringMap(member.attributes) {
			if _, own := attributes[key]; !own {
				attributes[key] = value
			}
		}
	}
	return personRecordOf(row, CleanPersonAliases(aliases, row.displayName), attributes, mergedIDs, level, PersonActive), true, nil
}

func personRecordOf(
	row personRow, aliases []string, attributes map[string]string, mergedIDs []string, level sql.NullInt64, fallback PersonStatus,
) PersonRecord {
	status := PersonStatus(row.status)
	if status != PersonActive && status != PersonMerged {
		status = fallback
	}
	return PersonRecord{
		ID: row.id, DisplayName: row.displayName, Aliases: aliases, Attributes: attributes, Status: status,
		MergedInto: stringPointer(row.mergedInto), MergedIDs: mergedIDs, Origin: row.origin, UserEditedAt: nullTime(row.userEditedAt),
		PrivacyLevel: levelPointer(level), PrivacyBasis: basisPointer(row.basis),
		CreatedAt: fromUnix(row.createdAt), UpdatedAt: fromUnix(row.updatedAt),
	}
}

// reindexPerson 重建一份档案的全文索引：自己与旧档案的名称、别名、属性的值。被并入的档案不单独索引。
func reindexPerson(tx *sql.Tx, id string) error {
	family, err := personFamilyRows(tx, id)
	if err != nil {
		return err
	}
	for _, member := range family {
		if _, err := tx.Exec("DELETE FROM person_fts WHERE rowid = ?", member.seq); err != nil {
			return err
		}
	}
	if len(family) == 0 || family[0].status != string(PersonActive) {
		return nil
	}
	var texts []string
	for _, member := range family {
		texts = append(texts, member.displayName)
		texts = append(texts, decodeStrings(member.aliases)...)
		attributes := decodeStringMap(member.attributes)
		for _, key := range sortedMapKeys(attributes) {
			texts = append(texts, attributes[key])
		}
	}
	_, err = tx.Exec("INSERT INTO person_fts (rowid, terms) VALUES (?, ?)", family[0].seq, indexTerms(texts...))
	return err
}

// MARK: 内部：校验

func validatedPersonName(raw string) (string, error) {
	name := CleanPersonName(raw)
	if name == "" {
		return "", domain.InvalidWrite("person name is empty")
	}
	if uniseg.GraphemeClusterCount(name) > maxPersonNameLength {
		return "", domain.InvalidWrite("person name is too long")
	}
	return name, rejectNUL(name, "display_name")
}

func validatedPersonAliases(raw []string, displayName string) ([]string, error) {
	aliases := CleanPersonAliases(raw, displayName)
	if len(aliases) > maxPersonAliases {
		return nil, domain.InvalidWrite("too many aliases")
	}
	for _, alias := range aliases {
		if uniseg.GraphemeClusterCount(alias) > maxPersonNameLength {
			return nil, domain.InvalidWrite("an alias is too long")
		}
		if err := rejectNUL(alias, "aliases"); err != nil {
			return nil, err
		}
	}
	return aliases, nil
}

func validatedPersonAttributes(raw map[string]string) (map[string]string, error) {
	attributes := map[string]string{}
	// 按键的次序处理：两个键清理之后相同时，结果不依赖 map 的遍历顺序。
	for _, rawKey := range sortedMapKeys(raw) {
		key := lowercased(strings.TrimSpace(rawKey))
		value := strings.TrimSpace(raw[rawKey])
		// 空的值表示去掉这个属性。
		if key == "" || value == "" {
			continue
		}
		if uniseg.GraphemeClusterCount(key) > maxPersonAttributeKey || uniseg.GraphemeClusterCount(value) > maxPersonAttributeLength {
			return nil, domain.InvalidWrite("a person attribute is too long")
		}
		if err := rejectNUL(key, "attributes"); err != nil {
			return nil, err
		}
		if err := rejectNUL(value, "attributes"); err != nil {
			return nil, err
		}
		attributes[key] = value
	}
	if len(attributes) > maxPersonAttributes {
		return nil, domain.InvalidWrite("too many person attributes")
	}
	return attributes, nil
}

// MARK: 内部：来源与等级

func insertPersonSources(tx *sql.Tx, sources []EvidenceTarget, personID string, author domain.WriteAuthor, timestamp float64) (int, error) {
	added := 0
	for _, source := range sources {
		target := source
		exists := false
		var err error
		switch source.kind {
		case "activity":
			id, ok := canonicalActivityID(source.id)
			if !ok {
				return 0, domain.LinkTargetMissing(source.kind, source.id)
			}
			target = ActivityTarget(id)
			exists, err = existsRow(tx, "SELECT 1 FROM activity WHERE id = ?", id)
		case "observation":
			exists, err = existsRow(tx, "SELECT 1 FROM observation WHERE id = ?", source.id)
		case "block":
			exists, err = existsRow(tx, "SELECT 1 FROM block WHERE id = ?", source.block)
		default:
			return 0, domain.InvalidWrite("unknown person source kind")
		}
		if err != nil {
			return 0, err
		}
		if !exists {
			return 0, domain.LinkTargetMissing(source.kind, source.StorageID())
		}
		const match = "person_id = ? AND to_kind = ? AND to_id = ?"
		key := []any{personID, target.kind, target.StorageID()}
		var state string
		err = tx.QueryRow("SELECT state FROM person_source WHERE "+match, key...).Scan(&state)
		switch {
		case errors.Is(err, sql.ErrNoRows):
			if _, err := tx.Exec(
				"INSERT INTO person_source (person_id, to_kind, to_id, state, created_by, created_at) VALUES (?, ?, ?, 'valid', ?, ?)",
				append(key, author.StorageValue(), timestamp)...,
			); err != nil {
				return 0, err
			}
		case err != nil:
			return 0, err
		case state == string(LinkValid):
			continue
		default:
			if _, err := tx.Exec("UPDATE person_source SET state = 'valid' WHERE "+match, key...); err != nil {
				return 0, err
			}
		}
		added++
	}
	return added, nil
}

// insertPersonMemorySource：作为新建依据的记忆记为档案的来源（to_kind = memory）。被合并掉的记忆换成保留的那条。
func insertPersonMemorySource(tx *sql.Tx, memoryID, personID string, author domain.WriteAuthor, timestamp float64) error {
	memory, ok, err := memoryRowResolving(tx, memoryID)
	if err != nil {
		return err
	}
	if !ok {
		return domain.NotFound("memory", memoryID)
	}
	_, err = tx.Exec(
		`INSERT INTO person_source (person_id, to_kind, to_id, state, created_by, created_at) VALUES (?, 'memory', ?, 'valid', ?, ?)
		 ON CONFLICT(person_id, to_kind, to_id) DO UPDATE SET state = 'valid'`,
		personID, memory.id, author.StorageValue(), timestamp)
	return err
}

// effectivePersonLevel 是一份档案此刻的等级（ADR-0016 的隐私规则）。**每次读取时算**，不依赖保存的那一列：
// 来源之后被重新分级（内容块被模型或用户定级、被本地检测标成 L4、作为依据的记忆被调高）时，不需要任何一处记得来通知档案。
//
//   - 用户设定的（或规则给定的）等级原样返回：用户的选择不被自动流程改动，也不随来源变化。
//   - 继承的：写入方声明过的等级与已失效来源的等级（都记在下限里）、此刻有效的来源的等级、
//     并入它的旧档案的下限与等级，取最高。没有等级的来源不参与；什么依据都没有才是未分类。
//
// family 的第一份是 row 自己。
func effectivePersonLevel(q querier, row personRow, family []personRow) (sql.NullInt64, error) {
	if !row.inherited() {
		return row.level, nil
	}
	mix := levelMix{highest: row.floor}
	ids := make([]string, 0, len(family))
	for i, member := range family {
		ids = append(ids, member.id)
		if i == 0 {
			continue
		}
		mix.add(member.floor)
		// 旧档案的等级是用户或规则给定的：它的名称与别名现在显示在这份档案上，等级随之并入。
		if !member.inherited() {
			mix.add(member.level)
		}
	}
	sources, err := personSourceMix(q, ids)
	if err != nil {
		return sql.NullInt64{}, err
	}
	mix.addMix(sources)
	stale := false
	for _, member := range append([]personRow{row}, family...) {
		stale = stale || member.stale
	}
	if stale && mix.highest.Int64 != int64(domain.CloudProhibited) {
		if stale, err = hasStaleSource(q, ids); err != nil {
			return sql.NullInt64{}, err
		}
		if stale {
			return sql.NullInt64{}, nil
		}
	}
	return mix.highest, nil
}

// hasStaleSource：这些档案的有效来源里，还有没有等级已作废、尚未重新定级的（被清除的都是超过分类器上限的文字）。
func hasStaleSource(q querier, ids []string) (bool, error) {
	const reopened = "privacy_level IS NULL AND privacy_floor_unclassified = 1"
	var stale bool
	err := q.QueryRow(`SELECT EXISTS (SELECT 1 FROM person_source s WHERE s.state = 'valid' AND s.person_id IN (`+placeholders(len(ids))+`) AND (
		    (s.to_kind = 'memory' AND EXISTS (SELECT 1 FROM memory WHERE id = s.to_id AND `+reopened+`))
		    OR (s.to_kind = 'activity' AND EXISTS (SELECT 1 FROM activity WHERE id = s.to_id AND `+reopened+`))
		    OR (s.to_kind = 'block' AND EXISTS (SELECT 1 FROM block WHERE id = CAST(s.to_id AS INTEGER) AND privacy_level IS NULL))
		    OR (s.to_kind = 'observation' AND EXISTS (
		        SELECT 1 FROM observation o JOIN context x ON x.id = o.context_id WHERE o.id = s.to_id AND (
		            (LENGTH(x.window_title) > ? AND x.title_level IS NULL)
		            OR EXISTS (SELECT 1 FROM content_block cb JOIN block b ON b.id = cb.block_id
		                       WHERE cb.content_id IN (o.text_content_id, o.ax_content_id)
		                         AND b.privacy_level IS NULL AND LENGTH(b.text) > ?))))))`,
		append(anySlice(ids), maxRatedCharacters, maxRatedCharacters)...).Scan(&stale)
	return stale, err
}

// personSourceMix：若干份档案（一份与并入它的旧档案）全部有效来源里已有等级的最高者。
func personSourceMix(q querier, ids []string) (levelMix, error) {
	var mix levelMix
	if len(ids) == 0 {
		return mix, nil
	}
	sources, err := queryRows(q, scanLinkEnd,
		"SELECT DISTINCT to_kind, to_id FROM person_source WHERE state = 'valid' AND person_id IN ("+placeholders(len(ids))+")",
		anySlice(ids)...)
	if err != nil {
		return mix, err
	}
	for _, source := range sources {
		found, ok, err := sourceMix(q, source.kind, source.id)
		if err != nil {
			return mix, err
		}
		if ok {
			mix.addMix(found)
		}
	}
	return mix, nil
}

// sourceMix 是一个来源的等级：证据同 targetMix；记忆取它自己的等级。
func sourceMix(q querier, kind, id string) (levelMix, bool, error) {
	if kind != "memory" {
		return targetMix(q, kind, id)
	}
	var mix levelMix
	var level sql.NullInt64
	err := q.QueryRow("SELECT privacy_level FROM memory WHERE id = ?", id).Scan(&level)
	if errors.Is(err, sql.ErrNoRows) {
		return mix, false, nil
	}
	mix.add(level)
	return mix, err == nil, err
}

// recalculatePersonPrivacy 把保存的那一列更新成此刻算出的等级。读取不依赖它；它只是给统计与排查看的。
func recalculatePersonPrivacy(tx *sql.Tx, id string) error {
	row, err := scanPerson(tx.QueryRow("SELECT "+personColumns+" FROM person WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil || !row.inherited() {
		return err
	}
	family, err := personFamilyRows(tx, id)
	if err != nil {
		return err
	}
	level, err := effectivePersonLevel(tx, row, family)
	if err != nil {
		return err
	}
	if sameNullInt(level, row.level) {
		return nil
	}
	_, err = tx.Exec("UPDATE person SET privacy_level = ? WHERE id = ?", level, id)
	return err
}

// raisePersonFloor：非用户改写了档案之后：这次声明的等级并入下限，等级只升不降（规则同 applyRewritePrivacy）。
// 用户设定过等级的档案，只有在新的等级更高时才被抬高并转为继承；不高于时保持用户设的。
func raisePersonFloor(tx *sql.Tx, id string, declared PrivacyFloor) error {
	row, err := scanPerson(tx.QueryRow("SELECT "+personColumns+" FROM person WHERE id = ?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	floor := levelMix{highest: row.floor}
	floor.addMix(mixOfFloor(declared))
	if declared.Level != nil {
		// 这次声明的等级来自现在的整份档案。
		if _, err := tx.Exec("UPDATE person SET privacy_stale = 0 WHERE id = ?", id); err != nil {
			return err
		}
	}
	if row.inherited() {
		if _, err := tx.Exec("UPDATE person SET privacy_floor = ? WHERE id = ?", floor.highest, id); err != nil {
			return err
		}
		return recalculatePersonPrivacy(tx, id)
	}
	family, err := personFamilyIDs(tx, id)
	if err != nil {
		return err
	}
	mix := floor
	sources, err := personSourceMix(tx, family)
	if err != nil {
		return err
	}
	mix.addMix(sources)
	if mix.isEmpty() || levelRank(mix.highest) <= levelRank(row.level) {
		_, err := tx.Exec("UPDATE person SET privacy_floor = ? WHERE id = ?", floor.highest, id)
		return err
	}
	if row.basis.Valid {
		floor.add(row.level)
	}
	if _, err := tx.Exec("UPDATE person SET privacy_floor = ?, privacy_basis = ? WHERE id = ?",
		floor.highest, string(domain.BasisInherited), id); err != nil {
		return err
	}
	return recalculatePersonPrivacy(tx, id)
}

// foldIntoPersonFloor 把失去的来源的等级并进档案的下限：来源被删除或过期之后，档案的等级保持失效前的值，不因来源消失而降低。
func foldIntoPersonFloor(tx *sql.Tx, lost levelMix, personID string) error {
	if lost.isEmpty() {
		return nil
	}
	_, err := tx.Exec("UPDATE person SET privacy_floor = MAX(COALESCE(privacy_floor, -1), ?) WHERE id = ?", lost.highest.Int64, personID)
	return err
}

// invalidatePersonMemorySources：一条记忆即将被删除：以它为依据的档案把它的等级并进下限，来源标成已删除。
// 在删除记忆的行之前调用。返回受影响的档案的标识。
func invalidatePersonMemorySources(tx *sql.Tx, memoryIDs []string) (map[string]bool, error) {
	affected := map[string]bool{}
	if len(memoryIDs) == 0 {
		return affected, nil
	}
	scope := "to_kind = 'memory' AND state = 'valid' AND to_id IN (" + placeholders(len(memoryIDs)) + ")"
	sources, err := queryRows(tx, scanLinkEnd, "SELECT person_id, to_id FROM person_source WHERE "+scope, anySlice(memoryIDs)...)
	if err != nil {
		return nil, err
	}
	for _, source := range sources {
		personID, memoryID := source.kind, source.id
		affected[personID] = true
		lost, ok, err := sourceMix(tx, "memory", memoryID)
		if err != nil {
			return nil, err
		}
		if ok {
			if err := foldIntoPersonFloor(tx, lost, personID); err != nil {
				return nil, err
			}
		}
	}
	if _, err := tx.Exec("UPDATE person_source SET state = 'source_deleted' WHERE "+scope, anySlice(memoryIDs)...); err != nil {
		return nil, err
	}
	return affected, nil
}

// MARK: 内部：用户删除过的名称

// personTombstoneKey 是名称墓碑的键：比较用的键的 SHA-256（不存名称本身）。
func personTombstoneKey(name string) string {
	sum := sha256.Sum256([]byte(PersonNameKey(name)))
	return hex.EncodeToString(sum[:])
}

// MARK: 来源失效之后

// removeUnsupportedPeople：用户删除了一段时间之后：一份档案的全部来源证据都被用户删除、名下也没有任何关联的记忆时，
// 把档案一并删除——它只来自被删掉的内容。用户创建或修改过的档案不动；还有别的来源或关联记忆的保留。
// 返回被删除的档案（标识与名称）。
func removeUnsupportedPeople(tx *sql.Tx, candidates map[string]bool) ([]ErasePreviewItem, error) {
	var removed []ErasePreviewItem
	for _, candidate := range sortedKeys(candidates) {
		row, ok, err := personRowResolving(tx, candidate)
		if err != nil {
			return nil, err
		}
		if !ok || row.protectionReason() != "" {
			continue
		}
		family, err := personFamilyIDs(tx, row.id)
		if err != nil {
			return nil, err
		}
		var total, gone int
		if err := tx.QueryRow(
			`SELECT COUNT(*) AS total, COALESCE(SUM(state = 'source_deleted'), 0) AS gone FROM person_source
			 WHERE person_id IN (`+placeholders(len(family))+`)`, anySlice(family)...,
		).Scan(&total, &gone); err != nil {
			return nil, err
		}
		if total == 0 || total != gone {
			continue
		}
		linked, err := linkedMemoryRows(tx, row.id)
		if err != nil {
			return nil, err
		}
		if len(linked) > 0 {
			continue
		}
		removed = append(removed, ErasePreviewItem{ID: row.id, Text: row.displayName})
		if err := deletePersonRows(tx, row.id); err != nil {
			return nil, err
		}
	}
	return removed, nil
}
