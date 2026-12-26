package overview

import (
	"math"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// Swift 的 `Date` 内部存的是相对 2001-01-01 的秒数。`Date(timeIntervalSince1970: x).timeIntervalSince1970`
// 因此是 (x − 978307200) + 978307200：2001 年之后的时间逐位不变，之前的带小数的时间会丢掉末尾几位。
// 这里照做，使时间值与 Swift 逐位相同。
const referenceDateOffset = 978_307_200.0

// swiftDate 把 Unix 秒变成 Swift 里经过 `Date` 之后再读出来的值。
func swiftDate(unix float64) float64 {
	return (unix - referenceDateOffset) + referenceDateOffset
}

// swiftInterval 对应 `a.timeIntervalSince(b)`：两个参照时间之差。
func swiftInterval(a, b float64) float64 {
	return (a - referenceDateOffset) - (b - referenceDateOffset)
}

// Render 是给模型看的紧凑文本。对应 `PerceptionOverview.rendered(timeZone:)`（PerceptionOverview.swift:210-237）。
// 输出与 Swift 逐字节相同。loc 为 nil 时按 UTC。
//
// 有几台设备的数据时（Devices 不为空）按设备分开写，见 renderDevices。
func (o *Overview) Render(loc *time.Location) string {
	st := newStyle(o.From, o.To, loc)
	var b strings.Builder
	if len(o.Devices) > 0 {
		o.renderDevices(&b, st)
		return b.String()
	}
	b.WriteString(titleLine(o, st))
	o.renderBody(&b, st)
	return b.String()
}

// renderBody 写出标题行之后的部分：统计与各段。
func (o *Overview) renderBody(b *strings.Builder, st style) {
	b.WriteString(statisticsText(o))
	labels := func(ids []string) []string {
		out := make([]string, len(ids))
		for i, id := range ids {
			out[i] = o.ObservationLabel(id)
		}
		return out
	}
	writeExcerpt := func(e *Excerpt) {
		b.WriteString(excerptPrefix(e.Time, e.BlockID, st))
		b.WriteString(draftMark(e.IsDraft))
		b.WriteString(e.Text)
		b.WriteString("\n")
	}
	for i := range o.Segments {
		segment := &o.Segments[i]
		b.WriteString(headerText(segment, o.IsFiltered, st))
		if !segment.GroupedByWindow {
			if len(segment.ObservationIDs) > 0 {
				b.WriteString(observationLine(labels(segment.ObservationIDs)))
			}
			for j := range segment.Excerpts {
				writeExcerpt(&segment.Excerpts[j])
			}
		}
		for j := range segment.Windows {
			window := &segment.Windows[j]
			b.WriteString(windowLine(window, labels(window.ObservationIDs)))
			for k := range window.Excerpts {
				writeExcerpt(&window.Excerpts[k])
			}
		}
		for j := range segment.BackgroundWindows {
			window := &segment.BackgroundWindows[j]
			b.WriteString(backgroundLine(window, o.ObservationLabel(window.ObservationID)))
			if window.Excerpt != nil {
				writeExcerpt(window.Excerpt)
			}
		}
	}
}

// 以下对应 Swift 的 `enum OverviewText`（PerceptionOverview.swift:241-437）。
// 构建概览时用同一组函数计算每一行的开销，所以渲染结果一定在预算之内。

// style 对应 `OverviewText.Style`。
type style struct {
	// 范围超过一天时，时间带上日期。只取决于范围的长度，所以每一行的宽度与时区无关。
	withDate bool
	loc      *time.Location
}

func newStyle(from, to float64, loc *time.Location) style {
	if loc == nil {
		loc = time.UTC
	}
	return style{withDate: swiftInterval(to, from) > 86_400, loc: loc}
}

const (
	maxNameScalars   = 24
	maxTitleScalars  = 40
	maxReasonScalars = 24
)

// preambleText 对应 `OverviewText.preamble`。
func preambleText(o *Overview, st style) string { return titleLine(o, st) + statisticsText(o) }

// titleLine 是概览的第一行：时间范围、时区、是否按权限过滤。
func titleLine(o *Overview, st style) string {
	var b strings.Builder
	b.WriteString("感知概览 " + dateTimeText(o.From, st) + " – " + dateTimeText(o.To, st) + "（" + offsetLabel(st.loc, o.From) + "）")
	if o.IsFiltered {
		b.WriteString("｜已按访问权限过滤\n")
	} else {
		b.WriteString("\n")
	}
	return b.String()
}

// statisticsText 是统计的几行。
func statisticsText(o *Overview) string {
	s := &o.Statistics
	var b strings.Builder
	b.WriteString("采集 " + strconv.Itoa(s.CaptureCount) + " 次｜活动 " + durationText(s.ActiveSeconds) + "｜空闲 " + durationText(s.IdleSeconds))
	if !o.IsFiltered || s.SkippedSeconds > 0 {
		b.WriteString("｜隐私跳过 " + durationText(s.SkippedSeconds))
	}
	b.WriteString("｜" + gapLabel(o.IsFiltered) + " " + durationText(s.GapSeconds) + "\n")
	if len(s.Apps) > 0 {
		shown := make([]string, len(s.Apps))
		for i, app := range s.Apps {
			shown[i] = appLabel(app.AppName, app.BundleID) + " " + durationText(app.Seconds)
		}
		rest := ""
		if s.AppCount > len(s.Apps) {
			rest = "；另 " + strconv.Itoa(s.AppCount-len(s.Apps)) + " 个"
		}
		b.WriteString("应用（活动时长）：" + strings.Join(shown, "；") + rest + "\n")
	}
	b.WriteString("切分 " + strconv.Itoa(s.ContentSegmentCount) + " 段，合并为 " + strconv.Itoa(len(o.Segments)) + " 段｜新增内容块 " +
		strconv.Itoa(s.NewBlockCount) + "，摘录 " + strconv.Itoa(s.ExcerptCount) + "\n")
	return b.String()
}

// headerText 对应 `OverviewText.header`。
func headerText(segment *Segment, isFiltered bool, st style) string {
	text := "#" + strconv.Itoa(segment.ID) + " " + timeText(segment.Start, st) + "–" + timeText(segment.End, st) + " " + durationText(segment.Duration()) + " "
	switch segment.Kind {
	case KindGap:
		return text + gapLabel(isFiltered) + "\n"
	case KindSkipped:
		text += "隐私跳过"
		if len(segment.SkipReasons) > 0 {
			reasons := make([]string, len(segment.SkipReasons))
			for i, reason := range segment.SkipReasons {
				reasons[i] = clipped(reason, maxReasonScalars)
			}
			text += "（" + strings.Join(reasons, "、") + "）"
		}
	case KindIdle:
		text += "空闲｜" + contextsText(segment)
	case KindActivity:
		text += contextsText(segment)
	}
	if segment.SwitchCount > 0 {
		text += "｜切换 " + strconv.Itoa(segment.SwitchCount) + " 次"
	}
	text += "｜采集 " + strconv.Itoa(segment.CaptureCount)
	if segment.Kind != KindSkipped {
		text += "｜新增 " + strconv.Itoa(segment.NewBlockCount)
	}
	// 并入这一段的其他时间：不让一个被合并的短空闲或跳过从时间上消失。
	var others []string
	if segment.Kind != KindIdle && segment.IdleSeconds > 0 {
		others = append(others, "空闲 "+durationText(segment.IdleSeconds))
	}
	if segment.Kind != KindSkipped && (segment.SkippedSeconds > 0 || len(segment.SkipReasons) > 0) {
		others = append(others, "隐私跳过 "+durationText(segment.SkippedSeconds))
	}
	if segment.GapSeconds > 0 {
		others = append(others, gapLabel(isFiltered)+" "+durationText(segment.GapSeconds))
	}
	if segment.Kind != KindActivity && segment.ActiveSeconds > 0 {
		others = append(others, "活动 "+durationText(segment.ActiveSeconds))
	}
	if len(others) > 0 {
		text += "｜含" + strings.Join(others, "、")
	}
	return text + "\n"
}

// contextsText 对应 `OverviewText.contexts(_:)`。
func contextsText(segment *Segment) string {
	// 分组的段：窗口与时长写在下面各自的一行里。
	if segment.GroupedByWindow {
		return strconv.Itoa(segment.ContextCount) + " 个窗口"
	}
	if len(segment.Contexts) == 0 {
		return "无窗口信息"
	}
	if segment.ContextCount == 1 {
		return contextLabel(&segment.Contexts[0])
	}
	parts := make([]string, 0, len(segment.Contexts)+1)
	for i := range segment.Contexts {
		parts = append(parts, contextLabel(&segment.Contexts[i])+" "+durationText(segment.Contexts[i].Seconds))
	}
	if segment.ContextCount > len(segment.Contexts) {
		parts = append(parts, "另 "+strconv.Itoa(segment.ContextCount-len(segment.Contexts))+" 个窗口")
	}
	return strings.Join(parts, "；")
}

// contextLabel 对应 `OverviewText.contextLabel`。
func contextLabel(context *ContextShare) string {
	return windowLabel(context.AppName, context.BundleID, context.WindowTitle)
}

func windowLabel(appName, bundleID, windowTitle *string) string {
	app := appLabel(appName, bundleID)
	if windowTitle == nil || *windowTitle == "" {
		return app
	}
	return app + "「" + clipped(*windowTitle, maxTitleScalars) + "」"
}

// appLabel 对应 `OverviewText.appLabel`。应用不可见与应用信息缺失写成同一个样子：两者对访问主体不应可区分。
func appLabel(name, bundleID *string) string {
	for _, candidate := range []*string{name, bundleID} {
		if candidate != nil && *candidate != "" {
			return clipped(*candidate, maxNameScalars)
		}
	}
	return "未知应用"
}

// backgroundLine 对应 `OverviewText.backgroundLine`：`  后台 微信「张伟」 观测 o:<短标识>｜新增 3`。
func backgroundLine(window *BackgroundWindow, label string) string {
	return "  后台 " + windowLabel(window.AppName, window.BundleID, window.WindowTitle) + " 观测 " + observationRef(label) +
		"｜新增 " + strconv.Itoa(window.NewBlockCount) + "\n"
}

// windowLine 对应 `OverviewText.windowLine`：`  窗口 微信「张伟」 1m 观测 o:<短标识> …`。没有标识时不写"观测"。
func windowLine(window *WindowExcerpts, labels []string) string {
	refs := ""
	if len(labels) > 0 {
		refs = " 观测 " + joinObservationRefs(labels)
	}
	return "  窗口 " + windowLabel(window.AppName, window.BundleID, window.WindowTitle) + " " + durationText(window.Seconds) + refs + "\n"
}

// draftMarkText 是输入框里的行（草稿）在文字前带的标记。对应 `OverviewText.draftMarkText`。
const draftMarkText = "〔输入框〕"

func draftMark(isDraft bool) string {
	if isDraft {
		return draftMarkText
	}
	return ""
}

// 感知数据与内容块在概览里的写法：与证据引用的写法相同（`o:<标识>`、`b:<数字>`）。
func observationRef(label string) string { return "o:" + label }
func blockRef(id int64) string           { return "b:" + strconv.FormatInt(id, 10) }

func joinObservationRefs(labels []string) string {
	refs := make([]string, len(labels))
	for i, label := range labels {
		refs[i] = observationRef(label)
	}
	return strings.Join(refs, " ")
}

// observationLine 对应 `OverviewText.observationLine`。
func observationLine(labels []string) string {
	return "  观测 " + joinObservationRefs(labels) + "\n"
}

// excerptPrefix 对应 `OverviewText.excerptPrefix`。
func excerptPrefix(date float64, blockID int64, st style) string {
	return "  " + timeText(date, st) + " " + blockRef(blockID) + " "
}

func gapLabel(isFiltered bool) string {
	if isFiltered {
		return "无可见数据"
	}
	return "无采集"
}

// Clipped 截断到 limit 个标量（含结尾的 "…"），换行与控制字符换成空格：一个内容块或标题在输出里永远只占一行的一部分。
// 对应 `OverviewText.clipped`（PerceptionOverview.swift:370）。按 Unicode 标量计（Go 的 rune），不是字形簇。
func Clipped(text string, limit int) string { return clipped(text, limit) }

func clipped(text string, limit int) string {
	total := utf8.RuneCountInString(text)
	var b strings.Builder
	count := 0
	truncated := false
	for _, r := range text {
		if count == limit-1 && total > limit {
			truncated = true
			break
		}
		if isLineBreaking(r) {
			b.WriteByte(' ')
		} else {
			b.WriteRune(r)
		}
		count++
	}
	if truncated {
		b.WriteString("…")
	}
	return b.String()
}

// isLineBreaking 对应 `OverviewText.isLineBreaking`。
func isLineBreaking(r rune) bool {
	return r < 0x20 || r == 0x7F || r == 0x85 || r == 0x2028 || r == 0x2029
}

// Measure 是 Clipped(text, limit) 的开销，不生成字符串；scalars 是**未截断**的标量数。读取时每个内容块算一次。
// 对应 `OverviewText.measure`（AmaiDatabase+Overview.swift:376）。
func Measure(text string, limit int, budget Budget) (scalars, units int) {
	last := 0
	for _, r := range text {
		if scalars < limit {
			if isLineBreaking(r) {
				r = ' '
			}
			last = budget.unitsOfRune(r)
			units += last
		}
		scalars++
	}
	if scalars > limit {
		units += budget.unitsOfRune('…') - last
	}
	return scalars, units
}

// durationText 对应 `OverviewText.duration`。`rounded()` 是四舍五入、半数远离零，与 math.Round 相同。
func durationText(seconds float64) string {
	total := int(math.Round(seconds))
	if total < 60 {
		return strconv.Itoa(total) + "s"
	}
	minutes := (total + 30) / 60
	if minutes < 60 {
		return strconv.Itoa(minutes) + "m"
	}
	return strconv.Itoa(minutes/60) + "h" + twoDigits(minutes%60) + "m"
}

// 时间一律定宽：`HH:mm`，范围超过一天时 `MM-dd HH:mm`。

// timeText 对应 `OverviewText.time`。
func timeText(date float64, st style) string {
	c := civilTime(date, st.loc)
	clock := twoDigits(c.hour) + ":" + twoDigits(c.minute)
	if st.withDate {
		return twoDigits(c.month) + "-" + twoDigits(c.day) + " " + clock
	}
	return clock
}

// dateTimeText 对应 `OverviewText.dateTime`。
func dateTimeText(date float64, st style) string {
	c := civilTime(date, st.loc)
	return strconv.Itoa(c.year) + "-" + twoDigits(c.month) + "-" + twoDigits(c.day) + " " + twoDigits(c.hour) + ":" + twoDigits(c.minute)
}

// offsetLabel 对应 `OverviewText.offsetLabel`。
func offsetLabel(loc *time.Location, date float64) string {
	offset := secondsFromGMT(loc, date)
	minutes := offset
	if minutes < 0 {
		minutes = -minutes
	}
	minutes /= 60
	sign := "+"
	if offset < 0 {
		sign = "-"
	}
	return "UTC" + sign + twoDigits(minutes/60) + ":" + twoDigits(minutes%60)
}

// secondsFromGMT 对应 `TimeZone.secondsFromGMT(for:)`：这个时刻该时区相对 UTC 的偏移。
// 时区规则来自各自平台的时区数据库（Swift 用 ICU 的，Go 用系统或内置的 tzdata），两者的版本可能不同。
func secondsFromGMT(loc *time.Location, date float64) int {
	if loc == nil || loc == time.UTC {
		return 0
	}
	_, offset := time.Unix(int64(math.Floor(date)), 0).In(loc).Zone()
	return offset
}

func twoDigits(value int) string {
	if value < 10 {
		return "0" + strconv.Itoa(value)
	}
	return strconv.Itoa(value)
}

type civil struct{ year, month, day, hour, minute int }

// civilTime 是公历的年月日时分。对应 `OverviewText.civil`（PerceptionOverview.swift:421-436）：
// 自己算而不用格式化器，结果不受区域设置影响。整数除法与取余都向零取整，Swift 与 Go 相同。
func civilTime(date float64, loc *time.Location) civil {
	seconds := int(math.Floor(date)) + secondsFromGMT(loc, date)
	days := int(math.Floor(float64(seconds) / 86_400))
	secondOfDay := seconds - days*86_400
	// 从 1970-01-01 起的天数换算成年月日（以 3 月为一年之始，闰日落在年末）。
	z := days + 719_468
	eraBase := z
	if z < 0 {
		eraBase = z - 146_096
	}
	era := eraBase / 146_097
	dayOfEra := z - era*146_097
	yearOfEra := (dayOfEra - dayOfEra/1460 + dayOfEra/36_524 - dayOfEra/146_096) / 365
	dayOfYear := dayOfEra - (365*yearOfEra + yearOfEra/4 - yearOfEra/100)
	shiftedMonth := (5*dayOfYear + 2) / 153
	day := dayOfYear - (153*shiftedMonth+2)/5 + 1
	month := shiftedMonth - 9
	if shiftedMonth < 10 {
		month = shiftedMonth + 3
	}
	year := yearOfEra + era*400
	if month <= 2 {
		year++
	}
	return civil{year, month, day, secondOfDay / 3600, secondOfDay % 3600 / 60}
}
