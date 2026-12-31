// Package workerlock fences the legacy process and the native worker on one shared volume.
package workerlock

import (
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
)

func Acquire(dir string) (*os.File, error) {
	fd, err := unix.Open(filepath.Join(dir, ".worker-owner.lock"), unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, err
	}
	if err = unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		unix.Close(fd)
		return nil, err
	}
	return os.NewFile(uintptr(fd), "worker-owner"), nil
}
