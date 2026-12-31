// Linux entrypoint for the legacy worker only. Inherit the lock across
// exec so a crashed supervisor cannot orphan an unlocked worker process.
package main

import (
	"github.com/GByyhbot/love-space/backend-go/internal/workerlock"
	"golang.org/x/sys/unix"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"syscall"
)

func main() {
	dir := os.Getenv("DATA_DIR")
	if len(os.Args) < 2 || !filepath.IsAbs(dir) {
		log.Fatal("absolute DATA_DIR and legacy command required")
	}
	exe, e := exec.LookPath(os.Args[1])
	if e != nil {
		log.Fatal(e)
	}
	f, e := workerlock.Acquire(dir)
	if e != nil {
		log.Fatal("worker lock: ", e)
	}
	if _, e = unix.FcntlInt(f.Fd(), unix.F_SETFD, 0); e != nil {
		log.Fatal(e)
	}
	e = syscall.Exec(exe, os.Args[1:], os.Environ())
	runtime.KeepAlive(f)
	log.Fatal(e)
}
