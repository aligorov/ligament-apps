package linkagent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestRecorderClientIdleScreenRenewsLeaseWithoutCopyingFrames(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var batch recordingBatch
		if err := json.NewDecoder(r.Body).Decode(&batch); err != nil ||
			batch.SessionID != "idle" || batch.Epoch != 2 || batch.LeaseTTLSeconds != 60 ||
			len(batch.Frames) != 0 || len(batch.Events) != 0 {
			t.Errorf("invalid idle batch: %+v, %v", batch, err)
		}
		calls.Add(1)
		_ = json.NewEncoder(w).Encode(BatchACK{SessionID: "idle", Epoch: 2, AckHighWatermarkSeq: 8})
	}))
	defer server.Close()
	client, err := NewRecorderClient(RecorderClientConfig{
		SessionID: "idle", IngestURL: server.URL + "/batch", Epoch: 2, HighWatermark: 8,
	})
	if err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 4; i++ {
		client.lastAckAt = time.Now().Add(-21 * time.Second)
		if err := client.Flush(t.Context()); err != nil {
			t.Fatal(err)
		}
		if err := client.Flush(t.Context()); err != nil {
			t.Fatal(err)
		}
		if calls.Load() != int32(i) || client.seqCounter.Load() != 8 {
			t.Fatal("idle heartbeat skipped, duplicated, or consumed a frame sequence")
		}
	}
}

func TestRecorderRevocationStopsCaptureAndDoesNotSpoolNewData(t *testing.T) {
	for _, code := range []int{401, 403, 410} {
		t.Run(fmt.Sprint(code), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(code) }))
			defer server.Close()
			spool, err := NewDiskSpooler(t.TempDir(), 1<<20)
			if err != nil {
				t.Fatal(err)
			}
			c, err := NewRecorderClient(RecorderClientConfig{SessionID: "declined", IngestURL: server.URL + "/batch", Epoch: 3, HighWatermark: 71, Spooler: spool})
			if err != nil {
				t.Fatal(err)
			}
			c.EnqueueFrame(RecordedFrame{FrameKind: "keyframe", PayloadBase64: "AA=="})
			if c.pendingFrames[0].Seq != 72 {
				t.Fatal("ignored durable cursor")
			}
			if err := c.Flush(t.Context()); !errors.Is(err, errRecorderRevoked) {
				t.Fatalf("revocation not reported: %v", err)
			}
			if c.EnqueueFrame(RecordedFrame{FrameKind: "periodic"}) {
				t.Fatal("accepted a frame after revocation")
			}
			if files, err := spool.ReadPendingBatches("declined"); err != nil || len(files) > 0 {
				t.Fatalf("unexpected disk write %v", err)
			}
		})
	}
}

func TestRecorderCompletionNeedsMatchingReceipt(t *testing.T) {
	for _, body := range []string{"", `{"ok":false}`, `{"ok":true,"session_id":"other"}`, `{"ok":true,"epoch":2}`, `{"ok":true} trailing`} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { _, _ = fmt.Fprint(w, body) }))
		c, err := NewRecorderClient(RecorderClientConfig{SessionID: "expected", IngestURL: srv.URL + "/batch"})
		if err != nil {
			t.Fatal(err)
		}
		err = c.Complete(t.Context(), "completed", "normal")
		srv.Close()
		if err == nil {
			t.Fatalf("accepted %q", body)
		}
	}
}

func TestRecorderClient_DirectFlush(t *testing.T) {
	var batchesReceived atomic.Int64

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/batch" {
			batchesReceived.Add(1)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(BatchACK{
				SessionID:           "test-sess",
				Epoch:               1,
				AckHighWatermarkSeq: 10,
				Status:              "ok",
			})
			return
		}
		if r.URL.Path == "/complete" {
			_, _ = fmt.Fprint(w, `{"ok":true}`)
			return
		}
		http.NotFound(w, r)
	}))
	defer ts.Close()

	client, err := NewRecorderClient(RecorderClientConfig{
		SessionID:  "test-sess",
		IngestURL:  ts.URL + "/batch",
		HTTPClient: ts.Client(),
	})
	if err != nil {
		t.Fatal(err)
	}

	client.EnqueueFrame(RecordedFrame{
		Seq:           1,
		Codec:         "jpeg",
		PayloadBase64: "aGVsbG8=",
	})
	client.EnqueueEvent(RecordedEvent{
		Seq:       2,
		EventType: "focus_change",
	})

	ctx := context.Background()
	if err := client.Flush(ctx); err != nil {
		t.Fatalf("Flush: %v", err)
	}

	if batchesReceived.Load() != 1 {
		t.Fatalf("expected 1 batch, got %d", batchesReceived.Load())
	}

	if err := client.Complete(ctx, "completed", "user_logout"); err != nil {
		t.Fatalf("Complete: %v", err)
	}
}

func TestRecorderClient_SpoolFallbackAndDrain(t *testing.T) {
	tempDir, err := os.MkdirTemp("", "rec_spool_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tempDir)

	spooler, err := NewDiskSpooler(tempDir, 10*1024*1024)
	if err != nil {
		t.Fatal(err)
	}

	var shouldFail atomic.Bool
	shouldFail.Store(true)
	var successfulBatches atomic.Int64

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if shouldFail.Load() {
			http.Error(w, "server unavailable", http.StatusServiceUnavailable)
			return
		}
		if r.URL.Path == "/batch" {
			successfulBatches.Add(1)
			_ = json.NewEncoder(w).Encode(BatchACK{
				SessionID:           "sess-spool",
				Epoch:               1,
				AckHighWatermarkSeq: 5,
				Status:              "ok",
			})
			return
		}
		if r.URL.Path == "/complete" {
			_, _ = fmt.Fprint(w, `{"ok":true}`)
			return
		}
	}))
	defer ts.Close()

	client, err := NewRecorderClient(RecorderClientConfig{
		SessionID:     "sess-spool",
		IngestURL:     ts.URL + "/batch",
		FailurePolicy: "resilient",
		Spooler:       spooler,
		HTTPClient:    ts.Client(),
	})
	if err != nil {
		t.Fatal(err)
	}

	client.EnqueueFrame(RecordedFrame{
		Seq:           1,
		PayloadBase64: "c3Bvb2xNZQ==",
	})

	ctx := context.Background()
	// Flush while server is down -> should spool without fatal error
	if err := client.Flush(ctx); err != nil {
		t.Fatalf("expected graceful resilient flush with spooling, got: %v", err)
	}

	// Verify batch was written to disk
	spooled, err := spooler.ReadPendingBatches("sess-spool")
	if err != nil || len(spooled) != 1 {
		t.Fatalf("expected 1 spooled batch, got %d (err=%v)", len(spooled), err)
	}

	// Now recover server
	shouldFail.Store(false)

	// Flush again with a new frame -> should send both live and spooled batch!
	client.EnqueueFrame(RecordedFrame{
		Seq:           2,
		PayloadBase64: "bGl2ZUZyYW1l",
	})
	if err := client.Flush(ctx); err != nil {
		t.Fatalf("Flush after recovery: %v", err)
	}

	// Disk spool should now be drained (0 batches remaining)
	remaining, _ := spooler.ReadPendingBatches("sess-spool")
	if len(remaining) != 0 {
		t.Fatalf("expected 0 spooled batches after recovery drain, got %d", len(remaining))
	}

	if successfulBatches.Load() != 2 {
		t.Fatalf("expected 2 successful batches (1 live + 1 spooled), got %d", successfulBatches.Load())
	}
}

func TestRecorderClientKeepsUnconfirmedBatchOnDisk(t *testing.T) {
	for _, test := range []struct {
		name string
		ack  string
	}{
		{"buffered_by_core", `{"session_id":"sess","epoch":1,"status":"buffered_locally","ack_high_watermark_seq":0,"first_frame_acked":true}`},
		{"partial_watermark", `{"session_id":"sess","epoch":1,"ack_high_watermark_seq":1}`},
		{"different_session", `{"session_id":"other","epoch":1,"ack_high_watermark_seq":2}`},
		{"different_epoch", `{"session_id":"sess","epoch":2,"ack_high_watermark_seq":2}`},
		{"malformed", `invalid response`},
	} {
		t.Run(test.name, func(t *testing.T) {
			dir := t.TempDir()
			spooler, err := NewDiskSpooler(dir, 1024*1024)
			if err != nil {
				t.Fatal(err)
			}
			var recovered atomic.Bool
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if recovered.Load() {
					_, _ = fmt.Fprint(w, `{"session_id":"sess","epoch":1,"ack_high_watermark_seq":2}`)
					return
				}
				_, _ = fmt.Fprint(w, test.ack)
			}))
			defer server.Close()
			client, err := NewRecorderClient(RecorderClientConfig{
				SessionID: "sess", IngestURL: server.URL + "/batch",
				Spooler: spooler, HTTPClient: server.Client(),
			})
			if err != nil {
				t.Fatal(err)
			}
			client.EnqueueFrame(RecordedFrame{FrameKind: "periodic"})
			client.EnqueueEvent(RecordedEvent{EventType: "lock"})
			if err := client.Flush(t.Context()); err != nil {
				t.Fatal(err)
			}
			// Reopen from disk; a second invalid ACK cannot remove the only copy.
			reopened, err := NewDiskSpooler(dir, 1024*1024)
			if err != nil {
				t.Fatal(err)
			}
			client, err = NewRecorderClient(RecorderClientConfig{
				SessionID: "sess", IngestURL: server.URL + "/batch",
				Spooler: reopened, HTTPClient: server.Client(),
			})
			if err != nil {
				t.Fatal(err)
			}
			if err := client.Flush(t.Context()); err == nil {
				t.Fatal("expected incomplete spool drain")
			}
			pending, err := reopened.ReadPendingBatches("sess")
			if err != nil || len(pending) != 1 || client.ackedSeq.Load() != 0 {
				t.Fatalf("batch lost or falsely acknowledged: pending=%d ack=%d err=%v",
					len(pending), client.ackedSeq.Load(), err)
			}
			if seq := client.seqCounter.Load(); seq != 2 {
				t.Fatalf("reopened client forgot queued sequence: %d", seq)
			}
			recovered.Store(true)
			if err := client.Flush(t.Context()); err != nil {
				t.Fatal(err)
			}
			pending, err = reopened.ReadPendingBatches("sess")
			if err != nil || len(pending) != 0 || client.ackedSeq.Load() != 2 {
				t.Fatalf("recovered ACK did not drain batch: pending=%d ack=%d err=%v",
					len(pending), client.ackedSeq.Load(), err)
			}
		})
	}
}

func TestRecorderClientCompletesAfterEverySequenceIsPersisted(t *testing.T) {
	dir := t.TempDir()
	spooler, err := NewDiskSpooler(filepath.Join(dir, "spool"), 1024*1024)
	if err != nil {
		t.Fatal(err)
	}
	archive := filepath.Join(dir, "committed")
	var available atomic.Bool
	var completions atomic.Int64
	var mu sync.Mutex
	var watermark int64
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/complete" {
			completions.Add(1)
			_, _ = fmt.Fprint(w, `{"ok":true}`)
			return
		}
		if !available.Load() {
			_, _ = fmt.Fprint(w, `{"session_id":"sess","epoch":1,"status":"buffered_locally"}`)
			return
		}
		var batch recordingBatch
		if err := json.NewDecoder(r.Body).Decode(&batch); err != nil {
			http.Error(w, "bad batch", http.StatusBadRequest)
			return
		}
		var sequences []int64
		for _, frame := range batch.Frames {
			sequences = append(sequences, frame.Seq)
		}
		for _, event := range batch.Events {
			sequences = append(sequences, event.Seq)
		}
		sort.Slice(sequences, func(i, j int) bool { return sequences[i] < sequences[j] })
		mu.Lock()
		defer mu.Unlock()
		file, err := os.OpenFile(archive, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			http.Error(w, "open archive", http.StatusInternalServerError)
			return
		}
		defer file.Close()
		for _, seq := range sequences {
			if seq <= watermark {
				continue
			}
			if seq != watermark+1 {
				http.Error(w, "sequence gap", http.StatusConflict)
				return
			}
			if _, err := fmt.Fprintln(file, seq); err != nil {
				http.Error(w, "write archive", http.StatusInternalServerError)
				return
			}
			watermark = seq
		}
		if err := file.Sync(); err != nil {
			http.Error(w, "sync archive", http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(BatchACK{SessionID: "sess", Epoch: 1, AckHighWatermarkSeq: watermark})
	}))
	defer server.Close()
	client, err := NewRecorderClient(RecorderClientConfig{
		SessionID: "sess", IngestURL: server.URL + "/batch", MaxBatchBytes: 350,
		Spooler: spooler, HTTPClient: server.Client(),
	})
	if err != nil {
		t.Fatal(err)
	}
	client.EnqueueEvent(RecordedEvent{EventType: "logon"})
	client.EnqueueFrame(RecordedFrame{FrameKind: "periodic"})
	client.EnqueueEvent(RecordedEvent{EventType: "unlock"})
	client.EnqueueFrame(RecordedFrame{FrameKind: "periodic"})
	if err := client.Complete(t.Context(), "completed", "logoff"); err == nil {
		t.Fatal("finalized despite incomplete ACK")
	}
	stored, err := spooler.ReadPendingBatches("sess")
	if err != nil || len(stored) != 4 || completions.Load() != 0 {
		t.Fatalf("unexpected end on outage: stored=%d completions=%d err=%v",
			len(stored), completions.Load(), err)
	}
	// Recover while the session can still accept recordings.
	available.Store(true)
	if err := client.Complete(t.Context(), "completed", "logoff"); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(archive)
	if err != nil || string(data) != "1\n2\n3\n4\n" || completions.Load() != 1 {
		t.Fatalf("archive=%q completions=%d err=%v", data, completions.Load(), err)
	}
	if _, err := os.Stat(filepath.Join(dir, "spool", "sess")); !os.IsNotExist(err) {
		t.Fatalf("spool was not removed after complete: %v", err)
	}
}

func TestRecorderClientDoesNotSkipSequenceOnQueueRejection(t *testing.T) {
	client, err := NewRecorderClient(RecorderClientConfig{
		SessionID: "sess", IngestURL: "http://fixture.invalid/batch", MaxQueueBytes: 200,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !client.EnqueueFrame(RecordedFrame{FrameKind: "periodic"}) ||
		client.EnqueueFrame(RecordedFrame{FrameKind: "periodic"}) {
		t.Fatal("expected one admitted and one rejected periodic frame")
	}
	client.EnqueueEvent(RecordedEvent{EventType: "lock"})
	if got := []int64{client.pendingFrames[0].Seq, client.pendingEvents[0].Seq}; !reflect.DeepEqual(got, []int64{1, 2}) {
		t.Fatalf("dropped frame consumed a sequence: %v", got)
	}
}

func TestRDSSupervisorRetriesBeforeReportingCompletedLogoff(t *testing.T) {
	const session = "sess-retry"
	var batches atomic.Int64
	var completed atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/complete" {
			completed.Store(true)
			_, _ = fmt.Fprint(w, `{"ok":true}`)
			return
		}
		if batches.Add(1) == 1 {
			_, _ = fmt.Fprint(w, `{"session_id":"sess-retry","epoch":1,"status":"buffered_locally"}`)
			return
		}
		_, _ = fmt.Fprint(w, `{"session_id":"sess-retry","epoch":1,"ack_high_watermark_seq":1}`)
	}))
	defer server.Close()
	var ended bool
	supervisor, err := NewRDSSupervisor(t.TempDir(), func(event any) error {
		ended = true
		if data, ok := event.(map[string]any); !ok ||
			data["type"] != "rdp_session_end" || data["recording_confirmed"] != true || !completed.Load() {
			t.Errorf("session ended before pending data was accepted: %+v", event)
		}
		return nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	client, err := NewRecorderClient(RecorderClientConfig{
		SessionID: session, IngestURL: server.URL + "/batch",
		Spooler: supervisor.spooler, HTTPClient: server.Client(),
	})
	if err != nil {
		t.Fatal(err)
	}
	client.EnqueueEvent(RecordedEvent{EventType: "logoff"})
	supervisor.sessions[7] = &activeRDSSession{coreSessionID: session, recorder: client}
	supervisor.HandleSessionLogoff(7, "user_logout")
	if !ended || batches.Load() != 2 || !completed.Load() {
		t.Fatalf("logoff retry did not finish: ended=%t attempts=%d completed=%t",
			ended, batches.Load(), completed.Load())
	}
}
