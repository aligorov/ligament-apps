package linkagent

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"log"
	"strings"
	"sync"
	"time"
)

var (
	errConsoleInvalidPolicy  = errors.New("console recording: invalid policy")
	errConsoleSessionBusy    = errors.New("console recording: another recording is active")
	errConsoleSessionChanged = errors.New("console recording: active user changed or unavailable")
	errRDPRequestExpired     = errors.New("rdp recording: connection request superseded")
)

// RDSSessionStartPolicy is returned by Core upon rdp_session_start or an explicit console recording request.
type RDSSessionStartPolicy struct {
	WTSSessionID  uint32    `json:"wts_session_id"`
	RDPRequestID  string    `json:"rdp_request_id,omitempty"`
	Username      string    `json:"username"`
	Domain        string    `json:"domain"`
	LogonTime     time.Time `json:"logon_time,omitempty"`
	CaptureKind   string    `json:"capture_kind,omitempty"`
	ExpiresAt     time.Time `json:"expires_at,omitempty"`
	RequesterName string    `json:"requester_name,omitempty"`
	Epoch         int64     `json:"epoch"`
	HighWatermark int64     `json:"high_watermark_seq"`
	EffectiveMode string    `json:"effective_mode"`
	SessionID     string    `json:"session_id"`
	Record        bool      `json:"record"`
	RecorderURL   string    `json:"recorder_url"`
	IngestToken   string    `json:"ingest_token"`
	FailurePolicy string    `json:"failure_policy"`
	TargetFPS     float64   `json:"target_fps"`
	Quality       int       `json:"quality"`
}

type activeRDSSession struct {
	wtsSession      WTSSession
	pendingRequest  string
	captureKind     string
	expiresAt       time.Time
	requesterName   string
	analysisEnabled bool
	coreSessionID   string
	cancel          context.CancelFunc
	captureDone     chan struct{}
	finishOnce      sync.Once
	stopMu          sync.Mutex
	stopReason      string
	recorder        *RecorderClient
	pipeName        string
	startedAt       time.Time
}

func (a *activeRDSSession) stop(reason string) {
	a.stopMu.Lock()
	if a.stopReason == "" {
		a.stopReason = reason
	}
	a.stopMu.Unlock()
	if a.cancel != nil {
		a.cancel()
	}
}

// RDSSupervisor records RDP sessions and explicitly authorized physical-console sessions.
type RDSSupervisor struct {
	spooler      *DiskSpooler
	sendToCore   func(any) error
	logger       *log.Logger
	mu           sync.RWMutex
	sessions     map[uint32]*activeRDSSession
	autoRecord   bool
	defaultFPS   float64
	defaultQual  int
	failPolicy   string
	spoolBaseDir string
}

func NewRDSSupervisor(spoolBaseDir string, sendToCore func(any) error, logger *log.Logger) (*RDSSupervisor, error) {
	spooler, err := NewDiskSpooler(spoolBaseDir, 5*1024*1024*1024)
	if err != nil {
		return nil, fmt.Errorf("rds supervisor: init spooler: %w", err)
	}
	return &RDSSupervisor{spooler: spooler, sendToCore: sendToCore, logger: logger,
		sessions: make(map[uint32]*activeRDSSession), autoRecord: true, defaultFPS: 1,
		defaultQual: 65, failPolicy: "resilient", spoolBaseDir: spoolBaseDir}, nil
}

func (s *RDSSupervisor) logf(format string, args ...any) {
	if s != nil && s.logger != nil {
		s.logger.Printf(format, args...)
	}
}

// WTSSendMessageW returns a delivery result separately from the dialog reply.
// Only a synchronous IDYES permits the worker to start.
func rdpConfirmationFailure(delivered bool, reply uint32) string {
	if !delivered {
		return "rdp_consent_unavailable"
	}
	switch reply {
	case 6: // IDYES
		return ""
	case 7: // IDNO
		return "rdp_consent_declined"
	case 32000: // IDTIMEOUT
		return "rdp_consent_timeout"
	default:
		return "rdp_consent_unconfirmed"
	}
}

func incompleteRecording(reason string) bool {
	switch reason {
	case "recording_declined", "rdp_consent_declined", "rdp_consent_timeout", "rdp_consent_unavailable",
		"rdp_consent_unconfirmed", "capture_unavailable", "indicator_unavailable", "recording_revoked":
		return true
	}
	return false
}

func retryRDPAfterUnlock(reason string) bool {
	switch reason {
	case "rdp_consent_timeout", "rdp_consent_unavailable", "capture_unavailable", "indicator_unavailable":
		return true
	}
	return false
}

func (s *RDSSupervisor) finishRecording(ctx context.Context, sess *activeRDSSession, reason string) bool {
	if sess.recorder == nil {
		return true
	}
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	status := "completed"
	if incompleteRecording(reason) {
		status = "incomplete"
	}
	for {
		if err := sess.recorder.Complete(ctx, status, reason); err == nil {
			return true
		}
		select {
		case <-ctx.Done():
			s.logf("[RECORDER] completion unconfirmed: session=%s", sess.coreSessionID)
			return false
		case <-ticker.C:
		}
	}
}

// completeSession waits until the capture process and its flush loop have stopped.
// The single finalizer prevents a late frame from being queued after Complete.
func (s *RDSSupervisor) completeSession(id uint32, sess *activeRDSSession, reason string) {
	sess.finishOnce.Do(func() {
		sess.stop(reason)
		if sess.captureDone != nil {
			<-sess.captureDone
		}
		sess.stopMu.Lock()
		reason = sess.stopReason
		sess.stopMu.Unlock()
		s.mu.Lock()
		if s.sessions[id] == sess {
			if sess.captureKind == "console" || reason == "session_locked" || reason == "display_changed" {
				delete(s.sessions, id)
			} else {
				// Do not repeat RDP consent prompts on every telemetry poll.
				s.sessions[id] = &activeRDSSession{wtsSession: sess.wtsSession, stopReason: reason}
			}
		}
		s.mu.Unlock()
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		confirmed := s.finishRecording(ctx, sess, reason)
		cancel()
		if incompleteRecording(reason) {
			confirmed = false
		}
		if s.sendToCore != nil {
			event := "rdp_session_end"
			if sess.captureKind == "console" {
				event = "console_recording_end"
			}
			_ = s.sendToCore(map[string]any{"type": event, "wts_session_id": id,
				"session_id": sess.coreSessionID, "reason": reason, "recording_confirmed": confirmed})
		}
	})
}

func (s *RDSSupervisor) HandleSessionLogon(session WTSSession) {
	if !session.IsRDP || s.sendToCore == nil || recordingSessionState(session, session) != "" {
		return
	}
	// Logon, RemoteConnect and polling can all see the same desktop before
	// Core answers. Reserve one request. An excluded host may receive no ACK.
	s.mu.Lock()
	current := s.sessions[session.SessionID]
	if current != nil && (current.pendingRequest == "" || time.Now().Before(current.expiresAt)) {
		s.mu.Unlock()
		return
	}
	pending := &activeRDSSession{wtsSession: session, pendingRequest: rand.Text(), expiresAt: time.Now().Add(30 * time.Second)}
	s.sessions[session.SessionID] = pending
	s.mu.Unlock()
	if err := s.sendToCore(map[string]any{"type": "rdp_session_start", "wts_session_id": session.SessionID,
		"rdp_request_id": pending.pendingRequest, "username": session.Username, "domain": session.Domain,
		"client_ip": session.ClientIP, "client_name": session.ClientName, "protocol_type": session.ProtocolType}); err != nil {
		s.mu.Lock()
		if s.sessions[session.SessionID] == pending {
			delete(s.sessions, session.SessionID)
		}
		s.mu.Unlock()
	}
}

func consoleSessionMatches(expected, actual WTSSession) bool {
	return !expected.IsRDP && recordingSessionState(expected, actual) == ""
}

func recordingSessionState(expected, actual WTSSession) string {
	if actual.SessionID == 0 || !actual.IsActive || actual.State != WTSActive {
		return "session_inactive"
	}
	protocol := WTSProtocolConsole
	if expected.IsRDP {
		protocol = WTSProtocolRDP
	}
	if actual.SessionID != expected.SessionID || actual.IsRDP != expected.IsRDP ||
		actual.IsConsole == actual.IsRDP || actual.ProtocolType != protocol ||
		actual.Username == "" || !strings.EqualFold(actual.Username, expected.Username) ||
		!strings.EqualFold(actual.Domain, expected.Domain) || expected.LogonTime.IsZero() || !actual.LogonTime.Equal(expected.LogonTime) {
		return "session_changed"
	}
	if actual.IsLocked {
		return "session_locked"
	}
	return ""
}

func (s *RDSSupervisor) SyncActiveSessions(sessions []WTSSession) {
	byID := make(map[uint32]WTSSession, len(sessions))
	for _, sess := range sessions {
		byID[sess.SessionID] = sess
	}
	s.mu.Lock()
	var stops []*activeRDSSession
	for id, active := range s.sessions {
		actual, exists := byID[id]
		live := exists && actual.IsRDP && actual.State == WTSActive && actual.Username != ""
		if active.captureKind == "console" {
			live = exists && consoleSessionMatches(active.wtsSession, actual) && time.Now().Before(active.expiresAt)
		} else if live && actual.IsLocked {
			// A lock may clear a failed RDP attempt, never an explicit refusal.
			live = active.coreSessionID == "" && active.pendingRequest == "" && !retryRDPAfterUnlock(active.stopReason)
		} else if live {
			// WTS numbers can be reused even if a disconnect event was lost.
			live = recordingSessionState(active.wtsSession, actual) == ""
		}
		if !live {
			delete(s.sessions, id)
			stops = append(stops, active)
		}
	}
	s.mu.Unlock()
	for _, active := range stops {
		id := active.wtsSession.SessionID
		if active.coreSessionID == "" {
			continue
		}
		reason := recordingSessionState(active.wtsSession, byID[id])
		if reason == "" {
			reason = "duration_elapsed"
		}
		s.completeSession(id, active, reason)
	}
	for _, sess := range sessions {
		s.HandleSessionLogon(sess)
	}
}

// Cancel immediately on lock, even between samples. The capture loop
// finalizes its own segment. Keep any previous RDP refusal in place.
func (s *RDSSupervisor) HandleSessionLock(sessionID uint32) {
	s.mu.Lock()
	active := s.sessions[sessionID]
	if active != nil && active.coreSessionID == "" && (active.pendingRequest != "" || retryRDPAfterUnlock(active.stopReason)) {
		delete(s.sessions, sessionID)
	}
	s.mu.Unlock()
	if active != nil && active.coreSessionID != "" {
		active.stop("session_locked")
	}
}

func (s *RDSSupervisor) HandleSessionLogoff(sessionID uint32, reason string) {
	s.mu.Lock()
	sess := s.sessions[sessionID]
	delete(s.sessions, sessionID)
	s.mu.Unlock()
	if sess != nil && sess.coreSessionID != "" {
		s.completeSession(sessionID, sess, reason)
	}
}

// StopConsoleRecording refuses to stop a newer recording that reused the WTS number.
func (s *RDSSupervisor) StopConsoleRecording(id uint32, sessionID, reason string) bool {
	s.mu.Lock()
	sess := s.sessions[id]
	if sess == nil || sess.captureKind != "console" || sess.coreSessionID != sessionID {
		s.mu.Unlock()
		return false
	}
	delete(s.sessions, id)
	s.mu.Unlock()
	s.completeSession(id, sess, reason)
	return true
}

func (s *RDSSupervisor) StopConsoleRecordingBySession(sessionID, reason string) bool {
	s.mu.RLock()
	var target uint32
	for id, session := range s.sessions {
		if session.captureKind == "console" && session.coreSessionID == sessionID {
			target = id
			break
		}
	}
	s.mu.RUnlock()
	return target != 0 && s.StopConsoleRecording(target, sessionID, reason)
}

func (s *RDSSupervisor) ApplySessionPolicy(ctx context.Context, policy RDSSessionStartPolicy) error {
	if !policy.Record || policy.IngestToken == "" || policy.RecorderURL == "" {
		return nil
	}
	expected := WTSSession{SessionID: policy.WTSSessionID, Username: policy.Username, Domain: policy.Domain, LogonTime: policy.LogonTime}
	if policy.CaptureKind == "console" {
		if !validUUID(policy.SessionID) || policy.WTSSessionID == 0 || strings.TrimSpace(policy.Username) == "" ||
			policy.Epoch < 1 || policy.HighWatermark < 0 || policy.LogonTime.IsZero() || policy.ExpiresAt.IsZero() ||
			len(policy.Username) > 256 || len(policy.Domain) > 256 || len(policy.RequesterName) > 512 ||
			strings.ContainsRune(policy.Username+policy.Domain+policy.RequesterName, 0) ||
			!time.Now().Before(policy.ExpiresAt) || time.Until(policy.ExpiresAt) > time.Hour+time.Minute {
			return errConsoleInvalidPolicy
		}
		all, err := EnumerateAllWTSSessions()
		if err != nil {
			return fmt.Errorf("console recording: enumerate sessions: %w", err)
		}
		var matched bool
		for _, session := range all {
			if consoleSessionMatches(expected, session) {
				expected, matched = session, true
				break
			}
		}
		if !matched {
			return errConsoleSessionChanged
		}
	} else if policy.CaptureKind != "" && policy.CaptureKind != "rdp" {
		return errors.New("recording: unsupported capture kind")
	}
	s.mu.RLock()
	previous := s.sessions[policy.WTSSessionID]
	s.mu.RUnlock()
	if policy.CaptureKind != "console" {
		if previous != nil && previous.coreSessionID == policy.SessionID && policy.SessionID != "" {
			return nil
		}
		// An older Core does not echo the request ID. In either case bind
		// confirmation to the desktop observed when the request was sent.
		if previous == nil || previous.pendingRequest == "" || !time.Now().Before(previous.expiresAt) ||
			policy.RDPRequestID != "" && policy.RDPRequestID != previous.pendingRequest ||
			!strings.EqualFold(policy.Username, previous.wtsSession.Username) ||
			!strings.EqualFold(policy.Domain, previous.wtsSession.Domain) {
			return errRDPRequestExpired
		}
		expected = previous.wtsSession
	} else if previous != nil {
		if previous.coreSessionID != policy.SessionID {
			return errConsoleSessionBusy
		}
		return nil
	}
	fps, quality, failure := policy.TargetFPS, policy.Quality, policy.FailurePolicy
	if fps <= 0 || fps > 5 {
		fps = s.defaultFPS
	}
	if quality <= 0 || quality > 100 {
		quality = s.defaultQual
	}
	if failure == "" {
		failure = s.failPolicy
	}
	recorder, err := NewRecorderClient(RecorderClientConfig{SessionID: policy.SessionID,
		Epoch: policy.Epoch, HighWatermark: policy.HighWatermark, IngestURL: policy.RecorderURL,
		IngestToken: policy.IngestToken, FailurePolicy: failure, Spooler: s.spooler})
	if err != nil {
		return fmt.Errorf("rds supervisor: init recorder client: %w", err)
	}
	var captureCtx context.Context
	var cancel context.CancelFunc
	if policy.CaptureKind == "console" {
		captureCtx, cancel = context.WithDeadline(ctx, policy.ExpiresAt)
	} else {
		captureCtx, cancel = context.WithCancel(ctx)
	}
	active := &activeRDSSession{wtsSession: expected, captureKind: policy.CaptureKind, expiresAt: policy.ExpiresAt,
		requesterName: policy.RequesterName, analysisEnabled: policy.EffectiveMode == "record+AI",
		coreSessionID: policy.SessionID, cancel: cancel, captureDone: make(chan struct{}), recorder: recorder, startedAt: time.Now().UTC()}
	s.mu.Lock()
	if current := s.sessions[policy.WTSSessionID]; current != previous {
		s.mu.Unlock()
		cancel()
		if current != nil && current.coreSessionID == policy.SessionID {
			return nil
		}
		return errConsoleSessionBusy
	}
	s.sessions[policy.WTSSessionID] = active
	s.mu.Unlock()
	go func() {
		reason := s.runSessionRecording(captureCtx, policy.WTSSessionID, active, fps, quality)
		if errors.Is(captureCtx.Err(), context.DeadlineExceeded) {
			reason = "duration_elapsed"
		} else if errors.Is(captureCtx.Err(), context.Canceled) {
			reason = "service_shutdown"
		}
		close(active.captureDone)
		s.completeSession(policy.WTSSessionID, active, reason)
	}()
	return nil
}

func (s *RDSSupervisor) StopAll(reason string) {
	s.mu.Lock()
	active := s.sessions
	s.sessions = make(map[uint32]*activeRDSSession)
	s.mu.Unlock()
	for _, session := range active {
		session.stop(reason)
	}
	for id, session := range active {
		if session.coreSessionID != "" {
			s.completeSession(id, session, reason)
		}
	}
}
