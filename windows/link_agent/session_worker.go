package linkagent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
)

const maxQueuedWorkerSignals = 256

var (
	workerLogMu sync.RWMutex
	workerLogFn = func(format string, args ...any) {}

	hostOpsMu           sync.RWMutex
	lockWTSSessionFn    = LockWTSSession
	logoffWTSSessionFn  = LogoffWTSSession
	applyHostPolicyFn   = ApplyHostPolicy
	readHostPolicyFn    = ReadHostPolicyStatus
	enumerateSessionsFn = EnumerateAllWTSSessions
)

// SetWorkerLogger configures a thread-safe diagnostic logger for worker lifecycle events.
func SetWorkerLogger(fn func(format string, args ...any)) {
	workerLogMu.Lock()
	defer workerLogMu.Unlock()
	if fn != nil {
		workerLogFn = fn
	}
}

func workerLog(format string, args ...any) {
	workerLogMu.RLock()
	fn := workerLogFn
	workerLogMu.RUnlock()
	if fn != nil {
		fn(format, args...)
	}
}

// SessionWorkerProcess is the framed IPC endpoint for one interactive desktop
// worker. Implementations must bound frame sizes and unblock Send/Receive on
// context cancellation.
type SessionWorkerProcess interface {
	Send(context.Context, []byte) error
	Receive(context.Context) ([]byte, error)
	Close() error
}

const (
	ReasonHostNoActiveUser       = "host_no_active_user"
	ReasonHostSessionAmbiguous   = "host_session_ambiguous"
	ReasonHostWorkerNotInstalled = "host_worker_not_installed"
	ReasonHostWorkerLaunchFailed = "host_worker_launch_failed"
	ReasonHostWorkerUnavailable  = "host_worker_unavailable"
)

var (
	ErrNoActiveInteractiveUser     = errors.New("link agent: no active interactive user")
	ErrAmbiguousInteractiveSession = errors.New("link agent: ambiguous interactive user sessions")
)

// InteractiveSession holds the identified single active interactive session.
type InteractiveSession struct {
	SessionID uint32
	Username  string
}

// WorkerLaunchError reports a specific safe reason when worker launch fails.
type WorkerLaunchError struct {
	Reason string
	Err    error
}

func (e *WorkerLaunchError) Error() string {
	if e.Err != nil {
		return fmt.Sprintf("link agent: %s: %v", e.Reason, e.Err)
	}
	return "link agent: " + e.Reason
}

func (e *WorkerLaunchError) Unwrap() error {
	return e.Err
}

func classifyWorkerLaunchError(err error) string {
	if err == nil {
		return ""
	}
	var launchErr *WorkerLaunchError
	if errors.As(err, &launchErr) && launchErr.Reason != "" {
		return launchErr.Reason
	}
	return ReasonHostWorkerUnavailable
}

// SessionWorkerLauncher starts a worker in the selected interactive session.
// The initial frame is the validated server offer envelope.
type SessionWorkerLauncher interface {
	Launch(context.Context, SessionOffer, []byte) (SessionWorkerProcess, error)
}

type workerSession struct {
	cancel             context.CancelFunc
	process            SessionWorkerProcess
	outbound           chan []byte
	sendMu             sync.RWMutex
	send               func(any) error
	mu                 sync.Mutex
	terminateRequested bool
	stopped            bool
}

func (s *workerSession) setSender(send func(any) error) {
	if send == nil {
		return
	}
	s.sendMu.Lock()
	s.send = send
	s.sendMu.Unlock()
}

func (s *workerSession) markTerminated() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.terminateRequested = true
}

func (s *workerSession) setProcess(p SessionWorkerProcess) {
	s.mu.Lock()
	s.process = p
	s.mu.Unlock()
}

func (s *workerSession) closeProcess() {
	s.mu.Lock()
	p := s.process
	s.process = nil
	s.mu.Unlock()
	if p != nil {
		_ = p.Close()
	}
}

func (s *workerSession) isTerminated() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.terminateRequested || s.stopped
}

func (s *workerSession) drainOutbound() {
	for {
		select {
		case sig := <-s.outbound:
			clear(sig)
		default:
			return
		}
	}
}

func (s *workerSession) sendFrame(msg any) error {
	s.sendMu.RLock()
	fn := s.send
	s.sendMu.RUnlock()
	if fn == nil {
		return errors.New("link agent: no active WSS sender")
	}
	return fn(msg)
}

// SessionWorkerBroker routes WSS session offers/signals to per-session
// interactive workers and returns only session-scoped worker responses.
type SessionWorkerBroker struct {
	launcher      SessionWorkerLauncher
	updater       *UpdateManager
	rdsSupervisor *RDSSupervisor
	serverURL     string
	sender        func(any) error
	mu            sync.Mutex
	sessions      map[string]*workerSession
}

func NewSessionWorkerBroker(launcher SessionWorkerLauncher) *SessionWorkerBroker {
	return &SessionWorkerBroker{
		launcher: launcher,
		updater:  NewUpdateManager(""),
		sessions: make(map[string]*workerSession),
	}
}

// SetRDSSupervisor binds the multi-session terminal server supervisor.
func (b *SessionWorkerBroker) SetRDSSupervisor(s *RDSSupervisor) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.rdsSupervisor = s
}

// SendFrame sends an application message over the currently active WSS control channel.
func (b *SessionWorkerBroker) SendFrame(msg any) error {
	b.mu.Lock()
	send := b.sender
	b.mu.Unlock()
	if send == nil {
		return errors.New("link agent: no active WSS sender")
	}
	return send(msg)
}

// SetServerURL sets the base server URL used to resolve relative update download paths.
func (b *SessionWorkerBroker) SetServerURL(serverURL string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.serverURL = serverURL
}

// RebindSender updates the outbound WSS sender for all active worker sessions
// after a control-channel reconnect so running sessions do not drop.
func (b *SessionWorkerBroker) RebindSender(send func(any) error) {
	if send == nil {
		return
	}
	b.mu.Lock()
	b.sender = send
	for _, s := range b.sessions {
		s.setSender(send)
	}
	b.mu.Unlock()
}

// Handler is an AgentMessageHandler suitable for RunAgent.
func (b *SessionWorkerBroker) Handler(ctx context.Context, message []byte, send func(any) error) error {
	b.RebindSender(send)
	var envelope Envelope
	if err := json.Unmarshal(message, &envelope); err != nil {
		return fmt.Errorf("link agent: decode worker envelope: %w", err)
	}
	switch envelope.Type {
	case "session_offer":
		offer, err := DecodeOffer(message)
		if err != nil {
			return err
		}
		workerLog("[LINK HOST] Offer received: session=%s access_type=%s access_mode=%s", offer.SessionID, offer.AccessType, offer.AccessMode)
		return b.start(ctx, offer, message, send)
	case "signal":
		if !validUUID(envelope.SessionID) || len(envelope.Signal) == 0 || !json.Valid(envelope.Signal) {
			return errors.New("link agent: invalid worker signal envelope")
		}
		return b.route(ctx, envelope.SessionID, message)
	case "session_close", "session_revoke", "session_terminate":
		if validUUID(envelope.SessionID) {
			b.stop(envelope.SessionID)
			b.mu.Lock()
			supervisor := b.rdsSupervisor
			b.mu.Unlock()
			if supervisor != nil {
				go supervisor.StopConsoleRecordingBySession(envelope.SessionID, "recording_revoked")
			}
		}
		return nil
	case "update_stage":
		if b.updater == nil {
			b.updater = NewUpdateManager("")
		}
		var cmd struct {
			Version     string `json:"version"`
			DownloadURL string `json:"download_url"`
			SHA256      string `json:"sha256"`
		}
		_ = json.Unmarshal(envelope.Payload, &cmd)
		if cmd.Version == "" {
			_ = json.Unmarshal(message, &cmd)
		}
		b.mu.Lock()
		srvURL := b.serverURL
		b.mu.Unlock()
		go func() {
			_ = b.updater.StageUpdate(context.Background(), srvURL, cmd.DownloadURL, cmd.Version, cmd.SHA256, send)
		}()
		return nil
	case "update_apply":
		if b.updater == nil {
			b.updater = NewUpdateManager("")
		}
		var cmd struct {
			Version     string `json:"version"`
			DownloadURL string `json:"download_url"`
			SHA256      string `json:"sha256"`
			DeadlineSec int    `json:"deadline_sec"`
		}
		_ = json.Unmarshal(envelope.Payload, &cmd)
		if cmd.Version == "" {
			_ = json.Unmarshal(message, &cmd)
		}
		b.mu.Lock()
		srvURL := b.serverURL
		b.mu.Unlock()
		go func() {
			_ = b.updater.ApplyUpdate(context.Background(), srvURL, cmd.DownloadURL, cmd.Version, cmd.DeadlineSec, send, cmd.SHA256)
		}()
		return nil
	case "console_recording_start":
		var policy RDSSessionStartPolicy
		err := json.Unmarshal(envelope.Payload, &policy)
		if err != nil || policy.SessionID == "" {
			err = json.Unmarshal(message, &policy)
		}
		b.mu.Lock()
		supervisor, base := b.rdsSupervisor, strings.TrimRight(b.serverURL, "/")
		b.mu.Unlock()
		endRejected := func(reason string) {
			_ = b.SendFrame(map[string]any{"type": "console_recording_end", "session_id": policy.SessionID,
				"wts_session_id": policy.WTSSessionID, "reason": reason, "recording_confirmed": false})
		}
		expectedPath := "/api/v1/link/sessions/" + policy.SessionID + "/recorder/batch"
		if err != nil || !validUUID(policy.SessionID) || policy.CaptureKind != "console" ||
			!policy.Record || policy.IngestToken == "" || policy.RecorderURL != expectedPath || base == "" {
			endRejected("invalid_policy")
			return nil
		}
		if supervisor == nil {
			endRejected("capture_unavailable")
			return nil
		}
		policy.RecorderURL = base + expectedPath
		go func() {
			if err := supervisor.ApplySessionPolicy(ctx, policy); err != nil {
				reason := "capture_unavailable"
				if errors.Is(err, errConsoleSessionBusy) {
					reason = "session_busy"
				}
				if errors.Is(err, errConsoleInvalidPolicy) {
					reason = "invalid_policy"
				}
				if errors.Is(err, errConsoleSessionChanged) {
					reason = "session_changed"
				}
				endRejected(reason)
			}
		}()
		return nil
	case "console_recording_stop":
		var command struct {
			SessionID    string `json:"session_id"`
			WTSSessionID uint32 `json:"wts_session_id"`
		}
		if json.Unmarshal(envelope.Payload, &command) != nil || command.SessionID == "" {
			_ = json.Unmarshal(message, &command)
		}
		if !validUUID(command.SessionID) || command.WTSSessionID == 0 {
			return errors.New("console recording: invalid stop request")
		}
		b.mu.Lock()
		supervisor := b.rdsSupervisor
		b.mu.Unlock()
		if supervisor != nil {
			go supervisor.StopConsoleRecording(command.WTSSessionID, command.SessionID, "admin_stopped")
		}
		return nil
	case "rdp_session_start_ack":
		b.mu.Lock()
		rds := b.rdsSupervisor
		srvURL := b.serverURL
		b.mu.Unlock()
		var policy RDSSessionStartPolicy
		err := json.Unmarshal(envelope.Payload, &policy)
		if err != nil || policy.SessionID == "" {
			policy = RDSSessionStartPolicy{}
			err = json.Unmarshal(message, &policy)
		}
		if err != nil || !policy.Record || !validUUID(policy.SessionID) || policy.WTSSessionID == 0 {
			return nil
		}
		endRejected := func(reason string) {
			_ = b.SendFrame(map[string]any{"type": "rdp_session_end", "session_id": policy.SessionID,
				"wts_session_id": policy.WTSSessionID, "reason": reason, "recording_confirmed": false})
		}
		if policy.CaptureKind != "" && policy.CaptureKind != "rdp" || policy.IngestToken == "" || policy.RecorderURL == "" {
			endRejected("invalid_policy")
			return nil
		}
		if rds == nil {
			endRejected("capture_unavailable")
			return nil
		}
		if strings.HasPrefix(policy.RecorderURL, "/") && srvURL != "" {
			policy.RecorderURL = strings.TrimRight(srvURL, "/") + policy.RecorderURL
		}
		go func() {
			if err := rds.ApplySessionPolicy(ctx, policy); err != nil {
				reason := "capture_unavailable"
				if errors.Is(err, errRDPRequestExpired) {
					reason = "rdp_request_expired"
				} else if errors.Is(err, errConsoleSessionBusy) {
					reason = "session_changed"
				}
				endRejected(reason)
			}
		}()
		return nil
	case "host_lock":
		var cmd struct {
			CommandID string `json:"command_id"`
			Username  string `json:"username"`
			Reason    string `json:"reason"`
		}
		_ = json.Unmarshal(envelope.Payload, &cmd)
		if cmd.CommandID == "" {
			_ = json.Unmarshal(message, &cmd)
		}
		workerLog("[HOST LOCK] Lock requested: command_id=%s user=%s reason=%s", cmd.CommandID, cmd.Username, cmd.Reason)
		hostOpsMu.RLock()
		enumFn := enumerateSessionsFn
		lockFn := lockWTSSessionFn
		hostOpsMu.RUnlock()
		go func() {
			sessions, err := enumFn()
			if err != nil {
				workerLog("[HOST LOCK] Enumerate sessions failed: %v", err)
				return
			}
			for _, s := range sessions {
				if cmd.Username != "" {
					u := strings.ToLower(s.Username)
					target := strings.ToLower(cmd.Username)
					if u != target && !strings.HasSuffix(target, "\\"+u) && !strings.HasPrefix(target, u+"@") {
						continue
					}
				} else if !s.IsConsole && !s.IsActive {
					continue
				}
				if err := lockFn(s); err != nil {
					workerLog("[HOST LOCK] Failed to lock session %d (%s): %v", s.SessionID, s.Username, err)
				} else {
					workerLog("[HOST LOCK] Successfully locked session %d (%s)", s.SessionID, s.Username)
				}
			}
		}()
		return nil
	case "host_logoff":
		var cmd struct {
			CommandID       string `json:"command_id"`
			WTSSessionID    uint32 `json:"wts_session_id"`
			TargetSessionID uint32 `json:"target_session_id"`
			Username        string `json:"username"`
		}
		_ = json.Unmarshal(envelope.Payload, &cmd)
		if cmd.CommandID == "" {
			_ = json.Unmarshal(message, &cmd)
		}
		sessID := cmd.WTSSessionID
		if sessID == 0 {
			sessID = cmd.TargetSessionID
		}
		workerLog("[HOST LOGOFF] Logoff requested: command_id=%s wts_session_id=%d user=%s", cmd.CommandID, sessID, cmd.Username)
		hostOpsMu.RLock()
		enumLogoffFn := enumerateSessionsFn
		logoffFn := logoffWTSSessionFn
		hostOpsMu.RUnlock()
		go func() {
			if sessID > 0 {
				if err := logoffFn(sessID, false); err != nil {
					workerLog("[HOST LOGOFF] Logoff session %d failed: %v", sessID, err)
				} else {
					workerLog("[HOST LOGOFF] Successfully logged off session %d", sessID)
				}
				return
			}
			sessions, err := enumLogoffFn()
			if err != nil {
				workerLog("[HOST LOGOFF] Enumerate sessions failed: %v", err)
				return
			}
			for _, s := range sessions {
				if cmd.Username != "" {
					u := strings.ToLower(s.Username)
					target := strings.ToLower(cmd.Username)
					if u != target && !strings.HasSuffix(target, "\\"+u) && !strings.HasPrefix(target, u+"@") {
						continue
					}
				} else if !s.IsConsole && !s.IsActive {
					continue
				}
				if err := logoffFn(s.SessionID, false); err != nil {
					workerLog("[HOST LOGOFF] Logoff session %d (%s) failed: %v", s.SessionID, s.Username, err)
				} else {
					workerLog("[HOST LOGOFF] Successfully logged off session %d (%s)", s.SessionID, s.Username)
				}
			}
		}()
		return nil
	case "apply_policy":
		var cmd ApplyPolicyCommand
		_ = json.Unmarshal(envelope.Payload, &cmd)
		if cmd.CommandID == "" {
			_ = json.Unmarshal(message, &cmd)
		}
		workerLog("[HOST POLICY] Apply policy requested: command_id=%s", cmd.CommandID)
		hostOpsMu.RLock()
		applyFn := applyHostPolicyFn
		readFn := readHostPolicyFn
		hostOpsMu.RUnlock()
		if err := applyFn(cmd); err != nil {
			workerLog("[HOST POLICY] Apply policy error: %v", err)
			return err
		}
		currentStatus := readFn()
		if send != nil {
			_ = send(map[string]any{
				"type":          "policy_status",
				"command_id":    cmd.CommandID,
				"policy_status": currentStatus,
			})
		}
		return nil
	default:
		// Heartbeats and other service-level frames remain owned by RunAgent.
		return nil
	}
}

func (b *SessionWorkerBroker) start(ctx context.Context, offer SessionOffer, frame []byte, send func(any) error) error {
	if b.launcher == nil {
		return sendRejectedAnswer(send, offer.SessionID, ReasonHostWorkerUnavailable)
	}
	workerCtx, cancel := context.WithCancel(ctx)
	session := &workerSession{
		cancel:   cancel,
		outbound: make(chan []byte, maxQueuedWorkerSignals),
		send:     send,
	}
	b.mu.Lock()
	if existing, exists := b.sessions[offer.SessionID]; exists {
		existing.setSender(send)
		b.mu.Unlock()
		cancel()
		return nil // Duplicate offer is idempotent; never launch a second desktop worker.
	}
	b.sessions[offer.SessionID] = session
	b.mu.Unlock()

	offerFrame := append([]byte(nil), frame...)
	go b.run(workerCtx, offer, offerFrame, session)
	return nil
}

func (b *SessionWorkerBroker) run(ctx context.Context, offer SessionOffer, frame []byte, session *workerSession) {
	initialOfferFrame := append([]byte(nil), frame...)
	defer clear(initialOfferFrame)
	defer clear(frame)
	defer b.remove(offer.SessionID, session)

	var restarts int
	restartWindow := time.Now()

	for {
		if ctx.Err() != nil || session.isTerminated() {
			return
		}

		currentOfferFrame := initialOfferFrame
		if restarts > 0 {
			currentOfferFrame = markRecorderRestart(initialOfferFrame)
		}
		process, err := b.launcher.Launch(ctx, offer, currentOfferFrame)
		if currentOfferFrame != nil && &currentOfferFrame[0] != &initialOfferFrame[0] {
			clear(currentOfferFrame)
		}
		if err != nil {
			if restarts == 0 {
				reason := classifyWorkerLaunchError(err)
				_ = sendRejectedAnswer(session.sendFrame, offer.SessionID, reason)
				return
			}
			workerLog("[LINK RECOVERY] Worker restart launch failed for session %s: %v", offer.SessionID, err)
			select {
			case <-ctx.Done():
				return
			case <-time.After(1 * time.Second):
			}
			if time.Since(restartWindow) >= 60*time.Second {
				restartWindow = time.Now()
				restarts = 0
			}
			restarts++
			if restarts > 3 {
				workerLog("[LINK RECOVERY] Worker restart limit reached (3 in 60s) for session %s, terminating", offer.SessionID)
				return
			}
			continue
		}

		b.mu.Lock()
		if b.sessions[offer.SessionID] != session || ctx.Err() != nil {
			b.mu.Unlock()
			_ = process.Close()
			return
		}
		session.setProcess(process)
		b.mu.Unlock()

		workerLog("[LINK HOST] Active worker attached to session %s (restart count: %d)", offer.SessionID, restarts)

		// Drain stale signals from previous dead worker only on restart
		if restarts > 0 {
			session.drainOutbound()
		}

		procCtx, procCancel := context.WithCancel(ctx)
		writerDone := make(chan error, 1)
		go func() {
			for {
				select {
				case <-procCtx.Done():
					writerDone <- procCtx.Err()
					return
				case signal := <-session.outbound:
					err := process.Send(procCtx, signal)
					clear(signal)
					if err != nil {
						writerDone <- err
						return
					}
				}
			}
		}()

		type readResult struct {
			frame []byte
			err   error
		}
		readResults := make(chan readResult, 1)
		go func() {
			for {
				frame, err := process.Receive(procCtx)
				select {
				case readResults <- readResult{frame: frame, err: err}:
				case <-procCtx.Done():
					clear(frame)
					return
				}
				if err != nil {
					return
				}
			}
		}()

		procDone := false
		for !procDone {
			select {
			case <-ctx.Done():
				procCancel()
				_ = process.Close()
				return
			case err := <-writerDone:
				if err != nil {
					workerLog("[LINK RECOVERY] Worker writer stopped for session %s: %v", offer.SessionID, err)
					procCancel()
					procDone = true
				}
			case result := <-readResults:
				if result.err != nil {
					workerLog("[LINK RECOVERY] Worker reader stopped for session %s: %v", offer.SessionID, result.err)
					procCancel()
					procDone = true
					break
				}
				response := result.frame
				if !validWorkerResponse(response, offer.SessionID) {
					clear(response)
					procCancel()
					procDone = true
					break
				}
				var envelope Envelope
				_ = json.Unmarshal(response, &envelope)
				if envelope.Type == "session_terminate" {
					var termination struct {
						Reason string `json:"reason"`
					}
					_ = json.Unmarshal(envelope.Payload, &termination)
					workerLog("[LINK HOST] Session terminated by worker: session=%s reason=%s", offer.SessionID, termination.Reason)
					session.markTerminated()
				}
				_ = session.sendFrame(json.RawMessage(response))
				clear(response)
			}
		}

		procCancel()
		_ = process.Close()

		if session.isTerminated() || ctx.Err() != nil {
			workerLog("[LINK HOST] Session %s terminated cleanly, not restarting", offer.SessionID)
			return
		}

		if time.Since(restartWindow) >= 60*time.Second {
			restartWindow = time.Now()
			restarts = 0
		}
		restarts++
		if restarts > 3 {
			workerLog("[LINK RECOVERY] Worker restart limit reached (3 in 60s) for session %s, giving up", offer.SessionID)
			return
		}

		workerLog("[LINK RECOVERY] Initiating recovery restart %d/3 for session %s in 500ms...", restarts, offer.SessionID)
		select {
		case <-ctx.Done():
			return
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func (b *SessionWorkerBroker) route(ctx context.Context, sessionID string, frame []byte) error {
	b.mu.Lock()
	session := b.sessions[sessionID]
	if session == nil {
		b.mu.Unlock()
		return nil // Offers and stale signals may race over independent WSS frames.
	}
	outbound := session.outbound
	b.mu.Unlock()
	queued := append([]byte(nil), frame...)
	select {
	case outbound <- queued:
		return nil
	case <-ctx.Done():
		clear(queued)
		return ctx.Err()
	default:
		clear(queued)
		b.stop(sessionID)
		return errors.New("link agent: worker signal queue limit exceeded")
	}
}

func (b *SessionWorkerBroker) stop(sessionID string) {
	b.mu.Lock()
	session := b.sessions[sessionID]
	if session != nil {
		delete(b.sessions, sessionID)
	}
	b.mu.Unlock()
	if session == nil {
		return
	}
	session.markTerminated()
	session.cancel()
	session.closeProcess()
}

func (b *SessionWorkerBroker) remove(sessionID string, expected *workerSession) {
	b.mu.Lock()
	owned := b.sessions[sessionID] == expected
	if owned {
		delete(b.sessions, sessionID)
	}
	b.mu.Unlock()
	if owned {
		b.stopProcess(expected)
	}
}

func (b *SessionWorkerBroker) stopProcess(session *workerSession) {
	if session == nil {
		return
	}
	session.markTerminated()
	session.cancel()
	session.closeProcess()
}

func sendRejectedAnswer(send func(any) error, sessionID, reason string) error {
	workerLog("[LINK HOST] Session answer rejected: session=%s reason=%s", sessionID, reason)
	answer, err := MarshalSessionAnswer(sessionID, false, reason, "")
	if err != nil {
		return err
	}
	return send(json.RawMessage(answer))
}

func validWorkerResponse(frame []byte, sessionID string) bool {
	if len(frame) == 0 || len(frame) > 512*1024 {
		return false
	}
	var envelope Envelope
	if json.Unmarshal(frame, &envelope) != nil || envelope.SessionID != sessionID {
		return false
	}
	switch envelope.Type {
	case "session_terminate":
		var request struct {
			SessionID string `json:"session_id"`
			Reason    string `json:"reason"`
		}
		if json.Unmarshal(envelope.Payload, &request) != nil || request.SessionID != sessionID {
			return false
		}
		switch request.Reason {
		case "host_local_disconnect",
			"peer_failed",
			"host_media_failed",
			"signaling_failed",
			"tail_lost",
			"host_worker_failed",
			"host_screen_capture_unavailable",
			"host_ready_timeout",
			"host_ui_unavailable",
			"host_consent_denied",
			"number_matching_failed",
			"number_matching_required",
			"invalid_offer",
			"invalid_offer_media",
			"candidate_queue_full",
			"session_ended",
			"user_closed",
			"ended_by_server":
			return true
		default:
			return strings.HasPrefix(request.Reason, "recorder_")
		}
	case "session_answer":
		var answer struct {
			SessionID string `json:"session_id"`
			Accepted  bool   `json:"accepted"`
			SDP       string `json:"sdp"`
		}
		return json.Unmarshal(envelope.Payload, &answer) == nil &&
			answer.SessionID == sessionID &&
			(!answer.Accepted || (answer.SDP != "" && len(answer.SDP) <= maxSessionSDPBytes))
	case "signal":
		var signal struct {
			Candidate json.RawMessage `json:"candidate"`
		}
		return len(envelope.Signal) > 0 && len(envelope.Signal) <= maxSessionICEServersSize &&
			json.Unmarshal(envelope.Signal, &signal) == nil && len(signal.Candidate) > 0 && json.Valid(signal.Candidate)
	default:
		return false
	}
}

// Only Core can choose the recording epoch and committed sequence. A process
// restart may happen within the same lease or after the lease has expired.
func markRecorderRestart(frame []byte) []byte {
	var env map[string]any
	if err := json.Unmarshal(frame, &env); err != nil {
		return frame
	}
	payload, ok := env["payload"].(map[string]any)
	if !ok {
		return frame
	}
	rec, ok := payload["recording"].(map[string]any)
	if !ok {
		return frame
	}
	if rec["enabled"] != true {
		return frame
	}
	rec["refresh_policy"] = true
	updated, err := json.Marshal(env)
	if err != nil {
		return frame
	}
	return updated
}
