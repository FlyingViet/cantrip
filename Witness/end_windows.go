package main

import "os"

// Windows has no gentle signal for a process without a window; the store's log survives a kill.
func end(p *os.Process) { _ = p.Kill() }
