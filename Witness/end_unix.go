//go:build !windows

package main

import (
	"os"
	"syscall"
)

func end(p *os.Process) { _ = p.Signal(syscall.SIGTERM) }
