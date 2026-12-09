package linkagent

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"
)

// SpooledBatch represents a batch of frames/events stored on local disk.
type SpooledBatch struct {
	SessionID  string    `json:"session_id"`
	BatchIndex int64     `json:"batch_index"`
	CreatedAt  time.Time `json:"created_at"`
	Payload    []byte    `json:"payload"`
	FilePath   string    `json:"-"`
	ByteSize   int64     `json:"-"`
}

// DiskSpooler manages temporary local disk persistence for session recordings
// during network drops or Recorder outages.
type DiskSpooler struct {
	baseDir  string
	maxBytes int64
	mu       sync.Mutex
}

// NewDiskSpooler initializes a spooler rooted at baseDir with maxBytes quota limit.
func NewDiskSpooler(baseDir string, maxBytes int64) (*DiskSpooler, error) {
	if baseDir == "" {
		baseDir = defaultSpoolDirectory()
	}
	if maxBytes <= 0 {
		maxBytes = 5 * 1024 * 1024 * 1024 // 5 GB default quota
	}
	if err := ensureSecureDirectory(baseDir); err != nil {
		return nil, fmt.Errorf("spooler: ensure base dir %s: %w", baseDir, err)
	}
	return &DiskSpooler{
		baseDir:  baseDir,
		maxBytes: maxBytes,
	}, nil
}

// WriteBatch persists an unconfirmed batch to disk under baseDir/{sessionID}/{index}.chunk.
func (s *DiskSpooler) WriteBatch(sessionID string, batchIndex int64, payload []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	sessionDir := filepath.Join(s.baseDir, sessionID)
	if err := ensureSecureDirectory(sessionDir); err != nil {
		return fmt.Errorf("spooler: ensure session dir: %w", err)
	}

	fileName := fmt.Sprintf("%012d.chunk", batchIndex)
	filePath := filepath.Join(sessionDir, fileName)
	if _, err := os.Lstat(filePath); !errors.Is(err, os.ErrNotExist) {
		if err != nil {
			return fmt.Errorf("spooler: check chunk: %w", err)
		}
		return fmt.Errorf("spooler: chunk %s still awaiting ACK", fileName)
	}

	record := SpooledBatch{
		SessionID:  sessionID,
		BatchIndex: batchIndex,
		CreatedAt:  time.Now().UTC(),
		Payload:    payload,
	}

	data, err := json.Marshal(record)
	if err != nil {
		return fmt.Errorf("spooler: marshal batch: %w", err)
	}

	var used int64
	err = filepath.WalkDir(s.baseDir, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || filepath.Ext(path) != ".chunk" {
			return nil
		}
		info, err := entry.Info()
		if err == nil {
			used += info.Size()
		}
		return err
	})
	if err != nil {
		return fmt.Errorf("spooler: check quota: %w", err)
	}
	if used+int64(len(data)) > s.maxBytes {
		return fmt.Errorf("spooler: quota reached (%d bytes), queued chunks still await ACK", s.maxBytes)
	}

	f, err := os.CreateTemp(sessionDir, fileName+".*.tmp")
	if err != nil {
		return fmt.Errorf("spooler: create temp chunk: %w", err)
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	if err = errors.Join(err, f.Close()); err != nil {
		return fmt.Errorf("spooler: persist temp chunk: %w", err)
	}
	if err := os.Rename(f.Name(), filePath); err != nil {
		return fmt.Errorf("spooler: commit chunk: %w", err)
	}
	return nil
}

// ReadPendingBatches returns all spooled batches for sessionID sorted by batch index ascending.
func (s *DiskSpooler) ReadPendingBatches(sessionID string) ([]SpooledBatch, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	sessionDir := filepath.Join(s.baseDir, sessionID)
	entries, err := os.ReadDir(sessionDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}

	batches := make([]SpooledBatch, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || filepath.Ext(entry.Name()) != ".chunk" {
			continue
		}
		path := filepath.Join(sessionDir, entry.Name())
		info, err := entry.Info()
		if err != nil {
			return nil, fmt.Errorf("spooler: stat chunk %s: %w", entry.Name(), err)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, fmt.Errorf("spooler: read chunk %s: %w", entry.Name(), err)
		}
		var record SpooledBatch
		if err := json.Unmarshal(data, &record); err != nil {
			return nil, fmt.Errorf("spooler: decode chunk %s: %w", entry.Name(), err)
		}
		if record.SessionID != sessionID || record.BatchIndex <= 0 || len(record.Payload) == 0 {
			return nil, fmt.Errorf("spooler: invalid chunk %s metadata", entry.Name())
		}
		record.FilePath = path
		record.ByteSize = info.Size()
		batches = append(batches, record)
	}

	sort.Slice(batches, func(i, j int) bool {
		return batches[i].BatchIndex < batches[j].BatchIndex
	})

	return batches, nil
}

// RemoveBatch deletes an acknowledged batch file from disk.
func (s *DiskSpooler) RemoveBatch(filePath string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return os.Remove(filePath)
}

// RemoveSession deletes the entire session directory after complete/drain.
func (s *DiskSpooler) RemoveSession(sessionID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	sessionDir := filepath.Join(s.baseDir, sessionID)
	return os.RemoveAll(sessionDir)
}
