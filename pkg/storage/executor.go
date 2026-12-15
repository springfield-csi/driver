// Copyright (C) 2023-2026  Red Hat, Inc.
//
// This copyrighted material is made available to anyone wishing to use,
// modify, copy, or redistribute it subject to the terms and conditions of
// the GNU General Public License v.2, or (at your option) any later version.
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY expressed or implied, including the implied warranties of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General
// Public License for more details.  You should have received a copy of the
// GNU General Public License along with this program; if not, write to the
// Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
// 02110-1301, USA.  Any Red Hat trademarks that are incorporated in the
// source code or documentation are not subject to the GNU General Public
// License and may only be used or replicated with the express permission of
// Red Hat, Inc.
//
// Red Hat Author(s): Todd Gill <tgill@redhat.com>

package storage

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"k8s.io/klog/v2"
)

// Executor is the interface storage managers use to run host commands.
// The mock in pkg/storage/testutil implements it, so managers can be unit
// tested without touching real devices.
type Executor interface {
	// Run executes a command and returns stdout.
	Run(name string, args ...string) (string, error)
	// RunWithStderr executes a command and returns both stdout and stderr.
	RunWithStderr(name string, args ...string) (string, string, error)
	// CommandExists reports whether a command is available.
	CommandExists(name string) bool
}

// NsenterExecutor runs commands on the host using nsenter
type NsenterExecutor struct {
	nsenterPath  string
	hostProcPath string
	useNsenter   bool
}

// NewExecutor creates a new command executor
// If running in a container, set useNsenter=true and ensure /host/proc is mounted
func NewExecutor() Executor {
	// Auto-detect if we should use nsenter
	useNsenter := false
	if _, err := os.Stat("/host/proc/1/ns/mnt"); err == nil {
		useNsenter = true
		klog.V(4).Info("Detected container environment, will use nsenter")
	} else {
		klog.V(4).Info("Running on host, direct execution")
	}

	return &NsenterExecutor{
		nsenterPath:  "/usr/bin/nsenter",
		hostProcPath: "/host/proc",
		useNsenter:   useNsenter,
	}
}

// NewExecutorWithNsenter creates an executor with explicit nsenter control
func NewExecutorWithNsenter(useNsenter bool) Executor {
	return &NsenterExecutor{
		nsenterPath:  "/usr/bin/nsenter",
		hostProcPath: "/host/proc",
		useNsenter:   useNsenter,
	}
}

// commandTimeout bounds every executed command so a hung storage command
// (e.g. a stuck pvcreate against a failing device) cannot block its gRPC
// handler forever.
const commandTimeout = 2 * time.Minute

// newCommand builds an exec.Cmd for the given command, running it via
// nsenter in the host's mount and IPC namespaces when the executor detects
// a container environment. The command is killed if it exceeds
// commandTimeout; the returned cancel function must be called when the
// command completes.
func (e *NsenterExecutor) newCommand(name string, args ...string) (*exec.Cmd, context.Context, context.CancelFunc) {
	binary := name
	var fullArgs []string

	if e.useNsenter {
		nsenterArgs := []string{
			fmt.Sprintf("--mount=%s/1/ns/mnt", e.hostProcPath),
			fmt.Sprintf("--ipc=%s/1/ns/ipc", e.hostProcPath),
			"--",
			name,
		}
		nsenterArgs = append(nsenterArgs, args...)
		binary = e.nsenterPath
		fullArgs = nsenterArgs
		klog.V(5).Infof("Executing via nsenter: %s %v", name, args)
	} else {
		fullArgs = args
		klog.V(5).Infof("Executing: %s %v", name, args)
	}

	ctx, cancel := context.WithTimeout(context.Background(), commandTimeout)
	cmd := exec.CommandContext(ctx, binary, fullArgs...)
	return cmd, ctx, cancel
}

// Run executes a command and returns stdout
func (e *NsenterExecutor) Run(name string, args ...string) (string, error) {
	cmd, ctx, cancel := e.newCommand(name, args...)
	defer cancel()

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	if err := cmd.Run(); err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return "", fmt.Errorf("command '%s %s' timed out after %s: %w",
				name, strings.Join(args, " "), commandTimeout, err)
		}
		return "", fmt.Errorf("command '%s %s' failed: %w (stderr: %s)",
			name, strings.Join(args, " "), err, stderr.String())
	}

	return stdout.String(), nil
}

// RunWithStderr executes a command and returns both stdout and stderr
func (e *NsenterExecutor) RunWithStderr(name string, args ...string) (string, string, error) {
	cmd, _, cancel := e.newCommand(name, args...)
	defer cancel()

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	return stdout.String(), stderr.String(), err
}

// CommandExists checks if a command is available
func (e *NsenterExecutor) CommandExists(name string) bool {
	_, err := e.Run("which", name)
	return err == nil
}
