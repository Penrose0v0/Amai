// V9：zalando/go-keyring 在 macOS 上的基本读写。用独立的服务名，结束时删除条目。
// 只验证了"从终端启动的进程"这一种运行方式；LaunchAgent 下的行为没有验证。
package main

import (
	"fmt"
	"time"

	"github.com/zalando/go-keyring"
)

func main() {
	const service, account = "com.amai.e18-prototype", "api-key"
	secret := "e18-not-a-real-secret-\n-多行与非 ASCII"
	t0 := time.Now()
	fmt.Println("set:", keyring.Set(service, account, secret), time.Since(t0).Round(time.Millisecond))
	t0 = time.Now()
	got, err := keyring.Get(service, account)
	fmt.Println("get:", err, "round-trip equal =", got == secret, time.Since(t0).Round(time.Millisecond))
	fmt.Println("delete:", keyring.Delete(service, account))
	_, err = keyring.Get(service, account)
	fmt.Println("get after delete:", err)
}
