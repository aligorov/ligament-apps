//go:build windows

package linkagent

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

func TestConsoleSessionMismatch15sTimeout(t *testing.T) {
	p := &windowsSessionWorkerProcess{
		sessionID: 2,
		pid:       1234,
	}

	t0 := time.Date(2026, 10, 25, 12, 0, 0, 0, time.UTC)

	// 1. Same session ID -> no mismatch
	if err := p.checkConsoleSessionMismatch(2, t0); err != nil {
		t.Fatalf("unexpected error for matching session: %v", err)
	}
	if !p.consoleMismatchSince.IsZero() {
		t.Fatalf("expected consoleMismatchSince to be zero, got %v", p.consoleMismatchSince)
	}

	// 2. Special console IDs (0, 0xFFFFFFFF) -> ignored
	if err := p.checkConsoleSessionMismatch(0, t0); err != nil {
		t.Fatalf("unexpected error for console 0: %v", err)
	}
	if err := p.checkConsoleSessionMismatch(0xFFFFFFFF, t0); err != nil {
		t.Fatalf("unexpected error for console 0xFFFFFFFF: %v", err)
	}
	if !p.consoleMismatchSince.IsZero() {
		t.Fatalf("expected consoleMismatchSince to remain zero, got %v", p.consoleMismatchSince)
	}

	// 3. First detection of mismatch -> records timestamp, returns nil (does not abort)
	if err := p.checkConsoleSessionMismatch(3, t0); err != nil {
		t.Fatalf("expected no error on first mismatch detection, got: %v", err)
	}
	if p.consoleMismatchSince != t0 {
		t.Fatalf("expected consoleMismatchSince to be %v, got %v", t0, p.consoleMismatchSince)
	}

	// 4. Repeated mismatch within 15 seconds (e.g., at 10s) -> returns nil
	t10 := t0.Add(10 * time.Second)
	if err := p.checkConsoleSessionMismatch(3, t10); err != nil {
		t.Fatalf("expected no error within 10s of mismatch, got: %v", err)
	}
	if p.consoleMismatchSince != t0 {
		t.Fatalf("expected consoleMismatchSince to remain %v, got %v", t0, p.consoleMismatchSince)
	}

	// 5. Active console returns to worker session before 15s (e.g. at 14s) -> resets timer
	t14 := t0.Add(14 * time.Second)
	if err := p.checkConsoleSessionMismatch(2, t14); err != nil {
		t.Fatalf("expected no error when active console returns: %v", err)
	}
	if !p.consoleMismatchSince.IsZero() {
		t.Fatalf("expected consoleMismatchSince to be reset, got %v", p.consoleMismatchSince)
	}

	// 6. New mismatch starts at 20s
	t20 := t0.Add(20 * time.Second)
	if err := p.checkConsoleSessionMismatch(3, t20); err != nil {
		t.Fatalf("expected no error on new mismatch detection, got: %v", err)
	}
	if p.consoleMismatchSince != t20 {
		t.Fatalf("expected consoleMismatchSince to be %v, got %v", t20, p.consoleMismatchSince)
	}

	// 7. Mismatch persists past 15 seconds (at 36s, 16s later) -> returns error
	t36 := t20.Add(16 * time.Second)
	err := p.checkConsoleSessionMismatch(3, t36)
	if err == nil {
		t.Fatalf("expected error when mismatch persists > 15s, got nil")
	}
	if !strings.Contains(err.Error(), "persisted > 15s") {
		t.Fatalf("expected error message to contain 'persisted > 15s', got: %v", err)
	}
}

func TestRemoteSessionIgnoresPhysicalConsoleMismatch(t *testing.T) {
	p := &windowsSessionWorkerProcess{
		sessionID:     2,
		pid:           1234,
		remoteSession: true,
	}
	t0 := time.Date(2026, 10, 25, 12, 0, 0, 0, time.UTC)

	if err := p.checkConsoleSessionMismatch(13, t0); err != nil {
		t.Fatalf("unexpected error for RDP session: %v", err)
	}
	if err := p.checkConsoleSessionMismatch(13, t0.Add(time.Hour)); err != nil {
		t.Fatalf("RDP worker must not be killed by physical console change: %v", err)
	}
	if !p.consoleMismatchSince.IsZero() {
		t.Fatalf("expected RDP mismatch timer to remain zero, got %v", p.consoleMismatchSince)
	}
}

func TestRemoteSessionProbeTracksProtocolChanges(t *testing.T) {
	remote := false
	probes := 0
	p := &windowsSessionWorkerProcess{
		sessionID: 2,
		pid:       1234,
		remoteProbe: func(sessionID uint32) bool {
			if sessionID != 2 {
				t.Fatalf("probe session = %d, want 2", sessionID)
			}
			probes++
			return remote
		},
	}
	t0 := time.Date(2026, 10, 25, 12, 0, 0, 0, time.UTC)
	p.refreshRemoteSession(t0)
	p.refreshRemoteSession(t0.Add(100 * time.Millisecond))
	if probes != 1 {
		t.Fatalf("probe count before interval = %d, want 1", probes)
	}

	remote = true
	p.refreshRemoteSession(t0.Add(linkHostRemoteProbePeriod))
	if !p.remoteSession {
		t.Fatal("console-to-RDP transition was not observed")
	}
	if err := p.checkConsoleSessionMismatch(13, t0.Add(linkHostRemoteProbePeriod)); err != nil {
		t.Fatalf("new RDP state must ignore physical console mismatch: %v", err)
	}

	remote = false
	p.refreshRemoteSession(t0.Add(2 * linkHostRemoteProbePeriod))
	if p.remoteSession {
		t.Fatal("RDP-to-console transition was not observed")
	}
	if err := p.checkConsoleSessionMismatch(13, t0.Add(2*linkHostRemoteProbePeriod)); err != nil {
		t.Fatalf("first mismatch after return to console should start grace period: %v", err)
	}
	if p.consoleMismatchSince.IsZero() {
		t.Fatal("return to console did not re-enable console mismatch tracking")
	}
}

// The helper is an ordinary child process in the current test session. Its
// pipe EOF models the bridge's terminal receive error, without a desktop GUI.
func TestWorkerCloseChild(t *testing.T) {
	args := os.Args
	if len(args) < 3 || args[len(args)-3] != "--worker-close-child" {
		return
	}
	name, err := windows.UTF16PtrFromString(args[len(args)-2])
	if err != nil {
		os.Exit(2)
	}
	pipe, err := windows.CreateFile(name, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil,
		windows.OPEN_EXISTING, 0, 0)
	if err != nil {
		os.Exit(3)
	}
	if args[len(args)-1] == "hung" {
		time.Sleep(15 * time.Second)
		os.Exit(4)
	}
	var frame [1]byte
	var read uint32
	if err := windows.ReadFile(pipe, frame[:], &read, nil); err == nil {
		os.Exit(5)
	}
	_ = windows.CloseHandle(pipe)
	// Model the asynchronous display thread finishing its wake request.
	time.Sleep(250 * time.Millisecond)
	os.Exit(0)
}

func TestWindowsWorkerCloseAllowsRestoreAndBoundsHungChild(t *testing.T) {
	for _, mode := range []string{"restore", "hung"} {
		t.Run(mode, func(t *testing.T) {
			pipeName, err := newLinkHostPipeName()
			if err != nil {
				t.Fatal(err)
			}
			name, err := windows.UTF16PtrFromString(pipeName)
			if err != nil {
				t.Fatal(err)
			}
			pipe, err := windows.CreateNamedPipe(name, windows.PIPE_ACCESS_DUPLEX,
				windows.PIPE_TYPE_MESSAGE|windows.PIPE_READMODE_MESSAGE|windows.PIPE_NOWAIT,
				1, 1024, 1024, 0, nil)
			if err != nil {
				t.Fatal(err)
			}
			worker := &windowsSessionWorkerProcess{pipe: pipe}
			t.Cleanup(func() { _ = worker.Close() })
			job, err := windows.CreateJobObject(nil, nil)
			if err != nil {
				t.Fatal(err)
			}
			worker.job = job
			executable, err := os.Executable()
			if err != nil {
				t.Fatal(err)
			}
			cmd := exec.Command(executable, "-test.run=^TestWorkerCloseChild$", "--", "--worker-close-child", pipeName, mode)
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = cmd.Process.Kill() })
			process, err := windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_TERMINATE|
				windows.PROCESS_SET_QUOTA, false, uint32(cmd.Process.Pid))
			if err != nil {
				t.Fatal(err)
			}
			worker.process = process
			if err := windows.AssignProcessToJobObject(job, process); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			if err := worker.acceptChild(ctx, uint32(cmd.Process.Pid)); err != nil {
				t.Fatal(err)
			}
			started := time.Now()
			if err := worker.Close(); err != nil {
				t.Fatal(err)
			}
			elapsed := time.Since(started)
			err = cmd.Wait()
			if mode == "restore" {
				if err != nil {
					t.Fatalf("graceful child was killed before restore: %v", err)
				}
				if elapsed < 200*time.Millisecond {
					t.Fatalf("Close returned before simulated restore: %v", elapsed)
				}
			} else {
				if err == nil || cmd.ProcessState.ExitCode() != 1 {
					t.Fatalf("hung child must be terminated with code 1: state=%v err=%v", cmd.ProcessState, err)
				}
				if elapsed < 4500*time.Millisecond || elapsed > 10*time.Second {
					t.Fatalf("hung child exceeded bounded shutdown: %v", elapsed)
				}
			}
			if err := worker.Close(); err != nil {
				t.Fatalf("second Close: %v", err)
			}
		})
	}
}
