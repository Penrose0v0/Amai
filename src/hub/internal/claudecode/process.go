package claudecode

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

// 子进程的启动与结束。执行器、一次性调用与流式对话共用。
//
// Swift 的两处实现（ClaudeCodeExecutor 里的 Process、ClaudeCodeClient 的 SystemProcessRunner / SystemProcessStreamer）
// 取消与超时时只调用 Process.terminate()（SIGTERM，只发给子进程本身），不确认它退出；一次性调用甚至不响应取消。
// 这里统一为：子进程在自己的进程组里（Windows 上是 Job Object）；结束 = 请整个组退出（SIGTERM），限时内没有退出就
// 强制结束（SIGKILL），并等到 Wait 返回（子进程已被回收）才算结束。Windows 没有前一步，直接是后一步。

// 强制结束之后最多再等这么久确认退出。SIGKILL 之后内核会很快回收；等不到说明进程卡在内核里，只能如实报告。
const killConfirmLimit = 5 * time.Second

// 子进程退出之后，标准输入输出的转发最多再等这么久（它启动的进程可能还握着管道）。
const pipeDrainLimit = 2 * time.Second

// 输出里一行的长度上限。stream-json 会把工具结果原样回显，几十 KB 很常见；超过上限的行被丢弃（只记数）。
const maxLineBytes = 32 << 20

type childSpec struct {
	executable  string
	arguments   []string
	environment map[string]string
	directory   string
	stdin       []byte
	// 子进程的标准错误写到这里；nil 时丢弃。
	stderr io.Writer
}

// child 由启动它的一方独自操作（terminate、settle、stop 不并发调用）。
type child struct {
	cmd   *exec.Cmd
	pid   int
	group *processGroup
	// 标准输出的读端。
	stdout *os.File
	// Wait 返回（子进程已被回收）之后关闭。
	exited chan struct{}
}

// startChild 启动子进程。失败时没有任何东西需要清理。
func startChild(spec childSpec) (*child, error) {
	reader, writer, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(spec.executable, spec.arguments...)
	cmd.Dir = spec.directory
	cmd.Env = environmentList(spec.environment)
	cmd.Stdin = bytes.NewReader(spec.stdin)
	// 标准输出直接接管道的写端（不经 exec 的转发 goroutine）：Wait 只等进程退出，读取由调用方自己做。
	cmd.Stdout = writer
	if spec.stderr != nil {
		cmd.Stderr = spec.stderr
	}
	cmd.WaitDelay = pipeDrainLimit
	group, err := startInGroup(cmd)
	_ = writer.Close()
	if err != nil {
		_ = reader.Close()
		return nil, err
	}
	c := &child{cmd: cmd, pid: cmd.Process.Pid, group: group, stdout: reader, exited: make(chan struct{})}
	go func() {
		_ = cmd.Wait()
		close(c.exited)
	}()
	return c, nil
}

func environmentList(environment map[string]string) []string {
	list := make([]string, 0, len(environment))
	for key, value := range environment {
		list = append(list, key+"="+value)
	}
	sort.Strings(list)
	return list
}

// terminate 请子进程（连同它启动的进程）退出。
func (c *child) terminate() { c.group.terminate() }

func (c *child) hasExited() bool {
	select {
	case <-c.exited:
		return true
	default:
		return false
	}
}

// waitExit 等子进程退出，最多等 limit。
func (c *child) waitExit(limit time.Duration) bool {
	if c.hasExited() {
		return true
	}
	timer := time.NewTimer(limit)
	defer timer.Stop()
	select {
	case <-c.exited:
		return true
	case <-timer.C:
		return false
	}
}

// settle 确认子进程结束：等它自己退出至多 grace，等不到就强制结束整个组再确认。
// 返回是否确认退出，以及是否动用了强制结束。之后顺手清掉组里剩下的进程，并关掉输出的读端。
func (c *child) settle(grace time.Duration) (exited, killed bool) {
	exited = c.waitExit(grace)
	if !exited {
		killed = true
		c.group.kill()
		exited = c.waitExit(killConfirmLimit)
	}
	// 子进程已经退出，组里可能还有它启动的进程：一并结束。组里没有进程时这是空操作。
	c.group.kill()
	c.group.waitEmpty(time.Second)
	c.group.release()
	_ = c.stdout.Close()
	return exited, killed
}

// stop 结束子进程并确认：先请它退出，等 grace，必要时强制结束。
func (c *child) stop(grace time.Duration) (exited, killed bool) {
	if !c.hasExited() {
		c.terminate()
	}
	return c.settle(grace)
}

// outputLine 是子进程输出的一行。oversized 为真时这一行超过了长度上限，text 为空。
type outputLine struct {
	text      string
	oversized bool
}

// lineStream 逐行读取子进程的输出。lines 在读到末尾或出错后关闭；之后 err 给出原因（正常结束为 nil）。
type lineStream struct {
	lines chan outputLine
	quit  chan struct{}
	once  sync.Once
	err   atomic.Pointer[error]
}

// readLines 在后台按 "\n" 切行（去掉行尾的 "\r"）。调用方不再读取时必须调用 abandon，并关闭 reader 让读取返回。
func readLines(reader io.Reader, limit int) *lineStream {
	stream := &lineStream{lines: make(chan outputLine, 16), quit: make(chan struct{})}
	go func() {
		defer close(stream.lines)
		buffered := bufio.NewReaderSize(reader, 64<<10)
		var line []byte
		oversized := false
		emit := func() bool {
			item := outputLine{oversized: oversized}
			if !oversized {
				item.text = string(bytes.TrimSuffix(line, []byte("\r")))
			}
			line, oversized = line[:0], false
			select {
			case stream.lines <- item:
				return true
			case <-stream.quit:
				return false
			}
		}
		for {
			chunk, err := buffered.ReadSlice('\n')
			if len(chunk) > 0 {
				complete := chunk[len(chunk)-1] == '\n'
				if complete {
					chunk = chunk[:len(chunk)-1]
				}
				if !oversized {
					if len(line)+len(chunk) > limit {
						oversized, line = true, line[:0]
					} else {
						line = append(line, chunk...)
					}
				}
				if complete && !emit() {
					return
				}
			}
			if err == nil || errors.Is(err, bufio.ErrBufferFull) {
				continue
			}
			// 末尾没有换行的最后一行。
			if (len(line) > 0 || oversized) && !emit() {
				return
			}
			if !errors.Is(err, io.EOF) && !errors.Is(err, os.ErrClosed) {
				stream.err.Store(&err)
			}
			return
		}
	}()
	return stream
}

// abandon：调用方不再读取。后台的读取在下一次送出一行时结束。
func (s *lineStream) abandon() { s.once.Do(func() { close(s.quit) }) }

func (s *lineStream) failure() error {
	if err := s.err.Load(); err != nil {
		return *err
	}
	return nil
}

// byteCounter 只数字节：子进程的标准错误一直读掉（写满管道会让子进程卡住），内容不进任何记录。
type byteCounter struct{ count atomic.Int64 }

func (c *byteCounter) Write(p []byte) (int, error) {
	c.count.Add(int64(len(p)))
	return len(p), nil
}

// cappedBuffer 保留开头的一段输出（用于按错误输出归类），其余只丢弃。并发安全。
type cappedBuffer struct {
	mu    sync.Mutex
	limit int
	data  []byte
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if room := b.limit - len(b.data); room > 0 {
		b.data = append(b.data, p[:min(room, len(p))]...)
	}
	return len(p), nil
}

func (b *cappedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return string(b.data)
}

// typeName 是错误的类型名：诊断里只记类型，不记描述（描述可能带有内容）。
func typeName(err error) string { return fmt.Sprintf("%T", err) }
