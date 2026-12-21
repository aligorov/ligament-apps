//go:build windows

package linkagent

import (
	"os"
	"sync/atomic"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Exercises the indicator itself on Windows. This test never opens a capture
// device or a recording session and only sends messages to this test process.
func TestRecordingIndicatorVisibleCircleAndStop(t *testing.T) {
	class, err := windows.UTF16PtrFromString(indicatorClass)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name           string
		message, param uintptr
		reason         string
	}{
		{"click", 0x0202, 0, "user_stopped"}, {"keyboard", 0x0100, 0x20, "user_stopped"},
		{"close", 0x0010, 0, "user_stopped"}, {"hidden", 0x0018, 0, "indicator_unavailable"},
		{"minimized", 0x0005, 1, "indicator_unavailable"}, {"display", 0x007e, 0, "display_changed"},
		{"shutdown", 0, 0, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			stopped := make(chan string, 1)
			var n atomic.Int32
			closeWindow, err := showRecordingIndicator(t.Context(), CaptureWorkerOptions{RequesterName: "Тест", ExpiresAt: time.Now().Add(time.Minute)}, func(reason string) {
				if n.Add(1) == 1 {
					stopped <- reason
				}
			})
			if err != nil {
				t.Fatal(err)
			}
			defer closeWindow()
			hwnd, _, _ := user32.NewProc("FindWindowW").Call(uintptr(unsafe.Pointer(class)), 0)
			var pid uint32
			user32.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
			if hwnd == 0 || int(pid) != os.Getpid() {
				t.Fatal("test window not found")
			}
			if visible, _, _ := user32.NewProc("IsWindowVisible").Call(hwnd); visible == 0 {
				t.Fatal("invisible indicator")
			}
			var rect [4]int32
			ok, _, _ := user32.NewProc("GetWindowRect").Call(hwnd, uintptr(unsafe.Pointer(&rect)))
			d := rect[2] - rect[0]
			if ok == 0 || d < 30 || d != rect[3]-rect[1] {
				t.Fatalf("bounds %v", rect)
			}
			if child, _, _ := user32.NewProc("GetWindow").Call(hwnd, 5); child != 0 {
				t.Fatal("unexpected child of the stop control")
			}
			region, _, _ := gdi32.NewProc("CreateRectRgn").Call(0, 0, 0, 0)
			defer procDeleteObject.Call(region)
			if ok, _, _ := user32.NewProc("GetWindowRgn").Call(hwnd, region); ok == 0 {
				t.Fatal("no window region")
			}
			contains := gdi32.NewProc("PtInRegion")
			inside, _, _ := contains.Call(region, uintptr(d/2), uintptr(d/2))
			corner, _, _ := contains.Call(region, 0, 0)
			if inside == 0 || corner != 0 {
				t.Error("indicator is not round")
			}
			if tc.message == 0 {
				closeWindow()
				if n.Load() != 0 {
					t.Fatal("automatic shutdown reported as a manual stop")
				}
				return
			}
			user32.NewProc("PostMessageW").Call(hwnd, tc.message, tc.param, 0)
			select {
			case reason := <-stopped:
				if reason != tc.reason {
					t.Fatalf("stop reason = %s, want %s", reason, tc.reason)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("stop control ignored")
			}
			closeWindow()
			if n.Load() != 1 {
				t.Fatalf("stop called %d times", n.Load())
			}
		})
	}
}
