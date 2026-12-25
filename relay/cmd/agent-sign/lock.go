package main

import (
	"errors"
	"fmt"
	"os"
	"syscall"
)

// checkOwner refuses to run as root on a directory of another user. That user could
// put links there, so root must not make, replace, or chmod files in it. The files
// would also belong to root, and the service could not open them later.
func checkOwner(dir string, uid int) error {
	if uid != 0 {
		return nil
	}
	fi, err := os.Stat(dir)
	if err != nil {
		return err
	}
	if st, ok := fi.Sys().(*syscall.Stat_t); ok && st.Uid != 0 {
		return fmt.Errorf("%s belongs to the user with uid %d. Run serve as that user, not as root", dir, st.Uid)
	}
	return nil
}

// lockFile takes an exclusive lock on path, or fails when another process holds
// it. It does not follow a symlink. Keep the file open for the life of the process.
// The kernel drops the lock when the process ends, also after a crash, so never
// delete the file.
func lockFile(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, fmt.Errorf("another agent-sign is running: it holds %s", path)
		}
		return nil, fmt.Errorf("lock %s: %w", path, err)
	}
	return f, nil
}
