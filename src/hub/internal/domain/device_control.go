package domain

// 设备操控的能力与授权方式（ADR-0031）。写进授权表的就是这些文字。

// DeviceCapability 是可以授权给外部 Agent 的一项设备能力。
type DeviceCapability string

const (
	// DeviceView：实时上下文与截图。
	DeviceView DeviceCapability = "view"
	// DeviceOpen：打开应用、文件与网址。
	DeviceOpen DeviceCapability = "open"
	// DeviceCommand：运行命令。
	DeviceCommand DeviceCapability = "command"
	// DeviceInput：点击、滚动与键盘输入。
	DeviceInput DeviceCapability = "input"
)

// Valid 报告这是不是认识的能力。
func (c DeviceCapability) Valid() bool {
	switch c {
	case DeviceView, DeviceOpen, DeviceCommand, DeviceInput:
		return true
	}
	return false
}

// DeviceGrantMode 是一项能力的授权方式。零值表示没有授权。
type DeviceGrantMode string

const (
	// DeviceAsk：每次先问用户。
	DeviceAsk DeviceGrantMode = "ask"
	// DeviceAllow：直接执行。
	DeviceAllow DeviceGrantMode = "allow"
	// DeviceAgent：由 Agent 按它在自己那台机器上的权限决定（ADR-0033）。
	DeviceAgent DeviceGrantMode = "agent"
)
