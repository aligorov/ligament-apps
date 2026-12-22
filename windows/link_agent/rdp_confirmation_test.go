package linkagent

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestRDPConfirmationRequiresExplicitYes(t *testing.T) {
	for _, tc := range []struct {
		delivered bool
		response  uint32
		want      string
	}{
		{true, 6, ""},
		{true, 7, "rdp_consent_declined"},
		{true, 32000, "rdp_consent_timeout"},
		{false, 0, "rdp_consent_unavailable"},
		{false, 6, "rdp_consent_unavailable"},
		{true, 32001, "rdp_consent_unconfirmed"},
		{true, 0, "rdp_consent_unconfirmed"},
		{true, 2, "rdp_consent_unconfirmed"},
	} {
		if got := rdpConfirmationFailure(tc.delivered, tc.response); got != tc.want {
			t.Errorf("delivered=%t response=%d: got %q, want %q", tc.delivered, tc.response, got, tc.want)
		}
	}
}

func TestRDPReusedWTSNumberRequiresNewRequest(t *testing.T) {
	first := WTSSession{SessionID: 8, Username: "alice", Domain: "CORP", LogonTime: time.Now(), IsRDP: true, IsActive: true, ProtocolType: WTSProtocolRDP}
	for _, pending := range []bool{false, true} {
		for _, change := range []string{"username", "logon", "domain"} {
			next := first
			switch change {
			case "username":
				next.Username = "bob"
			case "domain":
				next.Domain = "BRANCH"
			case "logon":
				next.LogonTime = first.LogonTime.Add(time.Minute)
			}
			old := &activeRDSSession{wtsSession: first, stopReason: "rdp_consent_declined"}
			if pending {
				old.pendingRequest, old.stopReason, old.expiresAt = "old", "", time.Now().Add(time.Second*30)
			}
			var requests int
			s := RDSSupervisor{sessions: map[uint32]*activeRDSSession{8: old}, sendToCore: func(msg any) error {
				requests++
				return nil
			}}
			s.SyncActiveSessions([]WTSSession{first})
			if requests != 0 {
				t.Fatal("duplicate prompt for the same logon")
			}
			s.SyncActiveSessions([]WTSSession{next})
			s.SyncActiveSessions([]WTSSession{next})
			if requests != 1 || s.sessions[8] == old || s.sessions[8].wtsSession != next {
				t.Errorf("WTS change=%s pending=%v: got %d new requests, want one", change, pending, requests)
			}
		}
	}
}

func TestRDPFailedOrExpiredRequestCanRetry(t *testing.T) {
	rdp := WTSSession{SessionID: 8, Username: "alice", LogonTime: time.Now(), IsRDP: true, IsActive: true, ProtocolType: WTSProtocolRDP}
	var requests []string
	s := RDSSupervisor{sessions: make(map[uint32]*activeRDSSession), sendToCore: func(raw any) error {
		requests = append(requests, raw.(map[string]any)["rdp_request_id"].(string))
		if len(requests) == 1 {
			return errors.New("connection lost")
		}
		return nil
	}}
	s.HandleSessionLogon(rdp)
	if s.sessions[8] != nil {
		t.Fatal("failed send blocked retry")
	}
	s.SyncActiveSessions([]WTSSession{rdp})
	s.sessions[8].expiresAt = time.Now().Add(-time.Second)
	p := RDSSessionStartPolicy{WTSSessionID: 8, RDPRequestID: requests[1], Username: "alice", SessionID: "expired", Record: true, RecorderURL: "https://core.test/batch", IngestToken: "test"}
	if err := s.ApplySessionPolicy(t.Context(), p); !errors.Is(err, errRDPRequestExpired) {
		t.Fatalf("expired request accepted: %v", err)
	}
	s.SyncActiveSessions([]WTSSession{rdp})
	s.SyncActiveSessions([]WTSSession{rdp})
	if len(requests) != 3 || requests[2] == requests[1] || s.sessions[8].pendingRequest != requests[2] {
		t.Fatal("retry must replace the expired request once")
	}
}

func TestRDPConnectionRequestsAreCoalescedUntilPolicyArrives(t *testing.T) {
	rdp := WTSSession{SessionID: 3, Username: "alice", IsRDP: true, IsActive: true, ProtocolType: WTSProtocolRDP, LogonTime: time.Now()}
	var requests []map[string]any
	s := RDSSupervisor{sessions: make(map[uint32]*activeRDSSession), sendToCore: func(raw any) error {
		requests = append(requests, raw.(map[string]any))
		return nil
	}}
	// RemoteConnect, Logon and the telemetry tick can precede the same policy.
	s.HandleSessionLogon(rdp)
	s.HandleSessionLogon(rdp)
	s.SyncActiveSessions([]WTSSession{rdp})
	if len(requests) != 1 {
		t.Fatalf("created %d attempts for one RDP connection", len(requests))
	}
	first, _ := requests[0]["rdp_request_id"].(string)
	s.HandleSessionLogoff(3, "remote_disconnect")
	s.HandleSessionLogon(rdp)
	if len(requests) != 2 || first == "" || first == requests[1]["rdp_request_id"] {
		t.Fatal("missing fresh request on reconnect")
	}
	policy := RDSSessionStartPolicy{WTSSessionID: 3, Username: "alice", SessionID: "stale", IngestToken: "test", RecorderURL: "http://localhost/batch", Record: true}
	raw, _ := json.Marshal(map[string]string{"rdp_request_id": first})
	if err := json.Unmarshal(raw, &policy); err != nil {
		t.Fatal(err)
	}
	if err := s.ApplySessionPolicy(t.Context(), policy); err == nil || s.sessions[3].coreSessionID != "" {
		t.Fatal("stale policy took over the new connection")
	}
}

func TestRDPWorkerRejectsStaleAndMisroutedCommands(t *testing.T) {
	broker := NewSessionWorkerBroker(nil)
	command := RDSSessionStartPolicy{WTSSessionID: 8, Username: "alice", RDPRequestID: "previous",
		SessionID: "9d02cfbd-bb80-428b-84e2-0010840dfab6", Record: true, IngestToken: "test", RecorderURL: "https://core.test/batch"}
	ends := make(chan map[string]any, 3)
	send := func(raw any) error { ends <- raw.(map[string]any); return nil }
	check := func(want string) {
		t.Helper()
		msg, _ := json.Marshal(map[string]any{"type": "rdp_session_start_ack", "payload": command})
		if err := broker.Handler(t.Context(), msg, send); err != nil {
			t.Fatal(err)
		}
		select {
		case end := <-ends:
			if end["type"] != "rdp_session_end" || end["session_id"] != command.SessionID || end["wts_session_id"] != command.WTSSessionID ||
				end["reason"] != want || end["recording_confirmed"] != false {
				t.Fatalf("incorrect rejection: %+v", end)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("Core was not told about %s", want)
		}
	}
	check("capture_unavailable")
	current := &activeRDSSession{pendingRequest: "current", expiresAt: time.Now().Add(time.Minute), wtsSession: WTSSession{SessionID: 8, Username: "alice"}}
	supervisor := &RDSSupervisor{sessions: map[uint32]*activeRDSSession{8: current}}
	broker.SetRDSSupervisor(supervisor)
	check("rdp_request_expired")
	command.CaptureKind = "console"
	check("invalid_policy")
	if supervisor.sessions[8] != current {
		t.Fatal("rejected command displaced the pending request")
	}
}

func TestRDPUnstartedSessionPreservesReasonAndRequiresFreshRequest(t *testing.T) {
	for _, reason := range []string{"rdp_consent_declined", "rdp_consent_timeout", "rdp_consent_unavailable", "rdp_consent_unconfirmed", "recording_declined"} {
		t.Run(reason, func(t *testing.T) {
			endpoint := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var body struct{ Status, Reason string }
				if r.URL.Path != "/complete" || json.NewDecoder(r.Body).Decode(&body) != nil ||
					body.Status != "incomplete" || body.Reason != reason {
					t.Errorf("unexpected recorder request %s: %+v", r.URL.Path, body)
				}
				_, _ = w.Write([]byte(`{"ok":true}`))
			}))
			defer endpoint.Close()
			rec, err := NewRecorderClient(RecorderClientConfig{SessionID: "session", IngestURL: endpoint.URL + "/batch", Epoch: 1})
			if err != nil {
				t.Fatal(err)
			}
			rdp := WTSSession{SessionID: 8, Username: "alice", IsRDP: true, IsActive: true, ProtocolType: WTSProtocolRDP, LogonTime: time.Now()}
			sess := &activeRDSSession{wtsSession: rdp, coreSessionID: "session", recorder: rec}
			requests, ends := 0, 0
			s := &RDSSupervisor{sessions: map[uint32]*activeRDSSession{8: sess}, sendToCore: func(raw any) error {
				msg := raw.(map[string]any)
				switch msg["type"] {
				case "rdp_session_end":
					ends++
					if msg["recording_confirmed"] != false || msg["reason"] != reason {
						t.Fatalf("incorrect end: %+v", msg)
					}
				case "rdp_session_start":
					requests++
				}
				return nil
			}}
			s.completeSession(8, sess, reason)
			s.SyncActiveSessions([]WTSSession{rdp})
			s.SyncActiveSessions([]WTSSession{rdp})
			if ends != 1 || requests != 0 {
				t.Fatalf("repeated prompt or completion: %d/%d", requests, ends)
			}
			s.HandleSessionLock(8)
			s.HandleSessionLogon(rdp)
			want := 0
			if reason == "rdp_consent_timeout" || reason == "rdp_consent_unavailable" {
				want = 1
			}
			if requests != want {
				t.Errorf("after unlock: got %d requests, want %d", requests, want)
			}
			s.HandleSessionLogoff(8, "remote_disconnect")
			s.HandleSessionLogon(rdp)
			if requests != want+1 || ends != 1 {
				t.Errorf("after reconnect: requests=%d ends=%d", requests, ends)
			}
		})
	}
}
