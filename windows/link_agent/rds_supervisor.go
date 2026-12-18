package linkagent

import (
	"context"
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
)

// RDSSessionStartPolicy is returned by Core upon rdp_session_start or an explicit console recording request.
type RDSSessionStartPolicy struct {
	WTSSessionID  uint32    `json:"wts_session_id"`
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

func (s *RDSSupervisor) finishRecording(ctx context.Context, sess *activeRDSSession, reason string) bool {
	if sess.recorder == nil {
		return true
	}
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	status := "completed"
	if reason == "recording_declined" || reason == "capture_unavailable" || reason == "indicator_unavailable" || reason == "recording_revoked" {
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
			if sess.captureKind == "console" {
				delete(s.sessions, id)
			} else {
				// Do not ask a declined RDP user again until a real logoff.
				s.sessions[id] = &activeRDSSession{wtsSession: sess.wtsSession}
			}
		}
		s.mu.Unlock()
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		confirmed := s.finishRecording(ctx, sess, reason)
		cancel()
		if reason == "recording_declined" || reason == "capture_unavailable" || reason == "indicator_unavailable" || reason == "recording_revoked" {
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
	if !session.IsRDP || !session.IsActive || session.Username == "" {
		return
	}
	s.mu.RLock()
	_, exists := s.sessions[session.SessionID]
	s.mu.RUnlock()
	if exists {
		return
	}
	if s.sendToCore != nil {
		_ = s.sendToCore(map[string]any{"type": "rdp_session_start", "wts_session_id": session.SessionID,
			"username": session.Username, "domain": session.Domain, "client_ip": session.ClientIP,
			"client_name": session.ClientName, "protocol_type": session.ProtocolType})
	}
}

func consoleSessionMatches(expected, actual WTSSession) bool {
	return actual.SessionID == expected.SessionID && actual.SessionID != 0 && actual.IsConsole &&
		!actual.IsRDP && actual.ProtocolType == WTSProtocolConsole && actual.IsActive &&
		actual.State == WTSActive && !actual.IsLocked && actual.Username != "" &&
		strings.EqualFold(actual.Username, expected.Username) && strings.EqualFold(actual.Domain, expected.Domain) &&
		(expected.LogonTime.IsZero() || (!actual.LogonTime.IsZero() && actual.LogonTime.Equal(expected.LogonTime)))
}

func (s *RDSSupervisor) SyncActiveSessions(sessions []WTSSession) {
	byID := make(map[uint32]WTSSession, len(sessions))
	for _, sess := range sessions {
		byID[sess.SessionID] = sess
		if sess.IsRDP && sess.State == WTSActive && sess.Username != "" {
			s.HandleSessionLogon(sess)
		}
	}
	s.mu.RLock()
	var stops []uint32
	for id, active := range s.sessions {
		actual, exists := byID[id]
		live := exists && actual.IsRDP && actual.State == WTSActive && actual.Username != ""
		if active.captureKind == "console" {
			live = exists && consoleSessionMatches(active.wtsSession, actual) && time.Now().Before(active.expiresAt)
		}
		if !live {
			stops = append(stops, id)
		}
	}
	s.mu.RUnlock()
	for _, id := range stops {
		s.HandleSessionLogoff(id, "session_inactive")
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
			policy.Epoch < 1 || policy.HighWatermark < 0 || policy.ExpiresAt.IsZero() ||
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
	if previous != nil {
		if policy.CaptureKind == "console" && previous.coreSessionID != policy.SessionID {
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
	if s.sessions[policy.WTSSessionID] != nil {
		s.mu.Unlock()
		cancel()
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
