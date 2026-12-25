//go:build windows

package main

import (
	"os/exec"
	"syscall"
)

// detachProcess starts the child in its own process group without a console
// (DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP) so it outlives the bridge.
func detachProcess(cmd *exec.Cmd) {
	const (
		createNewProcessGroup = 0x00000200
		detachedProcess       = 0x00000008
	)
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: detachedProcess | createNewProcessGroup}
}
