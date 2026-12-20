//go:build !amai_testcontrol

package main

// 正式构建：没有测试控制服务（见 testcontrol_on.go）。
const testControlBuild = false
