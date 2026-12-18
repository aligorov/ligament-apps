//go:build windows

package linkagent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"runtime"
	"sync/atomic"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32 = windows.NewLazySystemDLL("user32.dll")
	gdi32  = windows.NewLazySystemDLL("gdi32.dll")

	procGetDC                   = user32.NewProc("GetDC")
	procReleaseDC               = user32.NewProc("ReleaseDC")
	procGetSystemMetrics        = user32.NewProc("GetSystemMetrics")
	procGetLastInputInfo        = user32.NewProc("GetLastInputInfo")
	procSetProcessDPIAware      = user32.NewProc("SetProcessDPIAware")
	procCreateCompatibleDC      = gdi32.NewProc("CreateCompatibleDC")
	procDeleteDC                = gdi32.NewProc("DeleteDC")
	procCreateDIBSection        = gdi32.NewProc("CreateDIBSection")
	procSelectObject            = gdi32.NewProc("SelectObject")
	procDeleteObject            = gdi32.NewProc("DeleteObject")
	procBitBlt                  = gdi32.NewProc("BitBlt")
	procSetPriorityClass        = kernel32.NewProc("SetPriorityClass")
	procSetNamedPipeHandleState = kernel32.NewProc("SetNamedPipeHandleState")
	procGetTickCount64          = kernel32.NewProc("GetTickCount64")
)

const (
	smCxVirtualScreen = 78
	smCyVirtualScreen = 79
	smXVirtualScreen  = 76
	smYVirtualScreen  = 77

	srccopy    = 0x00CC0020
	captureblt = 0x40000000

	belowNormalPriorityClass = 0x00004000
	pipeReadmodeMessage      = 0x00000002
)

type lastInputInfo struct {
	cbSize uint32
	dwTime uint32
}

type bitmapInfo struct {
	Header struct {
		Size          uint32
		Width         int32
		Height        int32
		Planes        uint16
		BitCount      uint16
		Compression   uint32
		SizeImage     uint32
		XPelsPerMeter int32
		YPelsPerMeter int32
		ClrUsed       uint32
		ClrImportant  uint32
	}
}

// RunCaptureWorker runs the headless screen capture loop inside a user RDP/WTS session.
func RunCaptureWorker(ctx context.Context, pipePath string, sessionID uint32, targetFPS float64, quality int, options ...CaptureWorkerOptions) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	if procSetProcessDPIAware.Find() == nil {
		_, _, _ = procSetProcessDPIAware.Call()
	}
	if procSetPriorityClass.Find() == nil {
		curProcess, _ := windows.GetCurrentProcess()
		_, _, _ = procSetPriorityClass.Call(uintptr(curProcess), uintptr(belowNormalPriorityClass))
	}

	if targetFPS <= 0 || targetFPS > 5.0 {
		targetFPS = 1.0
	}
	if quality <= 0 || quality > 100 {
		quality = 65
	}

	// Connect to supervisor's Named Pipe
	pipePathUTF16, err := windows.UTF16PtrFromString(pipePath)
	if err != nil {
		return fmt.Errorf("worker: invalid pipe path: %w", err)
	}

	var pipeHandle windows.Handle
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		h, err := windows.CreateFile(
			pipePathUTF16,
			windows.GENERIC_READ|windows.GENERIC_WRITE,
			0,
			nil,
			windows.OPEN_EXISTING,
			0,
			0,
		)
		if err == nil {
			pipeHandle = h
			break
		}
		if !errors.Is(err, windows.ERROR_PIPE_BUSY) && !errors.Is(err, windows.ERROR_FILE_NOT_FOUND) {
			return fmt.Errorf("worker: connect pipe: %w", err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	defer windows.CloseHandle(pipeHandle)

	// Set pipe to message mode
	mode := uint32(pipeReadmodeMessage)
	if procSetNamedPipeHandleState.Find() == nil {
		_, _, _ = procSetNamedPipeHandleState.Call(uintptr(pipeHandle), uintptr(unsafe.Pointer(&mode)), 0, 0)
	}

	if len(options) > 0 && options[0].ShowIndicator {
		workerCtx, cancel := context.WithDeadline(ctx, options[0].ExpiresAt)
		defer cancel()
		var userStopped atomic.Bool
		stopIndicator, err := showRecordingIndicator(workerCtx, options[0], func() {
			userStopped.Store(true)
			cancel()
		})
		if err != nil {
			_ = writeWorkerMessage(pipeHandle, WorkerEventMessage{Type: WorkerMsgEvent, EventKind: "indicator_unavailable", OccurredAt: time.Now().UTC().Format(time.RFC3339Nano)})
			return err
		}
		defer stopIndicator()
		defer func() {
			if userStopped.Load() {
				_ = writeWorkerMessage(pipeHandle, WorkerEventMessage{Type: WorkerMsgEvent, EventKind: "user_stopped", OccurredAt: time.Now().UTC().Format(time.RFC3339Nano)})
			}
		}()
		ctx = workerCtx
	}

	var prevHash [sha256.Size]byte
	var missing bool
	markGap := func() error {
		if missing {
			return nil
		}
		missing = true
		return writeWorkerMessage(pipeHandle, WorkerEventMessage{Type: WorkerMsgEvent, EventKind: "capture_unavailable", OccurredAt: time.Now().UTC().Format(time.RFC3339Nano)})
	}
	var seq int64
	lastHeartbeat := time.Now()

	frameInterval := time.Duration(float64(time.Second) / targetFPS)
	ticker := time.NewTicker(frameInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
		}

		// Adjust capture rate if user is idle
		idleSeconds := queryUserIdleSeconds()
		if idleSeconds > 10.0 {
			// Idle mode: capture only 1 frame every 10 seconds
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(time.Duration(10.0-1.0/targetFPS) * time.Second):
			}
		}

		if len(options) > 0 && options[0].ShowIndicator {
			expected := WTSSession{SessionID: sessionID, Username: options[0].Username, Domain: options[0].Domain, LogonTime: options[0].LogonTime}
			sessions, err := EnumerateAllWTSSessions()
			valid := false
			if err == nil {
				for _, session := range sessions {
					if consoleSessionMatches(expected, session) {
						valid = true
						break
					}
				}
			}
			if !valid {
				_ = writeWorkerMessage(pipeHandle, WorkerEventMessage{Type: WorkerMsgEvent, EventKind: "session_inactive", OccurredAt: time.Now().UTC().Format(time.RFC3339Nano)})
				return errors.New("console recording: active user changed")
			}
		}

		if err := ctx.Err(); err != nil {
			return err
		}

		// Stay on the authorized user's desktop. Never switch to Winlogon.
		if locked, _ := queryWTSSessionLockAndLogon(sessionID); locked {
			if err := markGap(); err != nil {
				return err
			}
			continue
		}

		img, w, h, err := captureScreenGDI()
		if err != nil {
			if err := markGap(); err != nil {
				return err
			}
			continue
		}

		currentHash := sha256.Sum256(img.Pix)
		if seq > 0 && !missing && currentHash == prevHash {
			// Screen is identical. Send heartbeat every 5 seconds to keep pipe alive.
			if time.Since(lastHeartbeat) > 5*time.Second {
				_ = writeWorkerMessage(pipeHandle, map[string]any{"type": WorkerMsgHeartbeat, "ts": time.Now().UnixMilli()})
				lastHeartbeat = time.Now()
			}
			continue
		}

		// Content changed: encode to JPEG
		var jpegBuf bytes.Buffer
		if err := jpeg.Encode(&jpegBuf, img, &jpeg.Options{Quality: quality}); err != nil || jpegBuf.Len() > 8<<20 {
			if err := markGap(); err != nil {
				return err
			}
			continue
		}

		seq++
		msg := WorkerFrameMessage{
			Type:          WorkerMsgFrame,
			Seq:           seq,
			Width:         w,
			Height:        h,
			Codec:         "jpeg",
			PayloadBase64: base64.StdEncoding.EncodeToString(jpegBuf.Bytes()),
			CapturedAt:    time.Now().UTC().Format(time.RFC3339Nano),
		}

		if err := writeWorkerMessage(pipeHandle, msg); err != nil {
			return fmt.Errorf("worker: pipe write failed: %w", err)
		}

		prevHash = currentHash
		missing = false
		lastHeartbeat = time.Now()
	}
}

func queryUserIdleSeconds() float64 {
	if procGetLastInputInfo.Find() != nil || procGetTickCount64.Find() != nil {
		return 0
	}
	var info lastInputInfo
	info.cbSize = uint32(unsafe.Sizeof(info))
	r, _, _ := procGetLastInputInfo.Call(uintptr(unsafe.Pointer(&info)))
	if r == 0 {
		return 0
	}
	tick, _, _ := procGetTickCount64.Call()
	diff := uint64(tick) - uint64(info.dwTime)
	return float64(diff) / 1000.0
}

func captureScreenGDI() (*image.RGBA, int, int, error) {
	if procGetDC.Find() != nil || procBitBlt.Find() != nil {
		return nil, 0, 0, errors.New("gdi: unavailable")
	}

	w := getSystemMetric(smCxVirtualScreen)
	h := getSystemMetric(smCyVirtualScreen)
	x := getSystemMetric(smXVirtualScreen)
	y := getSystemMetric(smYVirtualScreen)

	if w <= 0 || h <= 0 {
		w = getSystemMetric(0) // SM_CXSCREEN
		h = getSystemMetric(1) // SM_CYSCREEN
		x = 0
		y = 0
	}
	if w <= 0 || h <= 0 {
		return nil, 0, 0, errors.New("gdi: invalid screen dimensions")
	}

	hdcScreenR, _, _ := procGetDC.Call(0)
	if hdcScreenR == 0 {
		return nil, 0, 0, errors.New("gdi: GetDC failed")
	}
	hdcScreen := windows.Handle(hdcScreenR)
	defer procReleaseDC.Call(0, uintptr(hdcScreen))

	hdcMemR, _, _ := procCreateCompatibleDC.Call(uintptr(hdcScreen))
	if hdcMemR == 0 {
		return nil, 0, 0, errors.New("gdi: CreateCompatibleDC failed")
	}
	hdcMem := windows.Handle(hdcMemR)
	defer procDeleteDC.Call(uintptr(hdcMem))

	var bi bitmapInfo
	bi.Header.Size = uint32(unsafe.Sizeof(bi.Header))
	bi.Header.Width = int32(w)
	bi.Header.Height = -int32(h) // Top-down DIB
	bi.Header.Planes = 1
	bi.Header.BitCount = 32
	bi.Header.Compression = 0 // BI_RGB

	var pBits *byte
	hBmpR, _, _ := procCreateDIBSection.Call(
		uintptr(hdcScreen),
		uintptr(unsafe.Pointer(&bi)),
		0,
		uintptr(unsafe.Pointer(&pBits)),
		0,
		0,
	)
	if hBmpR == 0 || pBits == nil {
		return nil, 0, 0, errors.New("gdi: CreateDIBSection failed")
	}
	hBmp := windows.Handle(hBmpR)
	defer procDeleteObject.Call(uintptr(hBmp))

	procSelectObject.Call(uintptr(hdcMem), uintptr(hBmp))

	r, _, _ := procBitBlt.Call(
		uintptr(hdcMem), 0, 0, uintptr(w), uintptr(h),
		uintptr(hdcScreen), uintptr(x), uintptr(y),
		uintptr(srccopy|captureblt),
	)
	if r == 0 {
		return nil, 0, 0, errors.New("gdi: BitBlt failed")
	}

	stride := w * 4
	rawBytes := unsafe.Slice(pBits, w*h*4)
	img := &image.RGBA{
		Pix:    make([]byte, len(rawBytes)),
		Stride: stride,
		Rect:   image.Rect(0, 0, w, h),
	}

	// GDI 32-bit DIB is BGRA, convert to RGBA
	for i := 0; i < len(rawBytes); i += 4 {
		img.Pix[i] = rawBytes[i+2]   // R
		img.Pix[i+1] = rawBytes[i+1] // G
		img.Pix[i+2] = rawBytes[i]   // B
		img.Pix[i+3] = 0xFF          // A
	}

	return img, w, h, nil
}

func getSystemMetric(idx int) int {
	if procGetSystemMetrics.Find() != nil {
		return 0
	}
	r, _, _ := procGetSystemMetrics.Call(uintptr(idx))
	return int(int32(r))
}

func writeWorkerMessage(h windows.Handle, msg any) error {
	data, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	var written uint32
	return windows.WriteFile(h, data, &written, nil)
}
