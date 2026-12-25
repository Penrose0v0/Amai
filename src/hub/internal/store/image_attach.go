package store

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// AttachImage 给一条已经写入的感知数据附上它的图像。对应 AmaiDatabase+Images.swift 的 attachImage。
//
// **调用前提**（这是摄入路径，不经过访问主体）：
//   - 图像已经由设备永久脱敏并编码，经 StageImage 到达；ref 是设备对它的声明。没有声明脱敏版本与状态的拒绝。
//     设备决定不保存图像（脱敏做不成）时调 MarkImageWithheld，不要调这里。
//   - 对应的感知数据已经由 Write 写入；这里不创建它。
//   - 图像与这条感知数据的内容块来自同一幅画面：按权限的遮挡在读取时用它们的坐标。
//
// 与 Swift 相同的两段式：
//  1. 第一个写事务里判定：感知数据不存在 / 落在墓碑里 / 图像已有结论 / 同屏去重命中，都在这一步了结，不碰文件；
//  2. 需要文件时，把暂存的上传转正（核对哈希与格式，改名到 <感知数据的 UTC 日期>/b-<随机>.<扩展名>）；
//  3. 第二个写事务**重新判断**（两个事务之间情况可能变了：被删除、进了墓碑、别的写入先存了同一张图），
//     插入图像的行并更新感知数据；
//  4. 没用上的文件删掉。
//
// 与 Swift 的差别：
//   - 不转码：存下来的就是设备上传的字节；
//   - 同屏去重比较设备给的像素摘要（PixelDigest），范围是**同一设备**的同一个面（scope + display_id + window_id）上、
//     这条感知数据之前时间最近的一张已存图像；摘要为空的不参与去重；
//   - 第二个事务出错时，转正的文件放回暂存而不是删掉：Swift 的调用方手里还有图像可以重试，这里重试靠的是暂存里的那份。
//
// 返回 domain.ErrInvalidWrite（声明不合法，或与上传的文件对不上）、文件操作的错误与数据库错误；出错时没有任何东西被保存。
func (s *Store) AttachImage(ctx context.Context, observationID string, ref ImageRef) (ImageAttachOutcome, error) {
	return s.attachImage(ctx, observationID, ref, false)
}

// AttachImageKeepingUpload 同 AttachImage，但暂存的上传留着不动（复制而不是转正；同屏去重命中时也不删）：
// 同一批里还有别的面引用同一个图像文件时，摄入服务对除最后一个之外的引用用它，最后一个引用再用掉暂存。
// 否则第一个面就把暂存转正了，后面的面只能回"缺图"、让设备再传一次。
func (s *Store) AttachImageKeepingUpload(ctx context.Context, observationID string, ref ImageRef) (ImageAttachOutcome, error) {
	return s.attachImage(ctx, observationID, ref, true)
}

func (s *Store) attachImage(ctx context.Context, observationID string, ref ImageRef, keepUpload bool) (ImageAttachOutcome, error) {
	upload, err := validateImageRef(ref)
	if err != nil {
		return ImageAttachOutcome{}, err
	}
	images := s.images()
	// 先看不动文件能不能了结：去重命中、墓碑、感知数据不存在都在这一步返回。
	var first imageCommit
	if err := s.write(ctx, func(tx *sql.Tx) error {
		var err error
		first, err = s.commitImage(tx, upload, observationID, nil)
		return err
	}); err != nil {
		return ImageAttachOutcome{}, err
	}
	if !first.needsFile {
		if !keepUpload {
			images.discardUnused(upload)
		}
		return first.outcome, nil
	}

	data, err := images.dir.ReadStaged(upload.sha256, upload.format)
	if errors.Is(err, blob.ErrAbsent) {
		return ImageAttachOutcome{Result: ImageNotUploaded}, nil
	}
	if err != nil {
		return ImageAttachOutcome{}, err
	}
	// 暂存的文件在磁盘上放过一阵：转正之前再核对一次内容就是声明的那份。
	if sum := sha256.Sum256(data); hex.EncodeToString(sum[:]) != upload.sha256 {
		s.log.Error("a staged image upload no longer matches its hash and was discarded")
		images.discardUnused(upload)
		return ImageAttachOutcome{Result: ImageNotUploaded}, nil
	}
	info, err := images.codec.Probe(data, upload.format)
	if err != nil {
		return ImageAttachOutcome{}, invalidImage(err)
	}
	if (ref.Width != 0 && ref.Width != info.Width) || (ref.Height != 0 && ref.Height != info.Height) ||
		(ref.Bytes != 0 && ref.Bytes != int64(len(data))) {
		return ImageAttachOutcome{}, domain.InvalidWrite("image reference does not match the uploaded file")
	}
	file := &newBlobFile{
		path:  blob.NewRelativePath(blob.DayName(fromUnix(first.wallTime)), upload.format),
		bytes: len(data), width: info.Width, height: info.Height, format: upload.format,
	}
	if keepUpload {
		// 复制一份到正式路径（原子写入），暂存的那份留给同一批里后面的引用。
		if err := images.dir.Write(data, file.path); err != nil {
			return ImageAttachOutcome{}, err
		}
	} else if err := images.dir.Promote(upload.sha256, upload.format, file.path, images.fileClock()); err != nil {
		if errors.Is(err, blob.ErrAbsent) {
			// 读出来之后被别的引用用掉了，或被清扫了。
			return ImageAttachOutcome{Result: ImageNotUploaded}, nil
		}
		return ImageAttachOutcome{}, err
	}
	var second imageCommit
	err = s.fail("image.attach.after-promote")
	if err == nil {
		err = s.write(ctx, func(tx *sql.Tx) error {
			var err error
			second, err = s.commitImage(tx, upload, observationID, file)
			return err
		})
	}
	if err != nil {
		// 没有任何行引用这个文件。放回暂存：这次上传没有白费，重试时还在。放不回去就删掉。
		// 复制出来的那份（暂存还在）直接删掉。
		if keepUpload {
			images.dir.Remove(file.path)
		} else if demoteErr := images.dir.Demote(file.path, upload.sha256, upload.format); demoteErr != nil {
			images.dir.Remove(file.path)
		}
		return ImageAttachOutcome{}, err
	}
	// 两个事务之间情况变了（被删除、进了墓碑、别的写入先存了同一张图）：刚转正的文件没有被任何行引用，删掉。
	if !second.usedFile {
		if removal := images.dir.Remove(file.path); removal.Kind == blob.Failed {
			// 留下的是一个没有记录的文件：清扫会删掉它。
			s.log.Error("could not remove an unused image file", "error", removal.Err)
		}
	}
	return second.outcome, nil
}

// newBlobFile 是已经在正式路径上的一个图像文件。
type newBlobFile struct {
	path          string
	bytes         int
	width, height int
	format        blob.Format
}

// imageCommit 是一次判定的结果。
type imageCommit struct {
	outcome ImageAttachOutcome
	// usedFile：给出的文件被一行图像记录引用了。
	usedFile bool
	// needsFile：需要先把文件准备好再提交；wallTime 是感知数据的时间（决定文件放进哪个日期目录）。
	needsFile bool
	wallTime  float64
}

// commitImage 在写事务里决定这张图怎样入库。两次调用（先不带文件，再带文件）走同一段判断：第二次时情况可能已经变了。
// 对应 AmaiDatabase+Images.swift 的 commitImage。
func (s *Store) commitImage(tx *sql.Tx, upload imageUpload, observationID string, file *newBlobFile) (imageCommit, error) {
	var (
		wallTime            float64
		deviceID, scope     string
		displayID, windowID sql.NullInt64
		state               string
	)
	err := tx.QueryRow(
		"SELECT wall_time, device_id, scope, display_id, window_id, image_state FROM observation WHERE id = ?", observationID,
	).Scan(&wallTime, &deviceID, &scope, &displayID, &windowID, &state)
	if errors.Is(err, sql.ErrNoRows) {
		return imageCommit{outcome: ImageAttachOutcome{Result: ImageObservationMissing}}, nil
	}
	if err != nil {
		return imageCommit{}, err
	}
	erased, err := inTombstone(tx, deviceID, wallTime)
	if err != nil {
		return imageCommit{}, err
	}
	if erased {
		return imageCommit{outcome: ImageAttachOutcome{Result: ImageTombstoned}}, nil
	}
	if state != "none" {
		return imageCommit{outcome: ImageAttachOutcome{Result: ImageAlreadyResolved, State: state}}, nil
	}

	// 同屏去重：同一设备的这个面上、这条感知数据之前最近的一张已存图像。
	// 逐像素相同才算相同（摘要由设备对已脱敏的像素计算）——光标闪烁、时钟跳秒都会得到不同的摘要；
	// 比的是"上一张"：画面变回更早的样子时另存一张。
	var (
		previousID      int64
		previousHash    []byte
		previousVersion int
	)
	err = tx.QueryRow(
		`SELECT b.id, b.hash, b.redaction_version FROM observation p JOIN blob b ON b.id = p.image_blob_id
		 WHERE p.image_blob_id IS NOT NULL AND p.device_id = ? AND p.scope = ? AND p.display_id IS ? AND p.window_id IS ?
		   AND p.wall_time <= ? AND p.id != ?
		 ORDER BY p.wall_time DESC LIMIT 1`,
		deviceID, scope, displayID, windowID, wallTime, observationID,
	).Scan(&previousID, &previousHash, &previousVersion)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return imageCommit{}, err
	}
	digest := upload.ref.PixelDigest
	if err == nil && len(digest) > 0 && bytes.Equal(previousHash, digest) {
		// 像素相同，说明按新版本的规则脱敏得到的也是这张图：已存的那张可以直接算作新版本。
		if upload.ref.RedactionVersion > previousVersion {
			if _, err := tx.Exec("UPDATE blob SET redaction_version = ? WHERE id = ?", upload.ref.RedactionVersion, previousID); err != nil {
				return imageCommit{}, err
			}
		}
		if err := s.fail("image.attach.before-reuse"); err != nil {
			return imageCommit{}, err
		}
		if _, err := tx.Exec(
			"UPDATE observation SET image_state = 'stored', image_blob_id = ?, image_withheld_reason = NULL WHERE id = ?",
			previousID, observationID,
		); err != nil {
			return imageCommit{}, err
		}
		return imageCommit{outcome: ImageAttachOutcome{Result: ImageReused, BlobID: previousID}}, nil
	}
	if file == nil {
		return imageCommit{needsFile: true, wallTime: wallTime}, nil
	}
	if digest == nil {
		// blob.hash 不可为 NULL；没有摘要的存成空值，它不会与任何摘要相等。
		digest = []byte{}
	}
	res, err := tx.Exec(
		`INSERT INTO blob (hash, path, bytes, width, height, format, redaction_state, redaction_version, redaction_regions, first_seen)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		digest, file.path, file.bytes, file.width, file.height, string(file.format),
		upload.ref.RedactionState, upload.ref.RedactionVersion, upload.regions, wallTime,
	)
	if err != nil {
		return imageCommit{}, err
	}
	blobID, err := res.LastInsertId()
	if err != nil {
		return imageCommit{}, err
	}
	if err := s.fail("image.attach.after-blob"); err != nil {
		return imageCommit{}, err
	}
	if _, err := tx.Exec(
		"UPDATE observation SET image_state = 'stored', image_blob_id = ?, image_withheld_reason = NULL WHERE id = ?",
		blobID, observationID,
	); err != nil {
		return imageCommit{}, err
	}
	if err := s.fail("image.attach.before-commit"); err != nil {
		return imageCommit{}, err
	}
	return imageCommit{outcome: ImageAttachOutcome{Result: ImageStored, BlobID: blobID, Bytes: file.bytes}, usedFile: true}, nil
}

// MarkImageWithheld 记下这条感知数据的图像没有保存，以及原因（设备上的永久脱敏没能完成，或设备决定不保存）。
// 原因是枚举值，不含内容。只在图像还没有结论时生效；返回是否记下了。对应 markImageWithheld。
func (s *Store) MarkImageWithheld(ctx context.Context, observationID string, reason ImageWithheldReason) (bool, error) {
	if !reason.Valid() {
		return false, domain.InvalidWrite("unknown image withheld reason")
	}
	var marked bool
	err := s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			"UPDATE observation SET image_state = 'withheld', image_withheld_reason = ? WHERE id = ? AND image_state = 'none'",
			string(reason), observationID,
		)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		marked = n > 0
		return err
	})
	return marked, err
}
