package domain

import (
	"net"
	"net/url"
	"strings"
)

// IsOnDeviceURL 报告一个服务地址是否在 Host 所在的机器上：`localhost`、回环地址（127.0.0.0/8、::1）是本机，
// 其他地址——包括局域网里的其他设备——都算远程（数据离开本机）。读不成 URL 的地址按远程处理。
//
// 这是外部模型服务"本地调用"与"远程外发"的分界（docs/project-structure-plan.md §5）：本机服务与原来的内置本机模型一样
// 不经外发闸门、不需要云端确认；远程服务与云端模型同样对待。
func IsOnDeviceURL(raw string) bool {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Host == "" {
		return false
	}
	host := parsed.Hostname()
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
