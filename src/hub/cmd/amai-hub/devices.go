package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// runDevices 经本机 socket 调运行中的 Hub 的管理端点（与 mcp-token 相同：吊销要立即对运行中的 Hub 生效）。
//
//	amai-hub devices list
//	amai-hub devices revoke <标识>
func runDevices(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	if len(args) == 0 || (args[0] != "list" && args[0] != "revoke") {
		fmt.Fprintln(stderr, "用法：amai-hub devices list | revoke <标识>（都可以加 --json）")
		return 2
	}
	action := args[0]
	asJSON := false
	var positional []string
	flags, ok := parseFlagsWithArgs("devices "+action, args[1:], stderr, func(fs *flag.FlagSet) {
		fs.BoolVar(&asJSON, "json", false, "以 JSON 输出")
	}, &positional)
	if !ok {
		return 2
	}
	if action == "revoke" && len(positional) != 1 {
		fmt.Fprintln(stderr, "amai-hub devices revoke: 需要一台设备的标识（见 amai-hub devices list）")
		return 2
	}
	if action == "list" && len(positional) != 0 {
		fmt.Fprintf(stderr, "amai-hub devices list: 多余的参数 %q\n", positional[0])
		return 2
	}
	cfg, err := resolveSettings(flags, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub: 配置读不出来：%v\n", err)
		return 2
	}
	local, err := newLocalClient(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "amai-hub devices: %v（需要 Hub 在运行）\n", err)
		return 1
	}
	printJSON := func(value any) int {
		encoded, _ := json.MarshalIndent(value, "", "  ")
		fmt.Fprintln(stdout, string(encoded))
		return 0
	}

	if action == "list" {
		var devices []app.DeviceView
		if err := local.call(http.MethodGet, "/v1/admin/devices", nil, &devices); err != nil {
			fmt.Fprintf(stderr, "amai-hub devices list: %v\n", err)
			return 1
		}
		if asJSON {
			return printJSON(devices)
		}
		for _, d := range devices {
			state := "有效"
			if d.ID == store.LocalDeviceID {
				state = "本机"
			}
			if d.RevokedAt != nil {
				state = "已吊销 " + d.RevokedAt.Local().Format(time.RFC3339)
			}
			seen := "从未登录"
			if d.LastSeenAt != nil {
				seen = "最近登录 " + d.LastSeenAt.Local().Format(time.RFC3339)
			}
			// 名称与平台是设备自报的：加引号并转义控制字符，不让它改写终端上的其他内容。
			fmt.Fprintf(stdout, "%s  %s  %s  %s  登记于 %s  %s  %s\n", d.ID, strconv.Quote(d.Name), strconv.Quote(d.Platform),
				strings.Join(d.Roles, ","), d.PairedAt.Local().Format(time.RFC3339), seen, state)
		}
		return 0
	}

	id := positional[0]
	if id == store.LocalDeviceID {
		fmt.Fprintln(stderr, "amai-hub devices revoke: local 是 Hub 所在的这台机器，本机的命令行与应用都用它，不能吊销")
		return 2
	}
	var revoked app.RevokedDevice
	if err := local.call(http.MethodPost, "/v1/admin/devices/"+url.PathEscape(id)+"/revoke", nil, &revoked); err != nil {
		fmt.Fprintf(stderr, "amai-hub devices revoke: %v\n设备没有被吊销；标识见 amai-hub devices list。\n", err)
		return 1
	}
	if asJSON {
		return printJSON(revoked)
	}
	if revoked.AlreadyRevoked {
		fmt.Fprintf(stdout, "%s（%s）之前已经吊销，没有变化。\n", revoked.ID, strconv.Quote(revoked.Name))
		return 0
	}
	fmt.Fprintf(stdout, "已吊销 %s（%s），立即生效：它的访问凭证作废，不能再登录。它已上报的数据保留。\n", revoked.ID, strconv.Quote(revoked.Name))
	if slices.Contains(revoked.Roles, auth.RoleOwner) {
		fmt.Fprintln(stdout, "它有 owner 角色：它此前配对的设备与签发的 MCP 令牌不会一起吊销，请用 devices list 与 mcp-token list 检查。")
	}
	return 0
}
