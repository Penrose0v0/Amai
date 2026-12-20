package app

import (
	"errors"
	"fmt"

	"github.com/Penrose0v0/Amai/src/hub/internal/dirlock"
)

// lockDataDir 给数据目录加进程间的排他锁（internal/dirlock；接管与回滚用同一把锁）。
func lockDataDir(path string) (unlock func(), err error) {
	unlock, err = dirlock.Acquire(path)
	if errors.Is(err, dirlock.ErrHeld) {
		return nil, ErrAlreadyRunning
	}
	if err != nil {
		return nil, fmt.Errorf("app: %w", err)
	}
	return unlock, nil
}
