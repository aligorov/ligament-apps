//go:build windows

package linkagent

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

func (s *RDSSupervisor) runSessionRecording(ctx context.Context, wtsSessionID uint32, active *activeRDSSession, fps float64, quality int) string {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	reason := "capture_unavailable"

	// Bind capture to the current authorized desktop. Console recording uses
	// the administrator's enabled policy and the visible in-session indicator.
	currentUser := func() bool {
		if active.captureKind == "console" {
			all, err := EnumerateAllWTSSessions()
			if err != nil || ctx.Err() != nil {
				return false
			}
			for _, session := range all {
				if consoleSessionMatches(active.wtsSession, session) {
					return true
				}
			}
			return false
		}
		return ctx.Err() == nil && wtsSessionID != 0 && active.wtsSession.Username != "" &&
			queryWTSProtocolType(wtsSessionID) == WTSProtocolRDP &&
			strings.EqualFold(queryWTSString(wtsSessionID, wtsInfoUserName), active.wtsSession.Username) &&
			strings.EqualFold(queryWTSString(wtsSessionID, wtsInfoDomainName), active.wtsSession.Domain)
	}
	if !currentUser() {
		return reason
	}
	// RDP keeps its existing per-session confirmation. Console recording
	// starts from Core's switch and still cannot capture before its indicator.
	if active.captureKind != "console" {

		notice := wtsapi.NewProc("WTSSendMessageW")
		if notice.Find() != nil {
			return reason
		}
		title, _ := windows.UTF16FromString("Ligament Recorder")
		body := "Разрешить запись экрана до отключения этого сеанса RDP? Запись будет храниться в архиве организации."
		if active.analysisEnabled {
			body += " Для этой записи разрешён анализ с помощью ИИ."
		}
		message, _ := windows.UTF16FromString(body)
		const yesNoDefaultNo = 0x04 | 0x100 | 0x40
		const idYes = 6
		type confirmation struct {
			ok    uintptr
			reply uint32
		}
		answer := make(chan confirmation, 1)
		// WTSSendMessage cannot be canceled. The bounded call may finish after a
		// stop request, but its result must never start capture in that case.
		go func() {
			var reply uint32
			ok, _, _ := notice.Call(0, uintptr(wtsSessionID), uintptr(unsafe.Pointer(&title[0])), uintptr((len(title)-1)*2),
				uintptr(unsafe.Pointer(&message[0])), uintptr((len(message)-1)*2), yesNoDefaultNo, 35, uintptr(unsafe.Pointer(&reply)), 1)
			answer <- confirmation{ok, reply}
		}()
		var response confirmation
		select {
		case <-ctx.Done():
			return "service_shutdown"
		case response = <-answer:
		}
		if response.ok == 0 || !currentUser() {
			return reason
		}
		if response.reply != idYes {
			reason = "recording_declined"
			return reason
		}

	}

	pipeNonce := make([]byte, 8)
	_, _ = rand.Read(pipeNonce)
	pipeName := fmt.Sprintf(`\\.\pipe\ligament-rds-%d-%s`, wtsSessionID, hex.EncodeToString(pipeNonce))
	active.pipeName = pipeName

	pipeNameUTF16, err := windows.UTF16PtrFromString(pipeName)
	if err != nil {
		s.logf("[RDS] encode pipe name failed: %v", err)
		return reason
	}

	sd, err := windows.SecurityDescriptorFromString(linkHostPipeSDDL)
	if err != nil {
		s.logf("[RDS] parse SDDL failed: %v", err)
		return reason
	}
	absSD, err := sd.ToAbsolute()
	if err != nil {
		s.logf("[RDS] convert SD to absolute failed: %v", err)
		return reason
	}
	secAttrs := windows.SecurityAttributes{
		Length:             uint32(unsafe.Sizeof(windows.SecurityAttributes{})),
		SecurityDescriptor: absSD,
	}

	pipe, err := windows.CreateNamedPipe(
		pipeNameUTF16,
		windows.PIPE_ACCESS_DUPLEX,
		windows.PIPE_TYPE_MESSAGE|windows.PIPE_READMODE_MESSAGE|windows.PIPE_NOWAIT|windows.PIPE_REJECT_REMOTE_CLIENTS,
		1, linkHostFrameLimit, linkHostFrameLimit, 0, &secAttrs,
	)
	if err != nil {
		s.logf("[RDS] create named pipe failed: %v", err)
		return reason
	}
	defer windows.CloseHandle(pipe)

	// Launch worker process in wtsSessionID under LocalSystem token
	exePath, err := os.Executable()
	if err != nil {
		s.logf("[RDS] resolve executable failed: %v", err)
		return reason
	}

	cmdLine := fmt.Sprintf("\"%s\" --capture-worker --pipe=%s --session-id=%d --fps=%.2f --quality=%d",
		exePath, pipeName, wtsSessionID, fps, quality)
	if active.captureKind == "console" {
		cmdLine += " --recording-indicator --expires-at=" + active.expiresAt.UTC().Format(time.RFC3339) +
			" --requester-base64=" + base64.RawURLEncoding.EncodeToString([]byte(active.requesterName)) +
			" --username-base64=" + base64.RawURLEncoding.EncodeToString([]byte(active.wtsSession.Username)) +
			" --domain-base64=" + base64.RawURLEncoding.EncodeToString([]byte(active.wtsSession.Domain)) +
			" --logon-time=" + active.wtsSession.LogonTime.UTC().Format(time.RFC3339Nano)
	}
	cmdLineUTF16, _ := windows.UTF16PtrFromString(cmdLine)
	dirUTF16, _ := windows.UTF16PtrFromString(filepath.Dir(exePath))
	desktopUTF16, _ := windows.UTF16PtrFromString(`winsta0\default`)

	token, err := systemTokenForSession(wtsSessionID)
	if err != nil {
		s.logf("[RDS] acquire system token for session %d failed: %v", wtsSessionID, err)
		return reason
	}
	defer token.Close()

	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		s.logf("[RDS] create job object failed: %v", err)
		return reason
	}
	defer windows.CloseHandle(job)

	limits := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	limits.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | windows.JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION
	_, _ = windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&limits)), uint32(unsafe.Sizeof(limits)))

	var env *uint16
	_ = windows.CreateEnvironmentBlock(&env, token, false)
	if env != nil {
		defer windows.DestroyEnvironmentBlock(env)
	}

	startup := windows.StartupInfo{
		Cb:      uint32(unsafe.Sizeof(windows.StartupInfo{})),
		Desktop: desktopUTF16,
	}
	var procInfo windows.ProcessInformation

	creationFlags := uint32(windows.CREATE_UNICODE_ENVIRONMENT | windows.CREATE_SUSPENDED | windows.CREATE_NO_WINDOW)
	err = windows.CreateProcessAsUser(
		token,
		nil,
		cmdLineUTF16,
		nil,
		nil,
		false,
		creationFlags,
		env,
		dirUTF16,
		&startup,
		&procInfo,
	)
	if err != nil {
		s.logf("[RDS] CreateProcessAsUser for session %d failed: %v", wtsSessionID, err)
		return reason
	}
	defer windows.CloseHandle(procInfo.Process)
	defer windows.CloseHandle(procInfo.Thread)
	defer func() {
		_ = windows.TerminateJobObject(job, 0)
		_, _ = windows.WaitForSingleObject(procInfo.Process, 5000)
	}()

	_ = windows.AssignProcessToJobObject(job, procInfo.Process)
	_, _ = windows.ResumeThread(procInfo.Thread)

	// Wait for pipe connection
	connected := false
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if ctx.Err() != nil {
			return reason
		}
		err := windows.ConnectNamedPipe(pipe, nil)
		if err == nil || errors.Is(err, windows.ERROR_PIPE_CONNECTED) {
			connected = true
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if !connected {
		s.logf("[RDS] worker for session %d failed to connect to pipe in time", wtsSessionID)
		return reason
	}

	// Flush ticker for outgoing batches
	flushTicker := time.NewTicker(2 * time.Second)
	defer flushTicker.Stop()

	var flush sync.WaitGroup
	flush.Add(1)
	defer func() { cancel(); flush.Wait() }()
	go func() {
		defer flush.Done()
		for {
			select {
			case <-ctx.Done():
				return
			case <-flushTicker.C:
				if errors.Is(active.recorder.Flush(ctx), errRecorderRevoked) {
					active.stop("recording_revoked")
					return
				}
			}
		}
	}()

	// Read loop from worker Named Pipe
	buffer := make([]byte, linkHostFrameLimit)
	for {
		if ctx.Err() != nil {
			return reason
		}
		available, peekErr := peekPipeBytes(pipe)
		if peekErr != nil {
			if errors.Is(peekErr, windows.ERROR_PIPE_NOT_CONNECTED) || errors.Is(peekErr, windows.ERROR_BROKEN_PIPE) {
				s.logf("[RDS] pipe closed for session %d", wtsSessionID)
				return reason
			}
			time.Sleep(20 * time.Millisecond)
			continue
		}
		if available == 0 {
			time.Sleep(20 * time.Millisecond)
			continue
		}
		if available > 12<<20 {
			s.logf("[RDS] oversized frame in session %d", wtsSessionID)
			return reason
		}
		if int(available) > len(buffer) {
			buffer = make([]byte, available)
		}

		var bytesRead uint32
		readErr := windows.ReadFile(pipe, buffer[:available], &bytesRead, nil)
		if readErr != nil {
			if errors.Is(readErr, windows.ERROR_NO_DATA) {
				time.Sleep(10 * time.Millisecond)
				continue
			}
			return reason
		}

		if bytesRead > 0 {
			payload := buffer[:bytesRead]
			var header struct {
				Type string `json:"type"`
			}
			if json.Unmarshal(payload, &header) == nil {
				switch header.Type {
				case WorkerMsgFrame:
					var frame WorkerFrameMessage
					if json.Unmarshal(payload, &frame) == nil {
						if !active.recorder.EnqueueFrame(RecordedFrame{
							FrameKind:     "periodic",
							Width:         frame.Width,
							Height:        frame.Height,
							Codec:         frame.Codec,
							PayloadBase64: frame.PayloadBase64,
							CapturedAt:    frame.CapturedAt,
						}) {
							active.recorder.EnqueueFrame(RecordedFrame{FrameKind: "capture_unavailable", CapturedAt: frame.CapturedAt})
						}
					}
				case WorkerMsgEvent:
					var ev WorkerEventMessage
					if json.Unmarshal(payload, &ev) == nil {
						if active.captureKind == "console" && (ev.EventKind == "user_stopped" || ev.EventKind == "indicator_unavailable" || ev.EventKind == "session_inactive") {
							if ev.EventKind == "indicator_unavailable" {
								return "capture_unavailable"
							}
							return ev.EventKind
						}
						if ev.EventKind == "capture_unavailable" {
							active.recorder.EnqueueFrame(RecordedFrame{FrameKind: "capture_unavailable", CapturedAt: ev.OccurredAt})
							continue
						}
						active.recorder.EnqueueEvent(RecordedEvent{
							EventType:  ev.EventKind,
							Source:     "host_system",
							OccurredAt: ev.OccurredAt,
							Metadata:   ev.Payload,
						})
					}
				}
			}
		}
	}
}
