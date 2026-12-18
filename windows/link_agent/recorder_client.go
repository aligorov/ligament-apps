package linkagent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var errRecorderRevoked = errors.New("recorder client: recording no longer authorized")

// RecorderClientConfig holds ingest endpoint details and compliance policies.
type RecorderClientConfig struct {
	SessionID     string
	IngestURL     string
	IngestToken   string
	Epoch         int64
	HighWatermark int64
	LeaseTTL      time.Duration
	MaxBatchBytes int
	MaxQueueBytes int
	FailurePolicy string // "resilient" (default) or "strict"
	Spooler       *DiskSpooler
	HTTPClient    *http.Client
}

// RecordedFrame represents a single captured screen frame for the ingest protocol.
type RecordedFrame struct {
	Seq           int64  `json:"seq"`
	FrameKind     string `json:"frame_kind"` // "periodic", "activity", "keyframe", "gap_marker"
	MonitorID     string `json:"monitor_id"`
	Width         int    `json:"width"`
	Height        int    `json:"height"`
	Codec         string `json:"codec"` // "jpeg", "webp", "png"
	PayloadBase64 string `json:"payload_base64"`
	CapturedAt    string `json:"captured_at"`
	WindowTitle   string `json:"window_title,omitempty"`
	ProcessName   string `json:"process_name,omitempty"`
}

// RecordedEvent represents a user interaction or OS lifecycle event in the session.
type RecordedEvent struct {
	Seq        int64          `json:"seq"`
	EventType  string         `json:"event_type"` // "focus_change", "lock", "unlock", "logon", "logoff"
	ActorID    string         `json:"actor_id,omitempty"`
	Source     string         `json:"source,omitempty"`
	OccurredAt string         `json:"occurred_at"`
	Metadata   map[string]any `json:"metadata,omitempty"`
}

// BatchACK represents the server response after ingesting a batch.
type BatchACK struct {
	SessionID           string `json:"session_id"`
	Epoch               int64  `json:"epoch"`
	AckHighWatermarkSeq int64  `json:"ack_high_watermark_seq"`
	FirstFrameAcked     bool   `json:"first_frame_acked"`
	LeaseExpiresAt      string `json:"lease_expires_at"`
	LeaseTTLMs          int64  `json:"lease_ttl_ms"`
	FramesCommitted     int    `json:"frames_committed"`
	EventsCommitted     int    `json:"events_committed"`
	Status              string `json:"status"`
}

type recordingBatch struct {
	SessionID       string          `json:"session_id"`
	Epoch           int64           `json:"epoch"`
	LeaseTTLSeconds int             `json:"lease_ttl_seconds"`
	Frames          []RecordedFrame `json:"frames"`
	Events          []RecordedEvent `json:"events"`
}

func (b recordingBatch) lastSequence() int64 {
	var last int64
	for _, f := range b.Frames {
		last = max(last, f.Seq)
	}
	for _, e := range b.Events {
		last = max(last, e.Seq)
	}
	return last
}

// RecorderClient implements the Ligament Link/RDS Recorder Ingest protocol in pure Go.
type RecorderClient struct {
	cfg        RecorderClientConfig
	httpClient *http.Client

	seqCounter atomic.Int64
	spoolIndex atomic.Int64
	ackedSeq   atomic.Int64
	deliveryMu sync.Mutex // Serialize spool, live delivery, and session completion.

	mu            sync.Mutex
	pendingFrames []RecordedFrame
	pendingEvents []RecordedEvent
	queuedBytes   int

	lastAckAt      time.Time
	startedAt      time.Time
	closed         bool
	captureMissing bool
}

// NewRecorderClient initializes a new Recorder Ingest client.
func NewRecorderClient(cfg RecorderClientConfig) (*RecorderClient, error) {
	if cfg.SessionID == "" {
		return nil, errors.New("recorder client: missing session_id")
	}
	if cfg.IngestURL == "" {
		return nil, errors.New("recorder client: missing ingest_url")
	}
	if cfg.Epoch <= 0 {
		cfg.Epoch = 1
	}
	if cfg.HighWatermark < 0 {
		return nil, errors.New("recorder client: invalid sequence")
	}
	if cfg.LeaseTTL <= 0 {
		cfg.LeaseTTL = 60 * time.Second
	}
	if cfg.MaxBatchBytes <= 0 {
		cfg.MaxBatchBytes = 2 * 1024 * 1024 // 2 MB
	}
	if cfg.MaxQueueBytes <= 0 {
		cfg.MaxQueueBytes = 64 * 1024 * 1024 // 64 MB
	}
	if cfg.FailurePolicy == "" {
		cfg.FailurePolicy = "resilient"
	}
	client := cfg.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	transport := *client
	transport.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }

	rc := &RecorderClient{
		cfg:           cfg,
		httpClient:    &transport,
		pendingFrames: make([]RecordedFrame, 0, 32),
		pendingEvents: make([]RecordedEvent, 0, 32),
		startedAt:     time.Now().UTC(),
	}
	rc.seqCounter.Store(cfg.HighWatermark)
	rc.ackedSeq.Store(cfg.HighWatermark)
	if cfg.Spooler != nil {
		pending, err := cfg.Spooler.ReadPendingBatches(cfg.SessionID)
		if err != nil {
			return nil, err
		}
		for _, b := range pending {
			last, err := rc.spooledLastSequence(b)
			if err != nil {
				return nil, err
			}
			rc.seqCounter.Store(max(rc.seqCounter.Load(), last))
			rc.spoolIndex.Store(max(rc.spoolIndex.Load(), b.BatchIndex))
		}
	}
	return rc, nil
}

// NextSeq returns the next monotonically increasing sequence number.
func (c *RecorderClient) NextSeq() int64 {
	return c.seqCounter.Add(1)
}

// EnqueueFrame appends a captured frame to the outgoing queue.
func (c *RecorderClient) EnqueueFrame(frame RecordedFrame) bool {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.closed {
		return false
	}
	if frame.FrameKind == "capture_unavailable" && c.captureMissing {
		return true
	}

	if frame.MonitorID == "" {
		frame.MonitorID = "primary"
	}
	if frame.CapturedAt == "" {
		frame.CapturedAt = time.Now().UTC().Format(time.RFC3339Nano)
	}

	approxSize := len(frame.PayloadBase64) + len(frame.WindowTitle) + len(frame.ProcessName) + 128
	if c.queuedBytes+approxSize > c.cfg.MaxQueueBytes {
		// Queue full - in resilient mode drop non-essential periodic frames; in strict return false
		if frame.FrameKind == "periodic" {
			return false
		}
	}
	if frame.Seq <= 0 {
		frame.Seq = c.NextSeq()
	}

	c.pendingFrames = append(c.pendingFrames, frame)
	c.captureMissing = frame.FrameKind == "capture_unavailable"
	c.queuedBytes += approxSize
	return true
}

// EnqueueEvent appends an audit event to the outgoing queue.
func (c *RecorderClient) EnqueueEvent(event RecordedEvent) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.closed {
		return
	}

	if event.Seq <= 0 {
		event.Seq = c.NextSeq()
	}
	if event.OccurredAt == "" {
		event.OccurredAt = time.Now().UTC().Format(time.RFC3339Nano)
	}

	c.pendingEvents = append(c.pendingEvents, event)
	c.queuedBytes += 256
}

// IsThrottled returns true if the memory queue exceeds 50% capacity.
func (c *RecorderClient) IsThrottled() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.queuedBytes >= c.cfg.MaxQueueBytes/2
}

// Flush builds a batch of pending items and attempts to send it to the Recorder.
// If sending fails and Spooler is configured, it spills the batch to disk.
func (c *RecorderClient) Flush(ctx context.Context) error {
	c.deliveryMu.Lock()
	defer c.deliveryMu.Unlock()
	if c.closed {
		return nil
	}
	drainErr := c.drainSpool(ctx)
	if errors.Is(drainErr, errRecorderRevoked) {
		return drainErr
	}
	processed, spooled, err := c.flushBatch(ctx, drainErr)
	if spooled {
		return nil
	}
	if processed || drainErr != nil {
		return errors.Join(drainErr, err)
	}

	lastAck := c.lastAckAt
	if lastAck.IsZero() {
		lastAck = c.startedAt
	}
	if time.Since(lastAck) < 20*time.Second {
		return nil
	}
	batch := c.newBatch()
	body, err := json.Marshal(batch)
	if err != nil {
		return err
	}
	return c.postBatchHTTP(ctx, body, 0)
}

func (c *RecorderClient) newBatch() recordingBatch {
	return recordingBatch{
		SessionID: c.cfg.SessionID, Epoch: c.cfg.Epoch,
		LeaseTTLSeconds: int(c.cfg.LeaseTTL.Seconds()),
		Frames:          []RecordedFrame{},
		Events:          []RecordedEvent{},
	}
}

// flushBatch keeps the queued items until Recorder ACKs them or the disk copy is committed.
func (c *RecorderClient) flushBatch(ctx context.Context, sendErr error) (processed, spooled bool, err error) {
	batch := c.newBatch()
	const overhead = 128
	size := 0
	c.mu.Lock()
	for i, j := 0, 0; i < len(c.pendingFrames) || j < len(c.pendingEvents); {
		isFrame := i < len(c.pendingFrames) &&
			(j == len(c.pendingEvents) || c.pendingFrames[i].Seq < c.pendingEvents[j].Seq)
		itemSize := 256
		if isFrame {
			f := c.pendingFrames[i]
			itemSize = len(f.PayloadBase64) + len(f.WindowTitle) + len(f.ProcessName) + 128
		}
		if size > 0 && size+itemSize+overhead > c.cfg.MaxBatchBytes {
			break
		}
		size += itemSize
		if isFrame {
			batch.Frames = append(batch.Frames, c.pendingFrames[i])
			i++
		} else {
			batch.Events = append(batch.Events, c.pendingEvents[j])
			j++
		}
	}
	c.mu.Unlock()
	if size == 0 {
		return false, false, nil
	}
	body, err := json.Marshal(batch)
	if err != nil {
		return true, false, fmt.Errorf("recorder client: marshal batch: %w", err)
	}
	if sendErr == nil {
		sendErr = c.postBatchHTTP(ctx, body, batch.lastSequence())
	}
	if sendErr != nil {
		if errors.Is(sendErr, errRecorderRevoked) {
			return true, false, sendErr
		}
		if c.cfg.Spooler == nil {
			return true, false, fmt.Errorf("recorder client: batch not acknowledged: %w", sendErr)
		}
		spoolIdx := c.spoolIndex.Add(1)
		if diskErr := c.cfg.Spooler.WriteBatch(c.cfg.SessionID, spoolIdx, body); diskErr != nil {
			return true, false, errors.Join(sendErr, diskErr)
		}
		spooled = true
	}

	c.mu.Lock()
	clear(c.pendingFrames[:len(batch.Frames)])
	clear(c.pendingEvents[:len(batch.Events)])
	c.pendingFrames = c.pendingFrames[len(batch.Frames):]
	c.pendingEvents = c.pendingEvents[len(batch.Events):]
	c.queuedBytes -= size
	c.mu.Unlock()
	return true, spooled, sendErr
}

func (c *RecorderClient) postBatchHTTP(ctx context.Context, body []byte, expectedSeq int64) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.cfg.IngestURL, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.cfg.IngestToken != "" {
		req.Header.Set("Authorization", "Bearer "+c.cfg.IngestToken)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusGone {
		c.mu.Lock()
		c.closed = true
		c.mu.Unlock()
		return errRecorderRevoked
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("recorder batch HTTP %d", resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4097))
	if err != nil || len(raw) > 4096 {
		return errors.New("recorder client: incomplete batch response")
	}
	var ack BatchACK
	if err := json.Unmarshal(raw, &ack); err != nil {
		return fmt.Errorf("recorder client: decode ACK: %w", err)
	}
	if ack.SessionID != c.cfg.SessionID || ack.Epoch != c.cfg.Epoch ||
		(ack.Status != "" && ack.Status != "ok") || ack.AckHighWatermarkSeq < expectedSeq {
		return fmt.Errorf("recorder client: incomplete ACK (sequence %d, require %d)", ack.AckHighWatermarkSeq, expectedSeq)
	}
	c.ackedSeq.Store(max(ack.AckHighWatermarkSeq, c.ackedSeq.Load()))
	c.lastAckAt = time.Now().UTC()
	return nil
}

func (c *RecorderClient) spooledLastSequence(b SpooledBatch) (int64, error) {
	var batch recordingBatch
	if err := json.Unmarshal(b.Payload, &batch); err != nil {
		return 0, fmt.Errorf("recorder client: invalid spooled batch %d: %w", b.BatchIndex, err)
	}
	last := batch.lastSequence()
	if batch.SessionID != c.cfg.SessionID || batch.Epoch != c.cfg.Epoch || last <= 0 {
		return 0, fmt.Errorf("recorder client: invalid spooled batch %d metadata", b.BatchIndex)
	}
	return last, nil
}

func (c *RecorderClient) drainSpool(ctx context.Context) error {
	if c.cfg.Spooler == nil {
		return nil
	}
	batches, err := c.cfg.Spooler.ReadPendingBatches(c.cfg.SessionID)
	if err != nil || len(batches) == 0 {
		return err
	}

	for _, b := range batches {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		last, err := c.spooledLastSequence(b)
		if err != nil {
			return err
		}
		if err := c.postBatchHTTP(ctx, b.Payload, last); err != nil {
			return err
		}
		if err := c.cfg.Spooler.RemoveBatch(b.FilePath); err != nil {
			return err
		}
	}
	return nil
}

// Complete notifies Recorder that the session has ended and flushes all remaining items.
func (c *RecorderClient) Complete(ctx context.Context, status, reason string) error {
	c.deliveryMu.Lock()
	defer c.deliveryMu.Unlock()
	c.mu.Lock()
	c.closed = true
	c.mu.Unlock()

	unconfirmed := c.drainSpool(ctx)
	if errors.Is(unconfirmed, errRecorderRevoked) {
		return unconfirmed
	}
	for {
		processed, spooled, err := c.flushBatch(ctx, unconfirmed)
		if !processed {
			break
		}
		if err != nil && !spooled {
			return err
		}
		if unconfirmed == nil {
			unconfirmed = err
		}
	}
	if unconfirmed != nil {
		return fmt.Errorf("recorder client: session still has unconfirmed batches: %w", unconfirmed)
	}

	base, ok := strings.CutSuffix(c.cfg.IngestURL, "/batch")
	if !ok {
		return errors.New("recorder client: invalid batch endpoint")
	}
	completeURL := base + "/complete"
	completePayload := map[string]any{
		"epoch":  c.cfg.Epoch,
		"status": status,
		"reason": reason,
	}
	body, _ := json.Marshal(completePayload)

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, completeURL, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.cfg.IngestToken != "" {
		req.Header.Set("Authorization", "Bearer "+c.cfg.IngestToken)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("recorder complete HTTP %d", resp.StatusCode)
	}
	var ack struct {
		OK        bool   `json:"ok"`
		SessionID string `json:"session_id"`
		Epoch     *int64 `json:"epoch"`
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4097))
	if err != nil || len(raw) > 4096 || json.Unmarshal(raw, &ack) != nil || !ack.OK ||
		ack.SessionID != "" && ack.SessionID != c.cfg.SessionID || ack.Epoch != nil && *ack.Epoch != c.cfg.Epoch {
		return errors.New("recorder client: unconfirmed completion")
	}
	if c.cfg.Spooler != nil {
		return c.cfg.Spooler.RemoveSession(c.cfg.SessionID)
	}
	return nil
}
