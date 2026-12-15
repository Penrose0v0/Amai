//go:build !amai_faultinject

package main

// 正式构建：没有故障注入（见 faultinject_on.go）。
const faultInjectionBuild = false
