package linkagent

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// UpdateManager координирует предзагрузку и установку релизных пакетов ПК.
type UpdateManager struct {
	mu              sync.Mutex
	cacheDir        string
	status          string
	version         string
	progress        int
	lastErr         string
	stagedHashes    map[string]string
	launchInstaller func(string, int) error
}

func NewUpdateManager(cacheDir string) *UpdateManager {
	if cacheDir == "" {
		cacheDir = defaultUpdateCacheDir()
	}
	_ = ensureSecureUpdateDir(cacheDir)
	return &UpdateManager{
		cacheDir:        cacheDir,
		status:          "idle",
		stagedHashes:    make(map[string]string),
		launchInstaller: executeInstallerDetached,
	}
}

func validateUpdateVersion(version string) error {
	v := strings.TrimSpace(version)
	if v == "" || len(v) > 64 || strings.Contains(v, "..") || strings.HasPrefix(v, "-") || strings.HasPrefix(v, ".") {
		return errors.New("invalid update version")
	}
	for i := 0; i < len(v); i++ {
		ch := v[i]
		isAlphaNum := (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
		if !isAlphaNum && ch != '.' && ch != '-' && ch != '_' && ch != '+' {
			return errors.New("invalid characters in update version")
		}
	}
	return nil
}

func validateExpectedSHA256(expectedSHA string) (string, error) {
	clean := strings.ToLower(strings.TrimSpace(expectedSHA))
	if len(clean) != 64 {
		return "", errors.New("valid sha256 checksum is required")
	}
	if _, err := hex.DecodeString(clean); err != nil {
		return "", errors.New("invalid sha256 hex format")
	}
	return clean, nil
}

func hashFileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// StageUpdate скачивает пакет в защищённый кэш и строго сверяет SHA-256.
func (m *UpdateManager) StageUpdate(ctx context.Context, rawServerURL, rawDownloadURL, version, expectedSHA string, send func(any) error) error {
	if err := validateUpdateVersion(version); err != nil {
		m.fail(send, version, err.Error())
		return err
	}
	cleanSHA, err := validateExpectedSHA256(expectedSHA)
	if err != nil {
		m.fail(send, version, err.Error())
		return err
	}
	if err := ensureSecureUpdateDir(m.cacheDir); err != nil {
		m.fail(send, version, fmt.Sprintf("secure cache dir: %v", err))
		return err
	}

	m.mu.Lock()
	if m.status == "staging" || m.status == "applying" {
		m.mu.Unlock()
		return errors.New("update already in progress")
	}
	m.status = "staging"
	m.version = version
	m.progress = 0
	m.lastErr = ""
	m.mu.Unlock()

	m.notify(send, "staging", version, 0, "")

	fullURL, err := resolvePackageURL(rawServerURL, rawDownloadURL)
	if err != nil {
		m.fail(send, version, fmt.Sprintf("invalid download URL: %v", err))
		return err
	}

	targetPath := filepath.Join(m.cacheDir, fmt.Sprintf("ligament_%s.msi", version))
	tempPath := targetPath + ".tmp"

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fullURL, nil)
	if err != nil {
		m.fail(send, version, fmt.Sprintf("create download request: %v", err))
		return err
	}

	client := &http.Client{Timeout: 15 * time.Minute}
	resp, err := client.Do(req)
	if err != nil {
		m.fail(send, version, fmt.Sprintf("download failed: %v", err))
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		m.fail(send, version, fmt.Sprintf("server HTTP %d", resp.StatusCode))
		return fmt.Errorf("server returned HTTP %d", resp.StatusCode)
	}

	out, err := os.OpenFile(tempPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		m.fail(send, version, fmt.Sprintf("create temp file: %v", err))
		return err
	}
	defer func() {
		out.Close()
		_ = os.Remove(tempPath)
	}()

	hasher := sha256.New()
	writer := io.MultiWriter(out, hasher)

	totalBytes := resp.ContentLength
	var downloaded int64

	buf := make([]byte, 64*1024)
	lastReport := time.Now()

	for {
		n, readErr := resp.Body.Read(buf)
		if n > 0 {
			if _, wErr := writer.Write(buf[:n]); wErr != nil {
				m.fail(send, version, fmt.Sprintf("write file: %v", wErr))
				return wErr
			}
			downloaded += int64(n)
			if totalBytes > 0 && time.Since(lastReport) > 2*time.Second {
				progress := int(float64(downloaded) / float64(totalBytes) * 100)
				m.notify(send, "staging", version, progress, "")
				lastReport = time.Now()
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			m.fail(send, version, fmt.Sprintf("stream read failed: %v", readErr))
			return readErr
		}
	}
	_ = out.Close()

	calculatedSHA := hex.EncodeToString(hasher.Sum(nil))
	if !strings.EqualFold(calculatedSHA, cleanSHA) {
		m.fail(send, version, fmt.Sprintf("sha256 mismatch: got %s, want %s", calculatedSHA, cleanSHA))
		return errors.New("sha256 checksum mismatch")
	}

	if err := os.Rename(tempPath, targetPath); err != nil {
		m.fail(send, version, fmt.Sprintf("rename temp file: %v", err))
		return err
	}

	m.mu.Lock()
	m.status = "staged"
	m.progress = 100
	m.stagedHashes[targetPath] = cleanSHA
	m.mu.Unlock()

	m.notify(send, "staged", version, 100, "")
	return nil
}

// ApplyUpdate повторно верифицирует SHA-256 пакета в кэше и запускает установщик.
func (m *UpdateManager) ApplyUpdate(ctx context.Context, rawServerURL, rawDownloadURL, version string, deadlineSec int, send func(any) error, expectedSHA ...string) error {
	if err := validateUpdateVersion(version); err != nil {
		m.fail(send, version, err.Error())
		return err
	}
	var wantSHA string
	if len(expectedSHA) > 0 && strings.TrimSpace(expectedSHA[0]) != "" {
		var err error
		wantSHA, err = validateExpectedSHA256(expectedSHA[0])
		if err != nil {
			m.fail(send, version, err.Error())
			return err
		}
	}

	targetPath := filepath.Join(m.cacheDir, fmt.Sprintf("ligament_%s.msi", version))

	m.mu.Lock()
	stagedSHA := m.stagedHashes[targetPath]
	m.mu.Unlock()
	if wantSHA == "" {
		wantSHA = stagedSHA
	}

	if _, err := os.Stat(targetPath); err != nil {
		if wantSHA == "" {
			m.fail(send, version, "sha256 checksum required to stage package")
			return errors.New("sha256 checksum required to stage package")
		}
		if stageErr := m.StageUpdate(ctx, rawServerURL, rawDownloadURL, version, wantSHA, send); stageErr != nil {
			return stageErr
		}
	} else {
		if wantSHA == "" {
			m.fail(send, version, "unstaged package without verified sha256")
			return errors.New("unstaged package without verified sha256")
		}
		diskSHA, hErr := hashFileSHA256(targetPath)
		if hErr != nil || !strings.EqualFold(diskSHA, wantSHA) {
			_ = os.Remove(targetPath)
			m.fail(send, version, "cached package sha256 verification failed")
			return errors.New("cached package sha256 verification failed")
		}
	}

	m.mu.Lock()
	m.status = "applying"
	m.mu.Unlock()

	m.notify(send, "applying", version, 100, "")

	startupDelaySec := 5
	if deadlineSec > 0 && deadlineSec < 5 {
		startupDelaySec = deadlineSec
	}

	return m.launchInstaller(targetPath, startupDelaySec)
}

func (m *UpdateManager) notify(send func(any) error, status, version string, progress int, errStr string) {
	if send == nil {
		return
	}
	_ = send(map[string]any{
		"type": "update_status",
		"payload": map[string]any{
			"status":   status,
			"version":  version,
			"progress": progress,
			"error":    errStr,
		},
	})
}

func (m *UpdateManager) fail(send func(any) error, version, errStr string) {
	m.mu.Lock()
	m.status = "failed"
	m.lastErr = errStr
	m.mu.Unlock()
	m.notify(send, "failed", version, 0, errStr)
}

func isLoopbackHost(host string) bool {
	h := host
	if parsedHost, _, err := net.SplitHostPort(host); err == nil {
		h = parsedHost
	}
	h = strings.Trim(h, "[]")
	if strings.EqualFold(h, "localhost") {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

func resolvePackageURL(base, path string) (string, error) {
	var resolved *url.URL
	if strings.HasPrefix(path, "http://") || strings.HasPrefix(path, "https://") {
		u, err := url.Parse(path)
		if err != nil {
			return "", err
		}
		resolved = u
	} else {
		baseURL, err := url.Parse(base)
		if err != nil {
			return "", err
		}
		if baseURL.Scheme == "wss" {
			baseURL.Scheme = "https"
		} else if baseURL.Scheme == "ws" {
			baseURL.Scheme = "http"
		}
		relURL, err := url.Parse(path)
		if err != nil {
			return "", err
		}
		resolved = baseURL.ResolveReference(relURL)
	}
	if resolved == nil || resolved.Host == "" {
		return "", errors.New("empty download host")
	}
	if resolved.Scheme != "https" && !(resolved.Scheme == "http" && isLoopbackHost(resolved.Host)) {
		return "", errors.New("insecure download scheme: https required")
	}
	return resolved.String(), nil
}
