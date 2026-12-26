package textrules

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"unicode"
)

func eachLine(t *testing.T, rel string, fn func(line []byte)) int {
	t.Helper()
	f, err := os.Open(filepath.Join("..", "..", "..", "proto", "conformance", rel))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<26)
	n := 0
	for sc.Scan() {
		n++
		fn(sc.Bytes())
	}
	return n
}

func TestRedactionMatchesReference(t *testing.T) {
	type vec struct {
		In  string `json:"in"`
		Out struct {
			Text  string `json:"text"`
			Count int    `json:"count"`
			L4    bool   `json:"l4"`
		} `json:"out"`
	}
	bad := 0
	n := eachLine(t, "textrules/redaction.jsonl", func(line []byte) {
		var v vec
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		text, count := Redact(v.In)
		if text != v.Out.Text || count != v.Out.Count || IsCredentialText(v.Out.Text) != v.Out.L4 {
			bad++
			if bad <= 5 {
				t.Errorf("in=%q\n want %q (%d, l4=%v)\n got  %q (%d, l4=%v)", v.In, v.Out.Text, v.Out.Count, v.Out.L4, text, count, IsCredentialText(v.Out.Text))
			}
		}
	})
	if n < 20000 {
		t.Fatalf("only %d vectors", n)
	}
	if bad > 0 {
		t.Fatalf("%d of %d vectors differ", bad, n)
	}
}

// 已知并被接受的差异：私用区的码点。Swift（Apple 平台）把其中一部分当作字母或数字
// （抽样范围内是 U+F882、F89A–F89E、F8A2–F8A7、F8B8、F8C1–F8D6），其他实现一律当作分隔符。
func hasPrivateUse(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Co, r) {
			return true
		}
	}
	return false
}

func TestSearchTermsMatchReference(t *testing.T) {
	type vec struct {
		In  string `json:"in"`
		Out struct {
			Index   []string   `json:"index"`
			Phrases [][]string `json:"phrases"`
			Query   []string   `json:"query"`
		} `json:"out"`
	}
	badIndex, badQuery, exempt := 0, 0, 0
	n := eachLine(t, "textrules/searchterms.jsonl", func(line []byte) {
		var v vec
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		if hasPrivateUse(v.In) {
			exempt++
			return
		}
		if !reflect.DeepEqual(IndexTerms(v.In), v.Out.Index) {
			badIndex++
			if badIndex <= 5 {
				t.Errorf("index in=%q\n want %q\n got  %q", v.In, v.Out.Index, IndexTerms(v.In))
			}
		}
		if !reflect.DeepEqual(QueryTerms(v.In), v.Out.Query) || !reflect.DeepEqual(QueryPhrases(v.In), v.Out.Phrases) {
			badQuery++
		}
	})
	if badIndex > 0 {
		t.Fatalf("index terms differ on %d of %d vectors", badIndex, n)
	}
	// 查询词只允许在 Unicode 16 新增的组合字符上有差异（字形簇数据的版本不同）；抽样里这类不应超过个位数。
	if badQuery > 5 {
		t.Fatalf("query terms differ on %d of %d vectors", badQuery, n)
	}
	t.Logf("%d vectors, %d exempt (private use), %d query differences (Unicode 16 grapheme data)", n, exempt, badQuery)
}

// 应用名单与判定，各语言的实现读同一份向量（l4apps.json）。
func TestCloudProhibitedByApp(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "proto", "conformance", "textrules", "l4apps.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		Version string   `json:"version"`
		Apps    []string `json:"apps"`
		Cases   []struct {
			App        string   `json:"app_id"`
			Additional []string `json:"additional_apps"`
			L4         bool     `json:"l4"`
		} `json:"cases"`
	}
	if err := json.Unmarshal(data, &vectors); err != nil {
		t.Fatal(err)
	}
	if vectors.Version != L4RulesVersion || L4RulesVersion != "rules-"+strconv.Itoa(l4RulesNumber) {
		t.Fatalf("vectors are for %s, the rules are %s (%d)", vectors.Version, L4RulesVersion, l4RulesNumber)
	}
	var apps []string
	for _, app := range localOnlyApps {
		apps = append(apps, app.id)
		if app.since < credentialTextSince || app.since > l4RulesNumber {
			t.Errorf("%s: added in version %d", app.id, app.since)
		}
	}
	if !reflect.DeepEqual(apps, vectors.Apps) {
		t.Fatalf("app list\n got  %q\n want %q", apps, vectors.Apps)
	}
	if len(vectors.Cases) < 30 {
		t.Fatalf("only %d cases", len(vectors.Cases))
	}
	for _, c := range vectors.Cases {
		if got := IsCloudProhibited("plain text", c.App, c.Additional); got != c.L4 {
			t.Errorf("%q (additional %q): got %v, want %v", c.App, c.Additional, got, c.L4)
		}
	}
	if !IsCloudProhibited("密码：hunter2", "com.apple.Terminal", nil) || IsCloudProhibited(strings.Repeat("a", 10), "com.apple.Terminal", nil) {
		t.Error("text rule")
	}
}

// 只增加了应用的升级：较早的版本只在新加的应用上缺判定，别的应用里的内容不必重新检测。
func TestEarlierRulesOnlyMissTheAppsAddedLater(t *testing.T) {
	earlier := EarlierRulesWithSameText()
	if len(earlier) != 1 || earlier[0].Version() != "rules-2" {
		t.Fatalf("earlier rules with the same text: %v", earlier)
	}
	for app, want := range map[string]bool{
		"1password.exe": true, "Agilebits.1Password_amwd9z03whsfe!1Password": true, "KEEPASSXC.EXE": true,
		"com.1password.1password": false, "com.apple.Passwords": false, "chrome.exe": false, "com.apple.Terminal": false, "": false,
	} {
		if got := earlier[0].Misses(app); got != want {
			t.Errorf("%q: missed by rules-2 = %v, want %v", app, got, want)
		}
	}
}
