package linkagent

import (
	"os"
	"testing"
)

func TestDiskSpooler_Lifecycle(t *testing.T) {
	tempDir, err := os.MkdirTemp("", "spool_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tempDir)

	spooler, err := NewDiskSpooler(tempDir, 10*1024*1024)
	if err != nil {
		t.Fatalf("NewDiskSpooler: %v", err)
	}

	sessionID := "test-session-123"

	// 1. Write batch 1
	payload1 := []byte(`{"frames":[{"seq":1}],"events":[]}`)
	if err := spooler.WriteBatch(sessionID, 1, payload1); err != nil {
		t.Fatalf("WriteBatch 1: %v", err)
	}

	// 2. Write batch 2
	payload2 := []byte(`{"frames":[{"seq":2}],"events":[]}`)
	if err := spooler.WriteBatch(sessionID, 2, payload2); err != nil {
		t.Fatalf("WriteBatch 2: %v", err)
	}

	// 3. Read pending batches
	batches, err := spooler.ReadPendingBatches(sessionID)
	if err != nil {
		t.Fatalf("ReadPendingBatches: %v", err)
	}
	if len(batches) != 2 {
		t.Fatalf("expected 2 batches, got %d", len(batches))
	}
	if batches[0].BatchIndex != 1 || string(batches[0].Payload) != string(payload1) {
		t.Fatalf("batch 0 mismatch: %+v", batches[0])
	}
	if batches[1].BatchIndex != 2 || string(batches[1].Payload) != string(payload2) {
		t.Fatalf("batch 1 mismatch: %+v", batches[1])
	}

	// 4. Remove batch 1
	if err := spooler.RemoveBatch(batches[0].FilePath); err != nil {
		t.Fatalf("RemoveBatch: %v", err)
	}
	batchesRemaining, err := spooler.ReadPendingBatches(sessionID)
	if err != nil || len(batchesRemaining) != 1 {
		t.Fatalf("expected 1 remaining batch, got %d (err=%v)", len(batchesRemaining), err)
	}

	// 5. Remove entire session
	if err := spooler.RemoveSession(sessionID); err != nil {
		t.Fatalf("RemoveSession: %v", err)
	}
	emptyBatches, err := spooler.ReadPendingBatches(sessionID)
	if err != nil || len(emptyBatches) != 0 {
		t.Fatalf("expected 0 batches after remove session, got %d", len(emptyBatches))
	}
}

func TestDiskSpooler_QuotaEnforcement(t *testing.T) {
	tempDir, err := os.MkdirTemp("", "spool_quota_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tempDir)

	// One chunk fits, two exceed the quota.
	spooler, err := NewDiskSpooler(tempDir, 1000)
	if err != nil {
		t.Fatal(err)
	}

	largePayload := make([]byte, 400)
	for i := range largePayload {
		largePayload[i] = 'A'
	}

	if err := spooler.WriteBatch("sess-old", 1, largePayload); err != nil {
		t.Fatal(err)
	}
	if err := spooler.WriteBatch("sess-new", 1, largePayload); err == nil {
		t.Fatal("admitted a batch above quota")
	}
	old, err := spooler.ReadPendingBatches("sess-old")
	if err != nil || len(old) != 1 {
		t.Fatalf("unacknowledged session lost at quota: %v", err)
	}
	if err := spooler.RemoveBatch(old[0].FilePath); err != nil {
		t.Fatal(err)
	}
	if err := spooler.WriteBatch("sess-new", 1, largePayload); err != nil {
		t.Fatal(err)
	}
}
