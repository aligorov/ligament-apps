//go:build !windows

package linkagent

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestExplicitConsoleLifecycleAndDeadline(t *testing.T) {
	original := enumerateAllWTSSessions
	t.Cleanup(func() { enumerateAllWTSSessions = original })
	user := WTSSession{SessionID: 7, Username: "alice", Domain: "CORP", LogonTime: time.Now().UTC(), IsConsole: true, IsActive: true, State: WTSActive}
	enumerateAllWTSSessions = func() ([]WTSSession, error) { return []WTSSession{user}, nil }
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer server.Close()
	ended := make(chan map[string]any, 4)
	supervisor, err := NewRDSSupervisor(t.TempDir(), func(raw any) error { ended <- raw.(map[string]any); return nil }, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { supervisor.StopAll("test_cleanup") })
	supervisor.HandleSessionLogon(user)
	supervisor.SyncActiveSessions([]WTSSession{user})
	if len(ended) != 0 || len(supervisor.sessions) != 0 {
		t.Fatal("console started automatically")
	}
	policy := RDSSessionStartPolicy{CaptureKind: "console", WTSSessionID: 7, Username: user.Username, Domain: user.Domain, LogonTime: user.LogonTime,
		SessionID: "11111111-1111-4111-8111-111111111111", Record: true, RecorderURL: server.URL + "/batch", IngestToken: "test", Epoch: 1, ExpiresAt: time.Now().Add(time.Minute)}
	if err := supervisor.ApplySessionPolicy(t.Context(), policy); err != nil {
		t.Fatal(err)
	}
	supervisor.SyncActiveSessions([]WTSSession{user})
	supervisor.mu.RLock()
	active := supervisor.sessions[7]
	supervisor.mu.RUnlock()
	if active == nil {
		t.Fatal("sync stopped authorized console")
	}
	if err := supervisor.ApplySessionPolicy(t.Context(), policy); err != nil {
		t.Fatal("duplicate policy not idempotent", err)
	}
	other := policy
	other.SessionID = "22222222-2222-4222-8222-222222222222"
	if err := supervisor.ApplySessionPolicy(t.Context(), other); err == nil {
		t.Fatal("replaced a recording")
	}
	locked := user
	locked.IsLocked = true
	supervisor.SyncActiveSessions([]WTSSession{locked})
	select {
	case event := <-ended:
		if event["type"] != "console_recording_end" || event["reason"] != "session_locked" {
			t.Fatal(event)
		}
	case <-time.After(time.Second):
		t.Fatal("locked console did not stop")
	}
	policy.SessionID = other.SessionID
	enumerateAllWTSSessions = func() ([]WTSSession, error) { return []WTSSession{locked}, nil }
	if err := supervisor.ApplySessionPolicy(t.Context(), policy); err != errConsoleSessionChanged {
		t.Fatal("new capture admitted while locked", err)
	}
	otherLogin := user
	otherLogin.LogonTime = user.LogonTime.Add(time.Minute)
	enumerateAllWTSSessions = func() ([]WTSSession, error) { return []WTSSession{otherLogin}, nil }
	if err := supervisor.ApplySessionPolicy(t.Context(), policy); err != errConsoleSessionChanged {
		t.Fatal("resumed after the WTS id was reused", err)
	}
	enumerateAllWTSSessions = func() ([]WTSSession, error) { return []WTSSession{user}, nil }
	policy.ExpiresAt = time.Now().Add(80 * time.Millisecond)
	if err := supervisor.ApplySessionPolicy(t.Context(), policy); err != nil {
		t.Fatal(err)
	}
	select {
	case event := <-ended:
		if event["reason"] != "duration_elapsed" {
			t.Fatal(event)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("deadline did not stop capture")
	}
}

func TestConsoleCompletionWaitsForCaptureBeforeFinalACK(t *testing.T) {
	var completed atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		completed.Store(true)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}))
	defer server.Close()
	supervisor, err := NewRDSSupervisor(t.TempDir(), nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	client, err := NewRecorderClient(RecorderClientConfig{SessionID: "test", IngestURL: server.URL + "/batch"})
	if err != nil {
		t.Fatal(err)
	}
	captureDone := make(chan struct{})
	ctx, cancel := context.WithCancel(t.Context())
	sess := &activeRDSSession{captureKind: "console", coreSessionID: "test", recorder: client, cancel: cancel, captureDone: captureDone}
	supervisor.sessions[7] = sess
	stopped := make(chan struct{})
	go func() { supervisor.StopConsoleRecording(7, "test", "admin_stopped"); close(stopped) }()
	<-ctx.Done()
	if completed.Load() {
		t.Fatal("Complete sent while capture still running")
	}
	close(captureDone)
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("completion did not finish")
	}
	if !completed.Load() {
		t.Fatal("Complete not sent after capture stopped")
	}
}
