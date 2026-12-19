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

type recordingPaint struct {
	DC              windows.Handle
	Erase           int32
	Bounds          [4]int32
	Restore, Update int32
	Reserved        [32]byte
}

type recordingTooltip struct {
	Size, Flags     uint32
	Window, ID      uintptr
	Bounds          [4]int32
	Instance        uintptr
	Text            *uint16
	Param, Reserved uintptr
}

const indicatorClass = "LigamentRecordingIndicator"

// A single opaque, topmost 30-DIP circle with contrasting rims. The whole
// surface stops recording. Keep the action, requester and expiry in the
// accessible window title and in the native tooltip.
func showRecordingIndicator(ctx context.Context, options CaptureWorkerOptions, onStop func()) (func(), error) {
	ready := make(chan error, 1)
	done := make(chan struct{})
	windowCtx, cancel := context.WithCancel(ctx)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		defer close(done)
		register := user32.NewProc("RegisterClassExW")
		unregister := user32.NewProc("UnregisterClassW")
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
		module := kernel32.NewProc("GetModuleHandleW")
		cursor := user32.NewProc("LoadCursorW")
		beginPaint := user32.NewProc("BeginPaint")
		endPaint := user32.NewProc("EndPaint")
		setShape := user32.NewProc("SetWindowRgn")
		ellipse := gdi32.NewProc("CreateEllipticRgn")
		brush := gdi32.NewProc("CreateSolidBrush")
		fill := gdi32.NewProc("FillRgn")
		workArea := user32.NewProc("SystemParametersInfoW")
		initControls := windows.NewLazySystemDLL("comctl32.dll").NewProc("InitCommonControlsEx")
		for _, proc := range []*windows.LazyProc{register, unregister, create, defWindow, destroy, postQuit, post,
			getMessage, translate, dispatch, show, update, isVisible, send, module, cursor, beginPaint, endPaint,
			setShape, ellipse, brush, fill, procDeleteObject, workArea, initControls} {
			if err := proc.Find(); err != nil {
				ready <- err
				return
			}
		}
		controls := [2]uint32{8, 4} // ICC_BAR_CLASSES includes tooltip controls.
		if ok, _, _ := initControls.Call(uintptr(unsafe.Pointer(&controls))); ok == 0 {
			ready <- errors.New("recording tooltip unavailable")
			return
		}
		dpi := uintptr(96)
		if getDPI := user32.NewProc("GetDpiForSystem"); getDPI.Find() == nil {
			if d, _, _ := getDPI.Call(); d >= 96 {
				dpi = d
			}
		}
		px := func(dip uintptr) uintptr { return (dip*dpi + 48) / 96 }
		size := px(30)
		var bounds [4]int32
		if ok, _, _ := workArea.Call(0x0030, 0, uintptr(unsafe.Pointer(&bounds)), 0); ok == 0 ||
			bounds[2]-bounds[0] < int32(size+px(16)) || bounds[3]-bounds[1] < int32(size+px(48)) {
			ready <- errors.New("recording indicator has no visible work area")
			return
		}
		x, y := uintptr(bounds[2])-size-px(16), uintptr(bounds[1])+px(48)
		instance, _, _ := module.Call(0)
		className, _ := windows.UTF16PtrFromString(indicatorClass)
		var stop sync.Once
		painted := false
		procedure := syscall.NewCallback(func(hwnd uintptr, message uint32, wParam, lParam uintptr) uintptr {
			switch message {
			case 0x000f: // WM_PAINT
				var ps recordingPaint
				dc, _, _ := beginPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
				ok := dc != 0
				for i, color := range []uintptr{0x00170f0c, 0x00ffffff, 0x003025ed} { // COLORREF, BGR
					inset := px([]uintptr{0, 1, 3}[i])
					rgn, _, _ := ellipse.Call(inset, inset, size-inset, size-inset)
					b, _, _ := brush.Call(color)
					filled, _, _ := fill.Call(dc, rgn, b)
					procDeleteObject.Call(rgn)
					procDeleteObject.Call(b)
					ok = ok && filled != 0
				}
				endPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
				painted = ok
				if !ok {
					stop.Do(onStop)
				}
				return 0
			case 0x0014: // WM_ERASEBKGND
				return 1
			case 0x0100: // WM_KEYDOWN
				if wParam != 0x20 && wParam != 0x0d && wParam != 0x1b {
					break
				}
				fallthrough
			case 0x0202, 0x0010, 0x007e: // click, close or display change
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
		hand, _, _ := cursor.Call(0, 32649)
		class := recordingWindowClass{Size: uint32(unsafe.Sizeof(recordingWindowClass{})),
			Procedure: procedure, Instance: windows.Handle(instance), Cursor: windows.Handle(hand), Name: className}
		if atom, _, err := register.Call(uintptr(unsafe.Pointer(&class))); atom == 0 {
			ready <- fmt.Errorf("recording indicator class: %w", err)
			return
		}
		defer unregister.Call(uintptr(unsafe.Pointer(className)), instance)
		label := "Ligament Record · Идёт запись экрана. Нажмите, чтобы остановить."
		if name := strings.Join(strings.Fields(options.RequesterName), " "); name != "" {
			if text := []rune(name); len(text) > 72 {
				name = string(text[:72]) + "…"
			}
			label += "\nИнициатор — " + name
		}
		if !options.ExpiresAt.IsZero() {
			label += "\nДо " + options.ExpiresAt.Local().Format("15:04")
		}
		title, err := windows.UTF16PtrFromString(label)
		if err != nil {
			ready <- err
			return
		}
		hwnd, _, err := create.Call(0x00000088, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(title)),
			0x80000000, x, y, size, size, 0, 0, instance, 0)
		if hwnd == 0 {
			ready <- fmt.Errorf("recording indicator window: %w", err)
			return
		}
		defer destroy.Call(hwnd)
		shape, _, _ := ellipse.Call(0, 0, size, size)
		if shape == 0 {
			ready <- errors.New("recording shape unavailable")
			return
		}
		if ok, _, _ := setShape.Call(hwnd, shape, 1); ok == 0 {
			procDeleteObject.Call(shape)
			ready <- errors.New("recording shape not applied")
			return
		} // Windows owns the region on success.
		tipClass, _ := windows.UTF16PtrFromString("tooltips_class32")
		tip, _, _ := create.Call(8, uintptr(unsafe.Pointer(tipClass)), 0, 0x80000003, 0, 0, 0, 0, hwnd, 0, instance, 0)
		if tip == 0 {
			ready <- errors.New("recording tooltip unavailable")
			return
		}
		tool := recordingTooltip{Size: uint32(unsafe.Sizeof(recordingTooltip{})), Flags: 0x11, Window: hwnd, ID: hwnd, Text: title}
		send.Call(tip, 0x0418, 0, px(330))                           // TTM_SETMAXTIPWIDTH
		send.Call(tip, 0x0432, 0, uintptr(unsafe.Pointer(&tool)))    // TTM_ADDTOOLW has no result value.
		if count, _, _ := send.Call(tip, 0x040d, 0, 0); count == 0 { // TTM_GETTOOLCOUNT
			ready <- errors.New("recording tooltip not attached")
			return
		}
		show.Call(hwnd, 4) // SW_SHOWNOACTIVATE
		update.Call(hwnd)
		if visible, _, _ := isVisible.Call(hwnd); visible == 0 || !painted {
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
				break
			}
			translate.Call(uintptr(unsafe.Pointer(&message)))
			dispatch.Call(uintptr(unsafe.Pointer(&message)))
		}
		runtime.KeepAlive(title)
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
