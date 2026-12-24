import 'dart:ffi' as ffi;
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'debug_log_service.dart';

// CoreGraphics struct for macOS
final class _CGPoint extends ffi.Struct {
  @ffi.Double()
  external double x;
  @ffi.Double()
  external double y;
}

// Win32 RECT struct for ClipCursor / MONITORINFO
final class _RECT extends ffi.Struct {
  @ffi.Int32()
  external int left;
  @ffi.Int32()
  external int top;
  @ffi.Int32()
  external int right;
  @ffi.Int32()
  external int bottom;
}

// macOS CGRect / CGSize for CGDisplayBounds
final class _CGSize extends ffi.Struct {
  @ffi.Double()
  external double width;
  @ffi.Double()
  external double height;
}

final class _CGRect extends ffi.Struct {
  external _CGPoint origin;
  external _CGSize size;
}

// Win32 MONITORINFO for GetMonitorInfoW
final class _MONITORINFO extends ffi.Struct {
  @ffi.Uint32()
  external int cbSize;
  external _RECT rcMonitor;
  external _RECT rcWork;
  @ffi.Uint32()
  external int dwFlags;
}

/// Геометрия монитора в координатах виртуального рабочего стола
/// (absolute desktop coordinates: x/y — смещение левого верхнего угла).
class ScreenRect {
  final int x;
  final int y;
  final int width;
  final int height;

  const ScreenRect(this.x, this.y, this.width, this.height);

  factory ScreenRect.fromLTRB(int left, int top, int right, int bottom) =>
      ScreenRect(left, top, right - left, bottom - top);

  factory ScreenRect.fromJson(Map<String, dynamic> json) => ScreenRect(
        (json['x'] as num?)?.toInt() ?? 0,
        (json['y'] as num?)?.toInt() ?? 0,
        (json['width'] as num? ?? json['w'] as num?)?.toInt() ?? 0,
        (json['height'] as num? ?? json['h'] as num?)?.toInt() ?? 0,
      );

  int get right => x + width;
  int get bottom => y + height;

  Map<String, dynamic> toJson() => {'x': x, 'y': y, 'width': width, 'height': height};

  @override
  String toString() => 'ScreenRect($x, $y, ${width}x$height)';

  @override
  bool operator ==(Object other) =>
      other is ScreenRect &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);
}

/// Сервис внедрения пользовательского ввода (мышь и клавиатура) на Windows, macOS и Linux.
class InputInjector {
  static final InputInjector instance = InputInjector._();
  InputInjector._() {
    _initMacCG();
    _initWinUser32();
  }

  // macOS CoreGraphics FFI handles
  ffi.DynamicLibrary? _cgLib;
  ffi.DynamicLibrary? _cfLib;
  int Function()? _cgMainDisplayID;
  int Function(int)? _cgDisplayPixelsWide;
  int Function(int)? _cgDisplayPixelsHigh;
  int Function(_CGPoint)? _cgWarpMouseCursorPosition;
  int Function(int)? _cgAssociateMouse;
  void Function(ffi.Pointer<ffi.Void>)? _cfRelease;
  ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, _CGPoint, int)? _cgEventCreateMouseEvent;
  ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, bool)? _cgEventCreateKeyboardEvent;
  ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, int, int)? _cgEventCreateScrollWheelEvent;
  void Function(int, ffi.Pointer<ffi.Void>)? _cgEventPost;
  int Function(int, ffi.Pointer<ffi.Uint32>, ffi.Pointer<ffi.Uint32>)? _cgGetActiveDisplayList;
  _CGRect Function(int)? _cgDisplayBounds;
  bool Function()? _axIsProcessTrusted;

  // Windows User32 FFI handles
  ffi.DynamicLibrary? _user32Lib;
  int Function(int, int)? _winSetCursorPos;
  void Function(int, int, int, int, int)? _winMouseEvent;
  void Function(int, int, int, int)? _winKeybdEvent;
  int Function(int)? _winBlockInput;
  int Function(ffi.Pointer<_RECT>)? _winClipCursor;
  int Function()? _winLockWorkStation;
  int Function(int)? _winGetSystemMetrics;
  int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_MONITORINFO>)? _winGetMonitorInfo;

  // Windows LL-хуки блокировки физического ввода: колбэки и message loop
  // живут в нативном input_block.cpp (runner, экспорт из exe) — из чистого
  // Dart LL-хуки недостижимы (NativeCallable.listener не возвращает
  // значение, а хук требует message pump потока-постановщика).
  // BlockInput требует админа и молча отказывает; LL-хуки работают без
  // повышения и пропускают инъекции агента (см. input_block.cpp).
  int Function()? _nativeInstallBlock;
  int Function()? _nativeRemoveBlock;
  void Function(int, bool)? _nativeSendUnicode;
  void Function(int, bool)? _nativeSendVk;
  void Function(int, int, int, int, int, int)? _nativeSendMouse;
  void Function()? _nativeSendSas;
  bool get hasWindowsSecurityShortcut => !kIsWeb && Platform.isWindows && _nativeSendSas != null;
  void Function(bool)? _nativeSetKeepAwake;
  void Function(ffi.Pointer<Utf8>)? _nativeSetDesktopScope;
  int Function()? _nativeConsumeDesktopChanged;
  int Function(int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)?
      _nativeGetMonitorRectByIndex;
  // Инцидент 2026-10-12 («перепутаны дисплеи»): rect по индексу УСТРОЙСТВА
  // (EnumDisplayDevices) — в этом порядке desktopCapturer нумерует "screen:N";
  // порядок EnumDisplayMonitors на 2+ мониторах иной.
  int Function(int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)?
      _nativeGetMonitorRectByDeviceIndex;
  int Function(int, int, int, int, int, int, ffi.Pointer<ffi.Uint8>, int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)?
      _nativeCaptureDesktopRectBmp;
  int Function(int, int, ffi.Pointer<ffi.Uint8>, int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)?
      _nativeCaptureDesktopBmp;

  void _initMacCG() {
    if (kIsWeb || !Platform.isMacOS) return;
    try {
      _cgLib = ffi.DynamicLibrary.open('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics');
      _cfLib = ffi.DynamicLibrary.open('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation');

      _cgMainDisplayID = _cgLib!.lookupFunction<ffi.Uint32 Function(), int Function()>('CGMainDisplayID');
      _cgDisplayPixelsWide = _cgLib!.lookupFunction<ffi.IntPtr Function(ffi.Uint32), int Function(int)>('CGDisplayPixelsWide');
      _cgDisplayPixelsHigh = _cgLib!.lookupFunction<ffi.IntPtr Function(ffi.Uint32), int Function(int)>('CGDisplayPixelsHigh');
      _cgWarpMouseCursorPosition = _cgLib!.lookupFunction<ffi.Int32 Function(_CGPoint), int Function(_CGPoint)>('CGWarpMouseCursorPosition');
      _cgAssociateMouse = _cgLib!.lookupFunction<ffi.Int32 Function(ffi.Uint32), int Function(int)>('CGAssociateMouseAndMouseCursorPosition');
      _cfRelease = _cfLib!.lookupFunction<ffi.Void Function(ffi.Pointer<ffi.Void>), void Function(ffi.Pointer<ffi.Void>)>('CFRelease');

      _cgEventCreateMouseEvent = _cgLib!.lookupFunction<
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, ffi.Uint32, _CGPoint, ffi.Uint32),
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, _CGPoint, int)>('CGEventCreateMouseEvent');

      _cgEventCreateKeyboardEvent = _cgLib!.lookupFunction<
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, ffi.Uint16, ffi.Bool),
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, bool)>('CGEventCreateKeyboardEvent');

      // Вариадик CGEventCreateScrollWheelEvent(source, units, wheelCount, wheel1, ...)
      _cgEventCreateScrollWheelEvent = _cgLib!.lookupFunction<
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, ffi.Uint32, ffi.Uint32,
              ffi.VarArgs<(ffi.Int32,)>),
          ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>, int, int, int)>(
          'CGEventCreateScrollWheelEvent');

      _cgGetActiveDisplayList = _cgLib!.lookupFunction<
          ffi.Int32 Function(ffi.Uint32, ffi.Pointer<ffi.Uint32>, ffi.Pointer<ffi.Uint32>),
          int Function(int, ffi.Pointer<ffi.Uint32>, ffi.Pointer<ffi.Uint32>)>(
              'CGGetActiveDisplayList');

      _cgDisplayBounds = _cgLib!.lookupFunction<
          _CGRect Function(ffi.Uint32),
          _CGRect Function(int)>('CGDisplayBounds');

      _cgEventPost = _cgLib!.lookupFunction<
          ffi.Void Function(ffi.Uint32, ffi.Pointer<ffi.Void>),
          void Function(int, ffi.Pointer<ffi.Void>)>('CGEventPost');

      // AXIsProcessTrusted (HIServices): без Accessibility-разрешения
      // инъекции мыши/клавиатуры молча игнорируются macOS.
      try {
        final axLib = ffi.DynamicLibrary.open(
            '/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices');
        _axIsProcessTrusted = axLib.lookupFunction<
            ffi.Bool Function(),
            bool Function()>('AXIsProcessTrusted');
      } catch (e) {
        debugPrint('input_injector: AXIsProcessTrusted недоступен: $e');
      }
    } catch (e) {
      debugPrint('input_injector: ошибка загрузки macOS CoreGraphics: $e');
    }
  }

  void _initWinUser32() {
    if (kIsWeb || !Platform.isWindows) return;
    try {
      _user32Lib = ffi.DynamicLibrary.open('user32.dll');
      _winSetCursorPos = _user32Lib!.lookupFunction<
          ffi.Int32 Function(ffi.Int32, ffi.Int32),
          int Function(int, int)>('SetCursorPos');
      _winMouseEvent = _user32Lib!.lookupFunction<
          ffi.Void Function(ffi.Uint32, ffi.Uint32, ffi.Uint32, ffi.Uint32, ffi.IntPtr),
          void Function(int, int, int, int, int)>('mouse_event');
      _winKeybdEvent = _user32Lib!.lookupFunction<
          ffi.Void Function(ffi.Uint8, ffi.Uint8, ffi.Uint32, ffi.IntPtr),
          void Function(int, int, int, int)>('keybd_event');
      _winBlockInput = _user32Lib!.lookupFunction<
          ffi.Int32 Function(ffi.Int32),
          int Function(int)>('BlockInput');
      _winClipCursor = _user32Lib!.lookupFunction<
          ffi.Int32 Function(ffi.Pointer<_RECT>),
          int Function(ffi.Pointer<_RECT>)>('ClipCursor');
      _winLockWorkStation = _user32Lib!.lookupFunction<
          ffi.Int32 Function(),
          int Function()>('LockWorkStation');
      _winGetSystemMetrics = _user32Lib!.lookupFunction<
          ffi.Int32 Function(ffi.Int32),
          int Function(int)>('GetSystemMetrics');
      _winGetMonitorInfo = _user32Lib!.lookupFunction<
          ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_MONITORINFO>),
          int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_MONITORINFO>)>('GetMonitorInfoW');
      // Нативные хелперы блокировки и ввода: экспорт из собственного exe
      // (windows/runner/input_block.cpp, dllexport).
      try {
        final exe = ffi.DynamicLibrary.executable();
        _nativeInstallBlock = exe.lookupFunction<ffi.Int32 Function(), int Function()>(
            'ligament_install_input_block');
        _nativeRemoveBlock = exe.lookupFunction<ffi.Int32 Function(), int Function()>(
            'ligament_remove_input_block');
        _nativeSendUnicode = exe.lookupFunction<ffi.Void Function(ffi.Uint16, ffi.Bool), void Function(int, bool)>(
            'ligament_send_unicode_char');
        _nativeSendVk = exe.lookupFunction<ffi.Void Function(ffi.Uint16, ffi.Bool), void Function(int, bool)>(
            'ligament_send_vk');
        _nativeSendMouse = exe.lookupFunction<
            ffi.Void Function(ffi.Int32, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Uint32, ffi.Uint32),
            void Function(int, int, int, int, int, int)>('ligament_send_mouse');
        _nativeSendSas = exe.lookupFunction<ffi.Void Function(), void Function()>(
            'ligament_send_sas');
        _nativeSetKeepAwake = exe.lookupFunction<ffi.Void Function(ffi.Bool), void Function(bool)>(
            'ligament_set_keep_awake');
        _nativeSetDesktopScope = exe.lookupFunction<ffi.Void Function(ffi.Pointer<Utf8>), void Function(ffi.Pointer<Utf8>)>(
            'ligament_set_desktop_scope');
        _nativeConsumeDesktopChanged = exe.lookupFunction<ffi.Int32 Function(), int Function()>(
            'ligament_consume_desktop_changed');
        _nativeGetMonitorRectByIndex = exe.lookupFunction<
            ffi.Int32 Function(ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>),
            int Function(int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)>(
            'ligament_get_monitor_rect_by_index');
        _nativeGetMonitorRectByDeviceIndex = exe.lookupFunction<
            ffi.Int32 Function(ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>),
            int Function(int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)>(
            'ligament_get_monitor_rect_by_device_index');
        try {
          _nativeCaptureDesktopRectBmp = exe.lookupFunction<
              ffi.Int32 Function(ffi.Int32, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>),
              int Function(int, int, int, int, int, int, ffi.Pointer<ffi.Uint8>, int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)>(
              'ligament_capture_desktop_rect_bmp');
        } catch (_) {}
        try {
          _nativeCaptureDesktopBmp = exe.lookupFunction<
              ffi.Int32 Function(ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>),
              int Function(int, int, ffi.Pointer<ffi.Uint8>, int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Int32>)>(
              'ligament_capture_desktop_bmp');
        } catch (_) {}
      } catch (e) {
        debugPrint('input_injector: нативные хелперы ввода/блокировки недоступны: $e');
      }
    } catch (e) {
      debugPrint('input_injector: ошибка загрузки user32.dll: $e');
    }
  }

  // === Мультимониторная геометрия (B-2) ===

  // Windows GetSystemMetrics codes
  static const int _smXVirtualScreen = 76;
  static const int _smYVirtualScreen = 77;
  static const int _smCxVirtualScreen = 78;
  static const int _smCyVirtualScreen = 79;


  /// Геометрия АКТИВНОГО транслируемого монитора (в координатах виртуального
  /// рабочего стола). Оператор присылает нормализованные координаты 0..1
  /// относительно видеопотока; инъекция маппится в этот rect, чтобы клик
  /// попадал на правильный монитор, а не всегда в primary.
  ScreenRect? _activeMonitorRect;

  ScreenRect? get activeMonitorRect => _activeMonitorRect;

  void setActiveMonitorRect(ScreenRect? rect) {
    _activeMonitorRect = (rect != null && rect.width > 0 && rect.height > 0) ? rect : null;
  }

  /// Поддерживается ли инъекция ввода на текущей платформе.
  /// На Android/iOS/Web InputInjector — no-op: UI должен честно показывать
  /// режим «Просмотр» вместо «Полный контроль».
  bool get isInputInjectionSupported =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  /// macOS: выдано ли приложению Accessibility-разрешение
  /// (Системные настройки → Конфиденциальность → Универсальный доступ).
  /// Без него CGEventPost молча отбрасывает события.
  bool? get macAccessibilityTrusted {
    if (kIsWeb || !Platform.isMacOS) return null;
    try {
      return _axIsProcessTrusted?.call() ?? false;
    } catch (_) {
      return null;
    }
  }

  /// Проверка, заблокирован ли рабочий стол Windows.
  bool isWorkstationLocked() => false;

  /// Нормализованные 0..1 координаты -> абсолютные координаты внутри rect.
  /// Чистая функция (тестируемая без устройства).
  static (int, int) mapNormToRect(double normX, double normY, ScreenRect rect) {
    final nx = normX.isFinite ? normX.clamp(0.0, 1.0) : 0.0;
    final ny = normY.isFinite ? normY.clamp(0.0, 1.0) : 0.0;
    final px = (rect.x + nx * (rect.width - 1)).round().clamp(rect.x, rect.right - 1);
    final py = (rect.y + ny * (rect.height - 1)).round().clamp(rect.y, rect.bottom - 1);
    return (px, py);
  }

  /// Абсолютная координата виртуального рабочего стола -> 0..65535 в границах
  /// виртуального стола (нормализация для MOUSEEVENTF_ABSOLUTE|VIRTUALDESK).
  /// Формула по MSDN: (pos - virtMin) * 65535 / (virtSize - 1).
  static int normalizeVirtualDeskAxis(int pos, int virtMin, int virtSize) {
    if (virtSize <= 1) return 0;
    final v = ((pos - virtMin) * 65535) ~/ (virtSize - 1);
    return v.clamp(0, 65535);
  }

  /// Rect всего виртуального рабочего стола (объединение всех мониторов).
  ScreenRect getVirtualDesktopRect() {
    if (kIsWeb) return const ScreenRect(0, 0, 1920, 1080);
    if (Platform.isWindows) {
      final vx = _winGetSystemMetrics?.call(_smXVirtualScreen) ?? 0;
      final vy = _winGetSystemMetrics?.call(_smYVirtualScreen) ?? 0;
      final vw = _winGetSystemMetrics?.call(_smCxVirtualScreen) ?? 0;
      final vh = _winGetSystemMetrics?.call(_smCyVirtualScreen) ?? 0;
      if (vw > 0 && vh > 0) return ScreenRect(vx, vy, vw, vh);
      final (w, h) = getScreenSize();
      return ScreenRect(0, 0, w, h);
    }
    if (Platform.isMacOS) {
      // Объединение bounds всех активных дисплеев (CG, координаты top-left).
      final displays = <int>[];
      try {
        const maxDisplays = 16;
        final buf = calloc<ffi.Uint32>(maxDisplays);
        final count = calloc<ffi.Uint32>();
        final err = _cgGetActiveDisplayList?.call(maxDisplays, buf, count) ?? -1;
        if (err == 0 && count.value > 0) {
          for (int i = 0; i < count.value && i < maxDisplays; i++) {
            displays.add(buf[i]);
          }
        }
        calloc.free(buf);
        calloc.free(count);
      } catch (_) {}
      if (displays.isNotEmpty && _cgDisplayBounds != null) {
        int minX = 1 << 30, minY = 1 << 30, maxX = -(1 << 30), maxY = -(1 << 30);
        for (final d in displays) {
          final b = _cgDisplayBounds!(d);
          final l = b.origin.x.round();
          final t = b.origin.y.round();
          final r = l + b.size.width.round();
          final bt = t + b.size.height.round();
          if (l < minX) minX = l;
          if (t < minY) minY = t;
          if (r > maxX) maxX = r;
          if (bt > maxY) maxY = bt;
        }
        if (maxX > minX && maxY > minY) {
          return ScreenRect(minX, minY, maxX - minX, maxY - minY);
        }
      }
      final (w, h) = getScreenSize();
      return ScreenRect(0, 0, w, h);
    }
    final (w, h) = getScreenSize();
    return ScreenRect(0, 0, w, h);
  }

  /// Геометрия primary-монитора (фолбэк, когда rect активного монитора
  /// определить не удалось — прежнее поведение).
  ScreenRect _fallbackInputRect() {
    if (!kIsWeb && Platform.isWindows) {
      final vw = _winGetSystemMetrics?.call(0) ?? 0; // SM_CXSCREEN
      final vh = _winGetSystemMetrics?.call(1) ?? 0; // SM_CYSCREEN
      if (vw > 0 && vh > 0) return ScreenRect(0, 0, vw, vh);
    }
    final (w, h) = getScreenSize();
    return ScreenRect(0, 0, w, h);
  }

  /// Извлекает числовые идентификаторы из id источника desktopCapturer.
  /// Форматы зависят от платформы/версии webrtc ("screen:123", "123",
  /// "screen:0:0") — возвращаются все найденные числа, валидация делается
  /// дальше через GetMonitorInfoW/CGDisplayBounds.
  static List<int> _parseSourceHandles(String sourceId) {
    final handles = <int>[];
    for (final m in RegExp(r'\d+').allMatches(sourceId)) {
      final v = int.tryParse(m.group(0)!);
      if (v != null && v >= 0) handles.add(v);
    }
    return handles;
  }

  /// Публичный доступ к разбору handle источников монитора для сопоставления.
  List<int> parseSourceHandles(String sourceId) => _parseSourceHandles(sourceId);

  /// Число активных мониторов (Windows: SM_CMONITORS = 80).
  int getMonitorCount() {
    if (kIsWeb) return 1;
    if (Platform.isWindows) {
      final count = _winGetSystemMetrics?.call(80) ?? 1;
      return count > 0 ? count : 1;
    }
    return 1;
  }

  /// Геометрия монитора по id источника desktopCapturer.
  /// Windows: id трактуется как HMONITOR или индекс монитора (0, 1...);
  /// macOS: как CGDirectDisplayID (CGDisplayBounds).
  /// Возвращает null, если платформа не поддерживается или id не resolves.
  ScreenRect? getMonitorRectForSource(String sourceId) {
    if (kIsWeb) return null;
    final handles = _parseSourceHandles(sourceId);
    if (handles.isEmpty) return null;

    if (Platform.isWindows) {
      if (_winGetMonitorInfo != null) {
        final mi = calloc<_MONITORINFO>();
        try {
          for (final h in handles) {
            if (h > 100) {
              mi.ref.cbSize = ffi.sizeOf<_MONITORINFO>();
              final rc = _winGetMonitorInfo!(ffi.Pointer.fromAddress(h), mi);
              if (rc != 0) {
                final r = mi.ref.rcMonitor;
                if (r.right > r.left && r.bottom > r.top) {
                  return ScreenRect.fromLTRB(r.left, r.top, r.right, r.bottom);
                }
              }
            }
          }
        } catch (_) {
          // невалидный handle
        } finally {
          calloc.free(mi);
        }
      }

      // Инцидент 2026-10-12: сначала индекс УСТРОЙСТВА — именно так
      // нумерует источники desktopCapturer ("screen:N" = EnumDisplayDevices).
      if (_nativeGetMonitorRectByDeviceIndex != null && handles.isNotEmpty) {
        final l = calloc<ffi.Int32>();
        final t = calloc<ffi.Int32>();
        final r = calloc<ffi.Int32>();
        final b = calloc<ffi.Int32>();
        try {
          final rc = _nativeGetMonitorRectByDeviceIndex!(handles.first, l, t, r, b);
          if (rc == 0 && r.value > l.value && b.value > t.value) {
            return ScreenRect.fromLTRB(l.value, t.value, r.value, b.value);
          }
        } catch (_) {
          // фолбэк ниже
        } finally {
          calloc.free(l);
          calloc.free(t);
          calloc.free(r);
          calloc.free(b);
        }
      }

      // C4: Разрешение по индексу монитора через нативный EnumDisplayMonitors (для 3+ мониторов)
      if (_nativeGetMonitorRectByIndex != null && handles.isNotEmpty) {
        final l = calloc<ffi.Int32>();
        final t = calloc<ffi.Int32>();
        final r = calloc<ffi.Int32>();
        final b = calloc<ffi.Int32>();
        try {
          final rc = _nativeGetMonitorRectByIndex!(handles.first, l, t, r, b);
          if (rc == 0 && r.value > l.value && b.value > t.value) {
            return ScreenRect.fromLTRB(l.value, t.value, r.value, b.value);
          }
        } catch (_) {
          // фолбэк на эвристику
        } finally {
          calloc.free(l);
          calloc.free(t);
          calloc.free(r);
          calloc.free(b);
        }
      }

      // Эвристическое разрешение по индексу монитора (0 -> Primary, 1 -> Secondary)
      final index = handles.first;
      final (pw, ph) = getScreenSize();
      if (index == 0) {
        return ScreenRect(0, 0, pw, ph);
      }
      final virt = getVirtualDesktopRect();
      if (index == 1) {
        if (virt.width > pw) {
          if (virt.x < 0) {
            return ScreenRect(virt.x, virt.y, -virt.x, virt.height);
          } else {
            return ScreenRect(pw, virt.y, virt.width - pw, virt.height);
          }
        } else if (virt.height > ph) {
          if (virt.y < 0) {
            return ScreenRect(virt.x, virt.y, virt.width, -virt.y);
          } else {
            return ScreenRect(virt.x, ph, virt.width, virt.height - ph);
          }
        }
      }
      return ScreenRect(0, 0, pw, ph);
    }

    if (Platform.isMacOS && _cgDisplayBounds != null) {
      for (final h in handles) {
        if (h <= 0 || h > 0xFFFFFFFF) continue;
        try {
          final b = _cgDisplayBounds!(h);
          final w = b.size.width.round();
          final ht = b.size.height.round();
          if (w > 0 && ht > 0) {
            return ScreenRect(b.origin.x.round(), b.origin.y.round(), w, ht);
          }
        } catch (_) {}
      }
      return null;
    }

    return null;
  }

  /// Прямой фоллбэк захвата экрана через Win32 GDI в формат BMP/JPEG.
  /// Используется Recorder'ом при недоступности WebRTC thumbnail источника.
  /// Поддерживает явный или активный [rect] монитора для multi-monitor сессий.
  Uint8List? captureDesktopBmp({
    int maxWidth = 1280,
    int maxHeight = 720,
    ScreenRect? rect,
  }) {
    if (kIsWeb || !Platform.isWindows) return null;
    if (_nativeCaptureDesktopRectBmp == null && _nativeCaptureDesktopBmp == null) {
      return null;
    }
    final targetRect = rect ?? _activeMonitorRect;
    const maxBuf = 10 * 1024 * 1024;
    final buf = calloc<ffi.Uint8>(maxBuf);
    final outLen = calloc<ffi.Int32>();
    final outW = calloc<ffi.Int32>();
    final outH = calloc<ffi.Int32>();
    try {
      int rc;
      if (_nativeCaptureDesktopRectBmp != null) {
        final srcX = targetRect?.x ?? 0;
        final srcY = targetRect?.y ?? 0;
        final srcW = targetRect?.width ?? 0;
        final srcH = targetRect?.height ?? 0;
        rc = _nativeCaptureDesktopRectBmp!(
            srcX, srcY, srcW, srcH, maxWidth, maxHeight, buf, maxBuf, outLen, outW, outH);
      } else {
        rc = _nativeCaptureDesktopBmp!(
            maxWidth, maxHeight, buf, maxBuf, outLen, outW, outH);
      }
      if (rc == 0 && outLen.value > 54 && outLen.value <= maxBuf) {
        return Uint8List.fromList(buf.asTypedList(outLen.value));
      }
      DebugLogService.instance.record('link.capture.gdi_failed', fields: {'rc': rc, 'out_len': outLen.value});
      return null;
    } catch (e) {
      debugPrint('input_injector: captureDesktopBmp failed: $e');
      DebugLogService.instance.record('link.capture.gdi_exception', error: e);
      return null;
    } finally {
      calloc.free(buf);
      calloc.free(outLen);
      calloc.free(outW);
      calloc.free(outH);
    }
  }

  /// Абсолютные координаты в виртуальном рабочем столе из нормализованных 0..1
  /// координат оператора: приоритет явного screenRect, затем активного монитора,
  /// при их отсутствии — в primary (прежнее поведение).
  (int, int) absoluteFromNorm(double normX, double normY, {ScreenRect? screenRect}) {
    final rect = screenRect ?? _activeMonitorRect ?? _fallbackInputRect();
    return mapNormToRect(normX, normY, rect);
  }

  /// Получение физических размеров основного экрана (пиксели)
  (int width, int height) getScreenSize() {
    if (kIsWeb) return (1920, 1080);
    if (Platform.isMacOS) {
      if (_cgMainDisplayID != null && _cgDisplayPixelsWide != null && _cgDisplayPixelsHigh != null) {
        final disp = _cgMainDisplayID!();
        final w = _cgDisplayPixelsWide!(disp);
        final h = _cgDisplayPixelsHigh!(disp);
        return (w > 0 ? w : 1920, h > 0 ? h : 1080);
      }
    } else if (Platform.isWindows) {
      final w = _winGetSystemMetrics?.call(0) ?? 1920; // SM_CXSCREEN = 0
      final h = _winGetSystemMetrics?.call(1) ?? 1080; // SM_CYSCREEN = 1
      return (w > 0 ? w : 1920, h > 0 ? h : 1080);
    }
    return (1920, 1080);
  }

  /// Перемещение курсора мыши в абсолютные координаты 0..1 относительно
  /// целевого экрана (или активного транслируемого монитора).
  void moveMouse(double normX, double normY, {ScreenRect? screenRect}) {
    if (kIsWeb) return;

    if (Platform.isMacOS) {
      final (px, py) = absoluteFromNorm(normX, normY, screenRect: screenRect);
      final pt = calloc<_CGPoint>();
      pt.ref.x = px.toDouble();
      pt.ref.y = py.toDouble();
      _cgWarpMouseCursorPosition?.call(pt.ref);
      calloc.free(pt);
      _postMacMouseEvent(5, px.toDouble(), py.toDouble(), 0); // 5 = kCGEventMouseMoved
    } else if (Platform.isWindows) {
      final (px, py) = absoluteFromNorm(normX, normY, screenRect: screenRect);
      final virt = getVirtualDesktopRect();
      final normVx = normalizeVirtualDeskAxis(px, virt.x, virt.width);
      final normVy = normalizeVirtualDeskAxis(py, virt.y, virt.height);
      const mouseEventfMove = 0x0001;
      const mouseEventfAbsolute = 0x8000;
      const mouseEventfVirtualDesk = 0x4000;
      const flags = mouseEventfMove | mouseEventfAbsolute | mouseEventfVirtualDesk;
      if (_nativeSendMouse != null) {
        _nativeSendMouse!(px, py, normVx, normVy, flags, 0);
      } else {
        _winClipCursor?.call(ffi.Pointer.fromAddress(0));
        _winSetCursorPos?.call(px, py);
        _winMouseEvent?.call(flags, normVx, normVy, 0, 0);
      }
    } else if (Platform.isLinux) {
      final (px, py) = absoluteFromNorm(normX, normY, screenRect: screenRect);
      Process.run('xdotool', ['mousemove', px.toString(), py.toString()]);
    }
  }

  final Set<int> _pressedMouseButtons = <int>{};
  final Set<int> _pressedWinKeyCodes = <int>{};
  final Set<int> _pressedMacKeyCodes = <int>{};
  double _lastNormX = 0.5;
  double _lastNormY = 0.5;
  ScreenRect? _lastScreenRect;

  /// Безопасный сброс всех зажатых кнопок мыши и клавиш (A2.3)
  void releaseAllPressed() {
    if (kIsWeb) return;
    for (final btn in _pressedMouseButtons.toList()) {
      mouseAction(action: 'up', button: btn, normX: _lastNormX, normY: _lastNormY, screenRect: _lastScreenRect);
    }
    _pressedMouseButtons.clear();
    if (Platform.isWindows) {
      for (final vk in _pressedWinKeyCodes.toList()) {
        if (_nativeSendVk != null) {
          _nativeSendVk!(vk, false);
        } else {
          _winKeybdEvent?.call(vk, 0, 0x0002, 0);
        }
      }
      _pressedWinKeyCodes.clear();
      _winClipCursor?.call(ffi.Pointer.fromAddress(0));
    } else if (Platform.isMacOS) {
      for (final code in _pressedMacKeyCodes.toList()) {
        if (_cgEventCreateKeyboardEvent != null && _cgEventPost != null && _cfRelease != null) {
          final ev = _cgEventCreateKeyboardEvent!(ffi.Pointer.fromAddress(0), code, false);
          if (ev.address != 0) {
            _cgEventPost!(0, ev);
            _cgEventPost!(1, ev);
            _cfRelease!(ev);
          }
        }
      }
      _pressedMacKeyCodes.clear();
    }
  }

  /// Нажатие или отпускание кнопки мыши (0: Left, 1: Middle, 2: Right, 3: XButton1, 4: XButton2)
  void mouseAction({
    required String action, // 'down' | 'up' | 'click'
    required int button,
    required double normX,
    required double normY,
    ScreenRect? screenRect,
  }) {
    if (kIsWeb) return;
    _lastNormX = normX;
    _lastNormY = normY;
    _lastScreenRect = screenRect;
    if (action == 'down') {
      _pressedMouseButtons.add(button);
    } else if (action == 'up') {
      _pressedMouseButtons.remove(button);
    }

    if (Platform.isMacOS) {
      final (px, py) = absoluteFromNorm(normX, normY, screenRect: screenRect);
      final pt = calloc<_CGPoint>();
      pt.ref.x = px.toDouble();
      pt.ref.y = py.toDouble();
      _cgWarpMouseCursorPosition?.call(pt.ref);
      calloc.free(pt);

      int eventDown = 1; // kCGEventLeftMouseDown
      int eventUp = 2;   // kCGEventLeftMouseUp
      int mouseBtn = 0;  // kCGMouseButtonLeft

      if (button == 2) {
        eventDown = 3; // kCGEventRightMouseDown
        eventUp = 4;   // kCGEventRightMouseUp
        mouseBtn = 1;  // kCGMouseButtonRight
      } else if (button == 1) {
        eventDown = 25; // kCGEventOtherMouseDown
        eventUp = 26;   // kCGEventOtherMouseUp
        mouseBtn = 2;   // kCGMouseButtonCenter
      } else if (button == 3) {
        eventDown = 25;
        eventUp = 26;
        mouseBtn = 3;   // XBUTTON1 / back
      } else if (button == 4) {
        eventDown = 25;
        eventUp = 26;
        mouseBtn = 4;   // XBUTTON2 / forward
      }

      if (action == 'down') {
        _postMacMouseEvent(eventDown, px.toDouble(), py.toDouble(), mouseBtn);
      } else if (action == 'up') {
        _postMacMouseEvent(eventUp, px.toDouble(), py.toDouble(), mouseBtn);
      } else {
        _postMacMouseEvent(eventDown, px.toDouble(), py.toDouble(), mouseBtn);
        _postMacMouseEvent(eventUp, px.toDouble(), py.toDouble(), mouseBtn);
      }
    } else if (Platform.isWindows) {
      final (px, py) = absoluteFromNorm(normX, normY, screenRect: screenRect);
      final virt = getVirtualDesktopRect();
      final normVx = normalizeVirtualDeskAxis(px, virt.x, virt.width);
      final normVy = normalizeVirtualDeskAxis(py, virt.y, virt.height);
      const mouseEventfMove = 0x0001;
      const mouseEventfAbsolute = 0x8000;
      const mouseEventfVirtualDesk = 0x4000;
      const baseFlags = mouseEventfMove | mouseEventfAbsolute | mouseEventfVirtualDesk;

      const leftDown = 0x0002;
      const leftUp = 0x0004;
      const rightDown = 0x0008;
      const rightUp = 0x0010;
      const midDown = 0x0020;
      const midUp = 0x0040;
      const xDown = 0x0080;
      const xUp = 0x0100;

      int flagDown = leftDown;
      int flagUp = leftUp;
      int mouseData = 0;

      if (button == 2) {
        flagDown = rightDown;
        flagUp = rightUp;
      } else if (button == 1) {
        flagDown = midDown;
        flagUp = midUp;
      } else if (button == 3) {
        flagDown = xDown;
        flagUp = xUp;
        mouseData = 1; // XBUTTON1
      } else if (button == 4) {
        flagDown = xDown;
        flagUp = xUp;
        mouseData = 2; // XBUTTON2
      }

      void sendWinMouseFlag(int flag) {
        if (_nativeSendMouse != null) {
          _nativeSendMouse!(px, py, normVx, normVy, flag | baseFlags, mouseData);
        } else {
          _winClipCursor?.call(ffi.Pointer.fromAddress(0));
          _winSetCursorPos?.call(px, py);
          _winMouseEvent?.call(flag | baseFlags, normVx, normVy, mouseData, 0);
        }
      }

      if (action == 'down') {
        sendWinMouseFlag(flagDown);
      } else if (action == 'up') {
        sendWinMouseFlag(flagUp);
      } else {
        sendWinMouseFlag(flagDown);
        sendWinMouseFlag(flagUp);
      }
    } else if (Platform.isLinux) {
      final (px, py) = absoluteFromNorm(normX, normY, screenRect: screenRect);
      _ensureLinuxPointerAt(px, py);
      final btnStr = button == 2 ? '3' : (button == 1 ? '2' : (button == 3 ? '8' : (button == 4 ? '9' : '1')));
      if (action == 'down') {
        Process.run('xdotool', ['mousedown', btnStr]);
      } else if (action == 'up') {
        Process.run('xdotool', ['mouseup', btnStr]);
      } else {
        Process.run('xdotool', ['click', btnStr]);
      }
    }
  }

  /// Перемещение курсора перед кликом на Linux (клик исполняется в текущей
  /// позиции курсора, поэтому координаты важны и для down/up).
  void _ensureLinuxPointerAt(int px, int py) {
    Process.run('xdotool', ['mousemove', px.toString(), py.toString()]);
  }

  void _postMacMouseEvent(int type, double x, double y, int button) {
    if (_cgEventCreateMouseEvent == null || _cgEventPost == null || _cfRelease == null) return;
    final pt = calloc<_CGPoint>();
    pt.ref.x = x;
    pt.ref.y = y;
    final event = _cgEventCreateMouseEvent!(ffi.Pointer.fromAddress(0), type, pt.ref, button);
    calloc.free(pt);
    if (event.address != 0) {
      _cgEventPost!(0, event); // 0 = kCGHIDEventTap
      _cgEventPost!(1, event); // 1 = kCGSessionEventTap
      _cfRelease!(event);
    }
  }

  /// Квантование wheel delta для Windows (WHEEL_DELTA = 120, C5)
  @visibleForTesting
  static int quantizeWindowsWheelDelta(double deltaY) {
    if (deltaY == 0.0) return 0;
    final ticks = (deltaY.abs() / 20.0).round().clamp(1, 10);
    return deltaY > 0 ? -ticks * 120 : ticks * 120;
  }

  /// Прокрутка колеса мыши
  void mouseWheel(double deltaY) {
    if (kIsWeb) return;
    if (Platform.isMacOS) {
      // m-1: корректный scroll через CGEventCreateScrollWheelEvent
      // (units = kCGScrollEventUnitLine = 1, wheelCount = 1).
      // Положительное значение прокручивает ВВЕРХ, у оператора deltaY>0 — вниз.
      final ticks = (-deltaY).round().clamp(-50, 50);
      if (ticks == 0) return;
      final ev = _cgEventCreateScrollWheelEvent?.call(ffi.Pointer.fromAddress(0), 1, 1, ticks);
      if (ev != null && ev.address != 0 && _cgEventPost != null && _cfRelease != null) {
        _cgEventPost!(0, ev); // kCGHIDEventTap
        _cgEventPost!(1, ev); // kCGSessionEventTap
        _cfRelease!(ev);
      }
    } else if (Platform.isWindows) {
      final dy = quantizeWindowsWheelDelta(deltaY);
      if (dy != 0) {
        if (_nativeSendMouse != null) {
          _nativeSendMouse!(0, 0, 0, 0, 0x0800, dy & 0xFFFFFFFF);
        } else {
          _winMouseEvent?.call(0x0800, 0, 0, dy, 0); // 0x0800 = MOUSEEVENTF_WHEEL
        }
      }
    } else if (Platform.isLinux) {
      final click = deltaY > 0 ? '5' : '4';
      Process.run('xdotool', ['click', click]);
    }
  }

  /// Ввод клавиши (key down / up) с поддержкой Unicode-символов (A-07)
  void keyAction({required String action, required String key, int? keyCode, String? char}) {
    if (kIsWeb) return;
    final isDown = action == 'down';

    if (Platform.isMacOS) {
      final macCode = _mapToMacKeyCode(key, keyCode);
      if (macCode != null && _cgEventCreateKeyboardEvent != null && _cgEventPost != null && _cfRelease != null) {
        if (isDown) {
          _pressedMacKeyCodes.add(macCode);
        } else {
          _pressedMacKeyCodes.remove(macCode);
        }
        final ev = _cgEventCreateKeyboardEvent!(ffi.Pointer.fromAddress(0), macCode, isDown);
        if (ev.address != 0) {
          _cgEventPost!(0, ev); // 0 = kCGHIDEventTap
          _cgEventPost!(1, ev); // 1 = kCGSessionEventTap
          _cfRelease!(ev);
        }
      }
    } else if (Platform.isWindows) {
      // A-07 (аудит 2026-10-10): надёжный ввод символов (кириллица, знаки препинания)
      // через аппаратный SendInput(KEYEVENTF_UNICODE).
      final textChar = (char != null && char.isNotEmpty) ? char : ((key.length == 1) ? key : null);
      final isNonControlChar = textChar != null && textChar.isNotEmpty && !_isControlKeyName(key);
      if (isNonControlChar && _nativeSendUnicode != null) {
        final codeUnit = textChar.codeUnitAt(0);
        _nativeSendUnicode!(codeUnit, isDown);
        return;
      }

      final winCode = _mapToWinKeyCode(key, keyCode);
      if (winCode != 0) {
        if (isDown) {
          _pressedWinKeyCodes.add(winCode);
        } else {
          _pressedWinKeyCodes.remove(winCode);
        }
        if (_nativeSendVk != null) {
          _nativeSendVk!(winCode, isDown);
        } else {
          final flags = isDown ? 0 : 0x0002; // 0x0002 = KEYEVENTF_KEYUP
          _winKeybdEvent?.call(winCode, 0, flags, 0);
        }
      }
    } else if (Platform.isLinux) {
      final act = isDown ? 'keydown' : 'keyup';
      final arg = (char != null && char.isNotEmpty) ? char : key;
      Process.run('xdotool', [act, arg]);
    }
  }

  bool _isControlKeyName(String key) {
    final clean = _normalizeKeyName(key);
    switch (clean) {
      case 'enter':
      case 'return':
      case 'tab':
      case 'backspace':
      case 'delete':
      case 'del':
      case 'escape':
      case 'esc':
      case 'control':
      case 'ctrl':
      case 'controlleft':
      case 'ctrlleft':
      case 'controlright':
      case 'ctrlright':
      case 'alt':
      case 'altleft':
      case 'altright':
      case 'shift':
      case 'shiftleft':
      case 'shiftright':
      case 'meta':
      case 'win':
      case 'arrowleft':
      case 'arrowright':
      case 'arrowup':
      case 'arrowdown':
      case 'left':
      case 'right':
      case 'up':
      case 'down':
      case 'capslock':
      case 'home':
      case 'end':
      case 'pageup':
      case 'pagedown':
      case 'insert':
        return true;
      default:
        return false;
    }
  }

  /// Блокировка или разблокировка ввода у локального пользователя (мышь/клавиатура).
  ///
  /// Windows: низкоуровневые хуки WH_KEYBOARD_LL/WH_MOUSE_LL — работают БЕЗ
  /// прав администратора (BlockInput молча отказывает в юзер-процессе) и
  /// пропускают инъекции самого агента (LLKHF/LLMHF_INJECTED), чтобы инженер
  /// сохранял управление. Курсор не ограничиваем: это блокирует и удалённую мышь.
  bool setInputBlocked(bool blocked) {
    if (kIsWeb) return false;
    try {
      if (Platform.isWindows) {
        if (blocked) {
          final rc = _nativeInstallBlock?.call() ?? -1;
          debugPrint('input_injector: install_input_block rc=$rc '
              '(0=LL-хуки активны, -1=хуки не встали, -2=исключение)');

          // LL hooks reject physical input and pass injected mouse events.
          // A 1x1 ClipCursor also traps the operator's SendInput/SetCursorPos.
          _winClipCursor?.call(ffi.Pointer.fromAddress(0));
          return rc == 0;
        } else {
          final removed = _nativeRemoveBlock?.call() == 0;
          _winClipCursor?.call(ffi.Pointer.fromAddress(0));
          _winBlockInput?.call(0);
          return removed;
        }
      } else if (Platform.isMacOS) {
        // CGAssociateMouseAndMouseCursorPosition: 0 отключает физическое движение курсора мышью
        return _cgAssociateMouse?.call(blocked ? 0 : 1) == 0;
      }
    } catch (e) {
      debugPrint('input_injector: ошибка изменения блокировки ввода: $e');
    }
    return false;
  }

  /// Удерживает сеанс Windows от ухода в блокировку экрана/сон во время активной сессии.
  void setKeepSessionAwake(bool active) {
    if (kIsWeb || !Platform.isWindows) return;
    try {
      _nativeSetKeepAwake?.call(active);
    } catch (_) {}
  }

  /// Ограничивает инъекцию ввода десктопом Winlogon при interactive scope.
  void setDesktopScope(String scope) {
    if (kIsWeb || !Platform.isWindows) return;
    try {
      final ptr = scope.toNativeUtf8();
      try {
        _nativeSetDesktopScope?.call(ptr);
      } finally {
        calloc.free(ptr);
      }
    } catch (_) {}
  }

  /// Проверяет и сбрасывает флаг смены активного рабочего стола Windows (Default <-> Winlogon).
  bool consumeDesktopChanged() {
    if (kIsWeb || !Platform.isWindows) return false;
    try {
      return (_nativeConsumeDesktopChanged?.call() ?? 0) != 0;
    } catch (_) {
      return false;
    }
  }

  void _sendWinCombo(List<int> keys) {
    for (final key in keys) {
      if (_nativeSendVk != null) {
        _nativeSendVk!(key, true);
      } else {
        _winKeybdEvent?.call(key, 0, 0, 0);
      }
    }
    for (final key in keys.reversed) {
      if (_nativeSendVk != null) {
        _nativeSendVk!(key, false);
      } else {
        _winKeybdEvent?.call(key, 0, 0x0002, 0);
      }
    }
  }

  /// Вызов системных горячих клавиш (Пуск, Ctrl+Alt+Del, Alt+Tab и т.д.)
  Future<void> triggerHotkey(String hotkey) async {
    if (kIsWeb) return;

    if (Platform.isWindows) {
      const vkTab = 0x09;
      const vkShift = 0x10;
      const vkControl = 0x11;
      const vkMenu = 0x12; // Alt
      const vkEscape = 0x1B;
      const vkLWin = 0x5B;
      const vkF4 = 0x73;

      switch (hotkey) {
        case 'win_space':
        case 'alt_shift':
        case 'ctrl_shift':
          final keys = hotkey == 'win_space'
              ? [vkLWin, 0x20]
              : hotkey == 'alt_shift'
                  ? [vkMenu, vkShift]
                  : [vkControl, vkShift];
          _sendWinCombo(keys);
          break;
        case 'win_key':
          _sendWinCombo([vkLWin]);
          break;
        case 'win_r':
          _sendWinCombo([vkLWin, 'R'.codeUnitAt(0)]);
          break;
        case 'win_d':
          _sendWinCombo([vkLWin, 'D'.codeUnitAt(0)]);
          break;
        case 'win_e':
          _sendWinCombo([vkLWin, 'E'.codeUnitAt(0)]);
          break;
        case 'win_x':
          _sendWinCombo([vkLWin, 'X'.codeUnitAt(0)]);
          break;
        case 'win_i':
          _sendWinCombo([vkLWin, 'I'.codeUnitAt(0)]);
          break;
        case 'win_l':
        case 'lock_screen':
          _winLockWorkStation?.call();
          break;
        case 'ctrl_c':
          _sendWinCombo([vkControl, 'C'.codeUnitAt(0)]);
          break;
        case 'ctrl_v':
        case 'paste':
          _sendWinCombo([vkControl, 'V'.codeUnitAt(0)]);
          break;
        case 'ctrl_a':
          _sendWinCombo([vkControl, 'A'.codeUnitAt(0)]);
          break;
        case 'ctrl_alt_del':
          // Ctrl+Shift+Esc is a different command, never a fallback for SAS.
          _nativeSendSas?.call();
          break;
        case 'task_mgr':
        case 'ctrl_shift_esc':
          _sendWinCombo([vkControl, vkShift, vkEscape]);
          break;
        case 'alt_tab':
          _sendWinCombo([vkMenu, vkTab]);
          break;
        case 'alt_f4':
          _sendWinCombo([vkMenu, vkF4]);
          break;
        case 'esc':
          _sendWinCombo([vkEscape]);
          break;
        case 'enter':
        case 'return':
          _sendWinCombo([0x0D]);
          break;
        case 'space':
          _sendWinCombo([0x20]);
          break;
      }
    } else if (Platform.isMacOS) {
      switch (hotkey) {
        case 'win_key':
        case 'spotlight':
        case 'cmd_space':
        case 'win_space':
          // Cmd + Space (Spotlight / переключение языка ввода)
          _postMacKey(55, true); // Cmd
          _postMacKey(49, true); // Space
          _postMacKey(49, false);
          _postMacKey(55, false);
          break;
        case 'alt_shift':
          // Option + Shift
          _postMacKey(58, true); // Option
          _postMacKey(56, true); // Shift
          _postMacKey(56, false);
          _postMacKey(58, false);
          break;
        case 'ctrl_shift':
          // Control + Shift
          _postMacKey(59, true); // Control
          _postMacKey(56, true); // Shift
          _postMacKey(56, false);
          _postMacKey(59, false);
          break;
        case 'win_l':
        case 'lock_screen':
          // Control + Command + Q (Блокировка экрана на macOS)
          _postMacKey(59, true); // Control
          _postMacKey(55, true); // Command
          _postMacKey(12, true); // Q
          _postMacKey(12, false);
          _postMacKey(55, false);
          _postMacKey(59, false);
          break;
        case 'win_r':
          // Cmd + Space как быстрый аналог Выполнить на macOS
          _postMacKey(55, true);
          _postMacKey(49, true);
          _postMacKey(49, false);
          _postMacKey(55, false);
          break;
        case 'win_d':
          // F11 (Показать рабочий стол)
          _postMacKey(103, true);
          _postMacKey(103, false);
          break;
        case 'win_e':
          // Открыть Finder (Cmd + Option + Space)
          _postMacKey(55, true);
          _postMacKey(58, true);
          _postMacKey(49, true);
          _postMacKey(49, false);
          _postMacKey(58, false);
          _postMacKey(55, false);
          break;
        case 'win_x':
          // F3 (Mission Control)
          _postMacKey(160, true);
          _postMacKey(160, false);
          break;
        case 'task_mgr':
        case 'ctrl_alt_del':
        case 'cmd_opt_esc':
          // Cmd + Option + Escape (Завершить принудительно)
          _postMacKey(55, true); // Cmd
          _postMacKey(58, true); // Option
          _postMacKey(53, true); // Esc
          _postMacKey(53, false);
          _postMacKey(58, false);
          _postMacKey(55, false);
          break;
        case 'alt_tab':
        case 'cmd_tab':
          // Cmd + Tab
          _postMacKey(55, true);
          _postMacKey(48, true);
          _postMacKey(48, false);
          _postMacKey(55, false);
          break;
        case 'alt_f4':
          // Cmd + Q
          _postMacKey(55, true);
          _postMacKey(12, true);
          _postMacKey(12, false);
          _postMacKey(55, false);
          break;
        case 'ctrl_c':
        case 'cmd_c':
          _postMacKey(55, true);
          _postMacKey(8, true);
          _postMacKey(8, false);
          _postMacKey(55, false);
          break;
        case 'ctrl_v':
        case 'cmd_v':
        case 'paste':
          _postMacKey(55, true);
          _postMacKey(9, true);
          _postMacKey(9, false);
          _postMacKey(55, false);
          break;
        case 'ctrl_a':
        case 'cmd_a':
          _postMacKey(55, true);
          _postMacKey(0, true);
          _postMacKey(0, false);
          _postMacKey(55, false);
          break;
        case 'esc':
          _postMacKey(53, true);
          _postMacKey(53, false);
          break;
        case 'enter':
        case 'return':
          _postMacKey(36, true);
          _postMacKey(36, false);
          break;
        case 'space':
          _postMacKey(49, true);
          _postMacKey(49, false);
          break;
      }
    } else if (Platform.isLinux) {
      const keyMap = {
        'win_key': 'Super_L',
        'win_space': 'Super+space',
        'alt_shift': 'Alt+Shift',
        'ctrl_shift': 'Ctrl+Shift',
        'win_r': 'Super+r',
        'win_d': 'Super+d',
        'win_e': 'Super+e',
        'win_x': 'Super+x',
        'win_l': 'Super+l',
        'task_mgr': 'Ctrl+Shift+Escape',
        'ctrl_alt_del': 'Ctrl+Alt+Delete',
        'ctrl_shift_esc': 'Ctrl+Shift+Escape',
        'alt_tab': 'Alt+Tab',
        'alt_f4': 'Alt+F4',
        'ctrl_c': 'Ctrl+c',
        'ctrl_v': 'Ctrl+v',
        'paste': 'Ctrl+v',
        'ctrl_a': 'Ctrl+a',
        'esc': 'Escape',
        'enter': 'Return',
        'return': 'Return',
        'space': 'space',
      };
      final combo = keyMap[hotkey];
      if (combo != null) {
        Process.run('xdotool', ['key', combo]);
      }
    }
  }

  void _postMacKey(int code, bool down) {
    if (_cgEventCreateKeyboardEvent == null || _cgEventPost == null || _cfRelease == null) return;
    final ev = _cgEventCreateKeyboardEvent!(ffi.Pointer.fromAddress(0), code, down);
    if (ev.address != 0) {
      _cgEventPost!(0, ev);
      _cfRelease!(ev);
    }
  }

  static String _normalizeKeyName(String key) {
    return key.toLowerCase().replaceAll(' ', '').replaceAll('_', '').replaceAll('-', '');
  }

  int? _mapToMacKeyCode(String key, int? code) {
    if (code != null && code > 0) return code;
    final clean = _normalizeKeyName(key);
    switch (clean) {
      case 'enter':
      case 'return': return 36;
      case 'tab': return 48;
      case 'space':
      case '': return 49;
      case 'backspace':
      case 'delete': return 51;
      case 'forwarddelete': return 117;
      case 'escape':
      case 'esc': return 53;
      case 'command':
      case 'meta':
      case 'metaleft':
      case 'commandleft': return 55;
      case 'metaright':
      case 'commandright': return 54;
      case 'shift':
      case 'shiftleft': return 56;
      case 'shiftright': return 60;
      case 'option':
      case 'alt':
      case 'altleft':
      case 'optionleft': return 58;
      case 'altright':
      case 'optionright': return 61;
      case 'control':
      case 'ctrl':
      case 'controlleft':
      case 'ctrlleft': return 59;
      case 'controlright':
      case 'ctrlright': return 62;
      case 'capslock': return 57;
      case 'arrowleft':
      case 'left': return 123;
      case 'arrowright':
      case 'right': return 124;
      case 'arrowdown':
      case 'down': return 125;
      case 'arrowup':
      case 'up': return 126;
      case 'home': return 115;
      case 'end': return 119;
      case 'pageup': return 116;
      case 'pagedown': return 121;
      case 'a': return 0;
      case 's': return 1;
      case 'd': return 2;
      case 'f': return 3;
      case 'h': return 4;
      case 'g': return 5;
      case 'z': return 6;
      case 'x': return 7;
      case 'c': return 8;
      case 'v': return 9;
      case 'b': return 11;
      case 'q': return 12;
      case 'w': return 13;
      case 'e': return 14;
      case 'r': return 15;
      case 'y': return 16;
      case 't': return 17;
      case '1': return 18;
      case '2': return 19;
      case '3': return 20;
      case '4': return 21;
      case '6': return 22;
      case '5': return 23;
      case 'equal': return 24;
      case '9': return 25;
      case '7': return 26;
      case 'minus': return 27;
      case '8': return 28;
      case '0': return 29;
      case 'o': return 31;
      case 'u': return 32;
      case 'i': return 34;
      case 'p': return 35;
      case 'l': return 37;
      case 'j': return 38;
      case 'k': return 40;
      case 'm': return 46;
      case 'n': return 45;
      default:
        if (key.length == 1) {
          final cu = key.toUpperCase().codeUnitAt(0);
          if (cu >= 65 && cu <= 90) {
            const macLetters = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6];
            return macLetters[cu - 65];
          }
        }
        return null;
    }
  }

  int _mapToWinKeyCode(String key, int? code) {
    if (code != null && code > 0) return code;
    final clean = _normalizeKeyName(key);
    switch (clean) {
      case 'enter':
      case 'return': return 0x0D; // VK_RETURN
      case 'tab': return 0x09;   // VK_TAB
      case 'space':
      case '': return 0x20;     // VK_SPACE
      case 'backspace': return 0x08; // VK_BACK
      case 'delete':
      case 'del': return 0x2E; // VK_DELETE
      case 'escape':
      case 'esc': return 0x1B;    // VK_ESCAPE
      case 'control':
      case 'ctrl':
      case 'controlleft':
      case 'ctrlleft': return 0x11; // VK_CONTROL
      case 'controlright':
      case 'ctrlright': return 0x11; // VK_CONTROL
      case 'alt':
      case 'altleft':
      case 'menu': return 0x12;    // VK_MENU
      case 'altright': return 0x12; // VK_MENU
      case 'shift':
      case 'shiftleft': return 0x10;  // VK_SHIFT
      case 'shiftright': return 0x10; // VK_SHIFT
      case 'meta':
      case 'win':
      case 'windows':
      case 'metaleft':
      case 'winleft': return 0x5B;    // VK_LWIN
      case 'metaright':
      case 'winright': return 0x5C;   // VK_RWIN
      case 'arrowleft':
      case 'left': return 0x25; // VK_LEFT
      case 'arrowright':
      case 'right': return 0x27; // VK_RIGHT
      case 'arrowup':
      case 'up': return 0x26;   // VK_UP
      case 'arrowdown':
      case 'down': return 0x28; // VK_DOWN
      case 'capslock': return 0x14; // VK_CAPITAL
      case 'home': return 0x24; // VK_HOME
      case 'end': return 0x23; // VK_END
      case 'pageup': return 0x21; // VK_PRIOR
      case 'pagedown': return 0x22; // VK_NEXT
      case 'insert': return 0x2D; // VK_INSERT
      case 'f1': return 0x70;
      case 'f2': return 0x71;
      case 'f3': return 0x72;
      case 'f4': return 0x73;
      case 'f5': return 0x74;
      case 'f6': return 0x75;
      case 'f7': return 0x76;
      case 'f8': return 0x77;
      case 'f9': return 0x78;
      case 'f10': return 0x79;
      case 'f11': return 0x7A;
      case 'f12': return 0x7B;
      default:
        // A-07 (аудит 2026-10-10): виртуальные коды клавиш Windows — однобайтовые (0x01..0xFE).
        // Символы кириллицы/Unicode (codeUnit > 127) НЕЛЬЗЯ передавать как VK — они обрабатываются через SendInput(KEYEVENTF_UNICODE).
        if (key.length == 1) {
          final cu = key.toUpperCase().codeUnitAt(0);
          if (cu <= 127) return cu;
        }
        if (clean.length == 1) {
          final cu = clean.toUpperCase().codeUnitAt(0);
          if (cu <= 127) return cu;
        }
        return 0;
    }
  }

  @visibleForTesting
  static int mapToWinKeyCodeForTesting(String key, [int? code]) {
    return instance._mapToWinKeyCode(key, code);
  }

  @visibleForTesting
  static int? mapToMacKeyCodeForTesting(String key, [int? code]) {
    return instance._mapToMacKeyCode(key, code);
  }
}
