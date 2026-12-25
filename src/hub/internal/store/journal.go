package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

// 墓碑日志（ADR-0021 第 6 条）：用户删除的时间段，以独立于数据库文件的方式另存一份。
//
// 墓碑**先于**数据的删除持久化：先把一行追加进这个文件并落盘，再在数据库里写墓碑、删数据。
// 数据库的快照（VACUUM INTO 的备份）不含这个文件；从任何备份恢复之后，Open 先重放这份日志、删除命中的数据，
// 才开始服务——恢复旧备份不会让已删除的数据重新出现。墓碑不过期，日志只追加。
//
// 格式：每行一个 JSON 对象，只有编号、时间与（只对一台设备生效时的）设备标识，没有任何内容。

const tombstoneJournalFileName = "tombstones.journal"

type journalEntry struct {
	Seq       int64   `json:"seq"`
	Start     float64 `json:"start"`
	End       float64 `json:"end"`
	CreatedAt float64 `json:"created_at"`
	// Device：只对这台设备生效（ADR-0025）；为空时对全部设备生效。
	Device string `json:"device,omitempty"`
}

type tombstoneJournal struct {
	mu      sync.Mutex
	path    string
	file    *os.File
	entries []journalEntry
}

// openTombstoneJournal 读出已有的日志并以追加方式打开。
// 末尾不完整的一行（追加到一半时崩溃：那次删除还没有开始动数据库）被截掉；中间的坏行说明文件损坏，报错而不是跳过。
func openTombstoneJournal(path string) (*tombstoneJournal, error) {
	j := &tombstoneJournal{path: path}
	data, err := os.ReadFile(path)
	created := false
	switch {
	case errors.Is(err, os.ErrNotExist):
		created = true
	case err != nil:
		return nil, err
	}
	valid := 0
	for len(data) > valid {
		end := bytes.IndexByte(data[valid:], '\n')
		if end < 0 {
			break
		}
		line := data[valid : valid+end]
		var entry journalEntry
		if err := json.Unmarshal(line, &entry); err != nil || entry.Seq <= 0 || entry.End < entry.Start {
			return nil, fmt.Errorf("tombstone journal is corrupt at byte %d", valid)
		}
		j.entries = append(j.entries, entry)
		valid += end + 1
	}
	if valid < len(data) {
		if err := os.Truncate(path, int64(valid)); err != nil {
			return nil, err
		}
	}
	j.file, err = os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return nil, err
	}
	if created || valid < len(data) {
		if err := j.file.Sync(); err != nil {
			_ = j.file.Close()
			return nil, err
		}
		if err := syncDirectory(filepath.Dir(path)); err != nil {
			_ = j.file.Close()
			return nil, err
		}
	}
	return j, nil
}

// append 追加一条并落盘。返回之后，这个墓碑即使数据库随后被换成旧快照也不会丢。
func (j *tombstoneJournal) append(entry journalEntry) error {
	line, err := json.Marshal(entry)
	if err != nil {
		return err
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	if _, err := j.file.Write(append(line, '\n')); err != nil {
		return err
	}
	if err := j.file.Sync(); err != nil {
		return err
	}
	j.entries = append(j.entries, entry)
	return nil
}

func (j *tombstoneJournal) all() []journalEntry {
	j.mu.Lock()
	defer j.mu.Unlock()
	return append([]journalEntry(nil), j.entries...)
}

func (j *tombstoneJournal) lastSeq() int64 {
	j.mu.Lock()
	defer j.mu.Unlock()
	var last int64
	for _, e := range j.entries {
		last = max(last, e.Seq)
	}
	return last
}

func (j *tombstoneJournal) close() error {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.file == nil {
		return nil
	}
	err := j.file.Close()
	j.file = nil
	return err
}

// syncDirectory 让新建的文件名本身落盘。
func syncDirectory(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
