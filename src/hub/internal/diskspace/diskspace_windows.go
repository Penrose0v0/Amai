// Package diskspace 查询文件系统的可用空间：接管与数据库升级之前先确认放得下。
package diskspace

import (
	"math"

	"golang.org/x/sys/windows"
)

// Free 是目录 path 所在的卷上当前用户可用的字节数（有磁盘配额时按配额）。
func Free(path string) (int64, error) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, err
	}
	var available uint64
	if err := windows.GetDiskFreeSpaceEx(name, &available, nil, nil); err != nil {
		return 0, err
	}
	return int64(min(available, math.MaxInt64)), nil
}
