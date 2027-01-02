//go:build linux

package service

import (
	"golang.org/x/sys/unix"
	"os"
)

// A shared, unlinked scratch file keeps large archives off the Go heap.
// Preallocate before mapping: a sparse mapping can SIGBUS when the disk fills.
func archiveBuffer(dir string, n int64) ([]byte, func(), error) {
	f, e := os.CreateTemp(dir, ".archive-*")
	if e != nil {
		return nil, nil, e
	}
	defer f.Close()
	if e = os.Remove(f.Name()); e != nil {
		return nil, nil, e
	}
	if e = unix.Fallocate(int(f.Fd()), 0, 0, n); e != nil {
		return nil, nil, e
	}
	b, e := unix.Mmap(int(f.Fd()), 0, int(n), unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if e != nil {
		return nil, nil, e
	}
	return b, func() { _ = unix.Munmap(b) }, nil
}

// Only advise for backup I/O. The kernel may ignore this hint.
func forgetArchivePages(f *os.File, offset, size int64) {
	if size > 0 {
		_ = unix.Fadvise(int(f.Fd()), offset, size, unix.FADV_DONTNEED)
	}
}
