package claudecode

import (
	"context"
	"fmt"
	"io"
	"time"
)

// 子进程执行的两种形态：等它结束、收齐输出（runner），或逐行读取输出（streamer）。测试中替换为假实现。
// 对应 ClaudeCodeClient.swift 的 ProcessRunning / ProcessStreaming 及其系统实现。

type runSpec struct {
	executable  string
	arguments   []string
	environment map[string]string
	directory   string
	stdin       []byte
	timeout     time.Duration
}

type runResult struct {
	// 退出码；被信号结束时是信号的编号。
	status   int
	stdout   []byte
	stderr   string
	timedOut bool
}

type runner interface {
	// run 等子进程结束并返回它的全部输出。ctx 取消时结束子进程并返回 ctx.Err()。
	run(ctx context.Context, spec runSpec) (runResult, error)
}

type streamer interface {
	// stream 把输出逐行交给 onLine（stdout 留空）。onLine 返回错误、ctx 取消或超时时结束子进程；
	// onLine 的错误与 ctx.Err() 原样返回。
	stream(ctx context.Context, spec runSpec, onLine func(line string) error) (runResult, error)
}

// 一次性调用收集的输出上限。结果是一个 JSON 对象，远小于它。
const maxCollectedOutput = 64 << 20

// 保留的错误输出上限：只用来按关键字归类。
const maxCollectedStderr = 64 << 10

// 取消或超时之后，等子进程自己退出的时间；之后强制结束。
const stopGrace = 2 * time.Second

type systemRunner struct{}

func (systemRunner) run(ctx context.Context, spec runSpec) (runResult, error) {
	var collected []byte
	result, err := systemStreamer{}.consume(ctx, spec, func(reader io.Reader) error {
		var readErr error
		collected, readErr = io.ReadAll(io.LimitReader(reader, maxCollectedOutput))
		return readErr
	})
	result.stdout = collected
	return result, err
}

type systemStreamer struct{}

func (s systemStreamer) stream(ctx context.Context, spec runSpec, onLine func(line string) error) (runResult, error) {
	return s.consume(ctx, spec, func(reader io.Reader) error {
		lines := readLines(reader, maxLineBytes)
		defer lines.abandon()
		for line := range lines.lines {
			if line.oversized {
				continue
			}
			if err := onLine(line.text); err != nil {
				return err
			}
		}
		return nil
	})
}

// consume 启动子进程，把它的标准输出交给 read（在后台），并处理取消与超时。
// 无论哪种结局，返回时子进程都已经结束（确认退出；确认不了时返回错误）。
func (systemStreamer) consume(ctx context.Context, spec runSpec, read func(io.Reader) error) (runResult, error) {
	stderr := &cappedBuffer{limit: maxCollectedStderr}
	process, err := startChild(childSpec{
		executable: spec.executable, arguments: spec.arguments, environment: spec.environment,
		directory: spec.directory, stdin: spec.stdin, stderr: stderr,
	})
	if err != nil {
		return runResult{}, fmt.Errorf("%w: %T", ErrToolNotFound, err)
	}
	readDone := make(chan error, 1)
	go func() { readDone <- read(process.stdout) }()

	timer := time.NewTimer(spec.timeout)
	defer timer.Stop()
	var result runResult
	var failure error
	exitedCh := process.exited
	var drain <-chan time.Time
waiting:
	for failure == nil && !result.timedOut && (exitedCh != nil || readDone != nil) {
		select {
		case <-exitedCh:
			// 进程退出了：管道里可能还有没读完的输出，最多再等一小会儿（它启动的进程可能还握着写端）。
			exitedCh = nil
			drainTimer := time.NewTimer(pipeDrainLimit)
			defer drainTimer.Stop()
			drain = drainTimer.C
		case err := <-readDone:
			readDone = nil
			failure = err
		case <-drain:
			break waiting
		case <-ctx.Done():
			failure = ctx.Err()
		case <-timer.C:
			result.timedOut = true
		}
	}
	// 到这里要么已经退出，要么要结束它（取消、超时、读取的一方不想再读）。
	exited, _ := process.stop(stopGrace)
	if readDone != nil {
		<-readDone // 读端已经关闭，读取会立即返回
	}
	result.status, _ = exitDescription(process.cmd)
	result.stderr = stderr.String()
	if failure == nil && !exited {
		failure = errProcessStillRunning
	}
	return result, failure
}

var errProcessStillRunning = fmt.Errorf("agentmcp: claude process did not exit after SIGKILL")
