//go:build !linux

package service

import "os"

func archiveBuffer(_ string, n int64) ([]byte, func(), error) { return make([]byte, n), func() {}, nil }

func forgetArchivePages(_ *os.File, _, _ int64) {}
