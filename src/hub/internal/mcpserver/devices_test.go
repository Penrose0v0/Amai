package mcpserver

import (
	"encoding/json"
	"strings"
	"testing"

	"google.golang.org/protobuf/proto"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/control"
)

// 设备工具的参数检查。授权、批准与执行在 internal/control 的测试里，整条路径在 internal/app 的 TestDeviceControl_*。

func deviceArguments(t *testing.T, raw string) arguments {
	t.Helper()
	var args arguments
	noError(t, json.Unmarshal([]byte(raw), &args))
	return args
}

func TestDevices_ArgumentsBecomeOperations(t *testing.T) {
	click := func(x, y int32, button amaiv1.PointerButton, count int32) *amaiv1.DeviceOperation {
		return &amaiv1.DeviceOperation{TimeoutSeconds: 30, Action: &amaiv1.DeviceOperation_Input{Input: &amaiv1.InputAction{
			ScreenshotId: "s", Input: &amaiv1.InputAction_Click{Click: &amaiv1.ClickInput{X: x, Y: y, Button: button, Count: count}},
		}}}
	}
	run := func(command, directory string, seconds int32) *amaiv1.DeviceOperation {
		return &amaiv1.DeviceOperation{TimeoutSeconds: seconds, Action: &amaiv1.DeviceOperation_Run{Run: &amaiv1.RunAction{Command: command, WorkingDirectory: directory}}}
	}
	for _, c := range []struct {
		tool, args string
		want       *amaiv1.DeviceOperation
	}{
		{"run_command", `{"command":"ls -l\n\tpwd"}`, run("ls -l\n\tpwd", "", 60)},
		{"run_command", `{"command":"ls","working_directory":"~/文档","timeout_seconds":5}`, run("ls", "~/文档", 5)},
		{"run_command", `{"command":"echo ❤\ufe0f"}`, run("echo ❤\ufe0f", "", 60)},
		{"run_command", `{"command":"ls","timeout_seconds":99999}`, run("ls", "", 600)},
		{"run_command", `{"command":"ls","timeout_seconds":-1}`, run("ls", "", 1)},
		{"control_screen", `{"screenshot":"s","action":"click","x":0,"y":7}`, click(0, 7, amaiv1.PointerButton_POINTER_BUTTON_LEFT, 1)},
		{"control_screen", `{"screenshot":"s","action":"double_click","x":3,"y":4}`, click(3, 4, amaiv1.PointerButton_POINTER_BUTTON_LEFT, 2)},
		{"control_screen", `{"screenshot":"s","action":"right_click","x":3,"y":4.0}`, click(3, 4, amaiv1.PointerButton_POINTER_BUTTON_RIGHT, 1)},
		{"control_screen", `{"screenshot":"s","action":"scroll","x":3,"y":4,"lines":-1000}`, &amaiv1.DeviceOperation{TimeoutSeconds: 30, Action: &amaiv1.DeviceOperation_Input{Input: &amaiv1.InputAction{
			ScreenshotId: "s", Input: &amaiv1.InputAction_Scroll{Scroll: &amaiv1.ScrollInput{X: 3, Y: 4, DeltaY: -100}},
		}}}},
		{"control_screen", `{"screenshot":"s","action":"type","text":"一家人 👨‍👩‍👧"}`, &amaiv1.DeviceOperation{TimeoutSeconds: 30, Action: &amaiv1.DeviceOperation_Input{Input: &amaiv1.InputAction{
			ScreenshotId: "s", Input: &amaiv1.InputAction_Type{Type: &amaiv1.TypeInput{Text: "一家人 👨‍👩‍👧"}},
		}}}},
		{"open_on_device", `{"application":" Safari ","url":"https://example.com/a?b=c"}`, &amaiv1.DeviceOperation{TimeoutSeconds: 30, Action: &amaiv1.DeviceOperation_Open{Open: &amaiv1.OpenAction{
			Application: "Safari", Target: &amaiv1.OpenAction_Url{Url: "https://example.com/a?b=c"},
		}}}},
	} {
		got, problem := deviceOperation(c.tool, deviceArguments(t, c.args))
		if problem != "" || !proto.Equal(got, c.want) {
			t.Errorf("%s %s: %v %q, want %v", c.tool, c.args, got, problem, c.want)
		}
	}
}

func TestDevices_ArgumentsThatAreRefused(t *testing.T) {
	const hidden = "invisible"
	for _, c := range []struct{ tool, args, says string }{
		{"run_command", `{}`, "required"},
		{"run_command", `{"command":" \n "}`, "required"},
		{"run_command", `{"command":["ls"]}`, "required"},
		{"run_command", `{"command":"` + strings.Repeat("a", maxCommandLength+1) + `"}`, "too long"},
		// 用户批准的是看到的文字：会让它看起来与执行的不同的字符都不收。
		{"run_command", `{"command":"echo ok\u001b[2K"}`, hidden},
		{"run_command", `{"command":"echo ok\rrm -rf ~"}`, hidden},
		{"run_command", `{"command":"echo \u202etxt.exe"}`, hidden},
		{"run_command", `{"command":"echo\u200b ok"}`, hidden},
		{"run_command", `{"command":"echo\u2028rm"}`, hidden},
		{"run_command", `{"command":"curl x.example/?q=\udb40\udc41"}`, hidden}, // 标签字符 U+E0041
		{"run_command", `{"command":"curl x.example/?q=\udb40\udd00"}`, hidden}, // 变体选择符 U+E0100
		{"run_command", `{"command":"echo\u3164"}`, hidden},
		{"run_command", `{"command":"ls","working_directory":"/tmp\u0000"}`, hidden},
		{"open_on_device", `{}`, "Give application"},
		{"open_on_device", `{"path":"~/a","url":"https://a.example"}`, "not both"},
		{"open_on_device", `{"path":"~/a\nb"}`, hidden},
		{"open_on_device", `{"url":"file:///etc/passwd"}`, "http or https"},
		{"open_on_device", `{"url":"javascript:alert(1)"}`, "http or https"},
		{"open_on_device", `{"url":"https:///nohost"}`, "http or https"},
		{"control_screen", `{"action":"click","x":1,"y":1}`, "screenshot is required"},
		{"control_screen", `{"screenshot":"s","action":"click","x":1}`, "needs x and y"},
		{"control_screen", `{"screenshot":"s","action":"click","x":-1,"y":1}`, "needs x and y"},
		{"control_screen", `{"screenshot":"s","action":"click","x":1.5,"y":1}`, "needs x and y"},
		{"control_screen", `{"screenshot":"s","action":"click","x":1e300,"y":1}`, "needs x and y"},
		{"control_screen", `{"screenshot":"s","action":"scroll","x":1,"y":1}`, "lines"},
		{"control_screen", `{"screenshot":"s","action":"type"}`, "needs text"},
		{"control_screen", `{"screenshot":"s","action":"type","text":"a\u0003b"}`, hidden},
		{"control_screen", `{"screenshot":"s","action":"key"}`, "needs keys"},
		{"control_screen", `{"screenshot":"s","action":"drag"}`, "action must be"},
	} {
		if got, problem := deviceOperation(c.tool, deviceArguments(t, c.args)); !strings.Contains(problem, c.says) {
			t.Errorf("%s %s: %v %q, want %q", c.tool, c.args, got, problem, c.says)
		}
	}
}

func TestDevices_ChoosingOne(t *testing.T) {
	pro, air, other := control.Device{ID: "dev-1", Name: "Pro"}, control.Device{ID: "dev-2", Name: "Air"}, control.Device{ID: "dev-3", Name: "air"}
	for _, c := range []struct {
		devices []control.Device
		args    string
		want    string
	}{
		{[]control.Device{pro}, `{}`, "dev-1"},
		{[]control.Device{pro}, `{"device":"Air"}`, ""}, // 点了名的不能悄悄换成另一台
		{[]control.Device{pro, air}, `{}`, ""},
		{[]control.Device{pro, air}, `{"device":" air "}`, "dev-2"},
		{[]control.Device{pro, air, other}, `{"device":"air"}`, ""},
		{[]control.Device{pro, air, other}, `{"device":"dev-3"}`, "dev-3"},
	} {
		got, problem := chooseDevice(c.devices, deviceArguments(t, c.args))
		if got.ID != c.want || (problem == "") != (c.want != "") {
			t.Errorf("%s of %d: %q %q, want %q", c.args, len(c.devices), got.ID, problem, c.want)
		}
	}
}
