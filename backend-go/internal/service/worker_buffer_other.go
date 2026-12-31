//go:build !linux

package service

func archiveBuffer(_ string, n int64) ([]byte, func(), error) { return make([]byte, n), func() {}, nil }
