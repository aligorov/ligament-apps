//go:build windows

package linkagent

import (
	"os"
	"sync/atomic"
	"syscall"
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
	}{
		{"click", 0x0202, 0}, {"keyboard", 0x0100, 0x20}, {"close", 0x0010, 0}, {"hidden", 0x0018, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			stopped := make(chan struct{})
			var n atomic.Int32
			closeWindow, err := showRecordingIndicator(t.Context(), CaptureWorkerOptions{RequesterName: "Тест", ExpiresAt: time.Now().Add(time.Minute)}, func() {
				if n.Add(1) == 1 {
					close(stopped)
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
			var tip uintptr
			getWindow, getClass := user32.NewProc("GetWindow"), user32.NewProc("GetClassNameW")
			enumWindows := user32.NewProc("EnumWindows")
			enum := syscall.NewCallback(func(candidate, _ uintptr) uintptr {
				owner, _, _ := getWindow.Call(candidate, 4) // GW_OWNER
				var name [64]uint16
				getClass.Call(candidate, uintptr(unsafe.Pointer(&name[0])), uintptr(len(name)))
				if owner == hwnd && windows.UTF16ToString(name[:]) == "tooltips_class32" {
					tip = candidate
					return 0
				}
				return 1
			})
			enumWindows.Call(enum, 0)
			if tip == 0 {
				t.Fatal("recording tooltip not found")
			}
			if count, _, _ := user32.NewProc("SendMessageW").Call(tip, 0x040d, 0, 0); count == 0 {
				t.Fatal("recording tooltip has no attached text")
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
			user32.NewProc("PostMessageW").Call(hwnd, tc.message, tc.param, 0)
			select {
			case <-stopped:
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
