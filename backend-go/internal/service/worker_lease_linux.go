package service

import (
	"github.com/GByyhbot/love-space/backend-go/internal/workerlock"
	"golang.org/x/sys/unix"
	"os"
)

func acquireWorker(dir string) (func(), error) {
	f, e := workerlock.Acquire(dir)
	if e != nil {
		return nil, e
	}
	return func() { f.Close() }, nil
}
func holdBackup(f *os.File) error { return unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB) }
