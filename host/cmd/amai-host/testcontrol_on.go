//go:build amai_testcontrol

package main

import "github.com/Penrose0v0/Amai/host/internal/testcontrol"

// 测试构建（go build -tags amai_testcontrol）：serve 时装上测试控制服务与查询服务（docs/benchmark.md §7.4）。
// 正式构建不编译这个文件，也就不导入 host/internal/testcontrol。

const testControlBuild = testcontrol.Enabled

func init() { configureServe = testcontrol.Install }
