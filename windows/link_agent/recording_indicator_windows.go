//go:build windows

package linkagent

import (
	"context"
	"errors"
	"fmt"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

type recordingWindowClass struct {
	Size, Style                   uint32
	Procedure                     uintptr
	ClassExtra, WindowExtra       int32
	Instance, Icon, Cursor, Brush windows.Handle
	Menu, Name                    *uint16
	SmallIcon                     windows.Handle
}

type recordingWindowMessage struct {
	Window  windows.Handle
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	X, Y    int32
	Private uint32
}

// showRecordingIndicator returns only after the visible stop control was drawn.
// Its window belongs to this capture process and to the user's desktop.
func showRecordingIndicator(ctx context.Context, options CaptureWorkerOptions, onStop func()) (func(), error) {
	ready := make(chan error, 1)
	done := make(chan struct{})
	windowCtx, cancel := context.WithCancel(ctx)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		defer close(done)
		register := user32.NewProc("RegisterClassExW")
		create := user32.NewProc("CreateWindowExW")
		defWindow := user32.NewProc("DefWindowProcW")
		destroy := user32.NewProc("DestroyWindow")
		postQuit := user32.NewProc("PostQuitMessage")
		post := user32.NewProc("PostMessageW")
		getMessage := user32.NewProc("GetMessageW")
		translate := user32.NewProc("TranslateMessage")
		dispatch := user32.NewProc("DispatchMessageW")
		show := user32.NewProc("ShowWindow")
		update := user32.NewProc("UpdateWindow")
		isVisible := user32.NewProc("IsWindowVisible")
		send := user32.NewProc("SendMessageW")
		stock := gdi32.NewProc("GetStockObject")
		module := kernel32.NewProc("GetModuleHandleW")
		for _, proc := range []*windows.LazyProc{register, create, defWindow, destroy, postQuit, post,
			getMessage, translate, dispatch, show, update, isVisible, send, stock, module} {
			if err := proc.Find(); err != nil {
				ready <- err
				return
			}
		}
		instance, _, _ := module.Call(0)
		className, _ := windows.UTF16PtrFromString("LigamentRecordingIndicator")
		var stop sync.Once
		procedure := syscall.NewCallback(func(hwnd uintptr, message uint32, wParam, lParam uintptr) uintptr {
			switch message {
			case 0x0111: // WM_COMMAND
				if uint16(wParam) != 1001 {
					break
				}
				fallthrough
			case 0x0010: // WM_CLOSE
				stop.Do(onStop)
				destroy.Call(hwnd)
				return 0
			case 0x0005: // WM_SIZE, SIZE_MINIMIZED
				if wParam == 1 {
					stop.Do(onStop)
				}
			case 0x0018: // WM_SHOWWINDOW
				if wParam == 0 {
					stop.Do(onStop)
				}
			case 0x0002: // WM_DESTROY
				stop.Do(onStop)
				postQuit.Call(0)
				return 0
			}
			result, _, _ := defWindow.Call(hwnd, uintptr(message), wParam, lParam)
			return result
		})
		class := recordingWindowClass{Size: uint32(unsafe.Sizeof(recordingWindowClass{})),
			Procedure: procedure, Instance: windows.Handle(instance), Brush: windows.Handle(6), Name: className}
		if atom, _, err := register.Call(uintptr(unsafe.Pointer(&class))); atom == 0 {
			ready <- fmt.Errorf("recording indicator class: %w", err)
			return
		}
		title, _ := windows.UTF16PtrFromString("Ligament Recorder — идёт запись экрана")
		width, height := uintptr(510), uintptr(175)
		x := uintptr(40)
		if screen, _, _ := procGetSystemMetrics.Call(0); screen > width+40 {
			x = screen - width - 20
		}
		hwnd, _, err := create.Call(0x00000088, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(title)),
			0x00C80000, x, 24, width, height, 0, 0, instance, 0)
		if hwnd == 0 {
			ready <- fmt.Errorf("recording indicator window: %w", err)
			return
		}
		defer destroy.Call(hwnd)
		label := "Идёт запись экрана этого компьютера."
		if name := strings.TrimSpace(options.RequesterName); name != "" {
			if text := []rune(name); len(text) > 72 {
				name = string(text[:72]) + "…"
			}
			label += "\nЗапросил — " + name
		}
		if !options.ExpiresAt.IsZero() {
			label += ". До " + options.ExpiresAt.Local().Format("15:04")
		}
		newChild := func(kind, text string, id uintptr, x, y, width, height uintptr) uintptr {
			cls, _ := windows.UTF16PtrFromString(kind)
			content, err := windows.UTF16PtrFromString(text)
			if err != nil {
				return 0
			}
			child, _, _ := create.Call(0, uintptr(unsafe.Pointer(cls)), uintptr(unsafe.Pointer(content)),
				0x50000000, x, y, width, height, hwnd, id, instance, 0)
			font, _, _ := stock.Call(17) // DEFAULT_GUI_FONT
			if child != 0 {
				send.Call(child, 0x0030, font, 1)
			}
			return child
		}
		if newChild("STATIC", label, 0, 14, 12, 468, 54) == 0 ||
			newChild("BUTTON", "Остановить запись", 1001, 270, 77, 214, 34) == 0 {
			ready <- errors.New("recording indicator controls unavailable")
			return
		}
		show.Call(hwnd, 4) // SW_SHOWNOACTIVATE
		update.Call(hwnd)
		if visible, _, _ := isVisible.Call(hwnd); visible == 0 {
			ready <- errors.New("recording indicator is not visible")
			return
		}
		defer stop.Do(onStop)
		ready <- nil
		go func() {
			select {
			case <-windowCtx.Done():
				post.Call(hwnd, 0x0010, 0, 0)
			case <-done:
			}
		}()
		var message recordingWindowMessage
		for {
			result, _, _ := getMessage.Call(uintptr(unsafe.Pointer(&message)), 0, 0, 0)
			if result == 0 || int32(result) == -1 {
				return
			}
			translate.Call(uintptr(unsafe.Pointer(&message)))
			dispatch.Call(uintptr(unsafe.Pointer(&message)))
		}
	}()
	select {
	case err := <-ready:
		if err != nil {
			cancel()
			<-done
			return nil, err
		}
	case <-ctx.Done():
		cancel()
		return nil, ctx.Err()
	case <-time.After(10 * time.Second):
		cancel()
		return nil, errors.New("recording indicator did not become visible")
	}
	return func() { cancel(); <-done }, nil
}
