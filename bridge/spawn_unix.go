//go:build !windows

package main

import (
	"os/exec"
	"syscall"
)

// detachProcess starts the child in a new session so it survives the bridge
// exiting and is not tied to the bridge's controlling terminal.
func detachProcess(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}
