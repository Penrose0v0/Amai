package store

import (
	"net/url"
	"path/filepath"
	"strings"
)

// FileURI 是 SQLite 打开一个文件用的 URI，不含查询参数；路径里的空格、`?`、`#`、`%` 与非 ASCII 字符按 URI 转义。
// absPath 必须是绝对路径。Windows 的盘符前要有一个斜杠（file:///C:/dir/x.sqlite）：没有它，盘符会被当成 URI 的主机名。
func FileURI(absPath string) string {
	path := filepath.ToSlash(absPath)
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return (&url.URL{Scheme: "file", Path: path}).String()
}
