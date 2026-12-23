package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 图像的持久化。对应 AmaiDatabase+Images.swift 与 AmaiDatabase+ImageLifecycle.swift；文件分工：
//
//	image_store.go      图像部分的状态、blobs 钩子的接入、已上传图像的暂存
//	image_attach.go     入库与同屏去重、标记未保存
//	image_read.go       按访问主体的读取与动态遮挡、按时间段列出
//	image_lifecycle.go  待删清单、保留期限、清扫与自检、统计
//	blob_backup.go      备份支持
//
// 三条不变量（前两条与 Swift 相同）：
//  1. **落盘的图像都已经过永久脱敏。** 写入接口只接受声明了脱敏版本与状态的图像（不变式 28）；脱敏在设备上完成，
//     未脱敏的像素不到 Hub。L4 的行留在图像里，由读取时按访问主体遮挡（ADR-0020）。
//  2. **没有任何感知数据引用的图像不保留。** 由基线 schema 的触发器保证：无论感知数据因为什么被删除，
//     最后一个引用消失时图像的行随之删除，文件路径记进待删清单；事务提交之后再删文件（不变式 29）。
//  3. **落盘的文件从不被原地修改**（不变式 30）：按权限的遮挡在读取时生成；入库不转码，暂存的文件转正时只改名。

// imageStore 是图像部分的状态，也是 blobs 钩子的实现（hooks.go）。
type imageStore struct {
	store *Store
	dir   *blob.Directory
	codec *blob.Codec
	// trashMu 串行化待删清单的处理与暂停计数：暂停返回之后，没有任何一次清单处理还在删文件。
	trashMu sync.Mutex
	// stagingMu：上传写暂存时取读锁，用户删除清空暂存时取写锁。清空因此不会删掉写到一半的临时文件（上传会改名失败），
	// 也不会漏掉清空时正在写的上传。
	stagingMu sync.RWMutex
	// paused 是正在进行的备份数；大于 0 时不处理待删清单（见 blob_backup.go）。
	paused int
	// fileClock 给文件的修改时间用。文件的修改时间属于文件系统的时钟，清扫拿它与调用方给的 now 比较，
	// 所以这里总是真实时间，不用 Store 的可注入时钟。
	fileClock func() time.Time
}

func newImageStore(s *Store) *imageStore {
	return &imageStore{
		store:     s,
		dir:       blob.NewDirectory(s.dir),
		codec:     blob.NewCodec(blob.Limits{}),
		fileClock: time.Now,
	}
}

// images 返回图像部分的状态。Open 里装上的 blobs 钩子就是它。
func (s *Store) images() *imageStore { return s.blobs.(*imageStore) }

// MARK: 已上传、尚未被引用的图像
//
// 图像本体先于引用它的批次到达（PUT /v1/blobs/{sha256}，然后才是批次里的 ImageRef），所以存储层要把它放一会儿。
// 做法：**只用文件系统，不建表**。上传的文件按内容哈希放在 blobs/incoming/u-<sha256>.<扩展名>；
// 批次引用它时在两个写事务之间把它改名到正式的路径（"转正"）；没有被引用的由清扫按修改时间删除。
//
// 为什么不建表：暂存的全部状态就是"这个哈希的文件在不在"，文件名已经能表达；不建表就没有"表与文件不一致"的新故障模式，
// 也不需要新的迁移。代价是内容哈希只在暂存期间可查——转正之后文件名换成随机的（被删除的图像不在文件名里留下指纹，
// 与 Swift 相同），数据库里也不存它；blob.hash 存的仍然是同屏去重用的像素摘要。

// StageImage 接收一张上传的图像，放进暂存，等批次来引用。供 blob 上传端点调用；重复上传是幂等的。
//
// 入库不转码：只核对字节的 SHA-256 与声明的一致、格式与声明的媒体类型一致（按文件头嗅探）、尺寸在上限之内。
// 任何一项不符返回 domain.ErrInvalidWrite，什么都不留下。
func (s *Store) StageImage(ctx context.Context, sha256Hex, contentType string, data []byte) (StagedImage, error) {
	if err := ctx.Err(); err != nil {
		return StagedImage{}, err
	}
	images := s.images()
	format, ok := blob.FormatForContentType(contentType)
	if !ok {
		return StagedImage{}, domain.InvalidWrite("image content type is not supported")
	}
	if _, ok := blob.StagedPath(sha256Hex, format); !ok {
		return StagedImage{}, domain.InvalidWrite("image sha256 must be 64 lowercase hex characters")
	}
	if len(data) > images.codec.Limits().MaxBytes {
		return StagedImage{}, domain.InvalidWrite("image exceeds the size limit")
	}
	if sum := sha256.Sum256(data); hex.EncodeToString(sum[:]) != sha256Hex {
		return StagedImage{}, domain.InvalidWrite("image bytes do not match the declared sha256")
	}
	info, err := images.codec.Probe(data, format)
	if err != nil {
		return StagedImage{}, invalidImage(err)
	}
	images.stagingMu.RLock()
	err = images.dir.WriteStaged(data, sha256Hex, format, images.fileClock())
	images.stagingMu.RUnlock()
	if err != nil {
		return StagedImage{}, err
	}
	return StagedImage{SHA256: sha256Hex, ContentType: format.ContentType(), Width: info.Width, Height: info.Height, Bytes: len(data)}, nil
}

// invalidImage 把文件头检查的失败变成"写入不合法"。说明里只有种类。
func invalidImage(err error) error {
	switch {
	case errors.Is(err, blob.ErrTooLarge):
		return domain.InvalidWrite("image exceeds the size limit")
	case errors.Is(err, blob.ErrFormatMismatch):
		return domain.InvalidWrite("image bytes do not match the declared content type")
	default:
		return domain.InvalidWrite("image cannot be decoded")
	}
}

// HasStagedImage 报告这张图是否已经上传、正在等待被引用。上传端点可以用它跳过重复的上传。
func (s *Store) HasStagedImage(sha256Hex, contentType string) bool {
	format, ok := blob.FormatForContentType(contentType)
	return ok && s.images().dir.HasStaged(sha256Hex, format)
}

// DiscardStagedImage 删除一张暂存的图像：引用它的批次不会被写入时调用（例如批次落在用户已删除的时间段内）。
// 本来就不在时什么都不做。
func (s *Store) DiscardStagedImage(sha256Hex, contentType string) error {
	format, ok := blob.FormatForContentType(contentType)
	if !ok {
		return nil
	}
	if removal := s.images().dir.RemoveStaged(sha256Hex, format); removal.Kind == blob.Failed {
		return removal.Err
	}
	return nil
}

// discardUnused 删除一张没有用上的上传（去重命中、感知数据不在、落在墓碑里、图像已有结论）。尽力而为：
// 删不掉的留给清扫。
func (i *imageStore) discardUnused(upload imageUpload) {
	if removal := i.dir.RemoveStaged(upload.sha256, upload.format); removal.Kind == blob.Failed {
		i.store.log.Error("could not remove an unused image upload", "error", removal.Err)
	}
}
