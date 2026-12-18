package linkagent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeSessionWorker struct {
	sent      chan []byte
	responses chan []byte
	closed    chan struct{}
	once      sync.Once
}

func newFakeSessionWorker() *fakeSessionWorker {
	return &fakeSessionWorker{
		sent:      make(chan []byte, 8),
		responses: make(chan []byte, 8),
		closed:    make(chan struct{}),
	}
}

func (p *fakeSessionWorker) Send(ctx context.Context, frame []byte) error {
	select {
	case <-p.closed:
		return errors.New("worker closed")
	case <-ctx.Done():
		return ctx.Err()
	case p.sent <- append([]byte(nil), frame...):
		return nil
	}
}

func (p *fakeSessionWorker) Receive(ctx context.Context) ([]byte, error) {
	select {
	case <-p.closed:
		return nil, errors.New("worker closed")
	case <-ctx.Done():
		return nil, ctx.Err()
	case frame := <-p.responses:
		return append([]byte(nil), frame...), nil
	}
}

func (p *fakeSessionWorker) Close() error {
	p.once.Do(func() { close(p.closed) })
	return nil
}

type fakeSessionWorkerLauncher struct {
	process *fakeSessionWorker
	started chan SessionOffer
	gate    <-chan struct{}
}

func (l *fakeSessionWorkerLauncher) Launch(ctx context.Context, offer SessionOffer, _ []byte) (SessionWorkerProcess, error) {
	select {
	case l.started <- offer:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if l.gate != nil {
		select {
		case <-l.gate:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return l.process, nil
}

func TestSessionWorkerBrokerRoutesOfferSignalsAndAnswer(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	process := newFakeSessionWorker()
	launcher := &fakeSessionWorkerLauncher{process: process, started: make(chan SessionOffer, 2)}
	broker := NewSessionWorkerBroker(launcher)
	answers := make(chan json.RawMessage, 2)
	accepted, err := json.Marshal(map[string]any{
		"type": "session_offer",
		"payload": map[string]any{
			"session_id": testSessionID, "operator_id": testOperatorID,
			"access_type": "attended", "access_mode": "control",
			"sdp": "v=0 offer", "ice_servers": []any{}, "dlp": map[string]any{},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	send := func(message any) error {
		frame, ok := message.(json.RawMessage)
		if !ok {
			return errors.New("unexpected response type")
		}
		answers <- append(json.RawMessage(nil), frame...)
		return nil
	}
	if err := broker.Handler(ctx, accepted, send); err != nil {
		t.Fatal(err)
	}
	select {
	case offer := <-launcher.started:
		if offer.SessionID != testSessionID || offer.AccessMode != "control" {
			t.Fatalf("unexpected worker offer: %+v", offer)
		}
	case <-time.After(time.Second):
		t.Fatal("worker launch not requested")
	}

	select {
	case <-time.After(time.Second):
	case <-process.closed:
		t.Fatal("worker closed before it was ready")
	default:
	}
	if err := broker.Handler(ctx, []byte(`{"type":"signal","session_id":"`+testSessionID+`","signal":{"candidate":{"candidate":"candidate:1"}}}`), send); err != nil {
		t.Fatal(err)
	}
	select {
	case raw := <-process.sent:
		var frame Envelope
		if err := json.Unmarshal(raw, &frame); err != nil || frame.Type != "signal" || frame.SessionID != testSessionID {
			t.Fatalf("unexpected worker signal: %s (%v)", raw, err)
		}
	case <-time.After(time.Second):
		t.Fatal("signal was not routed to worker")
	}

	answer, _ := MarshalSessionAnswer(testSessionID, true, "", "v=0 answer")
	process.responses <- answer
	select {
	case raw := <-answers:
		var frame Envelope
		if err := json.Unmarshal(raw, &frame); err != nil || frame.Type != "session_answer" || frame.SessionID != testSessionID {
			t.Fatalf("unexpected agent response: %s (%v)", raw, err)
		}
	case <-time.After(time.Second):
		t.Fatal("worker answer was not sent to WSS")
	}

	if err := broker.Handler(ctx, []byte(`{"type":"session_close","session_id":"`+testSessionID+`"}`), send); err != nil {
		t.Fatal(err)
	}
	select {
	case <-process.closed:
	case <-time.After(time.Second):
		t.Fatal("session close did not stop worker")
	}
}

func TestSessionWorkerBrokerQueuesSignalsWhileWorkerLaunches(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	gate := make(chan struct{})
	process := newFakeSessionWorker()
	launcher := &fakeSessionWorkerLauncher{
		process: process, started: make(chan SessionOffer, 1), gate: gate,
	}
	broker := NewSessionWorkerBroker(launcher)
	noop := func(any) error { return nil }
	offer := []byte(`{"type":"session_offer","payload":{"session_id":"` + testSessionID + `","operator_id":"` + testOperatorID + `","access_type":"attended","access_mode":"view","sdp":"v=0","ice_servers":[],"dlp":{}}}`)
	if err := broker.Handler(ctx, offer, noop); err != nil {
		t.Fatal(err)
	}
	select {
	case <-launcher.started:
	case <-time.After(time.Second):
		t.Fatal("worker launch not entered")
	}
	queued := []byte(`{"type":"signal","session_id":"` + testSessionID + `","signal":{"candidate":{"candidate":"candidate:early"}}}`)
	if err := broker.Handler(ctx, queued, noop); err != nil {
		t.Fatal(err)
	}
	close(gate)
	select {
	case raw := <-process.sent:
		if string(raw) != string(queued) {
			t.Fatalf("queued worker frame = %s, want %s", raw, queued)
		}
	case <-time.After(time.Second):
		t.Fatal("queued signal was not flushed after worker start")
	}
	broker.stop(testSessionID)
}

func TestSessionWorkerBrokerFailsClosedWithoutLauncher(t *testing.T) {
	broker := NewSessionWorkerBroker(nil)
	var got json.RawMessage
	err := broker.Handler(context.Background(), []byte(`{"type":"session_offer","payload":{"session_id":"`+testSessionID+`","operator_id":"`+testOperatorID+`","access_type":"attended","access_mode":"view","sdp":"v=0","ice_servers":[],"dlp":{}}}`), func(message any) error {
		var ok bool
		got, ok = message.(json.RawMessage)
		if !ok {
			return errors.New("unexpected response type")
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	var envelope struct {
		Type    string `json:"type"`
		Payload struct {
			Accepted bool   `json:"accepted"`
			Reason   string `json:"reason"`
		} `json:"payload"`
	}
	if err := json.Unmarshal(got, &envelope); err != nil {
		t.Fatal(err)
	}
	if envelope.Type != "session_answer" || envelope.Payload.Accepted || envelope.Payload.Reason != "host_worker_unavailable" {
		t.Fatalf("unexpected fail-closed response: %s", got)
	}
}

func TestValidWorkerResponseAcceptsScopedTerminationReasons(t *testing.T) {
	for _, reason := range []string{
		"host_local_disconnect", "peer_failed", "host_media_failed", "signaling_failed", "tail_lost", "recorder_tail_lost",
		"host_worker_failed", "host_screen_capture_unavailable", "host_ready_timeout", "host_ui_unavailable", "host_consent_denied",
		"number_matching_failed", "number_matching_required", "invalid_offer", "invalid_offer_media", "candidate_queue_full",
		"session_ended", "user_closed", "ended_by_server",
	} {
		frame := []byte(`{"type":"session_terminate","session_id":"` + testSessionID + `","payload":{"session_id":"` + testSessionID + `","reason":"` + reason + `"}}`)
		if !validWorkerResponse(frame, testSessionID) {
			t.Fatalf("expected scoped termination %q to be accepted", reason)
		}
	}
	wrongSession := []byte(`{"type":"session_terminate","session_id":"` + testOperatorID + `","payload":{"session_id":"` + testOperatorID + `","reason":"host_local_disconnect"}}`)
	if validWorkerResponse(wrongSession, testSessionID) {
		t.Fatal("accepted disconnect outside the worker session scope")
	}
	wrongReason := []byte(`{"type":"session_terminate","session_id":"` + testSessionID + `","payload":{"session_id":"` + testSessionID + `","reason":"revoke_other_session"}}`)
	if validWorkerResponse(wrongReason, testSessionID) {
		t.Fatal("accepted an unscoped worker termination reason")
	}
}

type errorLauncher struct {
	err error
}

func (l *errorLauncher) Launch(context.Context, SessionOffer, []byte) (SessionWorkerProcess, error) {
	return nil, l.err
}

func TestSessionWorkerBrokerPropagatesSafeRejectionReasons(t *testing.T) {
	reasons := []string{
		ReasonHostNoActiveUser,
		ReasonHostSessionAmbiguous,
		ReasonHostWorkerNotInstalled,
		ReasonHostWorkerLaunchFailed,
		ReasonHostWorkerUnavailable,
	}
	for _, reason := range reasons {
		t.Run(reason, func(t *testing.T) {
			launcher := &errorLauncher{
				err: &WorkerLaunchError{Reason: reason, Err: errors.New("underlying detail")},
			}
			broker := NewSessionWorkerBroker(launcher)
			sent := make(chan []byte, 1)
			err := broker.Handler(context.Background(), []byte(`{"type":"session_offer","payload":{"session_id":"`+testSessionID+`","operator_id":"`+testOperatorID+`","access_type":"attended","access_mode":"view","sdp":"v=0","ice_servers":[],"dlp":{}}}`), func(message any) error {
				raw, ok := message.(json.RawMessage)
				if !ok {
					return errors.New("unexpected response type")
				}
				sent <- raw
				return nil
			})
			if err != nil {
				t.Fatal(err)
			}
			var got []byte
			select {
			case got = <-sent:
			case <-time.After(time.Second):
				t.Fatal("timed out waiting for rejected session_answer")
			}
			var envelope struct {
				Type    string `json:"type"`
				Payload struct {
					Accepted bool   `json:"accepted"`
					Reason   string `json:"reason"`
				} `json:"payload"`
			}
			if err := json.Unmarshal(got, &envelope); err != nil {
				t.Fatal(err)
			}
			if envelope.Type != "session_answer" || envelope.Payload.Accepted || envelope.Payload.Reason != reason {
				t.Fatalf("reason = %q, want %q; payload = %s", envelope.Payload.Reason, reason, got)
			}
		})
	}
}

func TestSessionWorkerBrokerLogsRejectionReason(t *testing.T) {
	logs := make(chan string, 1)
	SetWorkerLogger(func(format string, args ...any) { logs <- fmt.Sprintf(format, args...) })
	defer SetWorkerLogger(func(string, ...any) {})
	broker := NewSessionWorkerBroker(&errorLauncher{err: &WorkerLaunchError{
		Reason: ReasonHostSessionAmbiguous, Err: errors.New("multiple users"),
	}})
	offer := []byte(`{"type":"session_offer","payload":{"session_id":"` + testSessionID + `","operator_id":"` + testOperatorID + `","access_type":"attended","access_mode":"view","sdp":"v=0","ice_servers":[],"dlp":{}}}`)
	if err := broker.Handler(context.Background(), offer, func(any) error { return nil }); err != nil {
		t.Fatal(err)
	}
	timeout := time.After(time.Second)
	for {
		select {
		case line := <-logs:
			if strings.Contains(line, ReasonHostSessionAmbiguous) {
				return
			}
		case <-timeout:
			t.Fatal("rejection reason was not logged")
		}
	}
}

func TestSessionWorkerBrokerLogsTerminationReason(t *testing.T) {
	logs := make(chan string, 1)
	SetWorkerLogger(func(format string, args ...any) { logs <- fmt.Sprintf(format, args...) })
	defer SetWorkerLogger(func(string, ...any) {})
	process := newFakeSessionWorker()
	launcher := &fakeSessionWorkerLauncher{process: process, started: make(chan SessionOffer, 1)}
	broker := NewSessionWorkerBroker(launcher)
	defer broker.stop(testSessionID)
	offer := []byte(`{"type":"session_offer","payload":{"session_id":"` + testSessionID + `","operator_id":"` + testOperatorID + `","access_type":"unattended","access_mode":"control","sdp":"v=0","ice_servers":[],"dlp":{}}}`)
	if err := broker.Handler(context.Background(), offer, func(any) error { return nil }); err != nil {
		t.Fatal(err)
	}
	select {
	case <-launcher.started:
	case <-time.After(time.Second):
		t.Fatal("worker did not start")
	}
	process.responses <- []byte(`{"type":"session_terminate","session_id":"` + testSessionID + `","payload":{"session_id":"` + testSessionID + `","reason":"host_media_failed"}}`)
	timeout := time.After(time.Second)
	for {
		select {
		case line := <-logs:
			if strings.Contains(line, "host_media_failed") {
				return
			}
		case <-timeout:
			t.Fatal("termination reason was not logged")
		}
	}
}

func TestClassifyWorkerLaunchError(t *testing.T) {
	if classifyWorkerLaunchError(nil) != "" {
		t.Fatal("expected empty string for nil error")
	}
	if classifyWorkerLaunchError(errors.New("generic error")) != ReasonHostWorkerUnavailable {
		t.Fatal("expected fallback to host_worker_unavailable")
	}
	custom := &WorkerLaunchError{Reason: ReasonHostNoActiveUser, Err: errors.New("no user")}
	if classifyWorkerLaunchError(custom) != ReasonHostNoActiveUser {
		t.Fatalf("got %q, want %q", classifyWorkerLaunchError(custom), ReasonHostNoActiveUser)
	}
	wrapped := fmt.Errorf("wrapped: %w", custom)
	if classifyWorkerLaunchError(wrapped) != ReasonHostNoActiveUser {
		t.Fatalf("got %q, want %q", classifyWorkerLaunchError(wrapped), ReasonHostNoActiveUser)
	}
}

func TestSessionWorkerBrokerRebindSenderAndRepeatedSessionAnswer(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	process := newFakeSessionWorker()
	launcher := &fakeSessionWorkerLauncher{process: process, started: make(chan SessionOffer, 1)}
	broker := NewSessionWorkerBroker(launcher)
	defer broker.stop(testSessionID)

	offer := []byte(`{"type":"session_offer","payload":{"session_id":"` + testSessionID + `","operator_id":"` + testOperatorID + `","access_type":"unattended","access_mode":"control","sdp":"v=0 offer1","ice_servers":[],"dlp":{}}}`)
	firstSender := func(any) error { return errors.New("old socket closed") }
	if err := broker.Handler(ctx, offer, firstSender); err != nil {
		t.Fatal(err)
	}
	select {
	case <-launcher.started:
	case <-time.After(time.Second):
		t.Fatal("worker launch not requested")
	}

	reboundCh := make(chan json.RawMessage, 2)
	broker.RebindSender(func(message any) error {
		if raw, ok := message.(json.RawMessage); ok {
			reboundCh <- append(json.RawMessage(nil), raw...)
		}
		return nil
	})

	answer1, _ := MarshalSessionAnswer(testSessionID, true, "", "v=0 answer1")
	process.responses <- answer1
	answer2, _ := MarshalSessionAnswer(testSessionID, true, "", "v=0 answer2-ice-restart")
	process.responses <- answer2

	for i := 0; i < 2; i++ {
		select {
		case <-reboundCh:
		case <-time.After(time.Second):
			t.Fatalf("did not receive answer #%d over rebound WSS sender", i+1)
		}
	}
}

func TestSessionWorkerBrokerRecoversFromWorkerCrash(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	proc1 := newFakeSessionWorker()
	proc2 := newFakeSessionWorker()

	var launchMu sync.Mutex
	launchCount := 0
	launcher := &dynamicFakeLauncher{
		launchFn: func(ctx context.Context, offer SessionOffer, frame []byte) (SessionWorkerProcess, error) {
			launchMu.Lock()
			defer launchMu.Unlock()
			launchCount++
			if launchCount == 1 {
				return proc1, nil
			}
			return proc2, nil
		},
		started: make(chan int, 4),
	}

	broker := NewSessionWorkerBroker(launcher)
	defer broker.stop(testSessionID)

	offer := []byte(`{"type":"session_offer","payload":{"session_id":"` + testSessionID + `","operator_id":"` + testOperatorID + `","access_type":"unattended","access_mode":"control","sdp":"v=0 offer","ice_servers":[],"dlp":{}}}`)
	sentFrames := make(chan string, 8)
	sender := func(msg any) error {
		if raw, ok := msg.(json.RawMessage); ok {
			sentFrames <- string(raw)
		}
		return nil
	}

	if err := broker.Handler(ctx, offer, sender); err != nil {
		t.Fatal(err)
	}

	select {
	case count := <-launcher.started:
		if count != 1 {
			t.Fatalf("expected launch #1, got %d", count)
		}
	case <-time.After(time.Second):
		t.Fatal("initial launch not called")
	}

	// First worker answers
	ans1, _ := MarshalSessionAnswer(testSessionID, true, "", "v=0 ans1")
	proc1.responses <- ans1

	select {
	case msg := <-sentFrames:
		if !strings.Contains(string(msg), "v=0 ans1") {
			t.Fatalf("expected ans1, got %s", msg)
		}
	case <-time.After(time.Second):
		t.Fatal("did not receive initial answer")
	}

	// Simulate unexpected worker crash / pipe broken
	_ = proc1.Close()

	// Broker should automatically recover and launch proc2 within ~500ms
	select {
	case count := <-launcher.started:
		if count != 2 {
			t.Fatalf("expected restart launch #2, got %d", count)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("worker recovery restart was not triggered after worker crash")
	}

	// proc2 answers after restart
	ans2, _ := MarshalSessionAnswer(testSessionID, true, "", "v=0 ans2-recovered")
	proc2.responses <- ans2

	select {
	case msg := <-sentFrames:
		if !strings.Contains(string(msg), "v=0 ans2-recovered") {
			t.Fatalf("expected ans2-recovered, got %s", msg)
		}
	case <-time.After(time.Second):
		t.Fatal("did not receive answer from recovered worker")
	}

	// Explicit session termination cleanly stops recovery
	term := []byte(`{"type":"session_terminate","session_id":"` + testSessionID + `","payload":{"session_id":"` + testSessionID + `","reason":"host_local_disconnect"}}`)
	proc2.responses <- term

	select {
	case msg := <-sentFrames:
		if !strings.Contains(string(msg), "host_local_disconnect") {
			t.Fatalf("expected termination frame, got %s", msg)
		}
	case <-time.After(time.Second):
		t.Fatal("did not receive termination frame")
	}

	// Close proc2: since it was terminated cleanly, launchCount should NOT increase
	_ = proc2.Close()
	select {
	case extra := <-launcher.started:
		t.Fatalf("unexpected recovery launch #%d after clean termination", extra)
	case <-time.After(750 * time.Millisecond):
		// Success: no restart occurred
	}
}

type dynamicFakeLauncher struct {
	launchFn func(context.Context, SessionOffer, []byte) (SessionWorkerProcess, error)
	started  chan int
	count    int
	mu       sync.Mutex
}

func (l *dynamicFakeLauncher) Launch(ctx context.Context, offer SessionOffer, frame []byte) (SessionWorkerProcess, error) {
	p, err := l.launchFn(ctx, offer, frame)
	if err == nil {
		l.mu.Lock()
		l.count++
		c := l.count
		l.mu.Unlock()
		select {
		case l.started <- c:
		default:
		}
	}
	return p, err
}

func TestSessionWorkerRestartRequestsRecorderPolicy(t *testing.T) {
	initial := []byte(`{"type":"session_offer","payload":{"session_id":"test","recording":{"epoch":1,"enabled":true}}}`)
	updated := markRecorderRestart(initial)
	var env struct {
		Payload struct {
			Recording struct {
				Epoch   int  `json:"epoch"`
				Refresh bool `json:"refresh_policy"`
			} `json:"recording"`
		} `json:"payload"`
	}
	if err := json.Unmarshal(updated, &env); err != nil {
		t.Fatal(err)
	}
	if env.Payload.Recording.Epoch != 1 || !env.Payload.Recording.Refresh {
		t.Fatalf("worker invented a recording epoch: %s", updated)
	}
	disabled := []byte(`{"payload":{"recording":{"enabled":false}}}`)
	if string(markRecorderRestart(disabled)) != string(disabled) {
		t.Fatal("recovery enabled a disabled recorder")
	}
}
