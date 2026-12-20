package store

import (
	"context"
	"database/sql"
	"errors"
	"net/url"
	"path/filepath"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 备份对图像文件的支持（docs/host-client-architecture.md §11.4）。
//
// 要备份的三样东西（数据库、图像文件、墓碑日志）必须相互一致。图像这一侧的做法：
//
//	pause := store.PauseImageFileRemoval()      // 1. 暂停处理待删清单
//	store.Backup(ctx, snapshot)                 // 2. 生成数据库快照（VACUUM INTO）
//	files, _ := store.SnapshotImageFiles(ctx, snapshot)   // 3. 列出快照引用的图像文件
//	…把 files 从 store.ImageDirectory() 复制走…              // 4. 复制
//	pause.Resume(ctx)                           // 5. 恢复，并把暂停期间积下的清单处理掉
//
// 为什么这样就一致：图像文件落盘后从不原地修改；一个有记录的文件只会经待删清单被删除，而清单在第 1 步之后不再处理，
// 所以第 2 步的快照里每一行图像记录指向的文件，在第 5 步之前都还在。快照之后新增的文件不被快照引用，不需要。
// 暂停必须在生成快照**之前**开始。

// ImageRemovalPause 是一次"暂停处理待删清单"。用完必须 Resume。
type ImageRemovalPause struct {
	images *imageStore
	once   sync.Once
}

// PauseImageFileRemoval 暂停删除图像文件，直到返回的对象被 Resume。可以嵌套（多个备份同时进行时，全部结束才恢复）。
// 返回时没有任何一次清单处理还在进行。
//
// 暂停期间：图像的行照常删除、路径照常记进待删清单，只是文件留着；用户删除（Erase）会因此返回
// domain.ErrResidueNotCleared——文件确实还在磁盘上，删除要到恢复之后才算完成；清扫不把这些文件当作无主文件。
func (s *Store) PauseImageFileRemoval() *ImageRemovalPause {
	images := s.images()
	images.trashMu.Lock()
	images.paused++
	images.trashMu.Unlock()
	return &ImageRemovalPause{images: images}
}

// Resume 结束暂停。最后一个暂停结束时立刻处理积下的待删清单；返回没能删掉的文件数（它们留在清单里，下一次清扫再试）。
// 多次调用只有第一次生效。
func (p *ImageRemovalPause) Resume(ctx context.Context) (filesNotRemoved int, err error) {
	resumed := false
	p.once.Do(func() { resumed = true })
	if !resumed {
		return 0, nil
	}
	p.images.trashMu.Lock()
	defer p.images.trashMu.Unlock()
	p.images.paused--
	if p.images.paused > 0 {
		return 0, nil
	}
	return p.images.removeTrashedFilesLocked(ctx)
}

// ImageDirectory 返回图像目录在磁盘上的位置：SnapshotImageFiles 给出的路径相对于它。
func (s *Store) ImageDirectory() string { return s.images().dir.Root() }

// SnapshotImageFiles 列出一个数据库快照（Backup 生成的文件）引用的全部图像文件，按图像标识排序。
// 只读打开快照，不改动它。快照里不符合路径格式的记录不列出（那不是这里会写出来的路径，备份不应照着它去复制任何东西），
// 并作为错误返回——清单里是一份残缺的列表时调用方必须知道。
func (s *Store) SnapshotImageFiles(ctx context.Context, snapshotFile string) ([]SnapshotImageFile, error) {
	abs, err := filepath.Abs(snapshotFile)
	if err != nil {
		return nil, domain.Unusable("path", err)
	}
	// immutable：快照是一个不会再变的文件；这样打开不加锁，也不会在它旁边建出 -wal / -shm。
	u := url.URL{Scheme: "file", Path: abs}
	db, err := sql.Open("sqlite", u.String()+"?mode=ro&immutable=1&_pragma=query_only(ON)")
	if err != nil {
		return nil, domain.Unusable("open", err)
	}
	defer db.Close()
	rows, err := db.QueryContext(ctx, "SELECT path, bytes, format FROM blob ORDER BY id")
	if err != nil {
		return nil, domain.Unusable("open", err)
	}
	defer rows.Close()
	var files []SnapshotImageFile
	malformed := 0
	for rows.Next() {
		var f SnapshotImageFile
		if err := rows.Scan(&f.Path, &f.Bytes, &f.Format); err != nil {
			return nil, err
		}
		if !blob.IsValidRelativePath(f.Path) {
			malformed++
			continue
		}
		files = append(files, f)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if malformed > 0 {
		s.log.Error("snapshot holds image records with malformed paths", "count", malformed)
		return files, ErrMalformedImagePaths
	}
	return files, nil
}

// ErrMalformedImagePaths：快照里有不符合路径格式的图像记录。
var ErrMalformedImagePaths = errors.New("store: snapshot holds image records with malformed paths")
