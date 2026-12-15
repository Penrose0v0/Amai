package textrules

import "unicode"

// digitValue 返回十进制数字字符的数值（任何文字的 Nd）。对应 Swift 的 Character.wholeNumberValue 在数字字符上的结果。
func digitValue(r rune) (int, bool) {
	if r >= '0' && r <= '9' {
		return int(r - '0'), true
	}
	if !unicode.Is(unicode.Nd, r) {
		return 0, false
	}
	// Nd 的每个十进制数字区段都是连续的 10 个码点，区段起点是最近的"数值为 0"的码点。
	for _, r16 := range unicode.Nd.R16 {
		if uint16(r) >= r16.Lo && uint32(r) <= uint32(r16.Hi) && r <= 0xFFFF {
			return int((uint16(r) - r16.Lo) % 10), true
		}
	}
	for _, r32 := range unicode.Nd.R32 {
		if uint32(r) >= r32.Lo && uint32(r) <= r32.Hi {
			return int((uint32(r) - r32.Lo) % 10), true
		}
	}
	return 0, false
}
