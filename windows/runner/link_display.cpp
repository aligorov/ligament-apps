// One interactive console worker owns the local notification windows and the
// OS power notifications. A missing heartbeat never restarts a display mode.
#include "link_display.h"
#include <windows.h>
#include <dwmapi.h>
#include <wtsapi32.h>

#include <atomic>
#include <vector>

namespace {
constexpr wchar_t kClass[] = L"LigamentLinkDisplay";
constexpr UINT kAffinity = 0x11;  // WDA_EXCLUDEFROMCAPTURE, Windows 10 2004+
constexpr int kExit = 1;
constexpr ULONGLONG kLeaseMs = 12000;

// Values form the v1 FFI contract with link_display_host.dart.
enum Result : int {
  kNormal = 0, kPrivacy = 1, kStandby = 2, kPending = 3, kRestoring = 4,
  kUnavailable = -1, kLocalExit = -2, kInterrupted = -3, kExpired = -4,
  kUnconfirmed = -5, kInputBlocked = -6, kWakeUnconfirmed = -7,
  kNoConsole = -8
};
std::atomic<int> status{kNormal};
std::atomic<bool> stop{false};
std::atomic<bool> standby{false};
std::atomic<ULONGLONG> renewed{0};

// Only accessed on the display thread. A new thread cannot start until the
// previous owner has destroyed its windows and published a terminal status.
struct Worker {
  int power = -1;
  int interrupted = 0;
  bool noticeFailed = false;
  std::vector<HWND> notices;
};
thread_local Worker* current = nullptr;

bool OnPhysicalDesktop() {
  DWORD session = 0;
  if (!LinkConsoleAllowed() || !ProcessIdToSessionId(GetCurrentProcessId(), &session) ||
      session == 0 || session != WTSGetActiveConsoleSessionId() ||
      GetSystemMetrics(SM_REMOTESESSION)) return false;
  HDESK desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
  if (!desk) return false;
  wchar_t name[128]{};
  DWORD bytes = 0;
  const bool ok = GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name), &bytes) &&
                  _wcsicmp(name, L"Default") == 0;
  CloseDesktop(desk);
  return ok;
}

LRESULT CALLBACK DisplayProc(HWND window, UINT msg, WPARAM w, LPARAM l) {
  switch (msg) {
    case WM_HOTKEY:
      if (w == kExit) current->interrupted = kLocalExit;
      return 0;
    case WM_DISPLAYCHANGE:
    case WM_DPICHANGED:
    case WM_DWMCOMPOSITIONCHANGED:
    case WM_WTSSESSION_CHANGE:
    case WM_CLOSE:
      if (!current->interrupted) current->interrupted = kInterrupted;
      return 0;
    case WM_POWERBROADCAST:
      if (w == PBT_POWERSETTINGCHANGE && l) {
        const auto* setting = reinterpret_cast<const POWERBROADCAST_SETTING*>(l);
        if (IsEqualGUID(setting->PowerSetting, GUID_CONSOLE_DISPLAY_STATE) &&
            setting->DataLength == sizeof(DWORD)) {
          DWORD value = 0;
          memcpy(&value, setting->Data, sizeof(value));
          current->power = static_cast<int>(value);
        }
      } else if (w == PBT_APMSUSPEND && !current->interrupted) {
        current->interrupted = kInterrupted;
      }
      return TRUE;
    case WM_PAINT: {
      PAINTSTRUCT paint{};
      HDC dc = BeginPaint(window, &paint);
      RECT area{};
      GetClientRect(window, &area);
      FillRect(dc, &area, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
      SetTextColor(dc, RGB(233, 236, 240));
      SetBkMode(dc, TRANSPARENT);
      HFONT font = CreateFontW(-24, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
          DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
          CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Segoe UI");
      HGDIOBJ previous = font ? SelectObject(dc, font) : nullptr;
      const wchar_t* text = standby.load()
          ? L"Ligament Link  /  Идёт удалённый сеанс\nЭкран перейдёт в режим ожидания\nCtrl + Alt + F11 — завершить сеанс"
          : L"Ligament Link  /  Идёт удалённый сеанс\nИзображение скрыто на этом ПК\nCtrl + Alt + F11 — завершить сеанс";
      RECT bounds = area;
      DrawTextW(dc, text, -1, &bounds, DT_CENTER | DT_WORDBREAK | DT_CALCRECT);
      area.top = (area.bottom - bounds.bottom) / 2;
      DrawTextW(dc, text, -1, &area, DT_CENTER | DT_WORDBREAK);
      if (previous) SelectObject(dc, previous);
      if (font) DeleteObject(font);
      EndPaint(window, &paint);
      return 0;
    }
  }
  return DefWindowProcW(window, msg, w, l);
}

BOOL CALLBACK AddNotice(HMONITOR monitor, HDC, LPRECT, LPARAM) {
  // Fail the whole request even if enumeration stops after a partial result.
  current->noticeFailed = true;
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfoW(monitor, &info)) return FALSE;
  const RECT& r = info.rcMonitor;
  const DWORD styles = WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW |
                       WS_EX_LAYERED | WS_EX_TRANSPARENT;
  HWND window = CreateWindowExW(styles, kClass, L"Ligament Link", WS_POPUP,
      r.left, r.top, r.right - r.left, r.bottom - r.top, nullptr, nullptr,
      GetModuleHandleW(nullptr), nullptr);
  if (!window) return FALSE;
  current->notices.push_back(window);
  if (!SetLayeredWindowAttributes(window, 0, 255, LWA_ALPHA)) return FALSE;
  if (!standby && !SetWindowDisplayAffinity(window, kAffinity)) return FALSE;
  if (!SetWindowPos(window, HWND_TOPMOST, r.left, r.top, r.right - r.left,
                    r.bottom - r.top, SWP_NOACTIVATE | SWP_SHOWWINDOW)) return FALSE;
  UpdateWindow(window);
  RECT actual{};
  if (!GetWindowRect(window, &actual) || !EqualRect(&actual, &r)) return FALSE;
  current->noticeFailed = false;
  return TRUE;
}

bool NoticesIntact() {
  BOOL enabled = FALSE;
  if (FAILED(DwmIsCompositionEnabled(&enabled)) || !enabled) return false;
  for (HWND window : current->notices) {
    DWORD affinity = 0;
    DWORD cloaked = 0;
    if (!IsWindowVisible(window) || IsIconic(window) ||
        !(GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TOPMOST) ||
        FAILED(DwmGetWindowAttribute(window, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) ||
        cloaked || (!standby && (!GetWindowDisplayAffinity(window, &affinity) ||
                                 affinity != kAffinity)))
      return false;
  }
  return !current->notices.empty();
}

void RemoveNotices() {
  for (HWND window : current->notices) DestroyWindow(window);
  current->notices.clear();
}

void Pump() {
  MsgWaitForMultipleObjects(0, nullptr, FALSE, 100, QS_ALLINPUT);
  MSG msg{};
  while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
    TranslateMessage(&msg);
    DispatchMessageW(&msg);
  }
}

int RunMode(HWND control) {
  if (!OnPhysicalDesktop()) return kNoConsole;
  if (LinkInputBlocked()) return kInputBlocked;
  if (!EnumDisplayMonitors(nullptr, nullptr, AddNotice, 0) ||
      current->noticeFailed || current->notices.empty() ||
      FAILED(DwmFlush())) return kUnavailable;
  const auto started = GetTickCount64();
  bool sent = false;
  int result = kNormal;
  for (;;) {
    Pump();
    const auto now = GetTickCount64();
    const auto last = renewed.load();
    if (current->interrupted) {
      result = current->interrupted;
      break;
    }
    if (stop) break;
    if (now > last && now - last >= kLeaseMs) {
      result = kExpired;
      break;
    }
    if (!OnPhysicalDesktop() || LinkInputBlocked()) {
      result = kInterrupted;
      break;
    }
    if (!sent && !NoticesIntact()) {
      result = kUnconfirmed;
      break;
    }
    if (!standby) {
      status = kPrivacy;
      continue;
    }
    // Show the local exit key before the one-shot request. Never repeatedly
    // power off a monitor awakened by real input or a Windows policy.
    if (!sent && now - started >= 3000) {
      if (current->power != 1 && current->power != 2) {
        result = kUnconfirmed;
        break;
      }
      RemoveNotices();
      sent = true;
      DefWindowProcW(control, WM_SYSCOMMAND, SC_MONITORPOWER, 2);
    }
    if (sent && current->power == 0) {
      status = kStandby;
    } else if (status == kStandby) {
      return kInterrupted;  // The OS already woke the display.
    } else if (now - started >= 7500) {
      result = kUnconfirmed;
      break;
    }
  }
  if (!sent) return result;
  status = kRestoring;
  standby = false;
  // Never treat delivery of SC_MONITORPOWER as evidence of a power change.
  current->power = -1;
  DefWindowProcW(control, WM_SYSCOMMAND, SC_MONITORPOWER, -1);
  const auto end = GetTickCount64() + 3000;
  while (current->power != 1 && GetTickCount64() < end) Pump();
  if (current->interrupted == kLocalExit) return kLocalExit;
  if (current->power != 1) return kWakeUnconfirmed;
  return result;
}

DWORD WINAPI DisplayThread(LPVOID) {
  Worker worker;
  current = &worker;
  // The thread needs physical coordinates even on mixed DPI desktops.
  // Do not add a hard loader dependency on this API for older clients.
  const auto entry = GetProcAddress(GetModuleHandleW(L"user32.dll"),
                                    "SetThreadDpiAwarenessContext");
  decltype(&SetThreadDpiAwarenessContext) setDpi = nullptr;
  static_assert(sizeof(entry) == sizeof(setDpi));
  memcpy(&setDpi, &entry, sizeof(setDpi));
  if (!setDpi || !setDpi(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)) {
    standby = false;
    current = nullptr;
    status = kUnavailable;
    return 0;
  }
  WNDCLASSW cls{};
  cls.lpfnWndProc = DisplayProc;
  cls.hInstance = GetModuleHandleW(nullptr);
  cls.lpszClassName = kClass;
  int result = kUnavailable;
  if (RegisterClassW(&cls)) {
    HWND control = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
        kClass, L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, cls.hInstance, nullptr);
    if (control) {
      const BOOL hotkey = RegisterHotKey(control, kExit, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_F11);
      const BOOL events = WTSRegisterSessionNotification(control, NOTIFY_FOR_THIS_SESSION);
      HPOWERNOTIFY power = standby
          ? RegisterPowerSettingNotification(control, &GUID_CONSOLE_DISPLAY_STATE,
                                              DEVICE_NOTIFY_WINDOW_HANDLE)
          : nullptr;
      if (hotkey && events && (!standby || power)) result = RunMode(control);
      RemoveNotices();
      if (power) UnregisterPowerSettingNotification(power);
      if (events) WTSUnRegisterSessionNotification(control);
      if (hotkey) UnregisterHotKey(control, kExit);
      DestroyWindow(control);
    }
    UnregisterClassW(kClass, cls.hInstance);
  }
  standby = false;
  current = nullptr;
  status = result;
  return 0;
}
}  // namespace

bool LinkDisplayActive() { return status.load() > 0; }
bool LinkDisplayStandby() { return standby.load(); }

// Called serially by the host isolate. Polling (-1) does not extend the lease.
// Only a fresh heartbeat (3) from the active, ordered control channel may do so.
extern "C" __declspec(dllexport) int ligament_link_display_v1(int command) {
  if (command == -1) return status.load();
  if (command == 0) {
    stop = true;
    // A local exit can win the race with a remote restore between polls.
    const auto result = status.load();
    return result > 0 ? kRestoring : result;
  }
  if (command == 3) {
    if (LinkDisplayActive() && !stop) renewed = GetTickCount64();
    return status.load();
  }
  if (command != kPrivacy && command != kStandby) return kUnavailable;
  if (!LinkConsoleAllowed()) return kNoConsole;
  if (LinkInputBlocked()) return kInputBlocked;
  if (LinkDisplayActive()) return kUnavailable;
  status = kPending;
  renewed = GetTickCount64();
  stop = false;
  standby = command == kStandby;
  HANDLE thread = CreateThread(nullptr, 0, DisplayThread, nullptr, 0, nullptr);
  if (!thread) {
    standby = false;
    status = kUnavailable;
    return kUnavailable;
  }
  CloseHandle(thread);
  return kPending;
}
