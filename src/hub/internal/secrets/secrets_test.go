package secrets_test

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/zalando/go-keyring"

	"github.com/Penrose0v0/Amai/src/hub/internal/files"
	"github.com/Penrose0v0/Amai/src/hub/internal/files/filestest"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
)

// 钥匙串的测试只用独立的测试服务名（随机前缀 `com.amai.tests.<随机>`），绝不读写真实条目。
// 大部分用例跑在 go-keyring 的内存替身上；只有 TestRealKeychain 碰操作系统的凭据存储。

func mockKeyring(t *testing.T) {
	t.Helper()
	keyring.MockInit()
	t.Cleanup(keyring.MockRestore)
}

func testPrefix(t *testing.T) string {
	t.Helper()
	random := make([]byte, 8)
	if _, err := rand.Read(random); err != nil {
		t.Fatal(err)
	}
	return "com.amai.tests." + hex.EncodeToString(random)
}

// 每种实现都要满足的行为。
func exerciseStore(t *testing.T, store secrets.Store) {
	t.Helper()
	if _, err := store.Get(secrets.NameOpenAI); !errors.Is(err, secrets.ErrNotFound) {
		t.Errorf("a missing entry: %v", err)
	}
	if err := store.Delete(secrets.NameOpenAI); err != nil {
		t.Errorf("deleting a missing entry: %v", err)
	}
	// "set, read, replace and delete an API key"（KeychainStoreTests.roundTrip）
	if _, ok := secrets.APIKey(store, secrets.NameOpenAI); ok {
		t.Error("a key exists before it was set")
	}
	if err := secrets.SetAPIKey(store, secrets.NameOpenAI, "first-key\n"); err != nil {
		t.Fatal(err)
	}
	if key, ok := secrets.APIKey(store, secrets.NameOpenAI); !ok || key != "first-key" {
		t.Errorf("key %q", key)
	}
	if err := secrets.SetAPIKey(store, secrets.NameOpenAI, "second-key"); err != nil {
		t.Fatal(err)
	}
	if key, _ := secrets.APIKey(store, secrets.NameOpenAI); key != "second-key" {
		t.Errorf("key %q after replacing", key)
	}
	if _, ok := secrets.APIKey(store, secrets.NameAnthropic); ok {
		t.Error("the other provider has a key")
	}
	if err := secrets.DeleteAPIKey(store, secrets.NameOpenAI); err != nil {
		t.Fatal(err)
	}
	if _, ok := secrets.APIKey(store, secrets.NameOpenAI); ok {
		t.Error("the key survived deletion")
	}

	// 令牌记录这样大的内容（几 KB 的 JSON，含非 ASCII 字符）；之后换成小的，再删除。
	large := []byte(`{"email":"测试@example.com","idToken":"` + strings.Repeat("abcdefghij", 450) + `"}`)
	for _, value := range [][]byte{large, []byte(`{"small":true}`), large[:2000], {}, {0x00, 0xFF, 0xFE, '\n'}, []byte("a\x00"), []byte("amai-chunked:v1:2")} {
		if err := store.Set(secrets.NameChatGPTCredential, value); err != nil {
			t.Fatalf("setting %d bytes: %v", len(value), err)
		}
		got, err := store.Get(secrets.NameChatGPTCredential)
		if err != nil || !bytes.Equal(got, value) {
			t.Errorf("%d bytes came back as %d bytes (%v)", len(value), len(got), err)
		}
	}
	if err := store.Delete(secrets.NameChatGPTCredential); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Get(secrets.NameChatGPTCredential); !errors.Is(err, secrets.ErrNotFound) {
		t.Errorf("after deletion: %v", err)
	}
	for _, name := range []string{"", "../escape", ".hidden", "a/b", "A", "空"} {
		if err := store.Set(name, []byte("x")); !errors.Is(err, secrets.ErrInvalidName) {
			if _, isMemory := store.(*secrets.Memory); !isMemory {
				t.Errorf("name %q was accepted: %v", name, err)
			}
		}
	}
}

func TestMemory(t *testing.T) {
	store := secrets.NewMemory()
	exerciseStore(t, store)
	// 交出去的是副本。
	_ = store.Set("k", []byte("value"))
	data, _ := store.Get("k")
	data[0] = 'X'
	if again, _ := store.Get("k"); string(again) != "value" {
		t.Error("the caller could change the stored value")
	}
}

func TestFile(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "secrets")
	store := secrets.NewFile(dir)
	exerciseStore(t, store)

	if err := secrets.SetAPIKey(store, secrets.NameAnthropic, "sk-ant-test"); err != nil {
		t.Fatal(err)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 || entries[0].Name() != secrets.NameAnthropic {
		t.Errorf("the directory holds %v: temporary files were left behind", entries)
	}
	path := filepath.Join(dir, secrets.NameAnthropic)
	for _, p := range []string{dir, path} {
		if private, err := files.IsPrivate(p); err != nil || !private {
			t.Errorf("%s is accessible to others (%v)", filepath.Base(p), err)
		}
	}
	// 别人能读的文件不用。
	filestest.OpenToEveryone(t, path)
	if _, err := store.Get(secrets.NameAnthropic); !errors.Is(err, secrets.ErrInsecurePermissions) {
		t.Errorf("a world-readable file was used: %v", err)
	}
	if _, ok := secrets.APIKey(store, secrets.NameAnthropic); ok {
		t.Error("a world-readable file yielded a key")
	}
	// 重新保存之后权限恢复。
	if err := secrets.SetAPIKey(store, secrets.NameAnthropic, "sk-ant-test-2"); err != nil {
		t.Fatal(err)
	}
	if key, ok := secrets.APIKey(store, secrets.NameAnthropic); !ok || key != "sk-ant-test-2" {
		t.Errorf("key %q", key)
	}
	// 已有的、权限更宽的目录被收紧。
	loose := filepath.Join(t.TempDir(), "loose")
	_ = os.Mkdir(loose, 0o700)
	filestest.OpenToEveryone(t, loose)
	if err := secrets.NewFile(loose).Set("k", []byte("v")); err != nil {
		t.Fatal(err)
	}
	if private, err := files.IsPrivate(loose); err != nil || !private {
		t.Errorf("the existing directory is still accessible to others (%v)", err)
	}
	// 符号链接不跟随。
	target := filepath.Join(t.TempDir(), "elsewhere")
	_ = os.WriteFile(target, []byte("other"), 0o600)
	if err := os.Symlink(target, filepath.Join(dir, secrets.NameOpenAI)); err != nil {
		if runtime.GOOS == "windows" {
			t.Skip("creating symbolic links needs a privilege on Windows")
		}
		t.Fatal(err)
	}
	if _, err := store.Get(secrets.NameOpenAI); !errors.Is(err, secrets.ErrInsecurePermissions) {
		t.Errorf("a symlink was followed: %v", err)
	}
}

func TestKeyringOnTheMock(t *testing.T) {
	mockKeyring(t)
	prefix := testPrefix(t)
	store := secrets.NewKeyring(prefix)
	if !store.Available() {
		t.Fatal("the mock keyring is not available")
	}
	exerciseStore(t, store)

	// 条目的命名与 Swift 的 KeychainStore 相同：service = "<前缀>.<名称>"，
	// account = "credential"（chatgpt 开头的名称）或 "api-key"。
	_ = secrets.SetAPIKey(store, secrets.NameAnthropic, "sk-ant-test")
	_ = store.Set(secrets.NameChatGPTHostID, []byte("urn:uuid:hub"))
	for _, entry := range []struct{ service, account, value string }{
		{prefix + ".anthropic", "api-key", "sk-ant-test"},
		{prefix + ".chatgpt.host-id", "credential", "urn:uuid:hub"},
	} {
		if value, err := keyring.Get(entry.service, entry.account); err != nil || value != entry.value {
			t.Errorf("%s / %s holds %q (%v)", entry.service, entry.account, value, err)
		}
	}
	// App 写的条目（原样的内容，没有任何包装）读得到。
	_ = keyring.Set(prefix+".openai", "api-key", "sk-written-by-the-app")
	_ = keyring.Set(prefix+".chatgpt.credential", "credential", `{"clientId":"oaiapp_test","refreshToken":"r"}`)
	if key, ok := secrets.APIKey(store, secrets.NameOpenAI); !ok || key != "sk-written-by-the-app" {
		t.Errorf("key %q", key)
	}
	if data, err := store.Get(secrets.NameChatGPTCredential); err != nil || !strings.Contains(string(data), "oaiapp_test") {
		t.Errorf("credential %q (%v)", data, err)
	}

	// 大的内容分片保存；换成小的之后，多出来的片被清掉；删除时全部清掉。
	large := bytes.Repeat([]byte("0123456789"), 400)
	_ = store.Set(secrets.NameChatGPTCredential, large)
	main, _ := keyring.Get(prefix+".chatgpt.credential", "credential")
	if main != "amai-chunked:v1:5" {
		t.Errorf("main entry %q", main)
	}
	users, _ := keyring.ListUsers(prefix + ".chatgpt.credential")
	if len(users) != 6 {
		t.Errorf("accounts %v", users)
	}
	_ = store.Set(secrets.NameChatGPTCredential, large[:1000])
	if users, _ = keyring.ListUsers(prefix + ".chatgpt.credential"); len(users) != 3 {
		t.Errorf("accounts after shrinking %v", users)
	}
	_ = store.Set(secrets.NameChatGPTCredential, []byte("small"))
	if users, _ = keyring.ListUsers(prefix + ".chatgpt.credential"); len(users) != 1 {
		t.Errorf("accounts after becoming small %v", users)
	}
	_ = store.Set(secrets.NameChatGPTCredential, large)
	_ = store.Delete(secrets.NameChatGPTCredential)
	if users, _ = keyring.ListUsers(prefix + ".chatgpt.credential"); len(users) != 0 {
		t.Errorf("accounts after deletion %v", users)
	}
	if err := store.Set(secrets.NameChatGPTCredential, make([]byte, 900*64+1)); !errors.Is(err, secrets.ErrTooLarge) {
		t.Errorf("an oversized value: %v", err)
	}
	// 缺了一片的条目不当作完整的内容交出去。
	_ = store.Set(secrets.NameChatGPTCredential, large)
	_ = keyring.Delete(prefix+".chatgpt.credential", "credential#3")
	if _, err := store.Get(secrets.NameChatGPTCredential); err == nil || errors.Is(err, secrets.ErrNotFound) {
		t.Errorf("an entry with a missing chunk: %v", err)
	}
	if secrets.NewKeyring("") == nil || secrets.DefaultServicePrefix != "com.amai.app" {
		t.Error("the default prefix changed")
	}
}

func TestOpenFallsBackToAFile(t *testing.T) {
	dir := t.TempDir()
	keyring.MockInitWithError(errors.New("no credential store here"))
	t.Cleanup(keyring.MockRestore)
	store, usingFile := secrets.Open(testPrefix(t), dir)
	if _, isFile := store.(*secrets.File); !isFile || !usingFile {
		t.Fatalf("got %T", store)
	}
	exerciseStore(t, store)

	keyring.MockInit()
	store, usingFile = secrets.Open(testPrefix(t), dir)
	if _, isKeyring := store.(*secrets.Keyring); !isKeyring || usingFile {
		t.Errorf("got %T", store)
	}
}

// "masked key shows only the last four characters"
func TestMasked(t *testing.T) {
	if secrets.Masked("sk-ant-abcdef1234") != "••••1234" || secrets.Masked("abc") != "••••" || secrets.Masked("") != "••••" {
		t.Error("masking is wrong")
	}
}

// 在操作系统真实的凭据存储上跑一遍，只用随机的测试服务名，结束时删除全部条目。
// 对应 Swift 的 KeychainStoreTests.roundTrip；另外核对"别的工具原样写入的条目读得到"与大内容的分片。
// 在 macOS（钥匙串）与 Windows（凭据管理器）上运行；`go test -short` 或设置 AMAI_SKIP_KEYCHAIN_TESTS 时跳过。
func TestRealKeychain(t *testing.T) {
	if (runtime.GOOS != "darwin" && runtime.GOOS != "windows") || testing.Short() || os.Getenv("AMAI_SKIP_KEYCHAIN_TESTS") != "" {
		t.Skip("the real keychain test runs on macOS and Windows without -short")
	}
	prefix := testPrefix(t)
	store := secrets.NewKeyring(prefix)
	t.Cleanup(func() {
		for _, name := range []string{secrets.NameOpenAI, secrets.NameAnthropic, secrets.NameChatGPTCredential, secrets.NameChatGPTHostID} {
			_ = store.Delete(name)
		}
		_ = keyring.DeleteAll(prefix + ".openai")
	})
	if !store.Available() {
		t.Skip("no usable keychain in this environment")
	}
	if err := secrets.SetAPIKey(store, secrets.NameOpenAI, "probe"); err != nil {
		t.Skipf("the keychain refused a write (locked or no session?): %v", err)
	}
	_ = store.Delete(secrets.NameOpenAI)
	exerciseStore(t, store)
	if runtime.GOOS == "windows" {
		// 分片的条目删除之后，各片也不留下。
		if users, err := keyring.ListUsers(prefix + ".chatgpt.credential"); err != nil || len(users) != 0 {
			t.Errorf("left in the credential manager: %v (%v)", users, err)
		}
		return
	}

	// Swift 的 KeychainStore 把内容原样存进钥匙串。用 `security` 原样写一个条目来代替它
	// （同样的 service / account，内容没有任何包装），再经这里读出来。
	const fake = "sk-test-not-a-real-key-0123"
	add := exec.Command("/usr/bin/security", "add-generic-password", "-s", prefix+".openai", "-a", "api-key", "-w", fake)
	if out, err := add.CombinedOutput(); err != nil {
		t.Fatalf("security add-generic-password: %v %s", err, out)
	}
	if key, ok := secrets.APIKey(store, secrets.NameOpenAI); !ok || key != fake {
		t.Errorf("a raw entry read back as %q", key)
	}
	if err := secrets.DeleteAPIKey(store, secrets.NameOpenAI); err != nil {
		t.Error(err)
	}
	if _, ok := secrets.APIKey(store, secrets.NameOpenAI); ok {
		t.Error("the raw entry survived deletion")
	}
}
