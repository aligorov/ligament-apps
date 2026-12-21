package linkagent

import (
	"context"
	"encoding/json"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestConsoleSessionIdentityRequiresActiveSameLogon(t *testing.T) {
	at := time.Now().UTC().Truncate(time.Second)
	expected := WTSSession{SessionID: 7, Username: "alice", Domain: "CORP", LogonTime: at}
	good := expected
	good.IsConsole, good.IsActive, good.ProtocolType, good.State = true, true, WTSProtocolConsole, WTSActive
	if !consoleSessionMatches(expected, good) {
		t.Fatal("matching active console refused")
	}
	for name, change := range map[string]func(*WTSSession){
		"locked":        func(s *WTSSession) { s.IsLocked = true },
		"disconnected":  func(s *WTSSession) { s.IsActive = false },
		"wrong state":   func(s *WTSSession) { s.State = WTSDisconnected },
		"other user":    func(s *WTSSession) { s.Username = "bob" },
		"other domain":  func(s *WTSSession) { s.Domain = "OTHER" },
		"reused logon":  func(s *WTSSession) { s.LogonTime = at.Add(time.Minute) },
		"missing logon": func(s *WTSSession) { s.LogonTime = time.Time{} },
		"other ID":      func(s *WTSSession) { s.SessionID++ },
		"rdp":           func(s *WTSSession) { s.IsRDP = true },
		"nonconsole":    func(s *WTSSession) { s.IsConsole = false },
	} {
		t.Run(name, func(t *testing.T) {
			candidate := good
			change(&candidate)
			if consoleSessionMatches(expected, candidate) {
				t.Fatal("changed desktop accepted")
			}
		})
	}
}

func TestConsoleLockCancelsOnlyTheCurrentCapture(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	current := &activeRDSSession{coreSessionID: "current", cancel: cancel}
	declined := &activeRDSSession{stopReason: "recording_declined"}
	s := RDSSupervisor{sessions: map[uint32]*activeRDSSession{8: current, 9: declined}}
	s.HandleSessionLock(9)
	s.HandleSessionLock(10)
	if ctx.Err() != nil || declined.stopReason != "recording_declined" || s.sessions[9] != declined {
		t.Fatal("lock changed another session or cleared a refusal")
	}
	s.HandleSessionLock(8)
	if ctx.Err() == nil || current.stopReason != "session_locked" {
		t.Fatal("lock left the capture running")
	}
}

func TestRDPResumeRequiresActiveLogonAndNewApproval(t *testing.T) {
	rdp := WTSSession{SessionID: 8, Username: "alice", Domain: "CORP", LogonTime: time.Now(), IsRDP: true, IsActive: true, ProtocolType: WTSProtocolRDP}
	if recordingSessionState(rdp, rdp) != "" {
		t.Fatal("active RDP logon rejected")
	}
	locked := rdp
	locked.IsLocked = true
	if recordingSessionState(rdp, locked) != "session_locked" {
		t.Fatal("locked RDP desktop accepted")
	}
	for _, cause := range []string{"user_stopped", "recording_declined", "recording_revoked", "indicator_unavailable", "capture_unavailable"} {
		t.Run(cause, func(t *testing.T) {
			requests := 0
			s := RDSSupervisor{sessions: make(map[uint32]*activeRDSSession), sendToCore: func(raw any) error {
				if raw.(map[string]any)["type"] == "rdp_session_start" {
					requests++
				}
				return nil
			}}
			s.sessions[8] = &activeRDSSession{wtsSession: rdp, stopReason: cause}
			s.SyncActiveSessions([]WTSSession{rdp})
			s.SyncActiveSessions([]WTSSession{locked})
			if requests != 0 {
				t.Fatal("repeated prompt before unlock")
			}
			s.SyncActiveSessions([]WTSSession{rdp})
			want := 0
			if cause == "indicator_unavailable" || cause == "capture_unavailable" {
				want = 1
			}
			if requests != want || s.sessions[8] != nil && s.sessions[8].coreSessionID != "" {
				t.Fatal("unexpected RDP state after unlock", requests)
			}
		})
	}
}

func TestConsoleStartRejectsInvalidOrStalePolicies(t *testing.T) {
	supervisor, err := NewRDSSupervisor(t.TempDir(), nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	base := RDSSessionStartPolicy{WTSSessionID: 7, SessionID: "11111111-1111-4111-8111-111111111111", Username: "alice", CaptureKind: "console",
		Record: true, RecorderURL: "https://core.test/api/v1/link/sessions/test/recorder/batch", IngestToken: "test", Epoch: 1, LogonTime: time.Now().Add(-time.Hour), ExpiresAt: time.Now().Add(time.Minute)}
	for _, change := range []func(*RDSSessionStartPolicy){
		func(p *RDSSessionStartPolicy) { p.LogonTime = time.Time{} },
		func(p *RDSSessionStartPolicy) { p.ExpiresAt = time.Now().Add(-time.Second) },
		func(p *RDSSessionStartPolicy) { p.ExpiresAt = time.Time{} },
		func(p *RDSSessionStartPolicy) { p.ExpiresAt = time.Now().Add(2 * time.Hour) },
		func(p *RDSSessionStartPolicy) { p.SessionID = "invalid" },
		func(p *RDSSessionStartPolicy) { p.WTSSessionID = 0 },
		func(p *RDSSessionStartPolicy) { p.Username = "" },
		func(p *RDSSessionStartPolicy) { p.RequesterName = "name\x00invalid" },
		func(p *RDSSessionStartPolicy) { p.HighWatermark = -1 },
	} {
		candidate := base
		change(&candidate)
		if err := supervisor.ApplySessionPolicy(t.Context(), candidate); err == nil {
			t.Fatalf("invalid policy accepted: %+v", candidate)
		}
	}
}

func TestConsoleStopIsBoundToRecordingAndWTS(t *testing.T) {
	var canceled atomic.Bool
	var reported atomic.Int32
	supervisor, err := NewRDSSupervisor(t.TempDir(), func(raw any) error {
		event := raw.(map[string]any)
		if event["type"] != "console_recording_end" || event["session_id"] != "recording" {
			t.Errorf("wrong end event: %+v", event)
		}
		reported.Add(1)
		return nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	supervisor.sessions[7] = &activeRDSSession{captureKind: "console", coreSessionID: "recording", cancel: func() { canceled.Store(true) }}
	if supervisor.StopConsoleRecording(8, "recording", "wrong") || supervisor.StopConsoleRecording(7, "other", "wrong") {
		t.Fatal("unrelated stop accepted")
	}
	if canceled.Load() || reported.Load() != 0 {
		t.Fatal("unrelated stop canceled capture")
	}
	if !supervisor.StopConsoleRecordingBySession("recording", "admin_stopped") || !canceled.Load() || reported.Load() != 1 {
		t.Fatal("matching stop not completed")
	}
	if supervisor.StopConsoleRecordingBySession("recording", "repeat") || reported.Load() != 1 {
		t.Fatal("stop repeated completion")
	}
}

func TestConsoleBrokerRejectsExternalDestinationAndMissingSupervisor(t *testing.T) {
	broker := NewSessionWorkerBroker(nil)
	broker.SetServerURL("https://core.test")
	id := "11111111-1111-4111-8111-111111111111"
	for _, endpoint := range []string{"https://other.test/batch", "/api/v1/link/sessions/" + id + "/recorder/batch"} {
		policy := RDSSessionStartPolicy{SessionID: id, WTSSessionID: 7, CaptureKind: "console", Record: true, IngestToken: "secret", RecorderURL: endpoint}
		raw, _ := json.Marshal(policy)
		frame, _ := json.Marshal(Envelope{Type: "console_recording_start", Payload: raw})
		var response map[string]any
		if err := broker.Handler(context.Background(), frame, func(message any) error { response = message.(map[string]any); return nil }); err != nil {
			t.Fatal(err)
		}
		if response["type"] != "console_recording_end" || response["recording_confirmed"] != false || response["session_id"] != id {
			t.Fatalf("no negative reply: %+v", response)
		}
		out, _ := json.Marshal(response)
		if strings.Contains(string(out), "secret") {
			t.Fatal("token leaked")
		}
	}
}
