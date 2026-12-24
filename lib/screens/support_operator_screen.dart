import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:crypto/crypto.dart' as crypto;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/io.dart';
import 'package:window_manager/window_manager.dart';

import '../api/client.dart';
import '../models/link_session_policy.dart';
import '../models/link_display.dart';
import '../services/link_display_controller.dart';
import '../widgets/link_display_controls.dart';
import '../widgets/remote_pointer_surface.dart';
import '../widgets/step_up_auth_dialog.dart';
import '../widgets/link_file_manager_dialog.dart';
import '../services/remote_keyboard.dart';
import '../services/auth_state.dart';
import '../services/debug_log_service.dart';
import '../services/link_windows_security.dart';
import '../services/support_service.dart';
import '../services/ws_service.dart';
import '../i18n/app_strings.dart';

enum OperatorZoomMode {
  fit,
  original,
  zoomIn,
}

enum MouseClickMode {
  left,
  right,
}

/// Состояние передачи файла в консоли оператора (Release B, B1.1).
class _ConsoleFileTransfer {
  final String id;
  final String filename;
  final int totalSize;
  final bool isOutgoing;
  int transferredBytes;
  double progress; // 0.0 .. 1.0
  String
      status; // 'sending', 'receiving', 'waiting_ack', 'completed', 'error', 'cancelled'
  String? errorMessage;
  bool isCancelled;
  final DateTime timestamp;

  _ConsoleFileTransfer({
    required this.id,
    required this.filename,
    required this.totalSize,
    required this.isOutgoing,
    this.status = 'sending',
    DateTime? timestamp,
  })  : transferredBytes = 0,
        progress = 0.0,
        errorMessage = null,
        isCancelled = false,
        timestamp = timestamp ?? DateTime.now();
}

/// Простой аккумулятор дайджеста для потокового хеширования
class _DigestAccumulator implements Sink<crypto.Digest> {
  crypto.Digest? digest;

  @override
  void add(crypto.Digest data) {
    digest = data;
  }

  @override
  void close() {}
}

/// Состояние потоковой загрузки файла на операторской стороне (OOM protection)
class _OperatorActiveDownload {
  final String id;
  final String filename;
  final int totalSize;
  final int totalChunks;
  final String? expectedChecksum;
  final String targetPath;
  final String partPath;
  final File partFile;
  final IOSink sink;
  final _DigestAccumulator digestSink;
  final ByteConversionSink inputSink;
  int receivedBytes = 0;
  int receivedChunks = 0;
  final DateTime startTime = DateTime.now();
  DateTime lastSpeedTime = DateTime.now();
  int lastSpeedBytes = 0;
  String currentSpeedText = '0 KB/s';

  _OperatorActiveDownload({
    required this.id,
    required this.filename,
    required this.totalSize,
    required this.totalChunks,
    required this.expectedChecksum,
    required this.targetPath,
    required this.partPath,
    required this.partFile,
    required this.sink,
    required this.digestSink,
    required this.inputSink,
  });
}

String _formatSpeed(num bytesPerSec) {
  if (bytesPerSec <= 0) return '0 KB/s';
  if (bytesPerSec < 1024 * 1024) {
    return '${(bytesPerSec / 1024).toStringAsFixed(1)} KB/s';
  }
  return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

/// Кнопка мыши для протокола агента (0 — левая, 1 — средняя, 2 — правая)
/// по полю buttons из PointerDownEvent с учетом принудительного режима ПКМ.
/// Чистая функция — покрыта юнит-тестами (M-4).
int pointerDownButton(int buttons, bool rightModeForced) =>
    remoteMouseButton(buttons, rightModeForced);

/// Ш4 (Д6): сигнал завершения сессии приходит в одном из видов —
/// верхний data['type'], нормализованный payload['type'] (как SDP) или signal['type'].
/// Матчится по всем уровням. Чистая функция — покрыта юнит-тестами.
bool isSessionTerminatedMessage(Map<String, dynamic> data) {
  final payload = (data['data'] is Map<String, dynamic>)
      ? data['data'] as Map<String, dynamic>
      : ((data['signal'] is Map<String, dynamic>)
          ? data['signal'] as Map<String, dynamic>
          : const <String, dynamic>{});
  final top = data['type']?.toString();
  final inner = payload['type']?.toString();
  final action = data['action']?.toString() ?? payload['action']?.toString();
  final status = data['status']?.toString() ?? payload['status']?.toString();
  final reason = data['reason']?.toString() ?? payload['reason']?.toString();
  return top == 'session_ended' ||
      top == 'support_ended' ||
      top == 'console_end' ||
      top == 'console_error' ||
      top == 'session_closed' ||
      top == 'session_terminated' ||
      inner == 'session_ended' ||
      inner == 'support_ended' ||
      inner == 'console_end' ||
      inner == 'console_error' ||
      inner == 'session_closed' ||
      inner == 'session_terminated' ||
      action == 'end' ||
      action == 'close' ||
      status == 'ended' ||
      status == 'closed' ||
      reason == 'session_ended' ||
      reason == 'session_closed' ||
      reason == 'ended_by_server' ||
      reason == 'server_ended';
}

/// Ш3 (§4.3): статус соединения по стадийным признакам — «Трансляция
/// активна» только при кадре И P2P; track без кадра остаётся промежуточным
/// «Подключено (P2P)». Чистая функция — покрыта юнит-тестами.
String consoleConnectionStatusKey(bool connected, bool frameReady) {
  if (connected && frameReady) return 'stream_active';
  if (connected) return 'p2p_connected';
  return 'init';
}

String mediaTransportFromStats(List<StatsReport> reports, String fallback) {
  String? localId;
  String? remoteId;
  for (final report in reports) {
    if (report.type != 'candidate-pair') continue;
    final values = report.values;
    if (values['state'] == 'succeeded' &&
        (values['nominated'] == true || values['selected'] == true)) {
      localId = values['localCandidateId']?.toString();
      remoteId = values['remoteCandidateId']?.toString();
      break;
    }
  }
  if (localId == null || remoteId == null) return fallback;

  var resolved = 0;
  var usesRelay = false;
  for (final report in reports) {
    if (report.type != 'local-candidate' && report.type != 'remote-candidate') {
      continue;
    }
    if (report.id != localId && report.id != remoteId) continue;
    resolved++;
    if (report.values['candidateType'] == 'relay') usesRelay = true;
  }
  if (resolved != 2) return fallback;
  return usesRelay ? 'TURN relay (WebRTC)' : 'Direct WebRTC';
}

/// Failed допускает ограниченную попытку восстановления. Closed терминален:
/// тот же peer нельзя оживить ICE restart — нужен новый сценарий подключения.
bool pcStateRequiresGraceTermination(RTCPeerConnectionState state) =>
    state == RTCPeerConnectionState.RTCPeerConnectionStateFailed;

class SupportOperatorScreen extends StatefulWidget {
  final String sessionId;
  final String? numberMatch;
  final Map<String, dynamic> sessionData;
  final bool isChatOnly;

  /// Режим «Экран» (этап 2.4, план §5.2): viewer — ВЛАДЕЛЕЦ ПК, а не
  /// инженер поддержки. Отличия: заголовок «Мой ПК», нет number-match и
  /// инженерных атрибутов SOS (бейдж категории), статус-тексты про своё
  /// устройство. Доступ не требует роли инженера — подключение к сессии
  /// разрешено владельцу (серверная склейка S3).
  final bool ownerMode;

  /// Режим Ligament Link (удалённый доступ к корпоративным и личным ПК).
  /// Использует сигнальный канал Link API и единую консоль управления.
  final bool isLink;
  final String? linkAgentId;
  final String? linkAccessMode;
  final LinkDisplayMode initialDisplay;

  const SupportOperatorScreen({
    super.key,
    required this.sessionId,
    this.numberMatch,
    required this.sessionData,
    this.isChatOnly = false,
    this.ownerMode = false,
    this.isLink = false,
    this.linkAgentId,
    this.linkAccessMode,
    this.initialDisplay = LinkDisplayMode.normal,
  });

  @override
  State<SupportOperatorScreen> createState() => _SupportOperatorScreenState();
}

class _SupportOperatorScreenState extends State<SupportOperatorScreen>
    with WidgetsBindingObserver, WindowListener {
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();

  String? _linkSessionId;
  int _linkCursor = 0;
  Timer? _linkSignalTimer;
  Timer? _linkHeartbeatTimer;
  Timer? _linkHostAnswerTimer;
  Timer? _linkConnectWatchdogTimer;
  int? _linkPollingAttempt;
  bool _linkRestarting = false;
  int _linkAttemptGeneration = 0;
  bool _linkRemoteDescriptionSet = false;
  final List<Map<String, dynamic>> _linkQueuedCandidates = [];
  Future<void>? _linkCandidateFlush;
  int? _linkCandidateRejectedAttempt;
  final Map<String, Future<void>> _linkCloseFutures = {};
  Timer? _linkRecoveryTimer;
  int? _linkIceRestartAttempt;
  final List<Map<String, dynamic>> _linkPendingRemoteCandidates = [];

  RTCPeerConnection? _peerConnection;
  RTCDataChannel? _dataChannel;
  WebSocketChannel? _wsChannel;
  final List<RTCIceCandidate> _pendingCandidates = [];

  late bool _isChatOnly;
  bool _requestingScreen = false;
  String? _currentNumberMatch;
  String _statusKey = 'init';
  String? _statusArg;
  // Readiness signals are independent: connection comes from the real peer,
  // not onTrack. onFirstFrameRendered is renderer telemetry, not proof that
  // the user sees non-black pixels in the window.
  bool _signalReady = false;
  bool _isConnected = false;
  bool _frameReady = false;
  bool _isInputBlocked = false;
  Timer? _blockConfirmation;
  int _blockRequestId = 0;
  bool? _requestedBlock;
  LinkSessionPolicy? _linkPolicy;
  late final LinkDisplayController _display;
  bool _isControlEnabled = true;
  MouseClickMode _mouseClickMode = MouseClickMode.left;
  double? _lastSentNormX;
  double? _lastSentNormY;
  int _dataMessageErrorCount = 0;
  bool _transportErrorBannerVisible = false;
  DateTime _lastInputUnavailableLog = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _lastMouseMoveTime;
  Timer? _pendingMouseMoveTimer;
  double? _pendingMouseMoveX;
  double? _pendingMouseMoveY;

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey _screenshotBoundaryKey = GlobalKey();
  bool _isFullScreen = false;
  String _videoQuality = 'balanced';
  final List<_ConsoleFileTransfer> _fileTransfers = [];
  final ValueNotifier<LinkFileTransferState?> _activeFileTransferNotifier =
      ValueNotifier<LinkFileTransferState?>(null);
  Timer? _transferResetTimer;
  bool _isSendingFile = false;
  _ConsoleFileTransfer? _currentSendingTransfer;
  Completer<bool>? _currentFileAckCompleter;
  final Map<String, _OperatorActiveDownload> _activeIncomingDownloads = {};
  final StreamController<Map<String, dynamic>> _fsStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  String? _customDownloadDir;
  String? _pendingDownloadId;
  Timer? _downloadTimeout;
  int _fileSequence = 0;
  bool _autoSyncClipboard = true; // Активный двусторонний буфер обмена по умолчанию
  String? _lastSentLocalClipboardText;
  String? _lastRemoteClipboardText;
  Timer? _clipboardWatcherTimer;
  Timer? _clipboardFetchTimer;
  Timer? _manualClipboardRequest;
  List<(KeyEvent, bool)>? _keysAfterPaste;
  int _inputGeneration = 0;
  bool _windowFocused = true;
  bool _appActive = true;

  bool get _canSyncLocalClipboard =>
      _autoSyncClipboard &&
      _windowFocused &&
      _appActive &&
      _clipboardIn &&
      _controlReady &&
      !_isCleanedUp &&
      !_isViewOnlySession;

  bool get _isDataChannelActive =>
      _dataChannel != null &&
      _dataChannel!.state == RTCDataChannelState.RTCDataChannelOpen;

  /// A-1 (аудит 2026-10-12): типы, допустимые в WS-сигнальном фолбэке
  /// _sendDataMessage. Команды управления вводом/буфером/файлами
  /// отправляются только через живой DataChannel (DTLS) — принимающая
  /// сторона их из сигналинга больше не исполняет (см. SupportService).
  static const Set<String> _signalingSafeTypes = {
    'screen_list',
    'switch_screen',
    'screen_switched',
    'chat_message',
    'chat_sync',
    'chat_ack',
    'session_ended',
  };

  /// A-1: ввод недоступен — DataChannel (DTLS) не открыт. Сигнальный
  /// WS-фолбэк для команд управления отключён, поэтому состояние честно
  /// отражается индикатором в UI.
  bool get _isInputUnavailable =>
      !_isViewOnlySession && _isControlEnabled && !_isDataChannelActive;

  /// Ввод разрешён только через живой DTLS DataChannel.
  bool get _controlReady => _isControlEnabled && _isDataChannelActive &&
      (!widget.isLink || (_frameReady && _isConnected)) &&
      !_isViewOnlySession && !_display.pauseInput && _screenSwitchTimer == null;

  bool get _mobileLayout => !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  bool get _clipboardIn => !widget.isLink || _linkPolicy?.allowClipboardIn == true;
  bool get _clipboardOut => !widget.isLink || _linkPolicy?.allowClipboardOut == true;
  bool get _filesAllowed => !widget.isLink || _linkPolicy?.allowFileTransfer == true;
  bool get _displayReady => _controlReady && _frameReady &&
      !_isInputBlocked && _requestedBlock == null && !_display.visible;

  void _startDisplayIfReady() {
    if (_frameReady && _isConnected && _isDataChannelActive && !_isViewOnlySession &&
        _dataChannel?.label == 'link-control-v1') {
      _display.ready();
    }
  }

  Future<int?> _decodedVideoFrames() async {
    final pc = _peerConnection;
    if (pc == null || !_frameReady) return null;
    final reports = await pc.getStats();
    if (!identical(pc, _peerConnection)) return null;
    for (final report in reports) {
      final info = report.values;
      if (report.type == 'inbound-rtp' &&
          (info['kind'] ?? info['mediaType']) == 'video') {
        return int.tryParse('${info['framesDecoded']}');
      }
    }
    return null;
  }

  Future<void> _chooseDisplay() async {
    if (!_displayReady) return;
    final selected = await chooseLinkDisplay(context,
        permissions: _display.permissions, ru: context.stringsRead.isRu);
    if (!mounted || _isCleanedUp || !_displayReady || selected == null) return;
    _releaseAllPressedInputs();
    _display.select(selected);
  }

  void _displayDisconnected() {
    _releaseAllPressedInputs();
    _clearScreenSwitch();
    _manualClipboardRequest?.cancel();
    _display.disconnect();
    _isInputBlocked = false;
    _requestedBlock = null;
    _blockConfirmation?.cancel();
    _blockConfirmation = null;
  }

  /// Ш3: активна ошибка стадии с кнопкой «Повторить».
  bool get _stageRetryActive =>
      _statusKey == 'pc_no_offer' ||
      _statusKey == 'pc_no_track' ||
      _statusKey == 'no_first_frame';

  void _logConnection(String event,
      {Object? error, Map<String, Object?> fields = const {}}) {
    final id = _linkSessionId ?? widget.sessionId;
    final uuid = RegExp(
        r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
    DebugLogService.instance.record(event, error: error, fields: {
      'attempt': _linkAttemptGeneration,
      if (uuid.hasMatch(id)) 'session_id': id,
      'owner': widget.ownerMode,
      'connected': _peerConnection?.connectionState ==
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      'frame_ready': _frameReady,
      'control_ready': _controlReady,
      ...fields,
      if (fields.containsKey('reason'))
        'reason': DebugLogService.protocolLabel(fields['reason']),
      if (error is ApiException) 'http_status': error.statusCode,
      if (error is ApiException)
        'reason': DebugLogService.protocolLabel(error.code),
    });
  }

  // Do not put untrusted wire types (or payload values) into diagnostics.
  static String _debugMessageType(Object? value) => const {
        'candidate',
        'session_answer',
        'session_terminate',
        'session_ended',
        'support_ended',
        'console_end',
        'request_offer',
        'ice_restart',
        'offer',
        'answer',
        'input_control',
        'screen_list',
        'switch_screen',
        'screen_switched',
        'chat_message',
        'chat_sync',
        'chat_ack',
        'ping',
        'pong',
        'mouse_move',
        'mouse_down',
        'mouse_up',
        'mouse_click',
        'wheel',
        'key_down',
        'key_up',
        'text_input',
        'block_input',
        'block_input_ack',
        'hotkey',
        'clipboard_set',
        'clipboard_get',
        'clipboard_data',
        'clipboard_error',
        'input_error',
        'file_start',
        'file_chunk',
        'file_end',
        'file_ack',
        'file_reject',
        'reboot',
        'video_quality',
        'telemetry',
        'screen_lock_state',
      }.contains(value)
          ? value as String
          : 'unknown';

  final Map<String, int> _mouseLogCounts = {};
  final Map<String, int> _mouseLogBytes = {};
  final Map<String, Object> _mouseLogErrors = {};
  Timer? _mouseLogTimer;

  void _logDataSend(String type, String result, String transport, int bytes,
      {Object? error}) {
    if (type == 'mouse_move') {
      final key = '$transport.$result';
      _mouseLogCounts[key] = (_mouseLogCounts[key] ?? 0) + 1;
      _mouseLogBytes[key] = (_mouseLogBytes[key] ?? 0) + bytes;
      if (error != null) _mouseLogErrors[key] = error;
      _mouseLogTimer ??= Timer(const Duration(seconds: 1), _flushMouseLog);
      return;
    }
    _logConnection('operator.data.outbound', error: error, fields: {
      'message_type': type,
      'operation': 'send',
      'result': result,
      'transport': transport,
      'bytes': bytes,
    });
  }

  void _flushMouseLog() {
    _mouseLogTimer?.cancel();
    _mouseLogTimer = null;
    for (final entry in _mouseLogCounts.entries) {
      final parts = entry.key.split('.');
      _logConnection('operator.data.mouse_summary',
          error: _mouseLogErrors[entry.key],
          fields: {
            'message_type': 'mouse_move',
            'transport': parts[0],
            'result': parts[1],
            'count': entry.value,
            'bytes': _mouseLogBytes[entry.key] ?? 0,
          });
    }
    _mouseLogCounts.clear();
    _mouseLogBytes.clear();
    _mouseLogErrors.clear();
  }

  void _setStatus(String key, [String? arg]) {
    _logConnection('operator.status',
        fields: {'state': DebugLogService.protocolLabel(key)});
    setState(() {
      _statusKey = key;
      _statusArg = arg;
    });
  }

  String _getStatusText(AppStrings strings) {
    switch (_statusKey) {
      case 'init':
        return strings.initStatus;
      case 'chat':
        return strings.chatModeStatus;
      case 'waiting_consent':
        return strings.waitingUserConsent(_statusArg ?? '2FA');
      case 'owner_waiting':
        // Этап 2.4: цель получила support_prompt(owner:true) и стартует
        // трансляцию без accept-диалога — ждём первый кадр.
        return strings.ownerScreenWaiting;
      case 'ended_by_server':
        return strings.sessionEndedByServer;
      case 'session_ended':
        return strings.sessionEndedByUser;
      case 'pc_no_offer':
      case 'pc_no_track':
        // Ш3/A-06: owner-режим ждёт ответа приложения хозяина —
        // подсказываем проверить, что оно запущено.
        return widget.ownerMode
            ? strings.consoleOfferTimeoutOwner
            : strings.consolePcNotResponding;
      case 'no_first_frame':
        return strings.consoleNoFirstFrame;
      case 'stage_retry':
        return strings.consoleStageReconnecting;
      case 'pc_failed':
        return strings.consolePcConnectionLost;
      case 'conn_error':
        return '${strings.connErrorPrefix} ${_statusArg ?? ''}';
      case 'requesting_access':
        return strings.requestingScreenAccess;
      case 'req_error':
        return '${strings.reqErrorPrefix} ${_statusArg ?? ''}';
      case 'p2p_connected':
        return strings.p2pConnected;
      case 'disconnected':
        if (_pcGraceTimer != null) {
          return strings.isRu
              ? 'Восстановление соединения… ($_graceSecondsLeft с)'
              : 'Reconnecting… ($_graceSecondsLeft s)';
        }
        return '${strings.isRu ? 'Отключено' : 'Disconnected'} (${_statusArg ?? ''})';
      case 'stream_active':
        return strings.streamActive;
      default:
        return _statusKey;
    }
  }

  List<Map<String, dynamic>> _screens = [];
  String? _selectedScreenId;
  String? _requestedScreenId;
  Timer? _screenSwitchTimer;
  int _videoViewKeyEpoch = 0;

  void _refreshRemoteRenderer() {
    if (!mounted || _isCleanedUp) return;
    final stream = _remoteRenderer.srcObject;
    if (stream != null) {
      try {
        _remoteRenderer.srcObject = stream;
      } catch (e) {
        _logConnection('operator.exception',
            error: e, fields: {'phase': 'refresh_remote_renderer'});
      }
    }
    if (_zoomMode == OperatorZoomMode.fit) {
      _applyVideoZoom(1.0);
    }
    setState(() {
      _videoViewKeyEpoch++;
    });
  }

  Map<String, dynamic>? get _currentSelectedScreenRect {
    if (_screens.isNotEmpty && _selectedScreenId != null) {
      final found = _screens.firstWhere(
        (s) => s['id']?.toString() == _selectedScreenId,
        orElse: () => const {},
      );
      if (found['rect'] is Map) {
        return Map<String, dynamic>.from(found['rect'] as Map);
      }
    }
    return null;
  }

  int _cpuPercent = 0;
  bool _cpuWarning = false;
  int _diskPercent = 0;
  int _diskFreeGb = 0;
  bool _diskWarning = false;

  // Мобильная адаптация экрана (Android/Link):
  bool _isMobileToolbarVisible = true;
  bool _isMobileLandscapeLocked = false;
  Timer? _touchLongPressTimer;
  PointerDownEvent? _pendingTouch;
  final Set<int> _activeTouches = {};

  OperatorZoomMode _zoomMode = OperatorZoomMode.fit;
  double _zoomScale = 1.0;
  final TransformationController _videoTransform = TransformationController();

  void _applyVideoZoom(double scale) {
    _zoomScale = scale.clamp(1.0, 8.0);
    final box = _videoKey.currentContext?.findRenderObject() as RenderBox?;
    final center = box?.size.center(Offset.zero) ?? Offset.zero;
    // Keep the image centred even on a tall screen with large letterboxes.
    _videoTransform.value = Matrix4.diagonal3Values(_zoomScale, _zoomScale, 1)
      ..setTranslationRaw(center.dx * (1 - _zoomScale),
          center.dy * (1 - _zoomScale), 0);
  }

  void _zoomToOriginal() {
    _zoomMode = OperatorZoomMode.original;
    final box = _videoKey.currentContext?.findRenderObject() as RenderBox?;
    _applyVideoZoom(box == null || box.size.isEmpty
        ? 1
        : math.max(_remoteRenderer.videoWidth / box.size.width,
            _remoteRenderer.videoHeight / box.size.height));
  }

  final FocusNode _keyboardFocus = FocusNode();
  final GlobalKey _videoKey = GlobalKey();

  /// Кнопка, нажатая в парном PointerDownEvent, по pointer id (M-4):
  /// в PointerUpEvent поле buttons уже 0, поэтому up обязан слать ту же
  /// кнопку, что была нажата (иначе middle/right клики залипают на агенте).
  final Map<int, int> _pointerDownButtons = {};

  /// Гарантированное освобождение всех зажатых кнопок мыши при потере фокуса или выходе

  /// Backoff реконнекта операторского WS (M-5).
  final ReconnectBackoff _wsBackoff = ReconnectBackoff();
  Timer? _wsReconnectTimer;
  Timer? _leaseTimer;

  // Ш3: единая система стадийных таймеров (Д5). Отдельного owner-таймера
  // больше нет — ожидание ответа хозяина ПК влито в offer-стадию.
  static const Duration _offerStageTimeout = Duration(seconds: 20);
  static const Duration _trackStageTimeout = Duration(seconds: 20);
  static const Duration _firstFrameTimeout = Duration(seconds: 15);
  // Ш4: grace-окно перед завершением по Failed/Closed P2P (60 секунд для устойчивого восстановления).
  static const Duration _pcGraceTimeout = Duration(seconds: 60);
  int _graceSecondsLeft = 60;
  Timer? _graceCountdownTimer;
  String? _stepUpToken;

  Timer? _offerStageTimer;
  Timer? _trackStageTimer;
  Timer? _firstFrameStageTimer;
  Timer? _pcGraceTimer;
  Timer? _dataChannelPingTimer;

  final RemoteKeyboard _remoteKeyboard = RemoteKeyboard();

  void _startLeaseRenewal() {
    _leaseTimer?.cancel();
    final auth = context.read<AuthState>();
    // Немедленное первое продление при открытии консоли (защита от истечения initial lease)
    auth.api?.renewSupportLease(widget.sessionId).catchError((Object error) {
      _logConnection('operator.async.error',
          error: error, fields: {'operation': 'cleanup_or_lease'});
      return <String, dynamic>{};
    });
    _leaseTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (!mounted || _isCleanedUp) return;
      try {
        await auth.api?.renewSupportLease(widget.sessionId);
      } on ApiException catch (e) {
        _logConnection('operator.exception',
            error: e,
            fields: {'phase': 'start_lease_renewal', 'result': 'failed'});
        if (e.statusCode == 410 ||
            e.statusCode == 404 ||
            e.statusCode == 403 ||
            e.code == 'session_ended') {
          _leaseTimer?.cancel();
          _leaseTimer = null;
          // Ш4: lease 410/404/403 — единое завершение с корректным выходом
          if (mounted && !_isCleanedUp) {
            _onSessionTerminated('ended_by_server', origin: 'lease');
          }
        }
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'start_lease_renewal', 'result': 'failed'});
      }
    });
  }

  /// Ш3: таймаут offer-стадии — после WS-open+request_offer нет offer/track.
  /// Только owner-режим (Консоль ПК): в SOS перед offer лежит человеческая
  /// стадия согласия без таймаута. ICE restart не мешает: таймер снимается
  /// приходом offer/track, а re-request при рестарте его не перезапускает.
  /// Guard — только жизненный цикл (Д5), готовность его НЕ гасит.
  void _startOfferStageTimer() {
    _offerStageTimer?.cancel();
    _offerStageTimer = null;
    if (!widget.ownerMode || _isCleanedUp) return;
    _offerStageTimer = Timer(_offerStageTimeout, () {
      if (!mounted || _isCleanedUp) return;
      _setStatus('pc_no_offer');
    });
  }

  void _cancelOfferStageTimer() {
    _offerStageTimer?.cancel();
    _offerStageTimer = null;
  }

  /// A-06 (аудит 2026-10-10): таймаут ожидания WebRTC track после получения offer
  void _startTrackStageTimer() {
    _trackStageTimer?.cancel();
    _trackStageTimer = null;
    if (_isCleanedUp) return;
    _trackStageTimer = Timer(_trackStageTimeout, () {
      if (!mounted || _isCleanedUp || _frameReady ||
          _remoteRenderer.srcObject?.getVideoTracks().isNotEmpty == true) {
        return;
      }
      _setStatus('pc_no_track');
    });
  }

  void _cancelTrackStageTimer() {
    _trackStageTimer?.cancel();
    _trackStageTimer = null;
  }

  /// Ш3: таймаут первого кадра — после onTrack нет onFirstFrameRendered.
  void _startFirstFrameStageTimer() {
    _firstFrameStageTimer?.cancel();
    _firstFrameStageTimer = null;
    if (_isCleanedUp) return;
    _firstFrameStageTimer = Timer(_firstFrameTimeout, () {
      if (!mounted || _isCleanedUp) return;
      // Link must wait for the renderer. Dimensions alone can belong to
      // the previous attempt or a stream that never produced a frame.
      if (!widget.isLink && _remoteRenderer.videoWidth > 0 && _remoteRenderer.videoHeight > 0) {
        _markFrameReady();
        return;
      }
      _setStatus('no_first_frame');
    });
  }

  void _cancelFirstFrameStageTimer() {
    _firstFrameStageTimer?.cancel();
    _firstFrameStageTimer = null;
  }

  void _cancelStageTimers() {
    _cancelOfferStageTimer();
    _cancelTrackStageTimer();
    _cancelFirstFrameStageTimer();
  }

  /// A-22 (аудит 2026-10-10) / A4.2: безопасное освобождение всех зажатых кнопок мыши и клавиш
  void _releaseAllPressedInputs() {
    _keysAfterPaste = null;
    _inputGeneration++;
    _pendingMouseMoveTimer?.cancel();
    _pendingMouseMoveTimer = null;
    _touchLongPressTimer?.cancel();
    _pendingTouch = null;
    _activeTouches.clear();
    _clipboardFetchTimer?.cancel();
    final rx = _lastSentNormX ?? 0.5;
    final ry = _lastSentNormY ?? 0.5;
    final selectedRect = _currentSelectedScreenRect;
    for (final btn in _pointerDownButtons.values.toList()) {
      _sendDataMessage({
        'type': 'mouse_up',
        'button': btn,
        'x': rx,
        'y': ry,
        if (selectedRect != null) 'screen_rect': selectedRect,
      });
    }
    _pointerDownButtons.clear();
    for (final message in _remoteKeyboard.releaseAll()) {
      _sendDataMessage(message);
    }
  }

  String? _effectiveAccessMode;

  bool get _isViewOnlySession {
    final mode = _effectiveAccessMode ??
        widget.linkAccessMode ??
        widget.sessionData['access_mode']?.toString();
    return mode == 'view_only' || mode == 'view';
  }

  bool get _canManageFiles =>
      !_isViewOnlySession && _isDataChannelActive && _filesAllowed &&
      !_display.pauseInput && !_isCleanedUp;

  bool get _canSendFiles => _canManageFiles && !_isSendingFile &&
      _pendingDownloadId == null && _activeIncomingDownloads.isEmpty;

  MediaStreamTrack? _remoteAudioTrack;
  bool _isAudioMuted = false;

  void _toggleRemoteAudio() {
    final nextMuted = !_isAudioMuted;
    setState(() {
      _isAudioMuted = nextMuted;
    });
    final audioTrack = _remoteAudioTrack;
    if (audioTrack != null) {
      audioTrack.enabled = !nextMuted;
      unawaited(_runOperatorTask('toggle_remote_audio',
          () => Helper.setVolume(nextMuted ? 0.0 : 1.0, audioTrack)));
    }
    final stream = _remoteRenderer.srcObject;
    if (stream != null) {
      for (final track in stream.getAudioTracks()) {
        track.enabled = !nextMuted;
        unawaited(_runOperatorTask('toggle_remote_audio',
            () => Helper.setVolume(nextMuted ? 0.0 : 1.0, track)));
      }
    }
  }

  /// Ш3/A-20: сброс стадийной готовности при переподключении (§4.3).
  void _resetStageReadiness() {
    _displayDisconnected();
    _isConnected = false;
    _frameReady = false;
    _cancelStageTimers();
    _releaseAllPressedInputs();
  }

  /// Renderer first-frame callback; it does not validate visible pixel content.
  void _markFrameReady() {
    if (!mounted || _isCleanedUp || _sessionTerminatedHandled) return;
    _logConnection('operator.frame.first', fields: {
      'width': _remoteRenderer.videoWidth,
      'height': _remoteRenderer.videoHeight,
    });
    _cancelFirstFrameStageTimer();
    if (!mounted || _isCleanedUp) return;
    setState(() {
      _frameReady = true;
      if (_isConnected) {
        _statusKey = consoleConnectionStatusKey(_isConnected, _frameReady);
        _statusArg = null;
      }
    });
    _startDisplayIfReady();
  }

  /// Ш3: повтор зависшей стадии — повторный request_offer и перезапуск
  /// стадийных таймеров; сигнальный канал потерян — реконнект WS.
  void _retryConnectionStage() {
    _logConnection('operator.action.retry',
        fields: {'origin': 'user', 'operation': 'retry'});
    if (!mounted || _isCleanedUp) return;
    _cancelStageTimers();
    _resetStageReadiness();
    _setStatus('stage_retry');
    if (widget.isLink) {
      unawaited(_restartLinkConnection());
      return;
    }
    if (_signalReady) {
      _sendWsSignal({'type': 'request_offer'});
      _startOfferStageTimer();
    } else {
      _wsReconnectTimer?.cancel();
      try {
        _wsChannel?.sink.close();
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'retry_connection_stage', 'result': 'failed'});
      }
      _wsChannel = null;
      _connectWebSocket();
    }
  }

  String? get _linkCloseId =>
      _linkSessionId ??
      widget.sessionData['session_id']?.toString() ??
      widget.sessionData['sos_session_id']?.toString();

  Future<void> _closeLinkSessionOnce(String? id, {ApiClient? api}) {
    api ??= _auth?.api;
    if (id == null || id.isEmpty || api == null) return Future<void>.value();
    final client = api;
    return _linkCloseFutures.putIfAbsent(id, () {
      return _runOperatorTask(
          'close_link_session', () => client.closeLinkSession(id));
    });
  }

  Future<void> _runOperatorTask(
      String phase, Future<void> Function() operation) async {
    try {
      await operation();
    } catch (error) {
      _logConnection('operator.exception',
          error: error, fields: {'phase': phase, 'result': 'failed'});
    }
  }

  bool _operatorAudioConfigured = false;
  MediaStream? _operatorKeepAliveAudio;

  Future<void> _kickstartDesktopPlayout() async {
    if (kIsWeb || !Platform.isWindows) {
      return;
    }
    if (_operatorKeepAliveAudio != null) return;
    try {
      final stream = await navigator.mediaDevices
          .getUserMedia(<String, dynamic>{'audio': true, 'video': false}).timeout(
              const Duration(milliseconds: 500));
      for (final track in stream.getAudioTracks()) {
        track.enabled = false;
      }
      _operatorKeepAliveAudio = stream;
    } catch (_) {}
  }

  Future<void> _ensureOperatorAudioSession() async {
    if (kIsWeb) return;
    if (_operatorAudioConfigured) return;
    _operatorAudioConfigured = true;

    if (Platform.isIOS) {
      await _runOperatorTask('ensure_audio_session', Helper.ensureAudioSession);
    } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      try {
        final outputs = await Helper.audiooutputs;
        if (outputs.isNotEmpty) {
          await Helper.selectAudioOutput(outputs.first.deviceId);
        }
      } catch (e) {
        _logConnection('operator.exception',
            error: e,
            fields: {'phase': 'select_audio_output', 'result': 'failed'});
      }
    }
  }

  Future<void> _disposeOperatorPeer(
      RTCPeerConnection? peer, RTCDataChannel? channel) async {
    _operatorAudioConfigured = false;
    final keepAlive = _operatorKeepAliveAudio;
    _operatorKeepAliveAudio = null;
    if (keepAlive != null) {
      for (final track in keepAlive.getTracks()) {
        try {
          track.stop();
        } catch (_) {}
      }
      await _runOperatorTask('keepalive_audio_dispose', keepAlive.dispose);
    }
    if (channel != null) {
      channel.onMessage = null;
      channel.onDataChannelState = null;
      await _runOperatorTask('data_channel_close', channel.close);
    }
    if (peer == null) return;
    peer.onIceGatheringState = null;
    peer.onIceCandidate = null;
    peer.onIceConnectionState = null;
    peer.onConnectionState = null;
    peer.onTrack = null;
    peer.onDataChannel = null;
    await _runOperatorTask('peer_close', peer.close);
    await _runOperatorTask('peer_dispose', peer.dispose);
  }

  Future<void> _restartLinkConnection() async {
    if (_linkRestarting || _isCleanedUp || _sessionTerminatedHandled) return;
    _displayDisconnected();
    _linkRestarting = true;
    _linkAttemptGeneration++;
    final peer = _peerConnection;
    final channel = _dataChannel;
    final closeId = _linkCloseId;
    _peerConnection = null;
    _dataChannel = null;
    _linkSessionId = null;
    _linkCandidateFlush = null;
    _linkRecoveryTimer?.cancel();
    _linkRecoveryTimer = null;
    _linkSignalTimer?.cancel();
    _linkSignalTimer = null;
    _linkHeartbeatTimer?.cancel();
    _linkHeartbeatTimer = null;
    _linkHostAnswerTimer?.cancel();
    _linkHostAnswerTimer = null;
    _linkConnectWatchdogTimer?.cancel();
    _linkConnectWatchdogTimer = null;
    _linkRemoteDescriptionSet = false;
    _linkQueuedCandidates.clear();
    _linkPendingRemoteCandidates.clear();
    _linkCursor = 0;
    try {
      _remoteRenderer.srcObject = null;
    } catch (error) {
      _logConnection('operator.exception',
          error: error,
          fields: {'phase': 'restart_link_connection', 'result': 'failed'});
    }
    unawaited(_closeLinkSessionOnce(closeId));
    await _disposeOperatorPeer(peer, channel);
    try {
      if (mounted && !_isCleanedUp && !_sessionTerminatedHandled) {
        await _startLinkConnection();
      }
    } finally {
      _linkRestarting = false;
    }
  }

  /// Ш4: grace-таймер завершения по Failed (60-секундное окно восстановления).
  void _schedulePcGraceTermination() {
    if (!mounted || _isCleanedUp || _sessionTerminatedHandled) return;
    if (_pcGraceTimer != null) return;

    _graceSecondsLeft = 60;
    _graceCountdownTimer?.cancel();
    _graceCountdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || _isCleanedUp || _pcGraceTimer == null) {
        t.cancel();
        return;
      }
      setState(() {
        _graceSecondsLeft--;
        if (_graceSecondsLeft < 0) _graceSecondsLeft = 0;
      });
    });

    _pcGraceTimer = Timer(_pcGraceTimeout, () {
      _graceCountdownTimer?.cancel();
      _graceCountdownTimer = null;
      if (!mounted || _isCleanedUp) return;
      _onSessionTerminated('pc_failed', origin: 'timeout');
    });

    if (widget.isLink) {
      // A host stop can close DTLS/ICE before its terminal signal arrives.
      // Give signaling priority; a closed channel is not restartable by ICE.
      unawaited(_pollLinkSignals());
      final attempt = _linkAttemptGeneration;
      _linkRecoveryTimer?.cancel();
      _linkRecoveryTimer = Timer(const Duration(seconds: 2), () {
        _linkRecoveryTimer = null;
        if (attempt == _linkAttemptGeneration && _pcGraceTimer != null) {
          _triggerIceRestart();
        }
      });
    } else {
      _triggerIceRestart();
    }
  }

  bool get _canRestartIce =>
      mounted &&
      !_isCleanedUp &&
      !_sessionTerminatedHandled &&
      !_sessionEnding &&
      !_linkRestarting &&
      _peerConnection != null &&
      _peerConnection!.connectionState !=
          RTCPeerConnectionState.RTCPeerConnectionStateClosed &&
      (!widget.isLink || _linkSessionId != null);

  void _triggerIceRestart() {
    if (!_canRestartIce) return;
    _logConnection('operator.ice.restart', fields: {'result': 'begin'});
    if (widget.isLink) {
      unawaited(_performLinkIceRestart());
    } else {
      unawaited(_runOperatorTask('trigger_ice_restart', () async {
        final peer = _peerConnection;
        final auth = _auth;
        if (peer == null || auth == null) return;
        final servers = await auth.refreshIceServers();
        if (!_canRestartIce || _peerConnection != peer) return;
        await peer.setConfiguration({...peer.getConfiguration, 'iceServers': servers});
        if (!_canRestartIce || _peerConnection != peer) return;
        await peer.restartIce();
        if (!_canRestartIce || _peerConnection != peer) return;
        _sendWsSignal({'type': 'request_offer', 'iceRestart': true});
      }));
    }
  }

  Future<void> _performLinkIceRestart() async {
    final peer = _peerConnection;
    final sessionId = _linkSessionId;
    final attempt = _linkAttemptGeneration;
    final api = _auth?.api;
    if (!_canRestartIce || _linkIceRestartAttempt == attempt || api == null) {
      return;
    }
    bool isCurrent() =>
        _canRestartIce &&
        attempt == _linkAttemptGeneration &&
        _peerConnection == peer &&
        _linkSessionId == sessionId;
    _linkIceRestartAttempt = attempt;
    try {
      final servers = await api.getLinkIceServers();
      if (!isCurrent()) return;
      await peer!.setConfiguration({...peer.getConfiguration, 'iceServers': servers});
      if (!isCurrent()) return;
      if (_dataChannel == null ||
          _dataChannel!.state == RTCDataChannelState.RTCDataChannelClosed) {
        try {
          final channel = await peer.createDataChannel(
            'link-control-v1',
            RTCDataChannelInit()..ordered = true,
          );
          if (!isCurrent()) {
            await channel.close();
            return;
          }
          _setupDataChannel(channel);
        } catch (e) {
          _logConnection('operator.exception',
              error: e,
              fields: {'phase': 'recreate_data_channel', 'result': 'failed'});
        }
      }
      final offer = await peer.createOffer({'iceRestart': true});
      if (!isCurrent()) return;
      await peer.setLocalDescription(offer);
      if (!isCurrent()) return;
      _linkRemoteDescriptionSet = false;
      await api.sendLinkSessionSignal(
        sessionId: sessionId!,
        signal: {'type': 'ice_restart', 'sdp': offer.sdp},
      );
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'perform_link_ice_restart', 'result': 'failed'});
    } finally {
      if (_linkIceRestartAttempt == attempt) _linkIceRestartAttempt = null;
    }
  }

  Future<String?> _promptStepUpAuth() async {
    if (!mounted) return null;
    return StepUpVerificationDialog.show(context);
  }

  bool _sessionTerminatedHandled = false;
  bool _sessionEnding = false;
  bool _hasTerminationError = false;
  String? _terminationErrorReason;

  void _retryAfterTermination() {
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => SupportOperatorScreen(
          sessionId: widget.sessionId,
          numberMatch: widget.numberMatch,
          sessionData: widget.sessionData,
          isChatOnly: widget.isChatOnly,
          ownerMode: widget.ownerMode,
          isLink: widget.isLink,
          linkAgentId: widget.linkAgentId,
          linkAccessMode: widget.linkAccessMode,
        ),
      ),
    );
  }

  /// Ш4: единое завершение — полный teardown, корректный выход со страницы
  /// (закрывая открытые диалоги/чаты) и уведомление. Повторный вызов
  /// безопасен — guard по _sessionTerminatedHandled.
  void _onSessionTerminated(String reasonKey, {String origin = 'unknown'}) {
    _logConnection('operator.session.terminated', fields: {
      'origin': origin,
      'reason': DebugLogService.protocolLabel(reasonKey),
      'result': !mounted || _sessionTerminatedHandled ? 'ignored' : 'stopping',
      'state': DebugLogService.protocolLabel(_statusKey),
    });
    if (!mounted || _sessionTerminatedHandled) return;
    _flushMouseLog();
    _sessionTerminatedHandled = true;
    final messenger = ScaffoldMessenger.of(context);
    final strings = context.stringsRead;
    _cancelStageTimers();
    _pcGraceTimer?.cancel();
    _pcGraceTimer = null;
    _graceCountdownTimer?.cancel();
    _graceCountdownTimer = null;
    _dataChannelPingTimer?.cancel();
    _dataChannelPingTimer = null;
    _leaseTimer?.cancel();
    _leaseTimer = null;
    _linkSignalTimer?.cancel();
    _linkSignalTimer = null;
    _linkHeartbeatTimer?.cancel();
    _linkHeartbeatTimer = null;
    _linkHostAnswerTimer?.cancel();
    _linkHostAnswerTimer = null;
    _linkConnectWatchdogTimer?.cancel();
    _linkConnectWatchdogTimer = null;
    if (widget.isLink) unawaited(_closeLinkSessionOnce(_linkCloseId));
    _setStatus(reasonKey);
    _isControlEnabled = false;
    _cleanupResources();
    _restoreWindowSize();
    // Закрыть маршруты поверх консоли (диалоги/чат/модалки), затем саму
    // консоль: pop верхнего route оставлял бы открытый чат (Д6).
    final consoleRoute = ModalRoute.of(context);
    if (consoleRoute != null && !consoleRoute.isCurrent) {
      Navigator.of(context).popUntil((r) => r == consoleRoute);
    }

    final isVoluntaryEnd =
        reasonKey == 'session_ended' || reasonKey == 'user_closed';
    if (isVoluntaryEnd) {
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      messenger.showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFFEF4444),
          content: Text(_terminationNotice(strings, reasonKey)),
        ),
      );
      return;
    }

    // При ошибке подключения или отклонении хостом НЕ закрываем экран сразу,
    // а оставляем окно открытым с понятным объяснением ошибки и кнопкой повтора.
    if (mounted) {
      setState(() {
        _hasTerminationError = true;
        _terminationErrorReason = reasonKey;
      });
    }
  }

  String _terminationNotice(AppStrings strings, String reasonKey) {
    switch (reasonKey) {
      case 'host_accessibility_permission_required':
        return strings.isRu
            ? 'На целевом Mac разрешите управление в настройках «Универсальный доступ».'
            : 'Allow Accessibility access on the target Mac.';
      case 'host_screen_capture_unavailable':
        return strings.isRu
            ? 'Хост не смог захватить экран. Проверьте разрешение записи экрана и активный рабочий стол.'
            : 'Host screen capture failed. Check screen recording permission and the active desktop.';
      case 'host_wayland_control_unavailable':
        return strings.isRu
            ? 'Управление Wayland пока не поддерживается. Используйте X11 или просмотр.'
            : 'Wayland control is not supported yet. Use X11 or view mode.';
      case 'host_linux_input_unavailable':
        return strings.isRu
            ? 'На Linux-хосте недоступен ввод X11. Проверьте графическую сессию и xdotool.'
            : 'X11 input is unavailable on the Linux host. Check the graphical session and xdotool.';
      case 'host_no_active_user':
        return strings.isRu
            ? 'На целевом ПК нет активного пользователя в системе.'
            : 'No active user session on the target PC.';
      case 'host_session_ambiguous':
        return strings.isRu
            ? 'На целевом ПК активно несколько сессий. Выбор сессии неоднозначен.'
            : 'Multiple active user sessions on the target PC.';
      case 'host_worker_not_installed':
        return strings.isRu
            ? 'Компонент рабочего места Link не установлен на целевом ПК.'
            : 'Link worker component is not installed on the target PC.';
      case 'host_worker_launch_failed':
        return strings.isRu
            ? 'Не удалось запустить рабочий процесс Link на целевом ПК.'
            : 'Failed to launch Link worker process on the target PC.';
      case 'host_worker_unavailable':
      case 'host_ready_timeout':
      case 'host_worker_failed':
        return strings.isRu
            ? 'Хост не подготовил рабочий стол. Проверьте службу Link и журнал на целевом ПК.'
            : 'The host desktop is not ready. Check the Link service and host log.';
      case 'host_ui_unavailable':
        return strings.isRu
            ? 'На целевом ПК не удалось показать окно подтверждения. Проверьте журнал Link worker.'
            : 'The target PC could not display the consent window. Check the Link worker log.';
      case 'host_media_failed':
        return strings.isRu
            ? 'Медиаканал с целевым ПК потерян. Проверьте сеть, ICE/TURN и журнал Link worker.'
            : 'The media connection to the target PC was lost. Check the network, ICE/TURN and Link worker log.';
      case 'tail_lost':
      case 'recorder_tail_lost':
        return strings.isRu
            ? 'Буферизация завершения: хвост записи сохранён в локальный spool-буфер хоста (Код: REC_SPOOL_PENDING / tail_lost).'
            : 'Session ending: recording tail spooled locally on host (Code: REC_SPOOL_PENDING / tail_lost).';
      case 'number_matching_failed':
      case 'number_matching_required':
        return strings.isRu
            ? 'Подтверждение числа на целевом ПК не выполнено.'
            : 'Number confirmation on the target PC was not completed.';
      case 'recorder_insecure_ingest':
        return strings.isRu
            ? 'Запись отклонена политикой безопасности: незащищённый адрес Recorder вне локальной сети (Код: REC_INSECURE_INGEST). Настройте HTTPS или включите режим Resilient.'
            : 'Session audit rejected: insecure HTTP ingest URL outside local network (Code: REC_INSECURE_INGEST).';
      case 'recorder_queue_overflow':
        return strings.isRu
            ? 'Переполнение очереди обязательной записи Recorder (Код: REC_QUEUE_OVERFLOW). Проверьте пропускную способность канала к серверу.'
            : 'Mandatory recording queue overflowed (Code: REC_QUEUE_OVERFLOW).';
      case 'recorder_first_frame_unavailable':
      case 'recorder_first_frame_unacked':
        return strings.isRu
            ? 'Таймаут подтверждения первого кадра записи (Код: REC_FIRST_FRAME_TIMEOUT). Сервер Recorder не подтвердил приём видео.'
            : 'First frame confirmation timeout (Code: REC_FIRST_FRAME_TIMEOUT).';
      case 'recorder_ack_lag':
      case 'recorder_ack_lag_exceeded':
        return strings.isRu
            ? 'Задержка подтверждений от сервера записи превысила допустимый лимит (Код: REC_ACK_LAG_EXCEEDED).'
            : 'Recorder acknowledgment lag exceeded limit (Code: REC_ACK_LAG_EXCEEDED).';
      case 'recorder_lease_expired':
        return strings.isRu
            ? 'Истёк срок аренды сессии записи (Код: REC_LEASE_EXPIRED).'
            : 'Recording session lease expired (Code: REC_LEASE_EXPIRED).';
      case 'recorder_spool_quota_exceeded':
        return strings.isRu
            ? 'Локальный дисковый кэш записи хоста переполнен (Код: REC_SPOOL_FULL). Освободите место на диске.'
            : 'Host local recording spool quota exceeded (Code: REC_SPOOL_FULL).';
      case 'session_ended':
        return strings.sessionEndedByUser;
      case 'pc_failed':
        return strings.consolePcConnectionLost;
      default:
        return strings.sessionEndedByServer;
    }
  }

  final List<SupportChatMessage> _chatMessages = [];
  late final ValueNotifier<List<SupportChatMessage>> _chatMessagesNotifier;
  int _unreadChatCount = 0;
  bool _chatOpen = false;

  Size? _previousWindowSize;

  Future<void> _expandWindowForOperator() async {
    if (!kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      try {
        final current = await windowManager.getSize();
        if (current.width <= 600 && current.height <= 850) {
          _previousWindowSize = current;
        }
        await windowManager.setMinimumSize(const Size(800, 600));
        await windowManager.setSize(const Size(1280, 820));
        await windowManager.setResizable(true);
      } catch (error) {
        _logConnection('operator.exception', error: error, fields: {
          'phase': 'expand_window_for_operator',
          'result': 'failed'
        });
      }
    }
  }

  bool _windowSizeRestored = false;

  Future<void> _restoreWindowSize() async {
    if (_windowSizeRestored) return;
    _windowSizeRestored = true;
    if (!kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      try {
        final targetSize = (_previousWindowSize != null &&
                _previousWindowSize!.width >= 580 &&
                _previousWindowSize!.height >= 720)
            ? _previousWindowSize!
            : const Size(620, 820);
        await windowManager.setMinimumSize(const Size(580, 720));
        await Future.delayed(const Duration(milliseconds: 50));
        await windowManager.setSize(targetSize);
        WidgetsBinding.instance.scheduleFrame();
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'restore_window_size', 'result': 'failed'});
      }
    }
  }

  Future<void> _loadChatHistory() async {
    if (!widget.isLink &&
        (widget.ownerMode || widget.sessionData['owner'] == true)) {
      return;
    }
    final auth = context.read<AuthState>();
    final effectiveSessionId =
        (widget.isLink && _linkSessionId != null && _linkSessionId!.isNotEmpty)
            ? _linkSessionId!
            : (widget.isLink ? '' : widget.sessionId);
    if (auth.api == null || effectiveSessionId.isEmpty) return;
    try {
      final list = await auth.api!.getSupportMessages(effectiveSessionId);
      bool changed = false;
      for (final item in list) {
        final chatMsg = SupportChatMessage.fromJson(item);
        final idx = _chatMessages.indexWhere((m) {
          if (chatMsg.clientId.isNotEmpty && m.clientId.isNotEmpty) {
            return m.clientId == chatMsg.clientId;
          }
          if (chatMsg.id.isNotEmpty && m.id.isNotEmpty) {
            return m.id == chatMsg.id;
          }
          return m.sender == chatMsg.sender &&
              m.text == chatMsg.text &&
              m.timestamp.difference(chatMsg.timestamp).abs().inSeconds < 5;
        });
        if (idx == -1) {
          _chatMessages.add(chatMsg);
          changed = true;
        } else if (_chatMessages[idx].id != chatMsg.id) {
          _chatMessages[idx] = chatMsg;
          changed = true;
        }
      }
      if (changed) {
        _chatMessages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
        _chatMessagesNotifier.value = List.of(_chatMessages);
        if (mounted) setState(() {});
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e, fields: {'phase': 'load_chat_history', 'result': 'failed'});
    }
  }

  AuthState? _auth;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _auth = context.read<AuthState>();
  }

  @override
  void onWindowFocus() {
    _windowFocused = true;
    _syncLocalClipboardNow();
  }

  @override
  void onWindowBlur() {
    _windowFocused = false;
    if (!_isCleanedUp) _releaseAllPressedInputs();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      _syncLocalClipboardNow();
    } else if (!_isCleanedUp) {
      _releaseAllPressedInputs();
      if (state == AppLifecycleState.paused) _display.restore();
    }
  }

  @override
  void initState() {
    super.initState();
    _display = LinkDisplayController(
      mode: widget.isLink && !widget.isChatOnly &&
              widget.sessionData['session_kind'] == 'console' && !_isViewOnlySession
          ? widget.initialDisplay
          : LinkDisplayMode.normal,
      send: _sendDataMessage,
      decodedFrames: _decodedVideoFrames,
      audit: (report) => _recordServerFileAudit(
        event: 'link.display',
        result: report.phase.name,
        detail: {
          'command_id': report.id,
          'mode': report.mode.name,
          'phase': report.phase.name,
          if (report.reason != null) 'reason': report.reason!.name,
        },
      ),
    )..addListener(() {
        if (!mounted || _isCleanedUp) return;
        if (_display.pauseInput) _releaseAllPressedInputs();
        setState(() {});
      });
    WidgetsBinding.instance.addObserver(this);
    if (!kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      windowManager.addListener(this);
    }
    _chatMessagesNotifier =
        ValueNotifier<List<SupportChatMessage>>(_chatMessages);
    _expandWindowForOperator();
    _isChatOnly = widget.isChatOnly;
    _currentNumberMatch = widget.numberMatch;
    _isControlEnabled = !_isViewOnlySession;
    if (widget.isLink) {
      final explicitSessionId = widget.sessionData['session_id']?.toString();
      if (explicitSessionId != null && explicitSessionId.isNotEmpty) {
        _linkSessionId = explicitSessionId;
      }
    }
    _loadChatHistory();
    if (_mobileLayout) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    if (_isChatOnly && !widget.isLink) {
      _statusKey = 'chat';
      _connectWebSocket();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showOperatorChatModal();
      });
    } else {
      _initRendererAndWebRTC();
    }
  }

  Future<void> _initRendererAndWebRTC() async {
    if (widget.isLink) {
      await _startLinkConnection();
      return;
    }
    _startLeaseRenewal();
    // Этап 2.4: в owner-режиме consent не нужен — цель стартует шаринг
    // сама по support_prompt(owner:true); number-match отсутствует.
    // Ш3: ожидание ответа хозяина ПК покрывает единый offer-таймер,
    // запускаемый при WS-open+request_offer.
    if (widget.ownerMode) {
      _setStatus('owner_waiting');
    } else {
      _setStatus('waiting_consent', _currentNumberMatch ?? '2FA');
    }
    await _remoteRenderer.initialize();
    _remoteRenderer.onResize = () {
      if (mounted && !_isCleanedUp) {
        setState(() {});
      }
    };
    // Ш3 (Д5): граница «изображение появилось» — нативный колбэк первого
    // кадра; трек ≠ кадр, чёрный экран больше не считается готовностью.
    _remoteRenderer.onFirstFrameRendered = () {
      _markFrameReady();
    };
    _connectWebSocket();
    await _setupPeerConnection();
  }

  Future<void> _startLinkConnection() async {
    final attempt = ++_linkAttemptGeneration;
    final watch = Stopwatch()..start();
    var phase = 'renderer_init';
    void logStep(String result,
        {Object? error, Map<String, Object?> fields = const {}}) {
      _logConnection('operator.link.step', error: error, fields: {
        'attempt': attempt,
        'phase': phase,
        'result': result,
        'elapsed_ms': watch.elapsedMilliseconds,
        ...fields,
      });
    }

    void beginStep(String nextPhase) {
      phase = nextPhase;
      watch.reset();
      logStep('begin');
    }

    if (!mounted || _isCleanedUp || _sessionTerminatedHandled) return;
    RTCPeerConnection? attemptPeer;
    RTCDataChannel? attemptChannel;
    String? attemptSessionId = _linkCloseId;
    final auth = context.read<AuthState>();
    final api = auth.api;
    if (api == null) {
      logStep('blocked', fields: {'reason': 'api_unavailable'});
      _setStatus('conn_error', 'No active API session');
      return;
    }
    _setStatus('init');
    logStep('begin');
    try {
      await _remoteRenderer.initialize();
      logStep('ready');
      if (_isCleanedUp || attempt != _linkAttemptGeneration) return;
      _remoteRenderer.onFirstFrameRendered = _markFrameReady;
      beginStep('get_ice');
      final iceServers = await api.getLinkIceServers();
      logStep('ready', fields: {'ice_servers': iceServers.length});
      if (_isCleanedUp || attempt != _linkAttemptGeneration) return;

      beginStep('peer_create');
      final peer = await createPeerConnection({
        'iceServers': iceServers,
        'sdpSemantics': 'unified-plan',
      });
      logStep('ready');
      await _kickstartDesktopPlayout();
      await _ensureOperatorAudioSession();
      peer.onIceGatheringState = (state) => _logConnection(
          'operator.ice.gathering',
          fields: {'ice_state': state.name});
      attemptPeer = peer;
      if (_isCleanedUp || attempt != _linkAttemptGeneration) {
        logStep('cancelled', fields: {'reason': 'stale_attempt'});
        await _disposeOperatorPeer(peer, attemptChannel);
        return;
      }
      _peerConnection = peer;

      peer.onIceCandidate = (candidate) {
        if (_isCleanedUp ||
            attempt != _linkAttemptGeneration ||
            _peerConnection != peer) {
          return;
        }
        if (candidate.candidate != null && candidate.candidate!.isNotEmpty) {
          final signal = {
            'type': 'candidate',
            'candidate': {
              'candidate': candidate.candidate,
              'sdpMid': candidate.sdpMid,
              'sdpMLineIndex': candidate.sdpMLineIndex,
            },
          };
          _sendWsSignal(signal);
        }
      };

      peer.onIceConnectionState = (iceState) {
        _logConnection('operator.ice.state',
            fields: {'ice_state': iceState.name});
        if (!mounted ||
            _isCleanedUp ||
            attempt != _linkAttemptGeneration ||
            _peerConnection != peer) {
          return;
        }
        if (iceState == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            iceState == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          _pcGraceTimer?.cancel();
          _pcGraceTimer = null;
        } else if (iceState ==
            RTCIceConnectionState.RTCIceConnectionStateFailed) {
          if (_linkRemoteDescriptionSet) {
            _schedulePcGraceTermination();
          }
        } else if (iceState ==
            RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
          if (_linkRemoteDescriptionSet && _pcGraceTimer == null) {
            _schedulePcGraceTermination();
          }
        }
      };

      peer.onConnectionState = (state) {
        _logConnection('operator.pc.state', fields: {'pc_state': state.name});
        if (!mounted ||
            _isCleanedUp ||
            attempt != _linkAttemptGeneration ||
            _peerConnection != peer) {
          return;
        }
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _pcGraceTimer?.cancel();
          _pcGraceTimer = null;
          _linkConnectWatchdogTimer?.cancel();
          _linkConnectWatchdogTimer = null;
          setState(() {
            _isConnected = true;
            _currentNumberMatch = null;
            _statusKey = consoleConnectionStatusKey(_isConnected, _frameReady);
            _statusArg = null;
          });
          _startDisplayIfReady();
          if (!_frameReady && _remoteRenderer.srcObject == null &&
              _trackStageTimer == null) {
            _startTrackStageTimer();
          }
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          setState(() => _isConnected = false);
          _displayDisconnected();
          _schedulePcGraceTermination();
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          _displayDisconnected();
          if (!_linkRemoteDescriptionSet) {
            return;
          }
          setState(() {
            _isConnected = false;
            _currentNumberMatch = null;
            _statusKey = 'disconnected';
            _statusArg = state.name;
          });
          _schedulePcGraceTermination();
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          _displayDisconnected();
          if (!_linkRemoteDescriptionSet) {
            return;
          }
          setState(() {
            _isConnected = false;
            _currentNumberMatch = null;
            _statusKey = 'disconnected';
            _statusArg = state.name;
          });
          _schedulePcGraceTermination();
        }
      };

      peer.onTrack = (RTCTrackEvent event) async {
        _logConnection('operator.track.received', fields: {
          'phase': event.track.kind == 'audio'
              ? 'audio'
              : event.track.kind == 'video'
                  ? 'video'
                  : 'unknown',
          'count': event.streams.length,
        });
        if (!mounted ||
            _isCleanedUp ||
            attempt != _linkAttemptGeneration ||
            _peerConnection != peer) {
          return;
        }
        await _ensureOperatorAudioSession();
        if (!mounted ||
            _isCleanedUp ||
            attempt != _linkAttemptGeneration ||
            _peerConnection != peer) {
          return;
        }

        if (event.track.kind == 'audio') {
          _remoteAudioTrack = event.track;
          event.track.enabled = !_isAudioMuted;
          try {
            await Helper.setVolume(_isAudioMuted ? 0.0 : 1.0, event.track);
          } catch (e) {
            _logConnection('operator.exception',
                error: e, fields: {'phase': 'set_audio_volume', 'result': 'failed'});
          }
          if (event.streams.isNotEmpty && _remoteRenderer.srcObject == null) {
            _remoteRenderer.srcObject = event.streams[0];
          }
          final currentStream = _remoteRenderer.srcObject;
          if (currentStream != null &&
              !currentStream
                  .getAudioTracks()
                  .any((t) => t.id == event.track.id)) {
            try {
              await currentStream.addTrack(event.track, addToNative: false);
            } catch (error) {
              _logConnection('operator.exception',
                  error: error,
                  fields: {'phase': 'add_audio_track', 'result': 'failed'});
            }
          }
          if (mounted &&
              !_isCleanedUp &&
              attempt == _linkAttemptGeneration &&
              _peerConnection == peer) {
            setState(() {});
          }
          return;
        }

        MediaStream? stream = _remoteRenderer.srcObject;
        if (stream != null) {
          if (!stream.getVideoTracks().any((t) => t.id == event.track.id)) {
            try {
              await stream.addTrack(event.track);
            } catch (error) {
              _logConnection('operator.exception',
                  error: error,
                  fields: {'phase': 'begin_step', 'result': 'failed'});
            }
          }
        } else if (event.streams.isNotEmpty) {
          stream = event.streams[0];
        } else {
          try {
            stream = await createLocalMediaStream('remote_stream');
            await stream.addTrack(event.track);
          } catch (error) {
            _logConnection('operator.exception',
                error: error,
                fields: {'phase': 'begin_step', 'result': 'failed'});
          }
        }

        if (stream != null) {
          if (_remoteAudioTrack != null &&
              !stream
                  .getAudioTracks()
                  .any((t) => t.id == _remoteAudioTrack!.id)) {
            try {
              await stream.addTrack(_remoteAudioTrack!, addToNative: false);
            } catch (error) {
              _logConnection('operator.exception',
                  error: error,
                  fields: {'phase': 'begin_step', 'result': 'failed'});
            }
          }
          for (final audio in stream.getAudioTracks()) {
            _remoteAudioTrack = audio;
            audio.enabled = !_isAudioMuted;
            unawaited(_runOperatorTask('remote_audio_volume',
                () => Helper.setVolume(_isAudioMuted ? 0.0 : 1.0, audio)));
          }
        }

        if (mounted &&
            !_isCleanedUp &&
            stream != null &&
            attempt == _linkAttemptGeneration &&
            _peerConnection == peer) {
          setState(() {
            _remoteRenderer.srcObject = stream;
            _isConnected = peer.connectionState ==
                RTCPeerConnectionState.RTCPeerConnectionStateConnected;
            _currentNumberMatch = null;
            _statusKey = consoleConnectionStatusKey(_isConnected, _frameReady);
            _statusArg = null;
          });
          if (!_frameReady) _startFirstFrameStageTimer();
          _cancelTrackStageTimer();
          _sendDataMessage({'type': 'screen_list'});
        }
      };

      peer.onDataChannel = (channel) {
        if (_isCleanedUp ||
            attempt != _linkAttemptGeneration ||
            _peerConnection != peer) {
          return;
        }
        _setupDataChannel(channel);
      };

      beginStep('transceiver_create');
      await peer.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      await peer.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      if (_isCleanedUp || attempt != _linkAttemptGeneration) {
        logStep('cancelled', fields: {'reason': 'stale_attempt'});
        await _disposeOperatorPeer(peer, attemptChannel);
        return;
      }

      logStep('ready', fields: {'count': 2});
      // View sessions need monitor discovery/selection too. The host enforces
      // access mode and DLP for every input command, not channel presence.
      final rawMode = widget.linkAccessMode ??
          widget.sessionData['access_mode']?.toString() ??
          'control';
      final accessMode = (rawMode == 'full_control' || rawMode == 'control')
          ? 'control'
          : 'view';
      beginStep('data_channel_create');
      final channel = await peer.createDataChannel(
        'link-control-v1',
        RTCDataChannelInit()..ordered = true,
      );
      attemptChannel = channel;
      if (_isCleanedUp || attempt != _linkAttemptGeneration) {
        await _disposeOperatorPeer(peer, channel);
        return;
      }
      _setupDataChannel(channel);
      logStep('ready');

      beginStep('offer_create');
      final offer = await peer.createOffer();
      logStep('ready');
      beginStep('set_local');
      await peer.setLocalDescription(offer);
      logStep('ready');
      if (_isCleanedUp || attempt != _linkAttemptGeneration) {
        logStep('cancelled', fields: {'reason': 'stale_attempt'});
        await _disposeOperatorPeer(peer, attemptChannel);
        return;
      }

      final targetAgentId = widget.linkAgentId ??
          widget.sessionData['agent_id']?.toString() ??
          widget.sessionId;
      final passedKind = widget.sessionData['session_kind']?.toString();
      final effectiveKind = (passedKind != null && passedKind.isNotEmpty)
          ? passedKind
          : (widget.ownerMode ? 'console' : (widget.isLink ? 'link' : 'sos'));
      final sosRequestId =
          widget.sessionData['sos_request_id']?.toString() ?? '';
      beginStep(sosRequestId.isNotEmpty ? 'request_sos' : 'request_link');
      final session = sosRequestId.isNotEmpty
          ? await api.startSOSSession(
              requestId: sosRequestId,
              sessionId: widget.sessionData['sos_session_id']?.toString() ?? '',
              clientSdp: offer.sdp ?? '',
              accessMode: accessMode,
            )
          : await api.requestLinkSession(
              agentId: targetAgentId,
              accessMode: accessMode,
              clientSdp: offer.sdp,
              stepUpToken: _stepUpToken,
              sessionKind: effectiveKind,
            );
      final id = session['session_id']?.toString();
      if (id == null || id.isEmpty) {
        throw StateError('Server did not return session_id');
      }
      attemptSessionId = id;
      if (_isCleanedUp || attempt != _linkAttemptGeneration) {
        logStep('cancelled', fields: {'reason': 'stale_attempt'});
        unawaited(_closeLinkSessionOnce(id, api: api));
        await _disposeOperatorPeer(peer, attemptChannel);
        return;
      }
      _linkSessionId = id;
      _emptySignalPollCount = 0;
      _emptyPollLogWatch.reset();
      logStep('accepted');
      if (session['access_mode'] != null) {
        _effectiveAccessMode = session['access_mode']?.toString();
      }
      if (_isViewOnlySession) _isControlEnabled = false;
      _linkPolicy = LinkSessionPolicy.fromWire(session['dlp_settings']);
      _display.configure(effectiveKind == 'console' && sosRequestId.isEmpty &&
              !_isChatOnly && accessMode == 'control'
          ? LinkDisplayPermissions.session(session, host: false)
          : const LinkDisplayPermissions());
      _startDisplayIfReady();
      _loadChatHistory();

      final confirmationRequired = session['confirmation_required'] == true;
      if (confirmationRequired) {
        _currentNumberMatch = session['confirmation_code']?.toString();
        _setStatus('waiting_consent', _currentNumberMatch);
      } else {
        _setStatus('owner_waiting');
      }

      _linkHostAnswerTimer?.cancel();
      _linkHostAnswerTimer = Timer(const Duration(seconds: 120), () {
        if (!_linkRemoteDescriptionSet &&
            mounted &&
            !_isCleanedUp &&
            attempt == _linkAttemptGeneration) {
          _logConnection('operator.host.answer_timeout',
              fields: {'origin': 'timeout', 'timeout_ms': 120000});
          _setStatus('pc_no_offer');
          _onSessionTerminated('pc_failed', origin: 'timeout');
        }
      });

      if (_isCleanedUp || attempt != _linkAttemptGeneration) return;
      _linkSignalTimer?.cancel();
      _linkSignalTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _pollLinkSignals(),
      );
      _linkHeartbeatTimer?.cancel();
      _linkHeartbeatTimer = Timer.periodic(
        const Duration(seconds: 20),
        (_) => _sendLinkHeartbeat(),
      );
      unawaited(_pollLinkSignals());
      // Ordered, one POST at a time, independently of polling and heartbeat.
      _flushLinkCandidates();
    } catch (e) {
      _logConnection('operator.exception',
          error: e, fields: {'phase': 'begin_step', 'result': 'failed'});
      logStep('failed', error: e);
      final failedPeer = attemptPeer;
      if (identical(_peerConnection, failedPeer)) _peerConnection = null;
      if (identical(_dataChannel, attemptChannel)) _dataChannel = null;
      unawaited(_disposeOperatorPeer(failedPeer, attemptChannel));
      final failedSessionId = attemptSessionId;
      unawaited(_closeLinkSessionOnce(failedSessionId, api: api));
      if (!mounted || _isCleanedUp || attempt != _linkAttemptGeneration) return;
      if (_linkSessionId == failedSessionId) _linkSessionId = null;
      _linkRemoteDescriptionSet = false;
      _linkQueuedCandidates.clear();
      _linkSignalTimer?.cancel();
      _linkSignalTimer = null;
      _linkHeartbeatTimer?.cancel();
      _linkHeartbeatTimer = null;
      _linkHostAnswerTimer?.cancel();
      _linkHostAnswerTimer = null;
      _linkConnectWatchdogTimer?.cancel();
      _linkConnectWatchdogTimer = null;
      if (e is ApiException &&
          e.statusCode == 403 &&
          (e.code == 'external_perimeter_stepup_required' ||
              e.message.contains('external_perimeter_stepup_required'))) {
        final token = await _promptStepUpAuth();
        if (!mounted || _isCleanedUp || attempt != _linkAttemptGeneration) {
          return;
        }
        if (token != null && token.isNotEmpty) {
          _stepUpToken = token;
          unawaited(_startLinkConnection());
          return;
        }
      }
      _setStatus('conn_error', e.toString());
    }
  }

  void _flushLinkCandidates() {
    final id = _linkSessionId;
    final api = _auth?.api;
    if (_linkCandidateFlush != null ||
        _linkQueuedCandidates.isEmpty ||
        id == null ||
        api == null ||
        _isCleanedUp ||
        _sessionEnding ||
        _sessionTerminatedHandled) {
      return;
    }
    _linkCandidateFlush = _drainLinkCandidates(api, id, _linkAttemptGeneration);
  }

  Future<void> _drainLinkCandidates(
      ApiClient api, String id, int attempt) async {
    try {
      while (!_isCleanedUp &&
          !_sessionTerminatedHandled &&
          !_sessionEnding &&
          attempt == _linkAttemptGeneration &&
          id == _linkSessionId &&
          _linkQueuedCandidates.isNotEmpty) {
        final candidate = _linkQueuedCandidates.removeAt(0);
        try {
          await api.sendLinkSessionSignal(sessionId: id, signal: candidate);
          _logConnection('operator.candidate.local', fields: {
            'attempt': attempt,
            'result': 'request_complete',
            'candidates': 1,
          });
        } catch (error) {
          _logConnection('operator.candidate.local', error: error, fields: {
            'attempt': attempt,
            'result': 'failed',
            'candidates': 1,
          });
          if (error is ApiException &&
              const {403, 404, 409, 410}.contains(error.statusCode)) {
            // Stop POSTs to a terminal session, including later ICE callbacks,
            // but let host signaling explain the actual stop reason.
            if (attempt == _linkAttemptGeneration) {
              _linkCandidateRejectedAttempt = attempt;
              _linkQueuedCandidates.clear();
              unawaited(_pollLinkSignals());
            }
            break;
          }
        }
      }
    } finally {
      if (attempt == _linkAttemptGeneration) _linkCandidateFlush = null;
    }
  }

  final Stopwatch _emptyPollLogWatch = Stopwatch()..start();
  int _emptySignalPollCount = 0;

  Future<void> _pollLinkSignals() async {
    final id = _linkSessionId;
    final auth = _auth ?? (mounted ? context.read<AuthState>() : null);
    final api = auth?.api;
    if (_linkPollingAttempt == _linkAttemptGeneration ||
        _isCleanedUp ||
        _sessionTerminatedHandled ||
        id == null ||
        api == null) {
      return;
    }
    final attempt = _linkAttemptGeneration;
    _linkPollingAttempt = attempt;
    try {
      final result =
          await api.getLinkSessionSignals(sessionId: id, after: _linkCursor);
      if (_isCleanedUp ||
          _sessionTerminatedHandled ||
          attempt != _linkAttemptGeneration ||
          id != _linkSessionId) {
        return;
      }
      final nextCursor = result['next_cursor'];
      if (nextCursor is int && nextCursor > _linkCursor) {
        _linkCursor = nextCursor;
      }
      final rawSignals = result['signals'];
      if (rawSignals is List && rawSignals.isEmpty) {
        _emptySignalPollCount++;
        if (_emptyPollLogWatch.elapsedMilliseconds >= 5000) {
          _logConnection('operator.signal.poll_summary', fields: {
            'count': _emptySignalPollCount,
            'cursor': _linkCursor,
            'result': 'empty',
            'operation': 'poll',
            'duration_ms': _emptyPollLogWatch.elapsedMilliseconds,
          });
          _emptySignalPollCount = 0;
          _emptyPollLogWatch.reset();
        }
      }
      if (rawSignals is List && rawSignals.isNotEmpty) {
        _logConnection('operator.signal.poll', fields: {
          'count': rawSignals.length,
          'cursor': _linkCursor,
          'result': 'received',
        });
      }
      if (rawSignals is List) {
        final signals = rawSignals
            .whereType<Map>()
            .map((raw) => Map<String, dynamic>.from(raw))
            .toList();
        // Terminal events must not sit behind awaited SDP/ICE operations.
        for (final event in signals) {
          final payload = event['payload'];
          if (payload is! Map) continue;
          final message = Map<String, dynamic>.from(payload);
          if (linkSignalType(event, message) == 'session_terminate' ||
              isSessionTerminatedMessage(message) ||
              (linkSignalType(event, message) == 'session_answer' &&
                  message['stage'] != 'consent' &&
                  message['accepted'] != true)) {
            await _handleLinkSignal(event);
            return;
          }
        }
        for (final event in signals) {
          if (_isCleanedUp ||
              _sessionTerminatedHandled ||
              attempt != _linkAttemptGeneration ||
              id != _linkSessionId) {
            return;
          }
          await _handleLinkSignal(event);
        }
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e, fields: {'phase': 'poll_link_signals', 'result': 'failed'});
    } finally {
      if (_linkPollingAttempt == attempt) _linkPollingAttempt = null;
    }
  }

  Future<void> _handleLinkSignal(Map<String, dynamic> event) async {
    final peer = _peerConnection;
    if (_isCleanedUp || _sessionTerminatedHandled) return;
    final payload = event['payload'];
    if (payload is! Map) return;
    final message = Map<String, dynamic>.from(payload);
    final type = linkSignalType(event, message);
    _logConnection('operator.signal.inbound', fields: {
      'message_type': _debugMessageType(type),
      'origin': 'host_signal',
    });

    if (type == 'session_terminate' || isSessionTerminatedMessage(message)) {
      _onSessionTerminated(
          message['reason']?.toString() ??
              message['status']?.toString() ??
              'ended_by_server',
          origin: 'host_signal');
      return;
    }
    if (peer == null) return;
    final attempt = _linkAttemptGeneration;
    final isReconnecting =
        _pcGraceTimer != null || !_isConnected || _statusKey == 'disconnected';
    if (type == 'session_answer' &&
        (!_linkRemoteDescriptionSet || isReconnecting)) {
      if (message['stage'] == 'consent') {
        _logConnection('operator.host.answer',
            fields: {'phase': 'consent', 'result': 'waiting'});

        final code = message['confirmation_code']?.toString();
        if (mounted) {
          setState(() {
            if (code != null && code.isNotEmpty) {
              _currentNumberMatch = code;
            }
            _statusKey = 'waiting_consent';
          });
        }
        return;
      }
      if (message['accepted'] != true) {
        _logConnection('operator.host.answer',
            fields: {'result': 'rejected', 'origin': 'host_answer'});
        _linkHostAnswerTimer?.cancel();
        _linkHostAnswerTimer = null;
        final reason = message['reason']?.toString();

        _onSessionTerminated(reason ?? 'host_worker_failed',
            origin: 'host_answer');
        return;
      }
      if (isReconnecting &&
          peer.signalingState == RTCSignalingState.RTCSignalingStateStable) {
        // The host worker restarted and sent an answer for a stale offer epoch.
        // WebRTC cannot apply a remote answer in stable state.
        // Immediately trigger an ICE restart with a fresh data channel to attach to the new worker.
        _triggerIceRestart();
        return;
      }
      final sdp = message['sdp']?.toString();
      if (sdp != null && sdp.isNotEmpty) {
        try {
          await peer.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
          if (_isCleanedUp ||
              _sessionTerminatedHandled ||
              attempt != _linkAttemptGeneration ||
              _peerConnection != peer) {
            return;
          }
          _linkRemoteDescriptionSet = true;
          if (!_frameReady && _remoteRenderer.srcObject == null) {
            _startTrackStageTimer();
          }
          _logConnection('operator.host.answer',
              fields: {'result': 'applied', 'phase': 'set_remote'});
          _linkHostAnswerTimer?.cancel();
          _linkHostAnswerTimer = null;
          _linkConnectWatchdogTimer?.cancel();
          _linkConnectWatchdogTimer =
              Timer(const Duration(milliseconds: 3500), () {
            if (!mounted || _isCleanedUp || _isConnected || !_canRestartIce) {
              return;
            }
            _logConnection('operator.ice.p2p_slow_fallback',
                fields: {'reason': 'accelerated_relay_fallback'});
            _triggerIceRestart();
          });
          if (_pcGraceTimer != null) {
            _pcGraceTimer?.cancel();
            _pcGraceTimer = null;
            _graceCountdownTimer?.cancel();
            _graceCountdownTimer = null;
          }
          if (mounted) {
            setState(() {
              _currentNumberMatch = null;
              _signalReady = true;
              if (isReconnecting) {
                _statusKey =
                    consoleConnectionStatusKey(_isConnected, _frameReady);
                _statusArg = null;
              }
            });
          }
          for (final cand in List<Map<String, dynamic>>.from(
              _linkPendingRemoteCandidates)) {
            await _addLinkRemoteCandidate(peer, cand);
          }
          if (_isCleanedUp || _peerConnection != peer) return;
          _linkPendingRemoteCandidates.clear();
        } catch (e) {
          _logConnection('operator.exception',
              error: e,
              fields: {'phase': 'handle_link_signal', 'result': 'failed'});
        }
      }
      return;
    }

    if (type == 'candidate') {
      final candValue = message['candidate'];
      if (candValue is Map) {
        final cand = Map<String, dynamic>.from(candValue);
        if (_linkRemoteDescriptionSet) {
          await _addLinkRemoteCandidate(peer, cand);
        } else if (_linkPendingRemoteCandidates.length < 256) {
          _linkPendingRemoteCandidates.add(cand);
          _logConnection('operator.candidate.remote', fields: {
            'result': 'queued',
            'candidates': _linkPendingRemoteCandidates.length
          });
        }
      }
      return;
    }

    final inner = (type == 'input_control' && message['data'] is Map)
        ? Map<String, dynamic>.from(message['data'] as Map)
        : message;
    final innerType = inner['type']?.toString();
    if (innerType == 'screen_list' ||
        innerType == 'screen_switched' ||
        innerType == 'chat_message' ||
        innerType == 'chat_sync') {
      _handleDataChannelMessage(inner);
      return;
    }
  }

  Future<void> _addLinkRemoteCandidate(
      RTCPeerConnection peer, Map<String, dynamic> candidate) async {
    if (_isCleanedUp || _sessionTerminatedHandled || _peerConnection != peer) {
      return;
    }
    try {
      await peer.addCandidate(RTCIceCandidate(
        candidate['candidate']?.toString(),
        candidate['sdpMid']?.toString(),
        candidate['sdpMLineIndex'] is num
            ? (candidate['sdpMLineIndex'] as num).toInt()
            : null,
      ));
      _logConnection('operator.candidate.remote',
          fields: {'result': 'applied', 'candidates': 1});
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'add_link_remote_candidate', 'result': 'failed'});
    }
  }

  Future<void> _sendLinkHeartbeat() async {
    final id = _linkSessionId;
    final auth = _auth ?? (mounted ? context.read<AuthState>() : null);
    final api = auth?.api;
    if (id == null || api == null || _isCleanedUp || _sessionTerminatedHandled) {
      return;
    }
    final attempt = _linkAttemptGeneration;
    try {
      await api.heartbeatLinkSession(id);
      _logConnection('operator.heartbeat',
          fields: {'result': 'request_complete'});
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'send_link_heartbeat', 'result': 'failed'});
      if (!_isCleanedUp &&
          !_sessionTerminatedHandled &&
          attempt == _linkAttemptGeneration &&
          id == _linkSessionId &&
          e is ApiException &&
          (e.statusCode == 409 ||
              e.statusCode == 404 ||
              e.statusCode == 410 ||
              e.statusCode == 403)) {
        _onSessionTerminated('ended_by_server', origin: 'heartbeat');
      } else {}
    }
  }

  void _connectWebSocket() {
    if (_isCleanedUp || _wsChannel != null) return;
    final auth = context.read<AuthState>();
    var serverUrl = auth.serverUrl ?? '';
    // M-5: принудительный wss. ws:// (в т.ч. из http:// адреса сервера)
    // запрещён: Bearer-токен не должен уходить в открытом канале.
    if (serverUrl.startsWith('https://')) {
      serverUrl = 'wss://${serverUrl.substring(8)}';
    } else {
      _setStatus(
          'conn_error',
          auth.isRu
              ? 'Требуется https/wss адрес сервера (открытый ws:// запрещён)'
              : 'https/wss server URL required (plain ws:// is forbidden)');
      return;
    }
    if (serverUrl.endsWith('/')) {
      serverUrl = serverUrl.substring(0, serverUrl.length - 1);
    }
    // M-5: токен — в Authorization-заголовке, а не в ?token= (токен в URL
    // попадает в логи прокси/сервера).
    final wsUrl = '$serverUrl/api/v1/support/ws/${widget.sessionId}';

    try {
      final uri = Uri.parse(wsUrl);
      if (uri.scheme != 'wss') {
        _setStatus('conn_error', 'ws:// forbidden: $wsUrl');
        return;
      }
      _wsChannel = IOWebSocketChannel.connect(
        uri,
        headers: {
          if (auth.token != null && auth.token!.isNotEmpty)
            'Authorization': 'Bearer ${auth.token}',
        },
        connectTimeout: const Duration(seconds: 12),
        pingInterval: const Duration(seconds: 20),
      );

      _wsChannel!.ready.then((_) {
        _logConnection('operator.ws.ready', fields: {'result': 'ready'});
        _wsBackoff.reset();
        if (mounted) {
          setState(() {
            // Ш3 (Д5): WS-открытие — только сигнальный канал, НЕ «подключено»
            _signalReady = true;
            if (_statusKey == 'disconnected') {
              _statusKey =
                  consoleConnectionStatusKey(_isConnected, _frameReady);
              _statusArg = null;
            }
          });
        }
        _sendWsSignal({'type': 'request_offer'});
        _sendWsSignal({'type': 'screen_list'});
        // Ш3: перезапуск стадийных таймеров (повторный request_offer ушёл).
        _startOfferStageTimer();
        if (!_frameReady && _remoteRenderer.srcObject != null) {
          _startFirstFrameStageTimer();
        }
      }).catchError((Object e) {
        _logConnection('operator.async.error',
            error: e, fields: {'operation': 'async_request'});

        final str = e.toString().toLowerCase();
        if (str.contains('409') ||
            str.contains('410') ||
            str.contains('404') ||
            str.contains('403') ||
            str.contains('session_ended') ||
            str.contains('not_found') ||
            str.contains('invalid_transition')) {
          _onSessionTerminated('ended_by_server', origin: 'ws_state');
        } else {
          _scheduleWsReconnect();
        }
      });

      _wsChannel!.stream.listen(
        (message) {
          _handleWsMessage(message);
        },
        onDone: () {
          _logConnection('operator.ws.done', fields: {'origin': 'ws_state'});
          _wsChannel = null;
          if (!mounted || _isCleanedUp) return;
          if (_statusKey == 'ended_by_server' ||
              _statusKey == 'session_ended') {
            return;
          }
          _cancelStageTimers();
          final auth = _auth ?? context.read<AuthState>();
          auth.api?.getCurrentSupportSession().then((session) {
            if (!mounted || _isCleanedUp) return;
            if (session == null ||
                session['status'] == 'ended' ||
                session['status'] == 'closed') {
              _onSessionTerminated('ended_by_server', origin: 'ws_state');
            } else {
              setState(() {
                _signalReady = false;
                _resetStageReadiness();
                _currentNumberMatch = null;
                _statusKey = 'disconnected';
                _statusArg = 'ws';
              });
              _scheduleWsReconnect();
            }
          }).catchError((Object error) {
            _logConnection('operator.async.error',
                error: error, fields: {'operation': 'async_request'});
            if (mounted && !_isCleanedUp) {
              setState(() {
                _signalReady = false;
                _resetStageReadiness();
                _currentNumberMatch = null;
                _statusKey = 'disconnected';
                _statusArg = 'ws';
              });
              _scheduleWsReconnect();
            }
          });
        },
        onError: (err) {
          _logConnection('operator.ws.error',
              error: err, fields: {'origin': 'ws_state'});
          _wsChannel = null;
          if (!mounted || _isCleanedUp) return;
          final errStr = err.toString().toLowerCase();
          if (errStr.contains('409') ||
              errStr.contains('410') ||
              errStr.contains('404') ||
              errStr.contains('403') ||
              errStr.contains('session_ended') ||
              errStr.contains('not_found') ||
              errStr.contains('invalid_transition')) {
            _onSessionTerminated('ended_by_server', origin: 'ws_state');
            return;
          }
          _cancelStageTimers();
          setState(() {
            _signalReady = false;
            _resetStageReadiness();
          });
          _setStatus('conn_error', err.toString());
          _scheduleWsReconnect();
        },
        cancelOnError: true,
      );
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'connect_web_socket', 'result': 'failed'});
      if (mounted) {
        final errStr = e.toString().toLowerCase();
        if (errStr.contains('409') ||
            errStr.contains('410') ||
            errStr.contains('404') ||
            errStr.contains('403') ||
            errStr.contains('session_ended') ||
            errStr.contains('not_found') ||
            errStr.contains('invalid_transition')) {
          _onSessionTerminated('ended_by_server', origin: 'ws_state');
        } else {
          _setStatus('conn_error', e.toString());
        }
      }
    }
  }

  /// M-5: реконнект операторского WS с экспоненциальным backoff
  /// (как в ws_service: 1с -> 2с -> ... -> 30с c джиттером).
  void _scheduleWsReconnect() {
    if (!mounted || _isCleanedUp) return;
    _wsReconnectTimer?.cancel();
    final delay = _wsBackoff.nextDelay();
    _logConnection('operator.ws.reconnect', fields: {
      'attempt': _wsBackoff.attempt,
      'timeout_ms': delay.inMilliseconds
    });

    _wsReconnectTimer = Timer(delay, () {
      if (mounted && !_isCleanedUp) {
        _connectWebSocket();
      }
    });
  }

  Future<void> _requestScreenAccess() async {
    if (_requestingScreen || !_isChatOnly || _isCleanedUp) return;
    _requestingScreen = true;
    _setStatus('requesting_access');
    final auth = context.read<AuthState>();
    try {
      final res = await auth.connectToSupportSession(widget.sessionId);
      if (mounted && !_isCleanedUp) {
        setState(() {
          _isChatOnly = false;
          _currentNumberMatch = res['number_match']?.toString();
        });
        await _initRendererAndWebRTC();
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'request_screen_access', 'result': 'failed'});
      if (mounted && !_isCleanedUp) {
        _setStatus('req_error', e.toString());
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text('${context.stringsRead.reqScreenErrorPrefix} $e'),
          ),
        );
      }
    } finally {
      if (mounted && !_isCleanedUp) setState(() => _requestingScreen = false);
    }
  }

  Future<void> _setupPeerConnection() async {
    final auth = context.read<AuthState>();
    final servers = await auth.refreshIceServers();
    if (!mounted || _isCleanedUp || _sessionTerminatedHandled) return;
    final config = <String, dynamic>{
      'iceServers': servers,
      'sdpSemantics': 'unified-plan',
    };

    _logConnection('operator.peer.create',
        fields: {'result': 'begin', 'ice_servers': servers.length});
    _peerConnection = await createPeerConnection(config);
    _logConnection('operator.peer.create', fields: {'result': 'ready'});
    await _kickstartDesktopPlayout();
    await _ensureOperatorAudioSession();
    _peerConnection!.onIceGatheringState = (state) => _logConnection(
        'operator.ice.gathering',
        fields: {'ice_state': state.name});

    _peerConnection!.onIceCandidate = (candidate) {
      if (candidate.candidate != null && candidate.candidate!.isNotEmpty) {
        _sendWsSignal({
          'candidate': {
            'candidate': candidate.candidate,
            'sdpMid': candidate.sdpMid,
            'sdpMLineIndex': candidate.sdpMLineIndex,
          },
        });
      }
    };

    _peerConnection!.onConnectionState = (state) {
      _logConnection('operator.pc.state', fields: {'pc_state': state.name});
      if (mounted && !_isCleanedUp) {
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          // Ш4: восстановление отменяет grace-завершение
          _pcGraceTimer?.cancel();
          _pcGraceTimer = null;
          setState(() {
            _isConnected = true;
            _currentNumberMatch = null;
            _statusKey = consoleConnectionStatusKey(_isConnected, _frameReady);
            _statusArg = null;
          });
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          _onSessionTerminated('pc_failed', origin: 'pc_state');
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          setState(() {
            _isConnected = false;
            _currentNumberMatch = null;
            _statusKey = 'disconnected';
            _statusArg = state.name;
          });
          _schedulePcGraceTermination();
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          // Ш4: Disconnected — временный статус, сессию НЕ завершаем;
          // идущий grace-таймер перезапускаем, чтобы ICE restart успел.
          setState(() {
            _isConnected = false;
            _currentNumberMatch = null;
            _statusKey = 'disconnected';
            _statusArg = state.name;
          });
          _schedulePcGraceTermination();
        }
      }
    };

    _peerConnection!.onIceConnectionState = (state) {
      _logConnection('operator.ice.state', fields: {'ice_state': state.name});
      if (_isCleanedUp) return;
      if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _sendWsSignal({'type': 'request_offer', 'iceRestart': true});
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateClosed) {
        if (!_isCleanedUp) {
          _onSessionTerminated('pc_failed', origin: 'ice_state');
        }
      } else if (state ==
          RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        _schedulePcGraceTermination();
      }
    };

    final peer = _peerConnection!;
    peer.onTrack = (RTCTrackEvent event) async {
      if (!mounted || _isCleanedUp || _peerConnection != peer) return;
      _logConnection('operator.track.received', fields: {
        'phase': event.track.kind == 'audio'
            ? 'audio'
            : event.track.kind == 'video'
                ? 'video'
                : 'unknown',
        'count': event.streams.length,
      });
      if (mounted) {
        await _ensureOperatorAudioSession();
        if (!mounted || _isCleanedUp || _peerConnection != peer) return;

        if (event.track.kind == 'audio') {
          _remoteAudioTrack = event.track;
          event.track.enabled = !_isAudioMuted;
          try {
            await Helper.setVolume(_isAudioMuted ? 0.0 : 1.0, event.track);
          } catch (e) {
            _logConnection('operator.exception',
                error: e,
                fields: {'phase': 'set_audio_volume', 'result': 'failed'});
          }
          if (event.streams.isNotEmpty && _remoteRenderer.srcObject == null) {
            _remoteRenderer.srcObject = event.streams[0];
          }
          final currentStream = _remoteRenderer.srcObject;
          if (currentStream != null &&
              !currentStream
                  .getAudioTracks()
                  .any((t) => t.id == event.track.id)) {
            try {
              await currentStream.addTrack(event.track, addToNative: false);
            } catch (error) {
              _logConnection('operator.exception', error: error, fields: {
                'phase': 'add_audio_track',
                'result': 'failed'
              });
            }
          }
          if (mounted) setState(() {});
          return;
        }
        // Ш3/A-06: трек пришёл — offer/track стадии пройдены (Д5: трек ≠ кадр)
        _cancelOfferStageTimer();
        _cancelTrackStageTimer();
        MediaStream? stream = _remoteRenderer.srcObject;
        if (stream != null) {
          if (!stream.getVideoTracks().any((t) => t.id == event.track.id)) {
            try {
              await stream.addTrack(event.track);
            } catch (e) {
              _logConnection('operator.exception',
                  error: e,
                  fields: {'phase': 'setup_peer_connection', 'result': 'failed'});
            }
          }
        } else if (event.streams.isNotEmpty) {
          stream = event.streams[0];
        } else {
          try {
            stream = await createLocalMediaStream('remote_stream');
            await stream.addTrack(event.track);
          } catch (e) {
            _logConnection('operator.exception',
                error: e,
                fields: {'phase': 'setup_peer_connection', 'result': 'failed'});
          }
        }
        if (stream != null) {
          if (_remoteAudioTrack != null &&
              !stream
                  .getAudioTracks()
                  .any((t) => t.id == _remoteAudioTrack!.id)) {
            try {
              await stream.addTrack(_remoteAudioTrack!, addToNative: false);
            } catch (error) {
              _logConnection('operator.exception', error: error, fields: {
                'phase': 'setup_peer_connection',
                'result': 'failed'
              });
            }
          }
          for (final audio in stream.getAudioTracks()) {
            _remoteAudioTrack = audio;
            audio.enabled = !_isAudioMuted;
            unawaited(_runOperatorTask('remote_audio_volume',
                () => Helper.setVolume(_isAudioMuted ? 0.0 : 1.0, audio)));
          }
        }
        if (mounted &&
            !_isCleanedUp &&
            _peerConnection == peer &&
            stream != null) {
          setState(() {
            _remoteRenderer.srcObject = stream;
            _isConnected = peer.connectionState ==
                RTCPeerConnectionState.RTCPeerConnectionStateConnected;
            _currentNumberMatch = null;
            // Ш3: «Трансляция активна» — только после первого кадра
            _statusKey = consoleConnectionStatusKey(_isConnected, _frameReady);
            _statusArg = null;
          });
          if (!_frameReady) _startFirstFrameStageTimer();
          _sendDataMessage({'type': 'screen_list'});
        }
      }
    };

    _peerConnection!.onDataChannel = (channel) {
      _setupDataChannel(channel);
    };
  }

  void _setupDataChannel(RTCDataChannel channel) {
    final prevChannel = _dataChannel;
    if (prevChannel != null && !identical(prevChannel, channel)) {
      _displayDisconnected();
      prevChannel.onDataChannelState = null;
      prevChannel.onMessage = null;
      try {
        prevChannel.close();
      } catch (_) {}
    }
    _dataChannel = channel;
    void handleState(RTCDataChannelState state) {
      _logConnection('operator.dc.state', fields: {'dc_state': state.name});
      if (_isCleanedUp || _sessionTerminatedHandled || _dataChannel != channel) {
        return;
      }
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        _transportErrorBannerVisible = false;
        _dataMessageErrorCount = 0;
        _startDisplayIfReady();
        if (mounted) {
          setState(() {
            _currentNumberMatch = null;
          });
        }
        _sendDataMessage({'type': 'screen_list'});
        if (widget.isLink && _chatMessages.isNotEmpty) {
          _sendDataMessage({
            'type': 'chat_sync',
            'messages': _chatMessages.map((m) => m.toJson()).toList(),
          });
        }
        _dataChannelPingTimer?.cancel();
        _dataChannelPingTimer = Timer.periodic(const Duration(seconds: 5), (_) {
          if (_isCleanedUp ||
              _dataChannel?.state != RTCDataChannelState.RTCDataChannelOpen) {
            _dataChannelPingTimer?.cancel();
            _dataChannelPingTimer = null;
            return;
          }
          _sendDataMessage({
            'type': 'ping',
            'timestamp': DateTime.now().millisecondsSinceEpoch,
          });
        });
        _startClipboardWatcher();
        _syncLocalClipboardNow();
      } else if (state == RTCDataChannelState.RTCDataChannelClosed ||
          state == RTCDataChannelState.RTCDataChannelClosing) {
        _displayDisconnected();
        _transportErrorBannerVisible = widget.isLink && !_isViewOnlySession;
        final transfer = _activeFileTransferNotifier.value;
        if (transfer != null && transfer.isActive && !transfer.isOutgoing) {
          _stopDownload(transfer.id, cancelled: false);
        }
        final ack = _currentFileAckCompleter;
        if (ack != null && !ack.isCompleted) ack.complete(false);
        _clipboardWatcherTimer?.cancel();
        _clipboardWatcherTimer = null;
        _dataChannelPingTimer?.cancel();
        _dataChannelPingTimer = null;
        if (widget.isLink) {
          _linkRecoveryTimer?.cancel();
          _linkRecoveryTimer = null;
          unawaited(_pollLinkSignals());
        }
        if (mounted) {
          setState(() {});
        }
      }
    }

    channel.onDataChannelState = handleState;
    if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
      handleState(RTCDataChannelState.RTCDataChannelOpen);
    }

    channel.onMessage = (RTCDataChannelMessage msg) {
      if (_isCleanedUp ||
          _sessionTerminatedHandled ||
          _dataChannel != channel ||
          msg.isBinary) {
        return;
      }
      try {
        final data = jsonDecode(msg.text) as Map<String, dynamic>;
        if (data['type'] == 'display_state') {
          if (channel.label == 'link-control-v1') _display.receive(data);
          return;
        }
        _logConnection('operator.data.inbound', fields: {
          'message_type': _debugMessageType(data['type']),
          'bytes': utf8.encode(msg.text).length,
        });
        _handleDataChannelMessage(data);
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'handle_state', 'result': 'failed'});
      }
    };
  }

  void _handleDataChannelMessage(Map<String, dynamic> data) {
    if (isSessionTerminatedMessage(data)) {
      final reason = data['reason']?.toString() ??
          data['status']?.toString() ??
          'session_ended';
      _onSessionTerminated(reason, origin: 'data_channel');
      return;
    }
    final type = data['type']?.toString();
    if (type == 'pong') {
      _pcGraceTimer?.cancel();
      _pcGraceTimer = null;
      return;
    }
    if (type == 'screen_switch_failed') {
      if (data['screen_id']?.toString() == _requestedScreenId) {
        _screenSwitchFailed();
      }
      return;
    }
    if (type == 'screen_switched') {
      final swScreenId = data['screen_id']?.toString();
      if (swScreenId != null && swScreenId.isNotEmpty && mounted) {
        _clearScreenSwitch();
        setState(() {
          _selectedScreenId = swScreenId;
          _videoViewKeyEpoch++;
        });
        _refreshRemoteRenderer();
      }
      return;
    }
    if (type == 'screen_list') {
      final list = data['screens'] as List<dynamic>? ?? [];
      final sel = data['selected_id']?.toString();
      final prevSelected = _selectedScreenId;
      if (mounted) {
        if (sel != null && sel == _requestedScreenId) _clearScreenSwitch();
        setState(() {
          _screens = list.cast<Map<String, dynamic>>();
          _selectedScreenId = sel ??
              (_screens.isNotEmpty ? _screens.first['id']?.toString() : null);
          if (sel != null && sel != prevSelected) {
            _videoViewKeyEpoch++;
          }
        });
        if (sel != null && sel != prevSelected) {
          _refreshRemoteRenderer();
        }
      }
    } else if (type == 'input_error') {
      if (mounted) {
        final shortcut = data['reason'] == 'shortcut_unavailable';
        final ru = context.stringsRead.isRu;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(shortcut
              ? (ru ? 'Ctrl+Alt+Del недоступно в этом сеансе' : 'Ctrl+Alt+Del is unavailable in this session')
              : (ru ? 'ПК отклонил удалённый ввод. Проверьте службу и доступ к рабочему столу.'
                  : 'The PC rejected remote input. Check the service and desktop access.')),
        ));
      }
    } else if (type == 'clipboard_error') {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(context.stringsRead.isRu
              ? 'Буфер обмена недоступен на защищённом экране Windows'
              : 'Clipboard unavailable on the Windows secure desktop'),
        ));
      }
    } else if (type == 'block_input_ack') {
      final id = data['request_id'];
      final expected = _requestedBlock;
      // Previous hosts send no ID. Only accept the outstanding direction.
      if (!mounted || expected == null || (id != null && id != _blockRequestId)) return;
      final rejected = data['error'] != null;
      if (!rejected && data['blocked'] != expected) return;
      _blockConfirmation?.cancel();
      setState(() {
        _blockConfirmation = null;
        if (!rejected) _isInputBlocked = expected;
        _requestedBlock = rejected && !expected ? false : null;
      });
      if (rejected) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(context.stringsRead.isRu
              ? 'ПК не подтвердил изменение блокировки ввода'
              : 'The PC did not confirm the input lock change'),
        ));
      }
    } else if (type == 'screen_lock_state') {
      // Игнорируем: консоль предоставляет прямой доступ к экрану
    } else if (type == 'telemetry') {
      if (mounted) {
        setState(() {
          _cpuPercent = (data['cpu_percent'] as num?)?.toInt() ?? _cpuPercent;
          _cpuWarning = data['cpu_warning'] == true || _cpuPercent >= 90;
          _diskPercent =
              (data['disk_percent'] as num?)?.toInt() ?? _diskPercent;
          _diskFreeGb = (data['disk_free_gb'] as num?)?.toInt() ?? _diskFreeGb;
          _diskWarning = data['disk_warning'] == true;
        });
      }
    } else if (type == 'clipboard_data') {
      final text = data['text']?.toString() ?? '';
      _handleIncomingRemoteClipboard(text);
    } else if (type == 'chat_message') {
      try {
        final msg = SupportChatMessage.fromJson(data);
        final isDuplicate = _chatMessages.any((m) {
          if (msg.clientId.isNotEmpty && m.clientId.isNotEmpty) {
            return m.clientId == msg.clientId;
          }
          if (msg.id.isNotEmpty && m.id.isNotEmpty) {
            return m.id == msg.id;
          }
          if (msg.clientId.isNotEmpty ||
              m.clientId.isNotEmpty ||
              msg.id.isNotEmpty ||
              m.id.isNotEmpty) {
            return false;
          }
          return m.sender == msg.sender &&
              m.text == msg.text &&
              m.timestamp.difference(msg.timestamp).abs().inSeconds < 5;
        });
        if (!isDuplicate) {
          _chatMessages.add(msg);
          _chatMessages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
          _chatMessagesNotifier.value = List.of(_chatMessages);
          if (mounted) {
            setState(() {
              if (msg.sender != 'operator' && !_chatOpen) {
                _unreadChatCount++;
              }
            });
            if (msg.sender != 'operator' && !widget.ownerMode && !_chatOpen) {
              context.read<AuthState>().alert.triggerChatNotification(
                    sender: msg.senderName,
                    message: msg.text,
                  );
            }
          }
          _sendDataMessage({
            'type': 'chat_ack',
            'id': msg.id,
            'client_id': msg.clientId,
          });
        }
      } catch (error) {
        _logConnection('operator.exception', error: error, fields: {
          'phase': 'handle_data_channel_message',
          'result': 'failed'
        });
      }
    } else if (type == 'chat_ack') {
      // Chat message ack received
    } else if (type == 'file_ack') {
      _logConnection('operator.file.ack', fields: {
        'message_type': 'file_ack',
        'result': data['ok'] == true ? 'accepted' : 'rejected'
      });
      final transferId = data['transfer_id']?.toString() ?? '';
      final ok = data['ok'] == true;
      final transfer = _currentSendingTransfer;
      final ack = _currentFileAckCompleter;
      if (transfer?.id == transferId && !transfer!.isCancelled &&
          (!ok || transfer.status == 'waiting_ack') &&
          ack != null && !ack.isCompleted) {
        ack.complete(ok);
      }
    } else if (type == 'file_reject') {
      final transferId = data['transfer_id']?.toString() ?? '';
      final ack = _currentFileAckCompleter;
      if (_currentSendingTransfer?.id == transferId &&
          ack != null && !ack.isCompleted) {
        ack.complete(false);
      } else if (_pendingDownloadId == transferId ||
          _activeIncomingDownloads.containsKey(transferId)) {
        _stopDownload(transferId, cancelled: false);
      }
    } else if (type == 'file_start') {
      _handleIncomingFileStart(data);
    } else if (type == 'file_chunk') {
      _handleIncomingFileChunk(data);
    } else if (type == 'file_end') {
      _handleIncomingFileEnd(data);
    } else if (type == 'fs_list_ack' || type == 'fs_action_ack') {
      _fsStreamController.add(data);
    }
  }

  void _handleWsMessage(dynamic message) async {
    try {
      final text =
          message is String ? message : utf8.decode(message as List<int>);
      final data = jsonDecode(text) as Map<String, dynamic>;
      _logConnection('operator.ws.inbound', fields: {
        'message_type': _debugMessageType(data['type']),
        'bytes': message is String
            ? utf8.encode(message).length
            : message is List<int>
                ? message.length
                : 0
      });

      final payload = (data['data'] is Map<String, dynamic>)
          ? data['data'] as Map<String, dynamic>
          : data;

      if (payload.containsKey('sdp')) {
        final sdpMap = payload['sdp'] as Map<String, dynamic>;
        final type = sdpMap['type']?.toString();
        final desc = RTCSessionDescription(sdpMap['sdp']?.toString(), type);

        if (_peerConnection != null) {
          await _peerConnection!.setRemoteDescription(desc);
          while (_pendingCandidates.isNotEmpty) {
            final c = _pendingCandidates.removeAt(0);
            try {
              await _peerConnection!.addCandidate(c);
            } catch (error) {
              _logConnection('operator.exception',
                  error: error,
                  fields: {'phase': 'handle_ws_message', 'result': 'failed'});
            }
          }

          if (type == 'offer') {
            // Ш3: offer пришёл — стадия пройдена, таймаут снимается
            _cancelOfferStageTimer();
            // A-06 (аудит 2026-10-10): запускаем таймаут ожидания трека
            _startTrackStageTimer();
            final answer = await _peerConnection!.createAnswer({
              'offerToReceiveVideo': 1,
              'offerToReceiveAudio': 1,
            });
            await _peerConnection!.setLocalDescription(answer);
            _sendWsSignal({'sdp': answer.toMap()});
          }
        }
      } else if (payload.containsKey('candidate')) {
        final cMap = payload['candidate'] as Map<String, dynamic>;
        final candidate = RTCIceCandidate(
          cMap['candidate']?.toString(),
          cMap['sdpMid']?.toString(),
          cMap['sdpMLineIndex'] as int?,
        );
        final remoteDesc = await _peerConnection?.getRemoteDescription();
        if (remoteDesc == null ||
            remoteDesc.type == null ||
            remoteDesc.type!.isEmpty) {
          _pendingCandidates.add(candidate);
        } else {
          await _peerConnection?.addCandidate(candidate);
        }
      } else if (isSessionTerminatedMessage(data)) {
        // Ш4 (Д6): завершение матчится и в верхнем data['type'], и в
        // нормализованном payload['type'] (как SDP)
        final reason = data['reason']?.toString() ??
            payload['reason']?.toString() ??
            data['status']?.toString() ??
            payload['status']?.toString() ??
            'session_ended';
        _onSessionTerminated(reason, origin: 'host_signal');
      } else {
        final innerType = payload['type'] ?? data['type'];
        if (innerType != null &&
            innerType != 'offer' &&
            innerType != 'answer' &&
            innerType != 'candidate') {
          _handleDataChannelMessage(payload['type'] != null ? payload : data);
        }
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e, fields: {'phase': 'handle_ws_message', 'result': 'failed'});
    }
  }

  void _sendChatMessage(String text) {
    _logConnection('operator.chat.action', fields: {
      'message_type': 'chat_message',
      'operation': 'send',
      'bytes': utf8.encode(text).length
    });
    if (text.trim().isEmpty) return;
    final auth = context.read<AuthState>();
    final operatorName = auth.displayName.isNotEmpty
        ? auth.displayName
        : context.stringsRead.defaultEngineerName;
    final ms = DateTime.now().millisecondsSinceEpoch;
    final msg = SupportChatMessage(
      id: 'msg_$ms',
      sender: 'operator',
      senderName: operatorName,
      text: text.trim(),
      timestamp: DateTime.now(),
      // Один client_id в DC/WS/REST-копиях: сервер (0074) пишет одну
      // строку, эхо глушится приёмником по ключу.
      clientId: 'operator-msg_$ms',
    );

    if (!_chatMessages.any((m) => m.id == msg.id)) {
      _chatMessages.add(msg);
      _chatMessages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      _chatMessagesNotifier.value = List.of(_chatMessages);
      if (mounted) setState(() {});
    }

    _sendDataMessage(msg.toJson());
    if (!widget.isLink) {
      _sendWsSignal(msg.toJson());
    }

    final effectiveSessionId =
        (widget.isLink && _linkSessionId != null && _linkSessionId!.isNotEmpty)
            ? _linkSessionId!
            : widget.sessionId;

    auth.api
        ?.sendSupportChatMessage(
      sessionId: effectiveSessionId,
      text: msg.text,
      senderName: operatorName,
      clientId: msg.clientId,
    )
        .catchError((e) {
      _logConnection('operator.async.error',
          error: e, fields: {'operation': 'async_request'});
    });
  }

  void _showOperatorChatModal() {
    if (_chatOpen) return;
    _chatOpen = true;
    setState(() {
      _unreadChatCount = 0;
    });
    _loadChatHistory();

    final textController = TextEditingController();
    final scrollController = ScrollController();

    Timer? historyPoller;
    if (!widget.ownerMode || widget.isLink) {
      historyPoller = Timer.periodic(const Duration(seconds: 2), (_) {
        _loadChatHistory();
      });
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final strings = ctx.strings;
        return ValueListenableBuilder<List<SupportChatMessage>>(
          valueListenable: _chatMessagesNotifier,
          builder: (context, messages, _) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (scrollController.hasClients) {
                scrollController.animateTo(
                  scrollController.position.maxScrollExtent,
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOut,
                );
              }
            });

            final clientDisplayName = widget.sessionData['employee_name'] ??
                widget.sessionData['username'] ??
                strings.defaultClientName;
            return Container(
              height: MediaQuery.of(context).size.height * 0.75,
              decoration: const BoxDecoration(
                color: Color(0xFF0F172A),
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                border: Border(
                  top: BorderSide(color: Color(0xFF334155), width: 1.5),
                  left: BorderSide(color: Color(0xFF334155), width: 1),
                  right: BorderSide(color: Color(0xFF334155), width: 1),
                ),
              ),
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 12),
                    child: Row(
                      children: [
                        const Icon(Icons.chat,
                            color: Color(0xFF38BDF8), size: 22),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            strings.chatWithUser(clientDisplayName),
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.bold),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close,
                              color: Color(0xFF94A3B8), size: 20),
                          onPressed: () => Navigator.of(ctx).pop(),
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                        ),
                      ],
                    ),
                  ),
                  const Divider(color: Color(0xFF1E293B), height: 1),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(
                      children: [
                        _buildOperatorChatChip(strings.isRu
                            ? '👋 Здравствуйте! Подключился к экрану.'
                            : '👋 Hello! Connected to screen.'),
                        _buildOperatorChatChip(strings.isRu
                            ? '📁 Пожалуйста, сохраните открытые файлы.'
                            : '📁 Please save your open files.'),
                        _buildOperatorChatChip(strings.isRu
                            ? '🔄 Сейчас потребуется перезагрузить систему.'
                            : '🔄 System reboot will be needed now.'),
                        _buildOperatorChatChip(strings.isRu
                            ? '✅ Проблема устранена, проверяйте!'
                            : '✅ Issue is resolved, please check!'),
                      ],
                    ),
                  ),
                  Expanded(
                    child: messages.isEmpty
                        ? Center(
                            child: Text(
                              strings.chatEmptyPrompt,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                  color: Color(0xFF64748B), fontSize: 13),
                            ),
                          )
                        : ListView.builder(
                            controller: scrollController,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 8),
                            itemCount: messages.length,
                            itemBuilder: (c, i) {
                              final msg = messages[i];
                              final isOperator = msg.sender == 'operator';
                              final timeStr =
                                  DateFormat('HH:mm').format(msg.timestamp);

                              return Align(
                                alignment: isOperator
                                    ? Alignment.centerRight
                                    : Alignment.centerLeft,
                                child: Container(
                                  margin: const EdgeInsets.only(bottom: 8),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 8),
                                  constraints: BoxConstraints(
                                    maxWidth:
                                        MediaQuery.of(context).size.width *
                                            0.75,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isOperator
                                        ? const Color(0xFF2563EB)
                                        : const Color(0xFF1E293B),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: isOperator
                                          ? const Color(0xFF3B82F6)
                                          : const Color(0xFF334155),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment: isOperator
                                        ? CrossAxisAlignment.end
                                        : CrossAxisAlignment.start,
                                    children: [
                                      if (!isOperator)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(bottom: 2),
                                          child: Text(
                                            msg.senderName,
                                            style: const TextStyle(
                                                color: Color(0xFF38BDF8),
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold),
                                          ),
                                        ),
                                      Text(msg.text,
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 13)),
                                      const SizedBox(height: 2),
                                      Text(
                                        timeStr,
                                        style: TextStyle(
                                            color: isOperator
                                                ? Colors.white70
                                                : const Color(0xFF64748B),
                                            fontSize: 9),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                  Container(
                    padding: EdgeInsets.only(
                      left: 12,
                      right: 12,
                      top: 8,
                      bottom: MediaQuery.of(context).viewInsets.bottom + 8,
                    ),
                    decoration: const BoxDecoration(
                      color: Color(0xFF0B0F19),
                      border: Border(top: BorderSide(color: Color(0xFF1E293B))),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: textController,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13),
                            decoration: InputDecoration(
                              hintText: strings.chatInputHint,
                              hintStyle: const TextStyle(
                                  color: Color(0xFF64748B), fontSize: 13),
                              filled: true,
                              fillColor: const Color(0xFF1E293B),
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 10),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(20),
                                borderSide: BorderSide.none,
                              ),
                            ),
                            onSubmitted: (val) {
                              if (val.trim().isNotEmpty) {
                                _sendChatMessage(val.trim());
                                textController.clear();
                              }
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          icon:
                              const Icon(Icons.send, color: Color(0xFF38BDF8)),
                          onPressed: () {
                            final val = textController.text.trim();
                            if (val.isNotEmpty) {
                              _sendChatMessage(val);
                              textController.clear();
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      _chatOpen = false;
      historyPoller?.cancel();
      textController.dispose();
      scrollController.dispose();
    });
  }

  Widget _buildOperatorChatChip(String text) {
    return Container(
      margin: const EdgeInsets.only(right: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () {
          _sendChatMessage(text);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFF334155)),
          ),
          child: Text(text,
              style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 11)),
        ),
      ),
    );
  }

  void _sendWsSignal(Map<String, dynamic> signal) {
    final sdp = signal['sdp'];
    final type = supportDebugMessageType(signal['type'] ??
        (signal.containsKey('candidate')
            ? 'candidate'
            : sdp is Map
                ? sdp['type']
                : signal.containsKey('sdp')
                    ? 'sdp'
                    : null));
    final fields = <String, Object?>{
      'message_type': type,
      'operation': 'send',
      'transport': widget.isLink ? 'http' : 'wss'
    };
    _logConnection('operator.signal.outbound',
        fields: {...fields, 'result': 'begin'});
    if (widget.isLink) {
      if (_isCleanedUp || _sessionTerminatedHandled) return;
      if (type == 'candidate') {
        if (_sessionEnding ||
            _linkCandidateRejectedAttempt == _linkAttemptGeneration) {
          return;
        }
        _linkQueuedCandidates.add(signal);
        _logConnection('operator.signal.outbound', fields: {
          ...fields,
          'result': 'queued',
          'count': _linkQueuedCandidates.length,
        });
        _flushLinkCandidates();
        return;
      }
      final id = _linkSessionId;
      final auth = _auth ?? (mounted ? context.read<AuthState>() : null);
      final api = auth?.api;
      if (id != null && api != null) {
        api.sendLinkSessionSignal(sessionId: id, signal: signal).then((_) {
          _logConnection('operator.signal.outbound',
              fields: {...fields, 'result': 'request_complete'});
        }).catchError((Object error) {
          _logConnection('operator.signal.outbound',
              error: error, fields: {...fields, 'result': 'failed'});
        });
      } else {
        _logConnection('operator.signal.outbound',
            fields: {...fields, 'result': 'blocked'});
      }
      return;
    }
    try {
      final text = jsonEncode(signal);
      _wsChannel?.sink.add(text);
      _logConnection('operator.signal.outbound', fields: {
        ...fields,
        'result': _wsChannel == null ? 'blocked' : 'queued',
        'bytes': utf8.encode(text).length,
      });
    } catch (error) {
      _logConnection('operator.signal.outbound',
          error: error, fields: {...fields, 'result': 'failed'});
    }
  }

  bool _sendDataMessage(Map<String, dynamic> msg) {
    final type = msg['type']?.toString() ?? '';
    if ((_display.pauseInput || _isViewOnlySession) &&
        const {'mouse_move', 'mouse_down', 'wheel', 'key_down', 'text_input',
          'hotkey', 'clipboard_set', 'clipboard_get', 'reboot'}.contains(type)) {
      return false;
    }
    if ((type == 'clipboard_set' && (!_clipboardIn || !_controlReady ||
            msg['text'] is! String || (msg['text'] as String).length > LinkSessionPolicy.maxClipboardLength)) ||
        (type == 'clipboard_get' && (!_clipboardOut || !_controlReady)) ||
        (type == 'block_input' && msg['blocked'] == true &&
          (_isViewOnlySession || _display.visible)) ||
        ((type.startsWith('file_') || type.startsWith('fs_')) &&
          (!_filesAllowed || _isViewOnlySession))) {
      return false;
    }
    // A-1: команды управления/буфера/файлов — только через DataChannel (DTLS);
    // сигнальный WS-фолбэк для них отключён (приёмник их не исполнит).
    final inputOnly = !_signalingSafeTypes.contains(type);
    bool sent = false;
    var loggedFailure = false;
    var bytes = 0;
    final debugType = _debugMessageType(type);
    if (_isDataChannelActive) {
      try {
        final text = jsonEncode(msg);
        bytes = utf8.encode(text).length;
        final send = _dataChannel!.send(RTCDataChannelMessage(text));
        sent = true;
        _logDataSend(debugType, 'requested', 'data_channel', bytes);
        unawaited(send.then((_) {
          _logDataSend(debugType, 'queued', 'data_channel', bytes);
        }).catchError((Object error) {
          _logDataSend(debugType, 'failed', 'data_channel', bytes,
              error: error);
        }));
      } catch (error) {
        loggedFailure = true;
        _logDataSend(debugType, 'failed', 'data_channel', bytes, error: error);
      }
    }
    if (!sent && !inputOnly) {
      // Фолбэк на сигнальный канал — только информационные типы
      // (чат/список экранов/завершение), никакого удалённого ввода.
      try {
        if (_wsChannel != null || widget.isLink) {
          _sendWsSignal({'type': 'input_control', 'data': msg});
          sent = true;
          _logDataSend(debugType, 'fallback_requested',
              widget.isLink ? 'http' : 'wss', bytes);
        }
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'send_data_message', 'result': 'failed'});
      }
    }
    if (!sent && !loggedFailure) {
      _logDataSend(debugType, 'blocked', 'data_channel', bytes);
    }
    if (sent) {
      if (_dataMessageErrorCount > 0) {
        _dataMessageErrorCount = 0;
        if (_transportErrorBannerVisible && mounted) {
          setState(() => _transportErrorBannerVisible = false);
        }
      }
    } else if (inputOnly) {
      // A-1: ввод недоступен без DataChannel — не отправляем вовсе.
      // Индикатор строится от состояния (_isInputUnavailable); лог —
      // не чаще раза в 3с, чтобы не спамить на каждом mouse_move.
      final now = DateTime.now();
      if (now.difference(_lastInputUnavailableLog).inSeconds >= 3) {
        _lastInputUnavailableLog = now;
      }
    } else {
      _dataMessageErrorCount++;
      if (_dataMessageErrorCount >= 10 &&
          !_transportErrorBannerVisible &&
          mounted) {
        setState(() => _transportErrorBannerVisible = true);
      }
    }
    return sent;
  }

  bool _isOutsideVideo(Offset globalPos) {
    if (!_frameReady) {
      return true;
    }

    final renderBox =
        _videoKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox == null) return false;

    final localPos = renderBox.globalToLocal(globalPos);
    final size = renderBox.size;
    if (size.width <= 0 || size.height <= 0) return false;

    final videoW = _remoteRenderer.videoWidth > 0
        ? _remoteRenderer.videoWidth.toDouble()
        : size.width;
    final videoH = _remoteRenderer.videoHeight > 0
        ? _remoteRenderer.videoHeight.toDouble()
        : size.height;

    final containerW = size.width;
    final containerH = size.height;
    final videoAspect = videoW / videoH;
    final containerAspect = containerW / containerH;

    double renderW = containerW;
    double renderH = containerH;
    double offsetX = 0.0;
    double offsetY = 0.0;

    // C1: Always-contain aspect ratio letterboxing (v1.1.42 math)
    if (containerAspect > videoAspect) {
      renderW = containerH * videoAspect;
      offsetX = (containerW - renderW) / 2.0;
    } else {
      renderH = containerW / videoAspect;
      offsetY = (containerH - renderH) / 2.0;
    }

    final relX = (localPos.dx - offsetX) / renderW;
    final relY = (localPos.dy - offsetY) / renderH;
    return relX < 0.0 || relX > 1.0 || relY < 0.0 || relY > 1.0;
  }

  void _sendPointerEvent(String action, PointerEvent event, int button) {
    if (!_controlReady || !_frameReady) {
      _logDataSend(
          supportDebugMessageType('mouse_$action'), 'blocked', 'ui', 0);
      return;
    }
    final renderBox =
        _videoKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox == null) return;

    final localPos = renderBox.globalToLocal(event.position);
    final size = renderBox.size;
    if (size.width <= 0 || size.height <= 0) return;

    final videoW = _remoteRenderer.videoWidth > 0
        ? _remoteRenderer.videoWidth.toDouble()
        : size.width;
    final videoH = _remoteRenderer.videoHeight > 0
        ? _remoteRenderer.videoHeight.toDouble()
        : size.height;

    final containerW = size.width;
    final containerH = size.height;
    final videoAspect = videoW / videoH;
    final containerAspect = containerW / containerH;

    double renderW = containerW;
    double renderH = containerH;
    double offsetX = 0.0;
    double offsetY = 0.0;

    // C1: Always-contain aspect ratio letterboxing (v1.1.42 math)
    if (containerAspect > videoAspect) {
      // Черные полосы по бокам (left / right)
      renderW = containerH * videoAspect;
      offsetX = (containerW - renderW) / 2.0;
    } else {
      // Черные полосы сверху / снизу (top / bottom)
      renderH = containerW / videoAspect;
      offsetY = (containerH - renderH) / 2.0;
    }

    final relX = (localPos.dx - offsetX) / renderW;
    final relY = (localPos.dy - offsetY) / renderH;

    final isOutside = relX < 0.0 || relX > 1.0 || relY < 0.0 || relY > 1.0;

    // Щелчки по чёрным полосам вокруг изображения игнорировать (не начинать нажатие вне экрана).
    // Но отпускание (mouse_up) ОБЯЗАНО отправляться с clamp-координатами, чтобы не допустить залипания кнопки.
    if (isOutside && action != 'mouse_up') {
      if (_pointerDownButtons.isEmpty) {
        return;
      }
    }

    final normX = relX.clamp(0.0, 1.0);
    final normY = relY.clamp(0.0, 1.0);
    _lastSentNormX = normX;
    _lastSentNormY = normY;
    final selectedRect = _currentSelectedScreenRect;

    if (action == 'move' || action == 'mouse_move') {
      final now = DateTime.now();
      _pendingMouseMoveX = normX;
      _pendingMouseMoveY = normY;
      final elapsed = _lastMouseMoveTime == null
          ? 1000
          : now.difference(_lastMouseMoveTime!).inMilliseconds;

      if (elapsed >= 16) {
        _lastMouseMoveTime = now;
        _pendingMouseMoveTimer?.cancel();
        _pendingMouseMoveTimer = null;
        _sendDataMessage({
          'type': 'mouse_move',
          'x': normX,
          'y': normY,
          if (selectedRect != null) 'screen_rect': selectedRect,
        });
      } else {
        if (_pendingMouseMoveTimer == null) {
          final remaining = 16 - elapsed;
          _pendingMouseMoveTimer =
              Timer(Duration(milliseconds: remaining > 0 ? remaining : 1), () {
            _pendingMouseMoveTimer = null;
            if (_pendingMouseMoveX != null &&
                _pendingMouseMoveY != null &&
                _controlReady) {
              _lastMouseMoveTime = DateTime.now();
              final rect = _currentSelectedScreenRect;
              _sendDataMessage({
                'type': 'mouse_move',
                'x': _pendingMouseMoveX!,
                'y': _pendingMouseMoveY!,
                if (rect != null) 'screen_rect': rect,
              });
            }
          });
        }
      }
    } else {
      // При нажатии/отпускании кнопки немедленно сбрасываем ожидающее перемещение
      _pendingMouseMoveTimer?.cancel();
      _pendingMouseMoveTimer = null;
      _lastMouseMoveTime = DateTime.now();
      _sendDataMessage({
        'type': action,
        'button': button,
        'x': normX,
        'y': normY,
        if (selectedRect != null) 'screen_rect': selectedRect,
      });
    }
  }

  void _showTextInputDialog() {
    final controller = TextEditingController();
    final strings = context.stringsRead;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: Row(
          children: [
            const Icon(Icons.keyboard_alt_outlined,
                color: Color(0xFF38BDF8), size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text(strings.textInputTitle,
                style: const TextStyle(color: Colors.white, fontSize: 16))),
          ],
        ),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                strings.textInputPrompt,
                style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  hintText: strings.textInputPlaceholder,
                  hintStyle: const TextStyle(color: Color(0xFF64748B)),
                  filled: true,
                  fillColor: const Color(0xFF0F172A),
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                onSubmitted: (val) {
                  Navigator.of(ctx).pop();
                  _sendTextToRemote(val);
                },
              ),
              const SizedBox(height: 14),
              Text(strings.quickKeys,
                  style:
                      const TextStyle(color: Color(0xFF94A3B8), fontSize: 11)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _buildQuickKeyButton('Enter', () => _sendSpecialKey('Enter')),
                  _buildQuickKeyButton('Tab', () => _sendSpecialKey('Tab')),
                  _buildQuickKeyButton('Esc', () => _sendSpecialKey('Escape')),
                  _buildQuickKeyButton(
                      'Backspace', () => _sendSpecialKey('Backspace')),
                  _buildQuickKeyButton('Win+R', () => _sendHotkey('win_r')),
                  _buildQuickKeyButton(
                      strings.isRu ? 'Диспетчер задач' : 'Task Manager',
                      () => _sendHotkey('task_mgr')),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(strings.cancel),
          ),
          ElevatedButton.icon(
            onPressed: () {
              final text = controller.text;
              Navigator.of(ctx).pop();
              _sendTextToRemote(text);
            },
            icon: const Icon(Icons.send, size: 14),
            label: Text(strings.send),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0284C7)),
          ),
        ],
      ),
    );
  }

  Widget _buildQuickKeyButton(String label, VoidCallback onPressed) {
    return InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xFF0F172A),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: const Color(0xFF475569)),
        ),
        child: Text(
          label,
          style: const TextStyle(
              color: Color(0xFF38BDF8),
              fontSize: 11,
              fontWeight: FontWeight.bold),
        ),
      ),
    );
  }

  void _sendSpecialKey(String key) {
    _logConnection('operator.action', fields: {
      'message_type': 'key_down',
      'operation': 'user_action',
      'result': 'requested'
    });
    if (!_controlReady) {
      _logConnection('operator.action.blocked',
          fields: {'reason': 'control_unavailable', 'result': 'blocked'});
      return;
    }
    final downSent = _sendDataMessage({'type': 'key_down', 'key': key});
    final upSent = _sendDataMessage({'type': 'key_up', 'key': key});
    if (!downSent || !upSent) return;
    final isRu = context.stringsRead.isRu;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(isRu ? 'Отправлена клавиша $key' : 'Key sent: $key'),
        duration: const Duration(milliseconds: 600),
      ),
    );
  }

  void _sendTextToRemote(String text) {
    _logConnection('operator.action', fields: {
      'message_type': 'text_input',
      'operation': 'user_action',
      'result': 'requested'
    });
    if (text.isEmpty) return;
    if (!_controlReady) {
      _logConnection('operator.action.blocked',
          fields: {'reason': 'control_unavailable', 'result': 'blocked'});
      return;
    }
    if (text.length > 4096) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.stringsRead.isRu
              ? 'Допустимо до 4096 единиц UTF-16'
              : 'Maximum 4096 UTF-16 code units')));
      return;
    }
    if (!_sendDataMessage({'type': 'text_input', 'text': text})) return;
    final isRu = context.stringsRead.isRu;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(isRu
            ? 'Текст отправлен на удалённый ПК'
            : 'Text sent to remote PC'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _toggleBlockInput() {
    _logConnection('operator.action', fields: {
      'message_type': 'block_input',
      'operation': 'user_action',
      'result': 'requested'
    });
    if (!_controlReady) {
      _logConnection('operator.action.blocked',
          fields: {'reason': 'control_unavailable', 'result': 'blocked'});
      return;
    }
    if (_blockConfirmation != null || _display.visible) return;
    _requestInputBlock(!_isInputBlocked && _requestedBlock == null);
  }

  void _requestInputBlock(bool blocked) {
    final id = ++_blockRequestId;
    _blockConfirmation?.cancel();
    _blockConfirmation = null;
    _requestedBlock = blocked;
    if (!_sendDataMessage({'type': 'block_input', 'blocked': blocked, 'request_id': id})) {
      _requestedBlock = blocked ? null : false;
      return;
    }
    setState(() {
      _blockConfirmation = Timer(const Duration(seconds: 5), () {
        if (!mounted || _isCleanedUp || _blockRequestId != id) return;
        // A late acknowledgement of the original request must not lock
        // the UI again or make displays available while the state is unknown.
        setState(() {
          _blockConfirmation = null;
          _requestedBlock = false;
        });
        _sendDataMessage({'type': 'block_input', 'blocked': false, 'request_id': ++_blockRequestId});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(context.stringsRead.isRu
                ? 'ПК не подтвердил блокировку ввода. Запрошена разблокировка.'
                : 'No input confirmation. Requested unblock.')));
      });
    });
  }

  void _sendHotkey(String action) {
    _logConnection('operator.action', fields: {
      'message_type': 'hotkey',
      'operation': 'user_action',
      'result': 'requested'
    });
    if (!_controlReady) {
      _logConnection('operator.action.blocked',
          fields: {'reason': 'control_unavailable', 'result': 'blocked'});
      return;
    }
    if (!_sendDataMessage({'type': 'hotkey', 'action': action})) return;
    final isRu = context.stringsRead.isRu;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
            isRu ? 'Отправлена комбинация: $action' : 'Shortcut sent: $action'),
        duration: const Duration(milliseconds: 900),
      ),
    );
  }

  void _clearScreenSwitch() {
    _screenSwitchTimer?.cancel();
    _screenSwitchTimer = null;
    _requestedScreenId = null;
  }

  void _screenSwitchFailed() {
    if (!mounted || _isCleanedUp || _requestedScreenId == null) return;
    setState(_clearScreenSwitch);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(context.stringsRead.isRu
          ? 'ПК не подтвердил переключение монитора. Обновите список экранов.'
          : 'Monitor switch not confirmed. Refresh the display list.'),
    ));
  }

  void _switchScreen(String screenId) {
    if (_screenSwitchTimer != null || _display.pauseInput) return;
    _logConnection('operator.action', fields: {
      'message_type': 'switch_screen',
      'operation': 'user_action',
      'result': 'requested',
      'screen_id': screenId,
    });
    _releaseAllPressedInputs();
    setState(() {
      _requestedScreenId = screenId;
      _screenSwitchTimer = Timer(const Duration(seconds: 25), _screenSwitchFailed);
    });
    if (!_sendDataMessage({'type': 'switch_screen', 'screen_id': screenId})) {
      _screenSwitchFailed();
    }
  }

  void _sendLocalClipboardToRemote() async {
    _logConnection('operator.action', fields: {
      'message_type': 'clipboard_set',
      'operation': 'user_action',
      'result': 'requested'
    });
    final strings = context.stringsRead;
    if (!_controlReady || !_clipboardIn || LinkWindowsSecurity.isSensitiveClipboard()) return;
    final generation = _inputGeneration;
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || _isCleanedUp || !_controlReady || generation != _inputGeneration ||
        LinkWindowsSecurity.isSensitiveClipboard()) {
      return;
    }
    final text = clip?.text ?? '';
    if (text.length > LinkSessionPolicy.maxClipboardLength) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(strings.isRu
          ? 'Текст буфера превышает лимит в 65 536 символов UTF-16'
          : 'Clipboard text exceeds 65,536 UTF-16 code units')));
      return;
    }
    if (text.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(strings.localClipboardEmpty)),
        );
      }
      return;
    }
    if (!_sendDataMessage({'type': 'clipboard_set', 'text': text})) return;
    _lastSentLocalClipboardText = text;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(strings.clipboardSentNotice(text.length))),
      );
    }
  }

  void _requestRemoteClipboard({bool silent = false}) {
    _logConnection('operator.action', fields: {
      'message_type': 'clipboard_get',
      'operation': 'user_action',
      'result': 'requested'
    });
    if (silent && !_autoSyncClipboard) return;
    if (_sendDataMessage({'type': 'clipboard_get'}) && !silent) {
      _manualClipboardRequest?.cancel();
      _manualClipboardRequest = Timer(const Duration(seconds: 5), () {
        _manualClipboardRequest = null;
      });
    }
  }

  void _handleIncomingRemoteClipboard(String text) {
    final requested = _manualClipboardRequest?.isActive == true;
    _manualClipboardRequest?.cancel();
    if (!_windowFocused || !_appActive || !_clipboardOut || !_controlReady || _isCleanedUp ||
        (!_autoSyncClipboard && !requested) ||
        text.isEmpty || text.length > LinkSessionPolicy.maxClipboardLength) {
      return;
    }
    if (!requested && (text == _lastSentLocalClipboardText || text == _lastRemoteClipboardText)) {
      return;
    }
    _lastRemoteClipboardText = text;
    _lastSentLocalClipboardText = text;
    Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.stringsRead.clipboardActiveSyncNotice),
          duration: const Duration(seconds: 1),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _syncLocalClipboardNow() {
    if (!_canSyncLocalClipboard) return;
    if (LinkWindowsSecurity.isSensitiveClipboard()) return;
    final generation = _inputGeneration;
    Clipboard.getData(Clipboard.kTextPlain).then((clip) {
      if (!_canSyncLocalClipboard || generation != _inputGeneration) return;
      if (LinkWindowsSecurity.isSensitiveClipboard()) return;
      final text = clip?.text;
      if (text != null &&
          text.isNotEmpty &&
          text != _lastRemoteClipboardText &&
          text != _lastSentLocalClipboardText &&
          _sendDataMessage({'type': 'clipboard_set', 'text': text})) {
        _lastSentLocalClipboardText = text;
      }
    }).catchError((_) {});
  }

  void _forwardKey(KeyEvent event, bool shortcut) {
    // Preserve both V and the modifier until any clipboard read completes.
    // Focus loss discards queued keys before releasing the sent ones.
    final waiting = _keysAfterPaste;
    if (waiting != null) {
      waiting.add((event, shortcut));
      return;
    }
    // A menu can consume key down, then restore focus before key up.
    // Only repeat or release keys sent from this view (including after paste).
    if (event is! KeyDownEvent &&
        !_remoteKeyboard.isPressed(event.physicalKey)) {
      return;
    }
    final pressed = event is KeyDownEvent || event is KeyRepeatEvent;
    if (shortcut && pressed && event.logicalKey == LogicalKeyboardKey.keyV &&
        _canSyncLocalClipboard) {
      unawaited(_pasteAndResume(event));
      return;
    }
    _sendDataMessage(_remoteKeyboard.message(event));
    if (shortcut && pressed && event.logicalKey == LogicalKeyboardKey.keyC) {
      _clipboardFetchTimer?.cancel();
      _clipboardFetchTimer = Timer(const Duration(milliseconds: 120), () {
        if (mounted && _controlReady) _requestRemoteClipboard(silent: true);
      });
    }
  }

  Future<void> _pasteAndResume(KeyEvent event) async {
    final waiting = _keysAfterPaste = <(KeyEvent, bool)>[];
    try {
      if (LinkWindowsSecurity.isSensitiveClipboard()) return;
      final clip = await Clipboard.getData(Clipboard.kTextPlain)
          .timeout(const Duration(milliseconds: 650));
      if (!identical(waiting, _keysAfterPaste) || !_canSyncLocalClipboard ||
          LinkWindowsSecurity.isSensitiveClipboard()) {
        return;
      }
      final text = clip?.text;
      if (text != null && text.length > LinkSessionPolicy.maxClipboardLength) return;
      if (text != null && text.isNotEmpty && text != _lastRemoteClipboardText &&
          text != _lastSentLocalClipboardText) {
        if (!_sendDataMessage({'type': 'clipboard_set', 'text': text})) return;
        _lastSentLocalClipboardText = text;
      }
      _sendDataMessage(_remoteKeyboard.message(event));
    } catch (_) {
      // Do not paste stale remote content after a failed clipboard read.
    } finally {
      if (identical(waiting, _keysAfterPaste)) {
        _keysAfterPaste = null;
        if (mounted && !_isCleanedUp && _controlReady) {
          for (final (key, shortcut) in waiting) {
            _forwardKey(key, shortcut);
          }
        }
      }
    }
  }

  void _startClipboardWatcher() {
    _clipboardWatcherTimer?.cancel();
    if (!_autoSyncClipboard) return;

    _clipboardWatcherTimer =
        Timer.periodic(const Duration(milliseconds: 750), (_) {
      _syncLocalClipboardNow();
    });
  }

  void _startRemoteDownload(String remoteFilePath, String localDestDir) {
    if (!_canSendFiles) return;
    _customDownloadDir = localDestDir;
    final id = 'file_${DateTime.now().microsecondsSinceEpoch}_${++_fileSequence}';
    _pendingDownloadId = id;
    _activeFileTransferNotifier.value = LinkFileTransferState(
      id: id,
      filename: remoteFilePath.split(RegExp(r'[/\\]')).last,
      totalSize: 0,
      transferredBytes: 0,
      progress: 0,
      isOutgoing: false,
      status: 'receiving',
    );
    if (!_sendDataMessage({
      'type': 'fs_download_start',
      'path': remoteFilePath,
      'transfer_id': id,
    })) {
      _stopDownload(id, cancelled: false);
      return;
    }
    _watchDownload(id);
  }

  void _watchDownload(String id) {
    _downloadTimeout?.cancel();
    _downloadTimeout = Timer(const Duration(seconds: 45), () {
      _stopDownload(id, cancelled: false);
    });
  }

  Future<void> _discardDownload(_OperatorActiveDownload dl) async {
    try {
      await dl.sink.close();
    } catch (_) {}
    try {
      await dl.partFile.delete();
    } catch (_) {}
  }

  void _stopDownload(String id, {required bool cancelled}) {
    final dl = _activeIncomingDownloads.remove(id);
    if (dl == null && id != _pendingDownloadId) return;
    _downloadTimeout?.cancel();
    _pendingDownloadId = null;
    _customDownloadDir = null;
    if (dl != null) unawaited(_discardDownload(dl));
    if (_isCleanedUp || !mounted) return;
    final status = cancelled ? 'cancelled' : 'error';
    if (cancelled) {
      _sendDataMessage({'type': 'file_reject', 'transfer_id': id, 'reason': 'cancelled_by_operator'});
    }
    setState(() {
      for (final transfer in _fileTransfers.where((t) => t.id == id)) {
        transfer.status = status;
      }
    });
    final current = _activeFileTransferNotifier.value;
    if (current == null || current.id != id) return;
    _activeFileTransferNotifier.value = LinkFileTransferState(
      id: id,
      filename: current.filename,
      totalSize: current.totalSize,
      transferredBytes: current.transferredBytes,
      progress: current.progress,
      isOutgoing: false,
      status: status,
    );
  }

  void _openFileManagerDialog() {
    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => LinkFileManagerDialog(
        sendDataMessage: _sendDataMessage,
        fsStream: _fsStreamController.stream,
        onUploadFile: (localFile, remoteDestDir) async {
          await _sendFileViaDataChannel(localFile, remoteDestDir: remoteDestDir);
        },
        onDownloadFile: (remoteFilePath, localDestDir) {
          _startRemoteDownload(remoteFilePath, localDestDir);
        },
        transferStateListenable: _activeFileTransferNotifier,
        onCancelTransfer: () {
          final current = _activeFileTransferNotifier.value;
          if (current == null || !current.isActive) return;
          if (!current.isOutgoing) {
            _stopDownload(current.id, cancelled: true);
          } else if (_currentSendingTransfer?.id == current.id) {
            _cancelActiveFileTransfer(_currentSendingTransfer!);
          }
        },
      ),
    );
  }

  bool _isCleanedUp = false;

  void _cleanupResources() {
    _flushMouseLog();
    if (_isCleanedUp) return;
    _blockConfirmation?.cancel();
    _clearScreenSwitch();
    _display.dispose();
    _isCleanedUp = true;
    _transferResetTimer?.cancel();
    _transferResetTimer = null;
    _downloadTimeout?.cancel();
    _currentSendingTransfer?.isCancelled = true;
    final ack = _currentFileAckCompleter;
    if (ack != null && !ack.isCompleted) ack.complete(false);
    _activeFileTransferNotifier.dispose();
    _linkAttemptGeneration++;
    _linkQueuedCandidates.clear();
    _linkRecoveryTimer?.cancel();
    _linkRecoveryTimer = null;
    // Ш3/Ш4: единая отмена стадийных и grace-таймеров
    _cancelStageTimers();
    _pcGraceTimer?.cancel();
    _pcGraceTimer = null;
    _graceCountdownTimer?.cancel();
    _graceCountdownTimer = null;
    _dataChannelPingTimer?.cancel();
    _dataChannelPingTimer = null;
    _leaseTimer?.cancel();
    _leaseTimer = null;
    _linkSignalTimer?.cancel();
    _linkSignalTimer = null;
    _linkHeartbeatTimer?.cancel();
    _linkHeartbeatTimer = null;
    _linkHostAnswerTimer?.cancel();
    _linkHostAnswerTimer = null;
    _linkConnectWatchdogTimer?.cancel();
    _linkConnectWatchdogTimer = null;
    _clipboardWatcherTimer?.cancel();
    _clipboardWatcherTimer = null;
    _clipboardFetchTimer?.cancel();
    _clipboardFetchTimer = null;
    _manualClipboardRequest?.cancel();
    _fsStreamController.close();
    for (final dl in _activeIncomingDownloads.values) {
      unawaited(_discardDownload(dl));
    }
    _activeIncomingDownloads.clear();
    if (widget.isLink) unawaited(_closeLinkSessionOnce(_linkCloseId));

    // Сначала сбрасываем зажатые кнопки мыши, пока DataChannel ещё активен
    _releaseAllPressedInputs();

    // Ш3/Ш4 (Д6): полный сброс признаков готовности
    _signalReady = false;
    _isConnected = false;
    _frameReady = false;
    _remoteRenderer.onFirstFrameRendered = null;
    _remoteRenderer.onResize = null;

    try {
      _remoteRenderer.srcObject = null;
    } catch (error) {
      _logConnection('operator.exception',
          error: error,
          fields: {'phase': 'cleanup_resources', 'result': 'failed'});
    }

    final dc = _dataChannel;
    _dataChannel = null;
    if (dc != null) {
      try {
        dc.onMessage = null;
        dc.onDataChannelState = null;
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'cleanup_resources', 'result': 'failed'});
      }
    }

    final pc = _peerConnection;
    _peerConnection = null;
    if (pc != null) {
      try {
        pc.onConnectionState = null;
        pc.onIceCandidate = null;
        pc.onIceConnectionState = null;
        pc.onTrack = null;
        pc.onDataChannel = null;
      } catch (error) {
        _logConnection('operator.exception',
            error: error,
            fields: {'phase': 'cleanup_resources', 'result': 'failed'});
      }
    }

    try {
      _wsChannel?.sink.close();
      _wsChannel = null;
    } catch (error) {
      _logConnection('operator.exception',
          error: error,
          fields: {'phase': 'cleanup_resources', 'result': 'failed'});
    }
    _wsReconnectTimer?.cancel();
    _wsReconnectTimer = null;

    // Keep native texture disposal outside the route/resize animation, but
    // await each operation so asynchronous failures are recorded as well.
    unawaited(Future<void>.delayed(const Duration(milliseconds: 500), () async {
      await _runOperatorTask('renderer_dispose', _remoteRenderer.dispose);
      await _disposeOperatorPeer(pc, dc);
    }));
  }

  void _endSession() async {
    if (_sessionEnding) return;
    final strings = context.stringsRead;
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: Text(strings.confirmEndSessionTitle,
            style: const TextStyle(color: Colors.white)),
        content: Text(
          strings.confirmEndSessionDesc,
          style: const TextStyle(color: Color(0xFF94A3B8)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: Text(strings.cancel),
          ),
          if (_controlReady && !_isViewOnlySession)
            OutlinedButton.icon(
              onPressed: () => Navigator.of(ctx).pop('lock_and_end'),
              icon: const Icon(Icons.lock, size: 14),
              label: Text(strings.endAndLockWorkstation),
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF38BDF8),
                side: const BorderSide(color: Color(0xFF38BDF8)),
              ),
            ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop('end'),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFEF4444)),
            child: Text(strings.endSession),
          ),
        ],
      ),
    );

    if ((action == 'end' || action == 'lock_and_end') && mounted) {
      if (action == 'lock_and_end') {
        _sendHotkey('win_l');
        await Future.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
      }
      final auth = context.read<AuthState>();
      final sessId = widget.sessionId;
      _display.restore();
      final isOwner = widget.ownerMode ||
          widget.sessionData['owner'] == true ||
          widget.sessionData['session_kind'] == 'console' ||
          widget.sessionData['mode'] == 'screen';
      _releaseAllPressedInputs();
      try {
        if (_dataChannel != null &&
            _dataChannel!.state == RTCDataChannelState.RTCDataChannelOpen) {
          _dataChannel!.send(
              RTCDataChannelMessage(jsonEncode({'type': 'session_ended'})));
        }
      } catch (error) {
        _logConnection('operator.exception',
            error: error, fields: {'phase': 'end_session', 'result': 'failed'});
      }
      try {
        _sendWsSignal({'type': 'session_ended'});
      } catch (error) {
        _logConnection('operator.exception',
            error: error, fields: {'phase': 'end_session', 'result': 'failed'});
      }
      _sessionEnding = true;
      _linkRecoveryTimer?.cancel();
      _linkRecoveryTimer = null;
      _linkSignalTimer?.cancel();
      _linkHeartbeatTimer?.cancel();
      try {
        // LINK never falls back to legacy support endpoints, even if creation
        // failed. A claimed SOS session still has a real id to release.
        if (widget.isLink) {
          await _closeLinkSessionOnce(_linkCloseId, api: auth.api).timeout(
            const Duration(seconds: 2),
          );
        } else if (isOwner) {
          await auth.api?.endSupportSession(sessionId: sessId).timeout(
                const Duration(seconds: 2),
              );
        } else {
          await auth.api
              ?.endSupportSessionAsOperator(sessionId: sessId)
              .timeout(
                const Duration(seconds: 2),
              );
        }
      } catch (e) {
        _logConnection('operator.exception',
            error: e, fields: {'phase': 'end_session', 'result': 'failed'});
      }
      if (mounted) {
        _onSessionTerminated('session_ended', origin: 'user');
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (!kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      windowManager.removeListener(this);
    }
    if (!_sessionTerminatedHandled) {
      _logConnection('operator.session.terminated', fields: {
        'origin': 'dispose',
        'reason': 'user_closed',
        'state': DebugLogService.protocolLabel(_statusKey),
        'result': 'stopping',
      });
    }
    _flushMouseLog();
    _pendingMouseMoveTimer?.cancel();
    _pendingMouseMoveTimer = null;
    _touchLongPressTimer?.cancel();
    _touchLongPressTimer = null;
    if (_mobileLayout) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
    _releaseAllPressedInputs();
    if (_isFullScreen &&
        !kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      try {
        windowManager.setFullScreen(false);
      } catch (error) {
        _logConnection('operator.exception',
            error: error, fields: {'phase': 'dispose', 'result': 'failed'});
      }
    }
    _chatMessagesNotifier.dispose();
    _keyboardFocus.dispose();
    _videoTransform.dispose();
    _cleanupResources();
    _restoreWindowSize();
    final auth = _auth;
    final sessId = widget.sessionId;
    // Принятая заявка SOS держит сессию с момента claim, даже если start не дошёл.
    final linkCloseId = _linkCloseId;
    if (auth != null && auth.api != null) {
      final isOwner = widget.ownerMode ||
          widget.sessionData['owner'] == true ||
          widget.sessionData['session_kind'] == 'console' ||
          widget.sessionData['mode'] == 'screen';
      try {
        // dispose() у оператора — тоже корректный конец сессии (окно
        // закрыли = сеанс завершён), иначе она висит active в очереди.
        if (widget.isLink) {
          unawaited(_closeLinkSessionOnce(linkCloseId, api: auth.api));
        } else if (sessId.isNotEmpty) {
          if (isOwner) {
            auth.api!
                .endSupportSession(sessionId: sessId)
                .catchError((Object error) {
              _logConnection('operator.async.error',
                  error: error, fields: {'operation': 'cleanup_or_lease'});
              return null;
            });
          } else {
            auth.api!
                .endSupportSessionAsOperator(sessionId: sessId)
                .catchError((Object error) {
              _logConnection('operator.async.error',
                  error: error, fields: {'operation': 'cleanup_or_lease'});
              return null;
            });
          }
        }
      } catch (error) {
        _logConnection('operator.exception',
            error: error, fields: {'phase': 'dispose', 'result': 'failed'});
      }
    }
    super.dispose();
  }

  // --- Release B Helper Methods ---

  Future<void> _toggleFullScreen() async {
    if (kIsWeb ||
        !(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return;
    }
    try {
      final next = !_isFullScreen;
      await windowManager.setFullScreen(next);
      if (mounted) setState(() => _isFullScreen = next);
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'toggle_full_screen', 'result': 'failed'});
    }
  }

  void _toggleMobileOrientationLock() {
    if (!_mobileLayout) return;
    final next = !_isMobileLandscapeLocked;
    setState(() => _isMobileLandscapeLocked = next);
    if (next) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
    final isRu = context.stringsRead.isRu;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(next
            ? (isRu
                ? 'Альбомная ориентация зафиксирована'
                : 'Landscape orientation locked')
            : (isRu ? 'Автоповорот включен' : 'Auto-rotation enabled')),
        duration: const Duration(milliseconds: 900),
      ),
    );
  }

  void _setVideoQuality(String quality) {
    setState(() => _videoQuality = quality);
    final int bitrate;
    switch (quality) {
      case 'best':
        bitrate = 4000000;
        break;
      case 'low':
        bitrate = 800000;
        break;
      case 'balanced':
      default:
        bitrate = 2500000;
        break;
    }
    _sendDataMessage({
      'type': 'video_quality',
      'quality': quality,
      'bitrate': bitrate,
    });
    if (mounted) {
      final label = quality == 'best'
          ? context.stringsRead.consoleQualityBest
          : (quality == 'low'
              ? context.stringsRead.consoleQualityLow
              : context.stringsRead.consoleQualityBalanced);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('${context.stringsRead.consoleVideoQuality}: $label'),
        duration: const Duration(seconds: 1),
      ));
    }
  }

  void _confirmReboot() {
    final strings = context.stringsRead;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: Row(
          children: [
            const Icon(Icons.restart_alt, color: Color(0xFFEF4444)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                strings.rebootConfirmTitle,
                style: const TextStyle(color: Colors.white, fontSize: 16),
              ),
            ),
          ],
        ),
        content: Text(
          strings.rebootConfirmBody,
          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(strings.cancel,
                style: const TextStyle(color: Colors.white70)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              Navigator.of(ctx).pop();
              _sendDataMessage({'type': 'reboot'});
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(strings.isRu
                    ? 'Команда перезагрузки отправлена'
                    : 'Reboot command sent'),
              ));
            },
            child: Text(strings.rebootConfirmBtn),
          ),
        ],
      ),
    );
  }

  Future<void> _takeScreenshot() async {
    final strings = context.stringsRead;
    try {
      final boundary = _screenshotBoundaryKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage();
      final ByteData? byteData;
      try {
        byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
      if (byteData == null) return;
      final bytes = byteData.buffer.asUint8List();

      final dir = _mobileLayout
          ? await getApplicationDocumentsDirectory()
          : await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory();
      final dirPath = dir.path;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      final timestamp = DateFormat('yyyyMMdd_HHmmss_SSS').format(DateTime.now());
      final pcName = widget.sessionData['device_name'] ?? 'remote';
      final safePcName =
          pcName.toString().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final filePath =
          '$dirPath${Platform.pathSeparator}Screenshot_${safePcName}_$timestamp.png';
      final file = File(filePath);
      await file.writeAsBytes(bytes, flush: true);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${strings.screenshotSaved}: $filePath'),
          duration: const Duration(seconds: 3),
        ));
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e, fields: {'phase': 'take_screenshot', 'result': 'failed'});

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${strings.error}: $e'),
        ));
      }
    }
  }

  Future<void> _showConnectionStatsDialog() async {
    final pc = _peerConnection;
    if (pc == null) return;

    List<StatsReport>? reports;
    try {
      reports = await pc.getStats();
    } catch (e) {
      _logConnection('operator.exception', error: e, fields: {
        'phase': 'show_connection_stats_dialog',
        'result': 'failed'
      });
    }

    String rtt = '—';
    String fps = '—';
    String bitrate = '—';
    String packetsLost = '—';
    String resolution =
        '${_remoteRenderer.videoWidth}x${_remoteRenderer.videoHeight}';
    String transportType = 'WebRTC (path unknown)';

    if (reports != null) {
      transportType = mediaTransportFromStats(reports, transportType);
      final statsFields = <String, Object?>{
        'transport': transportType.startsWith('TURN')
            ? 'relay'
            : transportType.startsWith('Direct')
                ? 'p2p'
                : 'unknown',
        'width': _remoteRenderer.videoWidth,
        'height': _remoteRenderer.videoHeight,
      };
      for (final report in reports) {
        final values = report.values;
        if (report.type == 'inbound-rtp' && values['kind'] == 'video') {
          for (final key in ['framesDecoded', 'framesReceived']) {
            final count = num.tryParse('${values[key]}');
            if (count != null) statsFields['frames'] = count;
          }
          final bytes = num.tryParse('${values['bytesReceived']}');
          if (bytes != null) statsFields['received_bytes'] = bytes;
        }
        if (report.type == 'candidate-pair' &&
            values['state'] == 'succeeded' &&
            (values['selected'] == true || values['nominated'] == true)) {
          final seconds = num.tryParse(
              '${values['currentRoundTripTime'] ?? values['roundTripTime']}');
          if (seconds != null) statsFields['rtt_ms'] = seconds * 1000;
        }
      }
      _logConnection('operator.stats.selected', fields: statsFields);
      for (final r in reports) {
        final values = r.values;
        if (r.type == 'inbound-rtp' && values['kind'] == 'video') {
          if (values['framesPerSecond'] != null) {
            fps = '${values['framesPerSecond']} fps';
          }
          if (values['packetsLost'] != null) {
            packetsLost = '${values['packetsLost']}';
          }
          if (values['bytesReceived'] != null) {
            final bytes = num.tryParse(values['bytesReceived'].toString()) ?? 0;
            bitrate = '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
          }
        }
        if (r.type == 'candidate-pair' &&
            (values['state'] == 'succeeded' ||
                values['nominated'] == true ||
                values['selected'] == true)) {
          if (values['currentRoundTripTime'] != null) {
            final seconds =
                num.tryParse(values['currentRoundTripTime'].toString()) ?? 0;
            rtt = '${(seconds * 1000).toStringAsFixed(0)} ms';
          } else if (values['roundTripTime'] != null) {
            final seconds =
                num.tryParse(values['roundTripTime'].toString()) ?? 0;
            rtt = '${(seconds * 1000).toStringAsFixed(0)} ms';
          }
        }
      }
    }

    if (!mounted) return;
    final strings = context.stringsRead;

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: Row(
          children: [
            const Icon(Icons.analytics_outlined, color: Color(0xFF38BDF8)),
            const SizedBox(width: 8),
            Expanded(child: Text(strings.connectionStats,
                style: const TextStyle(color: Colors.white, fontSize: 16))),
          ],
        ),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildStatRow(
                strings.isRu ? 'Транспорт:' : 'Transport:', transportType),
            _buildStatRow(
                strings.isRu ? 'Задержка (RTT):' : 'Latency (RTT):', rtt),
            _buildStatRow(
                strings.isRu ? 'Частота кадров (FPS):' : 'Framerate (FPS):',
                fps),
            _buildStatRow(
                strings.isRu ? 'Разрешение видео:' : 'Video Resolution:',
                resolution),
            _buildStatRow(strings.isRu ? 'Потери пакетов:' : 'Packets Lost:',
                packetsLost),
            _buildStatRow(
                strings.isRu ? 'Получено данных:' : 'Data Received:', bitrate),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(strings.close,
                style: const TextStyle(color: Color(0xFF38BDF8))),
          ),
        ],
      ),
    );
  }

  Widget _buildStatRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 10,
        children: [
          Text(label,
              style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13)),
          Text(value,
              style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 13)),
        ],
      ),
    );
  }

  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _pickAndSendFile() async {
    _logConnection('operator.file.action',
        fields: {'operation': 'pick_file', 'result': 'requested'});
    final strings = context.stringsRead;
    if (_isSendingFile) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(strings.consoleFileAlreadyTransferring),
      ));
      return;
    }
    if (!_isDataChannelActive) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(strings.consoleFilesRequireDataChannel),
      ));
      return;
    }

    try {
      final result = await FilePicker.platform.pickFiles(allowMultiple: false);
      final filePath = result?.files.single.path;
      if (filePath == null || filePath.isEmpty) return;
      final file = File(filePath);
      if (!await file.exists()) return;

      final totalSize = await file.length();
      _logConnection('operator.file.selected',
          fields: {'bytes': totalSize, 'count': 1});
      if (totalSize > 1024 * 1024 * 1024) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(strings.consoleFileLimitExceeded),
          ));
        }
        return;
      }

      if (!mounted || _isCleanedUp) return;
      await _sendFileViaDataChannel(file);
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'pick_and_send_file', 'result': 'failed'});
    }
  }

  Future<void> _sendFileViaDataChannel(File file, {String? remoteDestDir}) async {
    final strings = context.stringsRead;
    if (!_canSendFiles) return;
    final filename = file.uri.pathSegments.last;
    final totalSize = await file.length();
    if (totalSize > 1024 * 1024 * 1024) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(strings.consoleFileLimitExceeded),
        ));
      }
      return;
    }

    // Stream hash calculation to avoid memory bloat
    final digest = await crypto.sha256.bind(file.openRead()).first;
    if (!mounted || !_canSendFiles) return;
    final checksum = digest.toString();

    const chunkSize = 32768; // 32 KB
    final totalChunks = (totalSize / chunkSize).ceil();
    final transferId = 'file_${DateTime.now().microsecondsSinceEpoch}_${++_fileSequence}';
    final startTime = DateTime.now();
    DateTime lastSpeedTime = startTime;
    int lastSpeedBytes = 0;
    String currentSpeedText = '0 KB/s';

    final transferItem = _ConsoleFileTransfer(
      id: transferId,
      filename: filename,
      totalSize: totalSize,
      isOutgoing: true,
      status: 'sending',
    );

    setState(() {
      _isSendingFile = true;
      _currentSendingTransfer = transferItem;
      _fileTransfers.insert(0, transferItem);
    });

    _activeFileTransferNotifier.value = LinkFileTransferState(
      id: transferId,
      filename: filename,
      totalSize: totalSize,
      transferredBytes: 0,
      progress: 0.0,
      isOutgoing: true,
      status: 'sending',
      speedText: '0 KB/s',
      targetDir: remoteDestDir,
    );

    final ack = _currentFileAckCompleter = Completer<bool>();

    try {
      final startPayload = <String, dynamic>{
        'type': 'file_start',
        'transfer_id': transferId,
        'filename': filename,
        'size': totalSize,
        'total_chunks': totalChunks,
        'checksum': checksum,
        'sender': 'operator',
      };
      if (remoteDestDir != null && remoteDestDir.isNotEmpty) {
        startPayload['dest_dir'] = remoteDestDir;
      }

      if (!_sendDataMessage(startPayload)) {
        throw StateError('data_channel_unavailable');
      }

      final raf = await file.open(mode: FileMode.read);
      try {
        for (int i = 0; i < totalChunks; i++) {
          if (transferItem.isCancelled || _isCleanedUp) return;
          if (ack.isCompleted) throw StateError('transfer_rejected');
          final chunkBytes = await raf.read(chunkSize);
          if (transferItem.isCancelled || _isCleanedUp) return;
          if (chunkBytes.isEmpty) throw StateError('source_changed');
          final b64 = base64Encode(chunkBytes);

          if (!_sendDataMessage({
            'type': 'file_chunk',
            'transfer_id': transferId,
            'chunk_index': i,
            'data': b64,
          })) {
            throw StateError('data_channel_unavailable');
          }

          final currentTransferred = (i + 1) * chunkSize;
          final actualTransferred =
              currentTransferred > totalSize ? totalSize : currentTransferred;

          final now = DateTime.now();
          final elapsedMs = now.difference(lastSpeedTime).inMilliseconds;
          if (elapsedMs >= 250) {
            final bytesDelta = actualTransferred - lastSpeedBytes;
            final sec = elapsedMs / 1000.0;
            final bytesPerSec = sec > 0 ? (bytesDelta / sec) : 0;
            currentSpeedText = _formatSpeed(bytesPerSec);
            lastSpeedTime = now;
            lastSpeedBytes = actualTransferred;
          }
          final progressVal =
              totalSize > 0 ? (actualTransferred / totalSize).clamp(0.0, 1.0) : 1.0;

          _activeFileTransferNotifier.value = LinkFileTransferState(
            id: transferId,
            filename: filename,
            totalSize: totalSize,
            transferredBytes: actualTransferred,
            progress: progressVal,
            isOutgoing: true,
            status: 'sending',
            speedText: currentSpeedText,
            targetDir: remoteDestDir,
          );

          if (mounted) {
            setState(() {
              transferItem.transferredBytes = actualTransferred;
              transferItem.progress = progressVal;
            });
          }

          // Backpressure Flow Control с гистерезисом (High: 2 MB, Low: 512 KB)
          if (i % 4 == 0 && _dataChannel != null) {
            try {
              int buffered = await _dataChannel!.getBufferedAmount();
              if (buffered > 2 * 1024 * 1024) {
                while (buffered > 512 * 1024 &&
                    !transferItem.isCancelled && !ack.isCompleted &&
                    !_isCleanedUp &&
                    _isDataChannelActive) {
                  await Future.delayed(const Duration(milliseconds: 15));
                  buffered = await _dataChannel!.getBufferedAmount();
                }
              }
            } catch (_) {}
          } else if (i % 16 == 0) {
            await Future.delayed(Duration.zero);
          }
        }
      } finally {
        await raf.close();
      }

      if (transferItem.isCancelled || _isCleanedUp) return;
      if (ack.isCompleted) throw StateError('transfer_rejected');
      if (!_sendDataMessage({
        'type': 'file_end',
        'transfer_id': transferId,
        'checksum': checksum,
      })) {
        throw StateError('data_channel_unavailable');
      }

      if (!mounted || _isCleanedUp) return;
      setState(() {
        transferItem.status = 'waiting_ack';
      });
      _activeFileTransferNotifier.value = LinkFileTransferState(
        id: transferId,
        filename: filename,
        totalSize: totalSize,
        transferredBytes: totalSize,
        progress: 1.0,
        isOutgoing: true,
        status: 'waiting_ack',
        speedText: currentSpeedText,
        targetDir: remoteDestDir,
      );

      final ok = await ack.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () => false,
      );
      if (!mounted || _isCleanedUp || transferItem.isCancelled) return;

      _activeFileTransferNotifier.value = LinkFileTransferState(
        id: transferId,
        filename: filename,
        totalSize: totalSize,
        transferredBytes: totalSize,
        progress: 1.0,
        isOutgoing: true,
        status: ok ? 'completed' : 'error',
        speedText: currentSpeedText,
        errorMessage: ok ? null : strings.consoleFileTransferFailed,
        targetDir: remoteDestDir,
      );
      _transferResetTimer?.cancel();
      _transferResetTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && _activeFileTransferNotifier.value?.id == transferId) {
          _activeFileTransferNotifier.value = null;
        }
      });

      DebugLogService.instance.record(
        ok ? 'link.file_transfer.completed' : 'link.file_transfer.failed',
        fields: {
          'transfer_id': transferId,
          'direction': 'upload',
          'filename': filename,
          'size_bytes': totalSize,
          'sha256': checksum,
          'target_dir': remoteDestDir ?? '',
          'source_path': file.path,
          'duration_ms': DateTime.now().difference(startTime).inMilliseconds,
          'result': ok ? 'ok' : 'fail',
        },
      );
      _recordServerFileAudit(
        event: 'link.file_transfer',
        detail: {
          'direction': 'upload',
          'filename': filename,
          'size_bytes': totalSize,
          'sha256': checksum,
          'target_dir': remoteDestDir ?? '',
          'source_path': file.path,
          'duration_ms': DateTime.now().difference(startTime).inMilliseconds,
        },
        result: ok ? 'ok' : 'fail',
      );

      if (mounted) {
        setState(() {
          transferItem.status = ok ? 'completed' : 'error';
          transferItem.errorMessage =
              ok ? null : strings.consoleFileTransferFailed;
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok
              ? '${strings.consoleFileSavedSuccess}: $filename'
              : '${strings.consoleFileTransferFailed}: $filename'),
          duration: const Duration(seconds: 3),
        ));
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'send_file_via_data_channel', 'result': 'failed'});
      if (!mounted || _isCleanedUp || transferItem.isCancelled) return;

      _activeFileTransferNotifier.value = LinkFileTransferState(
        id: transferId,
        filename: filename,
        totalSize: totalSize,
        transferredBytes: transferItem.transferredBytes,
        progress: transferItem.progress,
        isOutgoing: true,
        status: 'error',
        errorMessage: e.toString(),
        targetDir: remoteDestDir,
      );
      _transferResetTimer?.cancel();
      _transferResetTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && _activeFileTransferNotifier.value?.id == transferId) {
          _activeFileTransferNotifier.value = null;
        }
      });

      _recordServerFileAudit(
        event: 'link.file_transfer',
        detail: {
          'direction': 'upload',
          'filename': filename,
          'size_bytes': totalSize,
          'sha256': checksum,
          'target_dir': remoteDestDir ?? '',
          'source_path': file.path,
          'error': e.toString(),
        },
        result: 'fail',
      );

      if (mounted) {
        setState(() {
          transferItem.status = 'error';
          transferItem.errorMessage = e.toString();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${strings.consoleFileTransferFailed}: $e'),
        ));
      }
    } finally {
      if (mounted && !_isCleanedUp && _currentSendingTransfer == transferItem) {
        _currentFileAckCompleter = null;
        setState(() {
          _isSendingFile = false;
          _currentSendingTransfer = null;
        });
      }
    }
  }

  void _cancelActiveFileTransfer(_ConsoleFileTransfer transfer) {
    if (transfer == _currentSendingTransfer && transfer.status == 'sending') {
      transfer.isCancelled = true;
      _sendDataMessage({
        'type': 'file_reject', 'transfer_id': transfer.id, 'reason': 'cancelled_by_operator',
      });
      _activeFileTransferNotifier.value = LinkFileTransferState(
        id: transfer.id,
        filename: transfer.filename,
        totalSize: transfer.totalSize,
        transferredBytes: transfer.transferredBytes,
        progress: transfer.progress,
        isOutgoing: transfer.isOutgoing,
        status: 'cancelled',
        errorMessage: 'Cancelled by operator',
      );
      _transferResetTimer?.cancel();
      _transferResetTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && !_isCleanedUp && _activeFileTransferNotifier.value?.id == transfer.id) {
          _activeFileTransferNotifier.value = null;
        }
      });
      setState(() {
        transfer.status = 'cancelled';
      });
    }
  }

  void _recordServerFileAudit({
    required String event,
    required Map<String, dynamic> detail,
    String result = 'ok',
  }) {
    final sessId = _linkCloseId;
    final api = _auth?.api;
    if (sessId == null || sessId.isEmpty || api == null) return;
    unawaited(api.recordLinkSessionAudit(
      sessId,
      event: event,
      detail: detail,
      result: result,
    ).catchError((e) {
      _logConnection('operator.audit_exception', error: e);
    }));
  }

  Future<void> _handleIncomingFileStart(Map<String, dynamic> data) async {
    final transferId =
        data['transfer_id']?.toString() ?? data['id']?.toString() ?? '';
    final filename = data['filename']?.toString() ?? 'remote_file';
    final totalSize = (data['size'] as num?)?.toInt() ?? 0;
    final totalChunks = (data['total_chunks'] as num?)?.toInt() ?? 1;
    final checksum = data['checksum']?.toString();

    if (!_canManageFiles || transferId.isEmpty ||
        (widget.isLink && _pendingDownloadId != transferId) ||
        _activeIncomingDownloads.containsKey(transferId)) {
      return;
    }
    if (totalSize < 0 || totalSize > 1024 * 1024 * 1024 ||
        totalChunks < 0 || (totalSize > 0 && totalChunks == 0)) {
      _stopDownload(transferId, cancelled: false);
      return;
    }

    final item = _ConsoleFileTransfer(
      id: transferId,
      filename: filename,
      totalSize: totalSize,
      isOutgoing: false,
      status: 'receiving',
    );

    try {
      final String dirPath;
      if (_customDownloadDir != null && _customDownloadDir!.isNotEmpty) {
        dirPath = _customDownloadDir!;
      } else if (!kIsWeb && Platform.isWindows) {
        final profile =
            Platform.environment['USERPROFILE'] ?? 'C:\\Users\\Default';
        dirPath = '$profile\\Downloads\\LigamentSupport';
      } else if (!kIsWeb && (Platform.isMacOS || Platform.isLinux)) {
        final home = Platform.environment['HOME'] ?? '/tmp';
        dirPath = '$home/Downloads/LigamentSupport';
      } else {
        dirPath = '/tmp/LigamentSupport';
      }

      final dir = Directory(dirPath);
      // Link uses a folder the operator has already selected. Install the
      // receiver synchronously so a following chunk cannot outrun file_start.
      if (!widget.isLink && !await dir.exists()) {
        await dir.create(recursive: true);
      }
      if (_isCleanedUp || !mounted) return;

      final targetPath = resolveNonCollidingFilePath(dir.path, filename);
      final partPath = resolveNonCollidingFilePath(dir.path, '$filename.part');
      final partFile = File(partPath);
      final sink = partFile.openWrite();
      final digestSink = _DigestAccumulator();
      final inputSink = crypto.sha256.startChunkedConversion(digestSink);

      final dl = _OperatorActiveDownload(
        id: transferId,
        filename: filename,
        totalSize: totalSize,
        totalChunks: totalChunks,
        expectedChecksum: checksum,
        targetPath: targetPath,
        partPath: partPath,
        partFile: partFile,
        sink: sink,
        digestSink: digestSink,
        inputSink: inputSink,
      );

      _activeIncomingDownloads[transferId] = dl;
      _pendingDownloadId = null;
      _customDownloadDir = null;
      _watchDownload(transferId);
      unawaited(sink.done.catchError((Object error) {
        if (_activeIncomingDownloads[transferId] == dl) {
          _stopDownload(transferId, cancelled: false);
        }
      }));

      _activeFileTransferNotifier.value = LinkFileTransferState(
        id: transferId,
        filename: filename,
        totalSize: totalSize,
        transferredBytes: 0,
        progress: 0.0,
        isOutgoing: false,
        status: 'receiving',
        speedText: '0 KB/s',
        targetDir: targetPath,
      );

      if (mounted) {
        setState(() {
          _fileTransfers.insert(0, item);
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${context.stringsRead.consoleFileIncoming}: $filename'),
          duration: const Duration(seconds: 2),
        ));
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'handle_incoming_file_start', 'result': 'failed'});
      _stopDownload(transferId, cancelled: false);
    }
  }

  void _handleIncomingFileChunk(Map<String, dynamic> data) {
    final transferId =
        data['transfer_id']?.toString() ?? data['id']?.toString() ?? '';
    final base64Data = data['data']?.toString() ?? '';
    final dl = _activeIncomingDownloads[transferId];
    if (dl == null || base64Data.isEmpty) return;

    try {
      final bytes = base64Decode(base64Data);
      if (data['chunk_index'] != dl.receivedChunks ||
          dl.receivedChunks >= dl.totalChunks ||
          dl.receivedBytes + bytes.length > dl.totalSize) {
        _stopDownload(transferId, cancelled: false);
        return;
      }
      _watchDownload(transferId);
      dl.sink.add(bytes);
      dl.inputSink.add(bytes);
      dl.receivedBytes += bytes.length;
      dl.receivedChunks++;

      final now = DateTime.now();
      final elapsedMs = now.difference(dl.lastSpeedTime).inMilliseconds;
      if (elapsedMs >= 250) {
        final bytesDelta = dl.receivedBytes - dl.lastSpeedBytes;
        final sec = elapsedMs / 1000.0;
        final bytesPerSec = sec > 0 ? (bytesDelta / sec) : 0;
        dl.currentSpeedText = _formatSpeed(bytesPerSec);
        dl.lastSpeedTime = now;
        dl.lastSpeedBytes = dl.receivedBytes;
      }
      final progressVal = dl.totalSize > 0
          ? (dl.receivedBytes / dl.totalSize).clamp(0.0, 1.0)
          : (dl.totalChunks > 0 ? (dl.receivedChunks / dl.totalChunks).clamp(0.0, 1.0) : 0.0);

      _activeFileTransferNotifier.value = LinkFileTransferState(
        id: transferId,
        filename: dl.filename,
        totalSize: dl.totalSize,
        transferredBytes: dl.receivedBytes,
        progress: progressVal,
        isOutgoing: false,
        status: 'receiving',
        speedText: dl.currentSpeedText,
        targetDir: dl.targetPath,
      );

      if (mounted) {
        setState(() {
          for (final t in _fileTransfers) {
            if (t.id == transferId) {
              t.transferredBytes = dl.receivedBytes;
              t.progress = progressVal;
              break;
            }
          }
        });
      }
    } catch (e) {
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'handle_incoming_file_chunk', 'result': 'failed'});
      _stopDownload(transferId, cancelled: false);
    }
  }

  Future<void> _handleIncomingFileEnd(Map<String, dynamic> data) async {
    final transferId =
        data['transfer_id']?.toString() ?? data['id']?.toString() ?? '';
    final dl = _activeIncomingDownloads.remove(transferId);
    if (dl == null) return;
    _downloadTimeout?.cancel();
    _activeFileTransferNotifier.value = LinkFileTransferState(
      id: dl.id, filename: dl.filename, totalSize: dl.totalSize,
      transferredBytes: dl.receivedBytes, progress: 1, isOutgoing: false,
      status: 'waiting_ack',
    );

    bool success = false;
    String actualChecksum = '';
    try {
      await dl.sink.flush();
      await dl.sink.close();
      dl.inputSink.close();

      actualChecksum = dl.digestSink.digest?.toString() ?? '';
      final endChecksum = data['checksum']?.toString();
      final expectedChecksum = (endChecksum != null && endChecksum.isNotEmpty)
          ? endChecksum
          : dl.expectedChecksum;

      final checksumMatch = expectedChecksum == null ||
          expectedChecksum.isEmpty ||
          actualChecksum.toLowerCase() == expectedChecksum.toLowerCase();

      final sizeMatch = dl.receivedBytes == dl.totalSize &&
          dl.receivedChunks == dl.totalChunks;

      if (!_isCleanedUp && checksumMatch && sizeMatch &&
          !await File(dl.targetPath).exists()) {
        await dl.partFile.rename(dl.targetPath);
        success = true;
      } else {
        await dl.partFile.delete().catchError((_) => dl.partFile);
      }
    } catch (e) {
      await dl.partFile.delete().catchError((_) => dl.partFile);
      _logConnection('operator.exception',
          error: e,
          fields: {'phase': 'handle_incoming_file_end', 'result': 'failed'});
    }

    if (_isCleanedUp || !mounted) return;
    _sendDataMessage(
        {'type': 'file_ack', 'transfer_id': transferId, 'ok': success});

    _activeFileTransferNotifier.value = LinkFileTransferState(
      id: transferId,
      filename: dl.filename,
      totalSize: dl.totalSize,
      transferredBytes: dl.receivedBytes,
      progress: success
          ? 1.0
          : (dl.totalSize > 0
              ? (dl.receivedBytes / dl.totalSize).clamp(0.0, 1.0)
              : 0.0),
      isOutgoing: false,
      status: success ? 'completed' : 'error',
      speedText: dl.currentSpeedText,
      errorMessage: success ? null : 'Checksum or size mismatch',
      targetDir: dl.targetPath,
    );
    _transferResetTimer?.cancel();
    _transferResetTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _activeFileTransferNotifier.value?.id == transferId) {
        _activeFileTransferNotifier.value = null;
      }
    });

    DebugLogService.instance.record(
      success ? 'link.file_transfer.completed' : 'link.file_transfer.failed',
      fields: {
        'transfer_id': transferId,
        'direction': 'download',
        'filename': dl.filename,
        'size_bytes': dl.receivedBytes,
        'sha256': actualChecksum,
        'target_path': dl.targetPath,
        'duration_ms': DateTime.now().difference(dl.startTime).inMilliseconds,
        'result': success ? 'ok' : 'fail',
      },
    );
    _recordServerFileAudit(
      event: 'link.file_transfer',
      detail: {
        'direction': 'download',
        'filename': dl.filename,
        'size_bytes': dl.receivedBytes,
        'sha256': actualChecksum,
        'target_path': dl.targetPath,
        'duration_ms': DateTime.now().difference(dl.startTime).inMilliseconds,
      },
      result: success ? 'ok' : 'fail',
    );

    if (mounted) {
      setState(() {
        for (final t in _fileTransfers) {
          if (t.id == transferId) {
            t.status = success ? 'completed' : 'error';
            t.progress = success ? 1.0 : t.progress;
            if (!success) {
              t.errorMessage = 'Checksum or size mismatch';
            }
            break;
          }
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(success
            ? '${context.stringsRead.consoleFileSavedSuccess}: ${dl.targetPath}'
            : '${context.stringsRead.consoleFileTransferFailed}: ${dl.filename}'),
        duration: const Duration(seconds: 4),
      ));
    }
  }

  Widget _buildFilesDrawer(AppStrings strings) {
    return Drawer(
      backgroundColor: const Color(0xFF1E293B),
      child: SafeArea(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: const BoxDecoration(
                border: Border(bottom: BorderSide(color: Color(0xFF334155))),
              ),
              child: Row(
                children: [
                  const Icon(Icons.folder_open,
                      color: Color(0xFF38BDF8), size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      strings.consoleFilesTitle,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close,
                        color: Colors.white70, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            if (_isViewOnlySession)
              Container(
                margin: const EdgeInsets.all(12),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFF59E0B)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.visibility,
                        color: Color(0xFFF59E0B), size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        strings.consoleFilesDisabledViewOnly,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 11),
                      ),
                    ),
                  ],
                ),
              )
            else if (!_isDataChannelActive)
              Container(
                margin: const EdgeInsets.all(12),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFF59E0B)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.cable, color: Color(0xFFF59E0B), size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        strings.consoleFilesRequireDataChannel,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ElevatedButton.icon(
                    onPressed: _canManageFiles ? _openFileManagerDialog : null,
                    icon: const Icon(Icons.folder_shared, size: 18),
                    label: Text(
                      strings.fileManagerTitle,
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                  ),
                  const SizedBox(height: 8),
                  ElevatedButton.icon(
                    onPressed: _canSendFiles ? _pickAndSendFile : null,
                    icon: _isSendingFile
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                                strokeWidth: 2, color: Colors.white),
                          )
                        : const Icon(Icons.upload_file, size: 18),
                    label: Text(
                      _isSendingFile
                          ? strings.consoleFileSending
                          : strings.consoleFilesSendBtn,
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0284C7),
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: const Color(0xFF334155),
                      disabledForegroundColor: const Color(0xFF64748B),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    strings.consoleFilesDestinationHint,
                    style:
                        const TextStyle(color: Color(0xFF64748B), fontSize: 10),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
            const Divider(color: Color(0xFF334155), height: 1),
            Expanded(
              child: _fileTransfers.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.folder_shared_outlined,
                              size: 40, color: Color(0xFF475569)),
                          const SizedBox(height: 8),
                          Text(
                            strings.consoleFilesEmpty,
                            style: const TextStyle(
                                color: Color(0xFF64748B), fontSize: 12),
                          ),
                        ],
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: _fileTransfers.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (ctx, idx) {
                        final t = _fileTransfers[idx];
                        return _buildFileTransferCard(t, strings);
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFileTransferCard(_ConsoleFileTransfer t, AppStrings strings) {
    Color statusColor;
    String statusText;
    switch (t.status) {
      case 'completed':
        statusColor = const Color(0xFF10B981);
        statusText = strings.consoleFileSavedSuccess;
        break;
      case 'waiting_ack':
        statusColor = const Color(0xFFF59E0B);
        statusText = strings.consoleFileWaitingAck;
        break;
      case 'cancelled':
        statusColor = const Color(0xFF64748B);
        statusText = strings.consoleFileCancelled;
        break;
      case 'error':
        statusColor = const Color(0xFFEF4444);
        statusText = t.errorMessage ?? strings.consoleFileTransferFailed;
        break;
      case 'sending':
      case 'receiving':
      default:
        statusColor = const Color(0xFF38BDF8);
        statusText =
            '${(t.progress * 100).toStringAsFixed(0)}% (${_formatFileSize(t.transferredBytes)} / ${_formatFileSize(t.totalSize)})';
        break;
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFF334155)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                t.isOutgoing ? Icons.upload : Icons.download,
                size: 16,
                color: const Color(0xFF38BDF8),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  t.filename,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if ((t.status == 'sending' && t == _currentSendingTransfer) ||
                  (t.status == 'receiving' && _activeIncomingDownloads.containsKey(t.id)))
                IconButton(
                  icon: const Icon(Icons.cancel,
                      size: 16, color: Color(0xFFEF4444)),
                  tooltip: strings.consoleFileCancelTooltip,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () => t.isOutgoing
                      ? _cancelActiveFileTransfer(t)
                      : _stopDownload(t.id, cancelled: true),
                ),
            ],
          ),
          if (t.status == 'sending' || t.status == 'receiving') ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: t.progress,
                minHeight: 4,
                backgroundColor: const Color(0xFF334155),
                valueColor:
                    const AlwaysStoppedAnimation<Color>(Color(0xFF38BDF8)),
              ),
            ),
          ],
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  statusText,
                  style: TextStyle(
                    color: statusColor,
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                _formatFileSize(t.totalSize),
                style: const TextStyle(color: Color(0xFF64748B), fontSize: 10),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMobileTopBar(
    BuildContext context,
    AppStrings strings,
    bool isLink,
    bool isOwner,
    String pcName,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: const BoxDecoration(
        color: Color(0xFF1E293B),
        border: Border(bottom: BorderSide(color: Color(0xFF334155))),
      ),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 38,
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.white, size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                tooltip: strings.backTooltip,
                onPressed: () => Navigator.of(context).pop(),
              ),
              Expanded(
                child: LayoutBuilder(builder: (context, constraints) {
                  // Keep all six actions, especially End, on the screen even
                  // when accessibility text leaves room for only a status dot.
                  final scale = MediaQuery.textScalerOf(context).scale(10) / 10;
                  final showBadge = constraints.maxWidth > (isLink ? 80 : 112) * scale;
                  return Tooltip(
                    message: pcName,
                    child: Row(
                      children: [
                        if (showBadge && (isLink || isOwner))
                          Container(
                            margin: const EdgeInsets.only(right: 6),
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: isLink ? const Color(0xFF0284C7) : const Color(0xFF8B5CF6),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              isLink ? 'LINK' : 'CONSOLE',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 10,
                              ),
                            ),
                          ),
                        if (constraints.maxWidth > 35) ...[
                          Flexible(
                            child: Text(
                              pcName,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (constraints.maxWidth >= 7)
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: _isConnected
                                  ? const Color(0xFF10B981)
                                  : const Color(0xFFF59E0B),
                              shape: BoxShape.circle,
                            ),
                          ),
                      ],
                    ),
                  );
                }),
              ),
              IconButton(
                icon: Icon(
                  _isMobileLandscapeLocked
                      ? Icons.screen_lock_landscape
                      : Icons.screen_rotation,
                  color: _isMobileLandscapeLocked
                      ? const Color(0xFF38BDF8)
                      : const Color(0xFF94A3B8),
                  size: 18,
                ),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                tooltip: _isMobileLandscapeLocked
                    ? (strings.isRu
                        ? 'Разблокировать поворот'
                        : 'Unlock orientation')
                    : (strings.isRu
                        ? 'Зафиксировать альбомную'
                        : 'Lock landscape'),
                onPressed: _toggleMobileOrientationLock,
              ),
              IconButton(
                icon: Icon(
                  _zoomMode == OperatorZoomMode.fit
                      ? Icons.fit_screen
                      : (_zoomMode == OperatorZoomMode.original
                          ? Icons.aspect_ratio
                          : Icons.zoom_in),
                  color: const Color(0xFF38BDF8),
                  size: 18,
                ),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                tooltip: _zoomMode == OperatorZoomMode.fit
                    ? strings.zoomFitTooltip
                    : strings.zoom1to1Tooltip,
                onPressed: () {
                  setState(() {
                    if (_zoomMode == OperatorZoomMode.fit) {
                      _zoomMode = OperatorZoomMode.zoomIn;
                      _applyVideoZoom(1.25);
                    } else if (_zoomMode == OperatorZoomMode.zoomIn) {
                      _zoomToOriginal();
                    } else {
                      _zoomMode = OperatorZoomMode.fit;
                      _applyVideoZoom(1);
                    }
                  });
                },
              ),
              IconButton(
                icon: const Icon(Icons.visibility_off_outlined,
                    color: Color(0xFF94A3B8), size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                tooltip: strings.isRu ? 'Во весь экран' : 'Full screen',
                onPressed: () =>
                    setState(() => _isMobileToolbarVisible = false),
              ),
              PopupMenuButton<String>(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                icon: const Icon(Icons.more_vert,
                    color: Color(0xFF38BDF8), size: 20),
                color: const Color(0xFF1E293B),
                itemBuilder: (ctx) => [
                  if (_display.permissions.available)
                    PopupMenuItem(
                      value: 'display',
                      enabled: _displayReady,
                      child: Text(displayTitle(strings.isRu)),
                    ),
                  PopupMenuItem(
                    value: 'quality_balanced',
                    child: Text(
                      strings.isRu
                          ? 'Качество: Баланс'
                          : 'Quality: Balanced',
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'quality_best',
                    child: Text(
                      strings.isRu ? 'Качество: Высокое' : 'Quality: Best',
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'quality_economy',
                    child: Text(
                      strings.isRu
                          ? 'Качество: Экономия'
                          : 'Quality: Economy',
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'screenshot',
                    enabled: _frameReady,
                    child: Text(
                      strings.consoleScreenshotTooltip,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'stats',
                    enabled: _isConnected,
                    child: Text(
                      strings.connectionStats,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  if (_controlReady && !_isViewOnlySession)
                    PopupMenuItem(
                      value: 'reboot',
                      child: Text(
                        strings.consoleRebootTooltip,
                        style: const TextStyle(
                            color: Color(0xFFF59E0B), fontSize: 13),
                      ),
                    ),
                  PopupMenuItem(
                    value: 'files',
                    enabled: _canManageFiles,
                    child: Text(
                      strings.consoleFilesTooltip,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                ],
                onSelected: (val) {
                  switch (val) {
                    case 'display':
                      unawaited(_chooseDisplay());
                      break;
                    case 'quality_balanced':
                      _setVideoQuality('balanced');
                      break;
                    case 'quality_best':
                      _setVideoQuality('best');
                      break;
                    case 'quality_economy':
                      _setVideoQuality('low');
                      break;
                    case 'screenshot':
                      if (_frameReady) _takeScreenshot();
                      break;
                    case 'stats':
                      if (_isConnected) _showConnectionStatsDialog();
                      break;
                    case 'reboot':
                      _confirmReboot();
                      break;
                    case 'files':
                      _scaffoldKey.currentState?.openEndDrawer();
                      break;
                  }
                },
              ),
              IconButton(
                icon: const Icon(Icons.call_end,
                    color: Color(0xFFEF4444), size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                tooltip: strings.endSession,
                onPressed: _endSession,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMobileBottomBar(
    BuildContext context,
    AppStrings strings,
    bool isOwner,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      decoration: const BoxDecoration(
        color: Color(0xFF1E293B),
        border: Border(top: BorderSide(color: Color(0xFF334155))),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 38,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () {
                  setState(() {
                    _mouseClickMode = _mouseClickMode == MouseClickMode.left
                        ? MouseClickMode.right
                        : MouseClickMode.left;
                  });
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(_mouseClickMode == MouseClickMode.right
                          ? strings.rightClickNotice
                          : strings.leftClickNotice),
                      duration: const Duration(milliseconds: 700),
                    ),
                  );
                },
                icon: Icon(
                  _mouseClickMode == MouseClickMode.right
                      ? Icons.mouse
                      : Icons.touch_app,
                  size: 18,
                  color: _mouseClickMode == MouseClickMode.right
                      ? const Color(0xFFF59E0B)
                      : const Color(0xFF38BDF8),
                ),
                tooltip: _mouseClickMode == MouseClickMode.right
                    ? strings.rightClickModeShort
                    : strings.leftClickModeShort,
              ),
              PopupMenuButton<String>(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                enabled: _controlReady,
                icon: const Icon(Icons.keyboard_command_key,
                    size: 18, color: Color(0xFF38BDF8)),
                tooltip: strings.hotkeysTooltip,
                color: const Color(0xFF1E293B),
                itemBuilder: (ctx) => [
                  PopupMenuItem(
                    value: 'win_space',
                    child: Text(
                      strings.isRu
                          ? 'Переключить язык (Win+Space)'
                          : 'Switch language (Win+Space)',
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'tab',
                    child: Text(
                      'Tab (Следующее поле)',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'esc',
                    child: Text(
                      'Escape (Отмена)',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'alt_tab',
                    child: Text(
                      'Alt+Tab (Сменить окно)',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'win_key',
                    child: Text(
                      'Клавиша Windows (Пуск)',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'win_d',
                    child: Text(
                      'Win+D (Свернуть все окна)',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'ctrl_alt_del',
                    child: Text(
                      'Ctrl+Alt+Del',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'task_mgr',
                    child: Text(
                      'Диспетчер задач',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'alt_f4',
                    child: Text(
                      'Alt+F4 (Закрыть окно)',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                ],
                onSelected: (val) {
                  if (val == 'tab') {
                    _sendSpecialKey('Tab');
                  } else {
                    _sendHotkey(val);
                  }
                },
              ),
              IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: _controlReady ? _showTextInputDialog : null,
                icon: const Icon(Icons.keyboard_alt_outlined,
                    size: 18, color: Color(0xFF38BDF8)),
                tooltip: strings.enterTextBtn,
              ),
              IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () =>
                    _sendDataMessage({'type': 'wheel', 'deltaY': -200}),
                icon: const Icon(Icons.arrow_upward,
                    size: 18, color: Color(0xFF38BDF8)),
                tooltip: strings.scrollUp,
              ),
              IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () =>
                    _sendDataMessage({'type': 'wheel', 'deltaY': 200}),
                icon: const Icon(Icons.arrow_downward,
                    size: 18, color: Color(0xFF38BDF8)),
                tooltip: strings.scrollDown,
              ),
              if (!isOwner ||
                  widget.sessionData['session_kind'] == 'sos' ||
                  widget.isLink)
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                  onPressed: _showOperatorChatModal,
                  icon: Badge(
                    isLabelVisible: _unreadChatCount > 0,
                    label: Text('$_unreadChatCount'),
                    child: const Icon(Icons.chat_bubble_outline,
                        size: 18, color: Color(0xFF38BDF8)),
                  ),
                  tooltip: strings.chatTitle,
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final isLink = widget.isLink;
    final isOwner = widget.ownerMode ||
        widget.sessionData['owner'] == true ||
        widget.sessionData['session_kind'] == 'console' ||
        widget.sessionData['mode'] == 'screen';
    final String clientName;
    final String pcName;
    final bool is1C;
    if (isLink) {
      clientName = widget.sessionData['hostname']?.toString() ??
          widget.sessionData['name']?.toString() ??
          'Ligament Link';
      pcName = widget.sessionData['hostname']?.toString() ??
          widget.sessionData['endpoint']?.toString() ??
          'Remote PC';
      is1C = false;
    } else if (isOwner) {
      // Этап 2.4: заголовок окна — «Мой ПК», а не «Помощь»: на другой
      // стороне экран самого владельца, категория SOS не показывается.
      clientName = widget.sessionData['name']?.toString() ??
          widget.sessionData['device_name']?.toString() ??
          strings.ownerScreenTitle;
      pcName = widget.sessionData['endpoint']?.toString() ??
          widget.sessionData['device_name']?.toString() ??
          strings.ownerScreenTitle;
      is1C = false;
    } else {
      clientName = (widget.sessionData['display_name'] ??
              widget.sessionData['employee_name'] ??
              widget.sessionData['username'] ??
              strings.clientFallback)
          .toString();
      pcName = widget.sessionData['device_name'] ??
          widget.sessionData['pc_name'] ??
          'PC';
      is1C = widget.sessionData['category'] == '1c';
    }

    return Scaffold(
      key: _scaffoldKey,
      endDrawer: _buildFilesDrawer(strings),
      backgroundColor: const Color(0xFF0B0F19),
      body: Column(
        children: [
          // Верхняя панель управления (Toolbar)
          if (_mobileLayout)
            if (_isMobileToolbarVisible)
              _buildMobileTopBar(context, strings, isLink, isOwner, pcName)
            else
              const SizedBox.shrink()
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: const BoxDecoration(
                color: Color(0xFF1E293B),
                border: Border(bottom: BorderSide(color: Color(0xFF334155))),
              ),
            child: SafeArea(
              bottom: false,
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  // Информация о клиенте и статус
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back,
                            color: Colors.white, size: 20),
                        tooltip: strings.backTooltip,
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      if (isLink)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0284C7),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.language,
                                  size: 13, color: Colors.white),
                              SizedBox(width: 4),
                              Text(
                                'LINK',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 11),
                              ),
                            ],
                          ),
                        )
                      else if (isOwner)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFF8B5CF6),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.computer,
                                  size: 13, color: Colors.white),
                              SizedBox(width: 4),
                              Text(
                                'CONSOLE',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 11),
                              ),
                            ],
                          ),
                        )
                      else
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF43F5E),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.help_outline,
                                  size: 13, color: Colors.white),
                              const SizedBox(width: 4),
                              Text(
                                is1C ? 'SOS · 1С' : 'SOS',
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 11),
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(width: 8),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '$clientName ($pcName)',
                            style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 13),
                          ),
                          Text(
                            _getStatusText(strings),
                            style: TextStyle(
                              // Ш3: «зелёный» статус — только P2P И кадр
                              color: (_isConnected && _frameReady)
                                  ? const Color(0xFF10B981)
                                  : const Color(0xFFF59E0B),
                              fontSize: 10,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),

                  // Выбор монитора
                  if (_screens.isNotEmpty)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DropdownButton<String>(
                          value: _screens.any((s) =>
                                  s['id']?.toString() == _selectedScreenId)
                              ? _selectedScreenId
                              : (_screens.isNotEmpty
                                  ? _screens.first['id']?.toString()
                                  : null),
                          dropdownColor: const Color(0xFF1E293B),
                          underline: const SizedBox(),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12),
                          items: _screens.map((s) {
                            return DropdownMenuItem<String>(
                              value: s['id']?.toString(),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.desktop_windows,
                                      size: 14, color: Color(0xFF38BDF8)),
                                  const SizedBox(width: 4),
                                  Text(s['name']?.toString() ?? strings.monitor,
                                      overflow: TextOverflow.ellipsis),
                                ],
                              ),
                            );
                          }).toList(),
                          disabledHint: const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          onChanged: _screenSwitchTimer != null || _display.pauseInput ? null : (val) {
                            if (val != null) _switchScreen(val);
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.refresh,
                              size: 16, color: Color(0xFF94A3B8)),
                          tooltip: strings.refreshScreensTooltip,
                          onPressed: () {
                            _sendDataMessage({'type': 'screen_list'});
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                duration: const Duration(seconds: 2),
                                content: Text(strings.refreshScreensSent),
                              ),
                            );
                          },
                        ),
                      ],
                    ),

                  // Масштабирование
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: Icon(
                          _zoomMode == OperatorZoomMode.fit
                              ? Icons.fit_screen
                              : Icons.aspect_ratio,
                          color: const Color(0xFF38BDF8),
                          size: 18,
                        ),
                        tooltip: _zoomMode == OperatorZoomMode.fit
                            ? strings.zoomFitTooltip
                            : strings.zoom1to1Tooltip,
                        onPressed: () {
                          setState(() {
                            if (_zoomMode == OperatorZoomMode.fit) {
                              _zoomToOriginal();
                            } else {
                              _zoomMode = OperatorZoomMode.fit;
                              _applyVideoZoom(1);
                            }
                          });
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.zoom_in,
                            color: Colors.white, size: 18),
                        tooltip: strings.zoomInTooltip,
                        onPressed: () {
                          setState(() {
                            _zoomMode = OperatorZoomMode.zoomIn;
                            _applyVideoZoom(_zoomScale + 0.25);
                          });
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.zoom_out,
                            color: Colors.white, size: 18),
                        tooltip: strings.zoomOutTooltip,
                        onPressed: () {
                          setState(() {
                            _applyVideoZoom(_zoomScale - 0.25);
                            if (_zoomScale <= 1.0) {
                              _zoomMode = OperatorZoomMode.fit;
                            }
                          });
                        },
                      ),
                    ],
                  ),

                  // Полноэкранный режим доступен только в desktop window_manager.
                  if (!kIsWeb &&
                      (Platform.isWindows ||
                          Platform.isMacOS ||
                          Platform.isLinux))
                    IconButton(
                      icon: Icon(
                        _isFullScreen
                            ? Icons.fullscreen_exit
                            : Icons.fullscreen,
                        color: _isFullScreen
                            ? const Color(0xFF38BDF8)
                            : Colors.white,
                        size: 20,
                      ),
                      tooltip: _isFullScreen
                          ? strings.consoleExitFullscreen
                          : strings.consoleFullscreen,
                      onPressed: _toggleFullScreen,
                    ),

                  // Качество видео (B3.3)
                  PopupMenuButton<String>(
                    icon: const Icon(Icons.high_quality,
                        color: Color(0xFF38BDF8), size: 20),
                    tooltip: strings.consoleVideoQuality,
                    color: const Color(0xFF1E293B),
                    initialValue: _videoQuality,
                    itemBuilder: (ctx) => [
                      PopupMenuItem(
                        value: 'best',
                        child: Row(
                          children: [
                            Icon(
                              _videoQuality == 'best'
                                  ? Icons.check
                                  : Icons.circle_outlined,
                              size: 14,
                              color: const Color(0xFF38BDF8),
                            ),
                            const SizedBox(width: 8),
                            Flexible(child: Text(strings.consoleQualityBest,
                                style: const TextStyle(color: Colors.white))),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'balanced',
                        child: Row(
                          children: [
                            Icon(
                              _videoQuality == 'balanced'
                                  ? Icons.check
                                  : Icons.circle_outlined,
                              size: 14,
                              color: const Color(0xFF38BDF8),
                            ),
                            const SizedBox(width: 8),
                            Flexible(child: Text(strings.consoleQualityBalanced,
                                style: const TextStyle(color: Colors.white))),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'low',
                        child: Row(
                          children: [
                            Icon(
                              _videoQuality == 'low'
                                  ? Icons.check
                                  : Icons.circle_outlined,
                              size: 14,
                              color: const Color(0xFF38BDF8),
                            ),
                            const SizedBox(width: 8),
                            Flexible(child: Text(strings.consoleQualityLow,
                                style: const TextStyle(color: Colors.white))),
                          ],
                        ),
                      ),
                    ],
                    onSelected: _setVideoQuality,
                  ),

                  // Звук удалённого ПК (системное аудио)
                  IconButton(
                    icon: Icon(
                      _isAudioMuted ? Icons.volume_off : Icons.volume_up,
                      color: _isAudioMuted
                          ? const Color(0xFFEF4444)
                          : (_remoteAudioTrack != null
                              ? const Color(0xFF38BDF8)
                              : const Color(0xFF94A3B8)),
                      size: 19,
                    ),
                    tooltip: _isAudioMuted
                        ? (strings.isRu
                            ? 'Включить звук удалённого ПК'
                            : 'Unmute remote PC audio')
                        : (_remoteAudioTrack != null
                            ? (strings.isRu
                                ? 'Выключить звук удалённого ПК'
                                : 'Mute remote PC audio')
                            : (strings.isRu
                                ? 'Звук удалённого ПК не поступает'
                                : 'Remote PC audio not receiving')),
                    onPressed: _isConnected ? _toggleRemoteAudio : null,
                  ),

                  if (_display.permissions.available)
                    IconButton(
                      tooltip: _isInputBlocked || _requestedBlock != null
                          ? (strings.isRu ? 'Сначала разблокируйте ввод' : 'Unblock input first')
                          : displayTitle(strings.isRu),
                      icon: Icon(Icons.desktop_windows_outlined,
                          color: Theme.of(context).colorScheme.primary, size: 20),
                      onPressed: _displayReady ? _chooseDisplay : null,
                    ),

                  // Блокировка ввода
                  IconButton(
                    icon: Icon(
                      _blockConfirmation != null ? Icons.hourglass_top :
                          _isInputBlocked ? Icons.lock :
                          _requestedBlock != null ? Icons.lock_reset : Icons.lock_open,
                      color: _isInputBlocked
                          ? const Color(0xFFEF4444)
                          : const Color(0xFF94A3B8),
                      size: 18,
                    ),
                    tooltip: _display.visible
                        ? (strings.isRu ? 'Сначала верните изображение' : 'Restore displays first')
                        : _requestedBlock != null && _blockConfirmation == null
                        ? (strings.isRu ? 'Повторить разблокировку ввода' : 'Retry unblocking input')
                        : _isInputBlocked
                        ? strings.unblockClientInputTooltip
                        : strings.blockClientInputTooltip,
                    onPressed: _controlReady && _blockConfirmation == null &&
                        !_display.visible ? _toggleBlockInput : null,
                  ),

                  // Горячие клавиши
                  PopupMenuButton<String>(
                    enabled: _controlReady,
                    icon: const Icon(Icons.keyboard,
                        color: Color(0xFF38BDF8), size: 20),
                    tooltip: strings.hotkeysTooltip,
                    color: const Color(0xFF1E293B),
                    itemBuilder: (ctx) => [
                      PopupMenuItem(
                          value: 'win_space',
                          child: Text(
                              strings.isRu
                                  ? 'Переключить язык (Win+Space)'
                                  : 'Switch language (Win+Space)',
                              style: const TextStyle(color: Colors.white))),
                      const PopupMenuItem(
                          value: 'alt_shift',
                          child: Text('Alt+Shift',
                              style: TextStyle(color: Colors.white))),
                      const PopupMenuItem(
                          value: 'ctrl_shift',
                          child: Text('Ctrl+Shift',
                              style: TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'win_key',
                          child: Text(strings.hotkeyWin,
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'win_r',
                          child: Text(strings.hotkeyWinR,
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'win_e',
                          child: Text(strings.hotkeyWinE,
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'win_x',
                          child: Text(strings.hotkeyWinX,
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'win_d',
                          child: Text(strings.hotkeyWinD,
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'win_l',
                          child: Text(
                              strings.isRu
                                  ? 'Заблокировать Windows (Win+L)'
                                  : 'Lock Windows (Win+L)',
                              style: const TextStyle(color: Colors.white))),
                      const PopupMenuItem(
                          value: 'ctrl_alt_del',
                          child: Text('Ctrl+Alt+Del',
                              style: TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'task_mgr',
                          child: Text(
                              strings.isRu ? 'Диспетчер задач' : 'Task Manager',
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'alt_tab',
                          child: Text(
                              strings.isRu
                                  ? 'Переключить окно (Alt+Tab)'
                                  : 'Switch Window (Alt+Tab)',
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'alt_f4',
                          child: Text(
                              strings.isRu
                                  ? 'Закрыть окно (Alt+F4)'
                                  : 'Close Window (Alt+F4)',
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'esc',
                          child: Text(
                              strings.isRu
                                  ? 'Отмена (Escape)'
                                  : 'Cancel (Escape)',
                              style: const TextStyle(color: Colors.white))),
                    ],
                    onSelected: _sendHotkey,
                  ),

                  // Быстрая кнопка Ctrl+Alt+Del (B3.2)
                  IconButton(
                    icon: const Icon(Icons.security,
                        color: Color(0xFFF59E0B), size: 18),
                    tooltip: 'Ctrl+Alt+Del',
                    onPressed: _controlReady
                        ? () => _sendHotkey('ctrl_alt_del')
                        : null,
                  ),

                  // DLP Active Clipboard Toggle
                  IconButton(
                    icon: Icon(
                      _autoSyncClipboard
                          ? Icons.assignment_turned_in
                          : Icons.assignment_outlined,
                      color: _autoSyncClipboard
                          ? const Color(0xFF38BDF8)
                          : const Color(0xFF64748B),
                      size: 18,
                    ),
                    tooltip: !_clipboardIn
                        ? (strings.isRu ? 'Передача буфера на ПК запрещена' : 'Clipboard to PC disabled')
                        : _autoSyncClipboard
                        ? strings.clipboardAutoSyncEnabled
                        : strings.clipboardAutoSyncDisabled,
                    onPressed: _controlReady && _clipboardIn
                        ? () {
                            setState(() {
                              _autoSyncClipboard = !_autoSyncClipboard;
                            });
                            if (_autoSyncClipboard) {
                              _startClipboardWatcher();
                              _syncLocalClipboardNow();
                            } else {
                              _clipboardWatcherTimer?.cancel();
                              _clipboardWatcherTimer = null;
                            }
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(_autoSyncClipboard
                                    ? strings.clipboardAutoSyncNoticeOn
                                    : strings.clipboardAutoSyncNoticeOff),
                                duration: const Duration(seconds: 1),
                              ),
                            );
                          }
                        : null,
                  ),

                  // Буфер обмена
                  PopupMenuButton<String>(
                    enabled: _controlReady && (_clipboardIn || _clipboardOut),
                    icon: const Icon(Icons.content_paste,
                        color: Color(0xFF38BDF8), size: 20),
                    tooltip: strings.clipboardTooltip,
                    color: const Color(0xFF1E293B),
                    itemBuilder: (ctx) => [
                      PopupMenuItem(
                          value: 'send',
                          enabled: _clipboardIn,
                          child: Text(strings.sendLocalBuffer,
                              style: const TextStyle(color: Colors.white))),
                      PopupMenuItem(
                          value: 'get',
                          enabled: _clipboardOut,
                          child: Text(strings.readRemoteBuffer,
                              style: const TextStyle(color: Colors.white))),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                          value: 'toggle_auto',
                          enabled: _clipboardIn,
                          child: Row(
                            children: [
                              Icon(
                                _autoSyncClipboard
                                    ? Icons.check_box
                                    : Icons.check_box_outline_blank,
                                size: 18,
                                color: _autoSyncClipboard
                                    ? const Color(0xFF10B981)
                                    : Colors.white54,
                              ),
                              const SizedBox(width: 8),
                              Flexible(child: Text(
                                _autoSyncClipboard
                                    ? strings.clipboardAutoSyncEnabled
                                    : strings.clipboardAutoSyncDisabled,
                                style: TextStyle(
                                  color: _autoSyncClipboard
                                      ? const Color(0xFF10B981)
                                      : Colors.white70,
                                ),
                              )),
                            ],
                          )),
                    ],
                    onSelected: (val) {
                      if (val == 'send') _sendLocalClipboardToRemote();
                      if (val == 'get') _requestRemoteClipboard();
                      if (val == 'toggle_auto') {
                        setState(() {
                          _autoSyncClipboard = !_autoSyncClipboard;
                        });
                        if (_autoSyncClipboard) {
                          _startClipboardWatcher();
                          _syncLocalClipboardNow();
                        } else {
                          _clipboardWatcherTimer?.cancel();
                          _clipboardWatcherTimer = null;
                        }
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(_autoSyncClipboard
                                ? strings.clipboardAutoSyncNoticeOn
                                : strings.clipboardAutoSyncNoticeOff),
                            duration: const Duration(seconds: 1),
                          ),
                        );
                      }
                    },
                  ),

                  // Снимок экрана удаленного ПК (B3.6)
                  IconButton(
                    icon: const Icon(Icons.camera_alt_outlined,
                        color: Color(0xFF38BDF8), size: 18),
                    tooltip: strings.consoleScreenshotTooltip,
                    onPressed: _frameReady ? _takeScreenshot : null,
                  ),

                  // Чат с пользователем (скрыт только для владельца консоли ПК без SOS)
                  if (!isOwner || widget.sessionData['session_kind'] == 'sos' || widget.isLink)
                    IconButton(
                      icon: Badge(
                        isLabelVisible: _unreadChatCount > 0,
                        label: Text('$_unreadChatCount'),
                        child: const Icon(Icons.chat_bubble_outline,
                            color: Color(0xFF38BDF8), size: 20),
                      ),
                      tooltip: strings.chatWithUserTooltip,
                      onPressed: _showOperatorChatModal,
                    ),

                  // Бейджи телеметрии (CPU, Диск)
                  if (_cpuPercent > 0 || _diskPercent > 0)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 3),
                          decoration: BoxDecoration(
                            color: _cpuWarning
                                ? const Color(0xFFEF4444).withValues(alpha: 0.2)
                                : const Color(0xFF334155),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                                color: _cpuWarning
                                    ? const Color(0xFFEF4444)
                                    : const Color(0xFF475569)),
                          ),
                          child: Text(
                            '⚡ CPU: $_cpuPercent%',
                            style: TextStyle(
                              color: _cpuWarning
                                  ? const Color(0xFFEF4444)
                                  : Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 3),
                          decoration: BoxDecoration(
                            color: _diskWarning
                                ? const Color(0xFFEF4444).withValues(alpha: 0.2)
                                : const Color(0xFF334155),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                                color: _diskWarning
                                    ? const Color(0xFFEF4444)
                                    : const Color(0xFF475569)),
                          ),
                          child: Text(
                            '💾 $_diskFreeGb ${strings.gbUnit} ($_diskPercent%)',
                            style: TextStyle(
                              color: _diskWarning
                                  ? const Color(0xFFEF4444)
                                  : Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),

                  // Индикатор транспорта (A3.2): DataChannel (P2P) vs WS (Релей)
                  if (_isConnected)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Tooltip(
                        message: _isDataChannelActive
                            ? (strings.isRu
                                ? 'Канал управления: DataChannel (WebRTC)'
                                : 'Control channel: DataChannel (WebRTC)')
                            : (widget.isLink
                                ? (strings.isRu
                                    ? 'Канал управления: DataChannel недоступен'
                                    : 'Control channel: DataChannel unavailable')
                                : (strings.isRu
                                    ? 'Канал управления: WebSocket (через сервер)'
                                    : 'Control channel: WebSocket (relayed)')),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 3),
                          decoration: BoxDecoration(
                            color: _isDataChannelActive
                                ? const Color(0xFF065F46)
                                : const Color(0xFF78350F),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                              color: _isDataChannelActive
                                  ? const Color(0xFF10B981)
                                  : const Color(0xFFF59E0B),
                            ),
                          ),
                          child: Text(
                            _isDataChannelActive
                                ? 'DC'
                                : (widget.isLink ? 'NO DC' : 'WS'),
                            style: TextStyle(
                              color: _isDataChannelActive
                                  ? const Color(0xFF34D399)
                                  : const Color(0xFFFBBF24),
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                    ),

                  // A-1 (аудит 2026-10-12): индикатор недоступности ввода.
                  // Команды управления исполняются принимающей стороной
                  // только из DTLS DataChannel; без P2P-канала ввод
                  // физически не работает — честно показываем это.
                  if ((_isConnected || _signalReady) && _isInputUnavailable)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Tooltip(
                        message: strings.isRu
                            ? 'Удалённый ввод недоступен: нет WebRTC DataChannel. Просмотр и чат работают.'
                            : 'Remote input unavailable: no WebRTC DataChannel. Viewing and chat still work.',
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF7F1D1D),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: const Color(0xFFEF4444)),
                          ),
                          child: Text(
                            strings.isRu ? 'ВВОД НЕДОСТУПЕН' : 'NO INPUT',
                            style: const TextStyle(
                              color: Color(0xFFFCA5A5),
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                    ),

                  // Статистика соединения (B3.7)
                  IconButton(
                    icon: const Icon(Icons.speed,
                        color: Color(0xFF38BDF8), size: 18),
                    tooltip: strings.connectionStats,
                    onPressed: _isConnected ? _showConnectionStatsDialog : null,
                  ),

                  // Переключатель управления / просмотра
                  IconButton(
                    icon: Icon(
                      _isControlEnabled
                          ? Icons.sports_esports
                          : Icons.visibility,
                      color: _isViewOnlySession
                          ? const Color(0xFF64748B)
                          : (_isControlEnabled
                              ? const Color(0xFF10B981)
                              : const Color(0xFF94A3B8)),
                      size: 20,
                    ),
                    tooltip: _isViewOnlySession
                        ? (strings.isRu
                            ? 'Режим только просмотр (управление запрещено)'
                            : 'View-only mode (control disabled)')
                        : (_isControlEnabled
                            ? strings.controlEnabledTooltip
                            : strings.controlDisabledTooltip),
                    onPressed: _isViewOnlySession
                        ? null
                        : () {
                            final next = !_isControlEnabled;
                            if (!next) {
                              _manualClipboardRequest?.cancel();
                              _display.restore();
                              if (_isInputBlocked || _requestedBlock != null) {
                                _requestInputBlock(false);
                              }
                              _releaseAllPressedInputs();
                            }
                            setState(() => _isControlEnabled = next);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(_isControlEnabled
                                    ? strings.controlEnabledNotice
                                    : strings.controlDisabledNotice),
                                duration: const Duration(milliseconds: 800),
                              ),
                            );
                          },
                  ),

                  // Ввод текста на удаленный ПК
                  IconButton(
                    icon: const Icon(Icons.keyboard_alt_outlined,
                        color: Color(0xFF38BDF8), size: 20),
                    tooltip: strings.enterTextTooltip,
                    onPressed: _controlReady ? _showTextInputDialog : null,
                  ),

                  // Режим клика мыши (ЛКМ / ПКМ)
                  IconButton(
                    icon: Icon(
                      _mouseClickMode == MouseClickMode.right
                          ? Icons.mouse
                          : Icons.touch_app,
                      color: _mouseClickMode == MouseClickMode.right
                          ? const Color(0xFFF59E0B)
                          : const Color(0xFF94A3B8),
                      size: 18,
                    ),
                    tooltip: _mouseClickMode == MouseClickMode.right
                        ? strings.rightClickModeTooltip
                        : strings.leftClickModeTooltip,
                    onPressed: () {
                      setState(() {
                        _mouseClickMode = _mouseClickMode == MouseClickMode.left
                            ? MouseClickMode.right
                            : MouseClickMode.left;
                      });
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(_mouseClickMode == MouseClickMode.right
                              ? strings.rightClickNotice
                              : strings.leftClickNotice),
                          duration: const Duration(milliseconds: 800),
                        ),
                      );
                    },
                  ),

                  // Кнопка запроса экрана в режиме чата
                  if (_isChatOnly)
                    ElevatedButton.icon(
                      onPressed: _requestingScreen ? null : _requestScreenAccess,
                      icon: const Icon(Icons.desktop_windows, size: 14),
                      label: Text(strings.requestScreen2fa,
                          style: const TextStyle(
                              fontSize: 11, fontWeight: FontWeight.bold)),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0284C7),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),

                  // Файлы (B1.1)
                  IconButton(
                    icon: Badge(
                      isLabelVisible: _isSendingFile,
                      smallSize: 8,
                      child: const Icon(Icons.folder_outlined,
                          color: Color(0xFF38BDF8), size: 20),
                    ),
                    tooltip: _filesAllowed
                        ? strings.fileManagerTitle
                        : (strings.isRu ? 'Передача файлов запрещена' : 'File transfer disabled'),
                    onPressed: _canManageFiles ? _openFileManagerDialog : null,
                  ),

                  // Перезагрузка удаленного ПК (B3.4)
                  IconButton(
                    icon: const Icon(Icons.restart_alt,
                        color: Color(0xFFF59E0B), size: 20),
                    tooltip: strings.consoleRebootTooltip,
                    onPressed: (_controlReady && !_isViewOnlySession)
                        ? _confirmReboot
                        : null,
                  ),

                  // Кнопка завершения сеанса
                  ElevatedButton.icon(
                    onPressed: _endSession,
                    icon: const Icon(Icons.call_end, size: 14),
                    label: Text(strings.endSession,
                        style: const TextStyle(
                            fontSize: 11, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFEF4444),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ],
              ),
            ),
          ),

          if (_display.visible)
            LinkDisplayNotice(controller: _display, ru: strings.isRu),

          // Карточка с контрольным числом (если сеанс ожидает подтверждения).
          if (!_isConnected && !_isChatOnly && _currentNumberMatch != null)
            Container(
              margin: const EdgeInsets.all(16),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFF38BDF8), width: 2),
              ),
              child: Column(
                children: [
                  Text(
                    strings.numberMatchForClient,
                    style:
                        const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0F172A),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      _currentNumberMatch!,
                      style: const TextStyle(
                        color: Color(0xFF38BDF8),
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 4,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    strings.numberMatchHintClient,
                    style:
                        const TextStyle(color: Color(0xFF64748B), fontSize: 11),
                  ),
                ],
              ),
            ),

          // Область удаленного экрана
          Expanded(
            child: Focus(
              focusNode: _keyboardFocus,
              autofocus: true,
              onFocusChange: (hasFocus) {
                if (!hasFocus) {
                  _releaseAllPressedInputs();
                }
              },
              onKeyEvent: (node, event) {
                if (!_controlReady) return KeyEventResult.ignored;
                _forwardKey(event, HardwareKeyboard.instance.isControlPressed ||
                    HardwareKeyboard.instance.isMetaPressed);
                return KeyEventResult.handled;
              },
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerHover: (ev) => _sendPointerEvent('move', ev, 0),
                onPointerMove: (ev) {
                  if (_activeTouches.contains(ev.pointer)) {
                    final down = _pendingTouch;
                    if (down?.pointer == ev.pointer) {
                      if ((ev.position - down!.position).distance <= 15) return;
                      _pendingTouch = null;
                      _touchLongPressTimer?.cancel();
                      if (_zoomMode != OperatorZoomMode.fit || !_controlReady) return;
                      // A one-finger drag in fit mode starts at the original touch.
                      final button = pointerDownButton(
                          down.buttons, _mouseClickMode == MouseClickMode.right);
                      _pointerDownButtons[ev.pointer] = button;
                      _sendPointerEvent('mouse_down', down, button);
                    }
                    if (!_pointerDownButtons.containsKey(ev.pointer)) return;
                  }
                  _sendPointerEvent('move', ev, 0);
                },
                onPointerDown: (ev) {
                  if (!_controlReady || !_frameReady) return;
                  _keyboardFocus.requestFocus();
                  if (_mobileLayout &&
                      (ev.kind == ui.PointerDeviceKind.touch ||
                          ev.kind == ui.PointerDeviceKind.stylus)) {
                    _activeTouches.add(ev.pointer);
                    _pendingTouch = null;
                    _touchLongPressTimer?.cancel();
                    if (_activeTouches.length > 1 || _isOutsideVideo(ev.position)) return;
                    // Delay the remote click until this is known to be a tap,
                    // rather than the beginning of a pan or pinch.
                    _pendingTouch = ev;
                    _touchLongPressTimer =
                        Timer(const Duration(milliseconds: 500), () {
                      if (!mounted || !_controlReady || _pendingTouch != ev) return;
                      _pendingTouch = null;
                      HapticFeedback.selectionClick();
                      _pointerDownButtons[ev.pointer] = 2;
                      _sendPointerEvent('mouse_down', ev, 2);
                    });
                    return;
                  }
                  if (_isOutsideVideo(ev.position)) return;
                  _syncLocalClipboardNow();
                  final btn = pointerDownButton(
                      ev.buttons, _mouseClickMode == MouseClickMode.right);
                  _pointerDownButtons[ev.pointer] = btn;
                  _sendPointerEvent('mouse_down', ev, btn);
                },
                onPointerUp: (ev) {
                  _activeTouches.remove(ev.pointer);
                  final down = _pendingTouch;
                  if (down != null && down.pointer == ev.pointer) {
                    _touchLongPressTimer?.cancel();
                    _pendingTouch = null;
                    if (!_controlReady || !_frameReady || _isOutsideVideo(ev.position)) return;
                    _syncLocalClipboardNow();
                    final button = pointerDownButton(
                        down.buttons, _mouseClickMode == MouseClickMode.right);
                    _pointerDownButtons[ev.pointer] = button;
                    _sendPointerEvent('mouse_down', down, button);
                  }
                  final btn = _pointerDownButtons.remove(ev.pointer);
                  if (btn == null || !_controlReady) return;
                  _sendPointerEvent('mouse_up', ev, btn);
                  if (_mouseClickMode == MouseClickMode.right) {
                    setState(() => _mouseClickMode = MouseClickMode.left);
                  }
                },
                onPointerCancel: (ev) {
                  _activeTouches.remove(ev.pointer);
                  if (_pendingTouch?.pointer == ev.pointer) {
                    _touchLongPressTimer?.cancel();
                    _pendingTouch = null;
                  }
                  final btn = _pointerDownButtons.remove(ev.pointer);
                  if (btn != null && _controlReady) {
                    _sendPointerEvent('mouse_up', ev, btn);
                  }
                },
                onPointerPanZoomUpdate: (ev) {
                  if (!_controlReady) {
                    _logConnection('operator.action.blocked', fields: {
                      'reason': 'control_unavailable',
                      'result': 'blocked'
                    });
                    return;
                  }
                  if (_zoomMode != OperatorZoomMode.zoomIn &&
                      ev.panDelta.dy != 0) {
                    _sendDataMessage(
                        {'type': 'wheel', 'deltaY': -ev.panDelta.dy});
                  }
                },
                onPointerSignal: (signal) {
                  if (!_controlReady) {
                    _logConnection('operator.action.blocked', fields: {
                      'reason': 'control_unavailable',
                      'result': 'blocked'
                    });
                    return;
                  }
                  if (signal is PointerScrollEvent) {
                    _sendDataMessage(
                        {'type': 'wheel', 'deltaY': signal.scrollDelta.dy});
                  }
                },
                child: Center(
                  child: _isChatOnly
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(20),
                              decoration: BoxDecoration(
                                color: const Color(0xFF0284C7)
                                    .withValues(alpha: 0.15),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(Icons.chat_outlined,
                                  size: 48, color: Color(0xFF38BDF8)),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              strings.chatModeTitle,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 8),
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 32),
                              child: Text(
                                strings.chatModeDesc,
                                style: const TextStyle(
                                    color: Color(0xFF94A3B8), fontSize: 13),
                                textAlign: TextAlign.center,
                              ),
                            ),
                            const SizedBox(height: 24),
                            ElevatedButton.icon(
                              onPressed: _requestingScreen ? null : _requestScreenAccess,
                              icon: const Icon(Icons.desktop_windows, size: 18),
                              label: Text(strings.requestScreenAccessBtn,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold)),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF0284C7),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 24, vertical: 14),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12)),
                              ),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: _showOperatorChatModal,
                              icon: const Icon(Icons.chat_bubble_outline,
                                  size: 16),
                              label: Text(_chatMessages.isEmpty
                                  ? strings.openChatWindowBtn
                                  : '💬 ${strings.chatTitle} (${_chatMessages.length})'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: const Color(0xFF38BDF8),
                                side:
                                    const BorderSide(color: Color(0xFF0284C7)),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 18, vertical: 12),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10)),
                              ),
                            ),
                          ],
                        )
                      : _hasTerminationError
                          ? Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 56,
                                    height: 56,
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFEF4444)
                                          .withValues(alpha: 0.15),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(
                                        Icons.error_outline_rounded,
                                        size: 32,
                                        color: Color(0xFFEF4444)),
                                  ),
                                  const SizedBox(height: 16),
                                  Text(
                                    strings.isRu
                                        ? 'Не удалось подключиться'
                                        : 'Connection failed',
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    _terminationNotice(strings,
                                        _terminationErrorReason ?? _statusKey),
                                    style: const TextStyle(
                                        color: Color(0xFFCBD5E1), fontSize: 13),
                                    textAlign: TextAlign.center,
                                  ),
                                  const SizedBox(height: 20),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      ElevatedButton.icon(
                                        onPressed: _retryAfterTermination,
                                        icon: const Icon(Icons.refresh_rounded,
                                            size: 16),
                                        label: Text(strings.retry),
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor:
                                              const Color(0xFF0284C7),
                                          foregroundColor: Colors.white,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 18, vertical: 12),
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10)),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      OutlinedButton(
                                        onPressed: () =>
                                            Navigator.of(context).pop(),
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor:
                                              const Color(0xFF94A3B8),
                                          side: const BorderSide(
                                              color: Color(0xFF334155)),
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 18, vertical: 12),
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10)),
                                        ),
                                        child: Text(strings.close),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            )
                          : _remoteRenderer.srcObject == null
                              ? Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const CircularProgressIndicator(
                                        color: Color(0xFF38BDF8)),
                                    const SizedBox(height: 16),
                                    Text(
                                      _getStatusText(strings),
                                      style: const TextStyle(
                                          color: Color(0xFF94A3B8),
                                          fontSize: 14),
                                      textAlign: TextAlign.center,
                                    ),
                                    // Ш3: повтор зависшей стадии подключения
                                    if (_stageRetryActive) ...[
                                      const SizedBox(height: 16),
                                      ElevatedButton.icon(
                                        onPressed: _retryConnectionStage,
                                        icon:
                                            const Icon(Icons.refresh, size: 16),
                                        label: Text(strings.retry),
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor:
                                              const Color(0xFF0284C7),
                                          foregroundColor: Colors.white,
                                        ),
                                      ),
                                    ],
                                  ],
                                )
                              : _statusKey == 'no_first_frame'
                                  // Ш3: трек есть, кадра нет — вместо чёрного экрана
                                  // понятная ошибка и повтор
                                  ? Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(Icons.videocam_off_outlined,
                                            size: 48, color: Color(0xFFF59E0B)),
                                        const SizedBox(height: 16),
                                        Text(
                                          _getStatusText(strings),
                                          style: const TextStyle(
                                              color: Color(0xFF94A3B8),
                                              fontSize: 14),
                                          textAlign: TextAlign.center,
                                        ),
                                        const SizedBox(height: 16),
                                        ElevatedButton.icon(
                                          onPressed: _retryConnectionStage,
                                          icon: const Icon(Icons.refresh,
                                              size: 16),
                                          label: Text(strings.retry),
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor:
                                                const Color(0xFF0284C7),
                                            foregroundColor: Colors.white,
                                          ),
                                        ),
                                      ],
                                    )
                                  : Stack(
                                      children: [
                                        Positioned.fill(
                                          child: InteractiveViewer(
                                            transformationController:
                                                _videoTransform,
                                            panEnabled: _zoomMode !=
                                                OperatorZoomMode.fit,
                                            scaleEnabled: _zoomMode ==
                                                OperatorZoomMode.zoomIn,
                                            minScale: 1.0,
                                            maxScale: 8.0,
                                            onInteractionEnd: (_) {
                                              _zoomScale = _videoTransform.value
                                                  .getMaxScaleOnAxis();
                                            },
                                            child: MouseRegion(
                                              cursor: SystemMouseCursors.basic,
                                              child: RepaintBoundary(
                                                key: _screenshotBoundaryKey,
                                                child: Container(
                                                  key: _videoKey,
                                                  child: RTCVideoView(
                                                    _remoteRenderer,
                                                    key: ValueKey(
                                                        'rtc_video_${_selectedScreenId ?? "0"}_$_videoViewKeyEpoch'),
                                                    objectFit: RTCVideoViewObjectFit
                                                        .RTCVideoViewObjectFitContain,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        // Кнопка вызова скрытой панели управления на Android/iOS
                                        if (_mobileLayout &&
                                            !_isMobileToolbarVisible)
                                          Positioned(
                                            top: MediaQuery.paddingOf(context).top + 8,
                                            right: (_isViewOnlySession ||
                                                    !_isControlEnabled)
                                                ? 140
                                                : 10,
                                            child: Material(
                                              color: Colors.transparent,
                                              child: InkWell(
                                                onTap: () => setState(() =>
                                                    _isMobileToolbarVisible =
                                                        true),
                                                borderRadius:
                                                    BorderRadius.circular(20),
                                                child: Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                      horizontal: 10,
                                                      vertical: 6),
                                                  decoration: BoxDecoration(
                                                    color: const Color(
                                                        0xCC0F172A),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            20),
                                                    border: Border.all(
                                                        color: const Color(
                                                            0xFF38BDF8)),
                                                  ),
                                                  child: const Row(
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      Icon(Icons.tune,
                                                          color: Color(
                                                              0xFF38BDF8),
                                                          size: 14),
                                                      SizedBox(width: 4),
                                                      Icon(
                                                          Icons
                                                              .keyboard_arrow_down,
                                                          color: Colors.white,
                                                          size: 14),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        // Бейдж «только просмотр» (A3.3)
                                        if (_isViewOnlySession ||
                                            !_isControlEnabled)
                                          Positioned(
                                            top: 10,
                                            right: 10,
                                            child: IgnorePointer(
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                        horizontal: 10,
                                                        vertical: 4),
                                                decoration: BoxDecoration(
                                                  color:
                                                      const Color(0xCC0F172A),
                                                  borderRadius:
                                                      BorderRadius.circular(6),
                                                  border: Border.all(
                                                      color: const Color(
                                                          0xFFF59E0B)),
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    const Icon(Icons.visibility,
                                                        size: 14,
                                                        color:
                                                            Color(0xFFF59E0B)),
                                                    const SizedBox(width: 6),
                                                    Text(
                                                      strings.isRu
                                                          ? 'Только просмотр'
                                                          : 'View Only',
                                                      style: const TextStyle(
                                                        color:
                                                            Color(0xFFF59E0B),
                                                        fontSize: 11,
                                                        fontWeight:
                                                            FontWeight.bold,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        // Баннер недоступности канала управления (A3.1)
                                        if (_transportErrorBannerVisible)
                                          Positioned(
                                            top: 10,
                                            left: 10,
                                            child: Container(
                                              constraints: BoxConstraints(
                                                maxWidth: MediaQuery.sizeOf(context).width - 20,
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 6),
                                              decoration: BoxDecoration(
                                                color: const Color(0xEE7F1D1D),
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                                border: Border.all(
                                                    color: const Color(
                                                        0xFFEF4444)),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  const Icon(
                                                      Icons
                                                          .warning_amber_rounded,
                                                      size: 16,
                                                      color: Colors.white),
                                                  const SizedBox(width: 8),
                                                  Flexible(child: Text(
                                                    strings.isRu
                                                        ? 'Канал управления не отвечает'
                                                        : 'Control channel unreachable',
                                                    style: const TextStyle(
                                                        color: Colors.white,
                                                        fontSize: 11,
                                                        fontWeight:
                                                            FontWeight.bold),
                                                  )),
                                                  const SizedBox(width: 10),
                                                  GestureDetector(
                                                    onTap: () {
                                                      if (widget.isLink) {
                                                        _triggerIceRestart();
                                                        return;
                                                      }
                                                      setState(() {
                                                        _dataMessageErrorCount =
                                                            0;
                                                        _transportErrorBannerVisible =
                                                            false;
                                                      });
                                                      _sendWsSignal(
                                                          {'type': 'ping'});
                                                    },
                                                    child: Text(
                                                      strings.isRu
                                                          ? 'Повторить'
                                                          : 'Retry',
                                                      style: const TextStyle(
                                                        color:
                                                            Color(0xFFFDE047),
                                                        fontSize: 11,
                                                        fontWeight:
                                                            FontWeight.bold,
                                                        decoration:
                                                            TextDecoration
                                                                .underline,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                ),
              ),
            ),
          ),

        ],
      ),
      // Reserve space below the video so command notices don't cover controls.
      bottomNavigationBar: !_controlReady ? null : _mobileLayout
          ? _buildMobileBottomBar(context, strings, isOwner)
          : Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: const BoxDecoration(
                  color: Color(0xFF1E293B),
                  border: Border(top: BorderSide(color: Color(0xFF334155))),
                ),
              child: SafeArea(
                top: false,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    TextButton.icon(
                      onPressed: () {
                        setState(() {
                          _mouseClickMode =
                              _mouseClickMode == MouseClickMode.left
                                  ? MouseClickMode.right
                                  : MouseClickMode.left;
                        });
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                                _mouseClickMode == MouseClickMode.right
                                    ? strings.rightClickNotice
                                    : strings.leftClickNotice),
                            duration: const Duration(milliseconds: 700),
                          ),
                        );
                      },
                      icon: Icon(
                        _mouseClickMode == MouseClickMode.right
                            ? Icons.mouse
                            : Icons.touch_app,
                        size: 16,
                        color: _mouseClickMode == MouseClickMode.right
                            ? const Color(0xFFF59E0B)
                            : const Color(0xFF38BDF8),
                      ),
                      label: Text(
                        _mouseClickMode == MouseClickMode.right
                            ? strings.rightClickModeShort
                            : strings.leftClickModeShort,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: _mouseClickMode == MouseClickMode.right
                              ? const Color(0xFFF59E0B)
                              : Colors.white,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () =>
                          _sendDataMessage({'type': 'wheel', 'deltaY': -180}),
                      icon: const Icon(Icons.arrow_upward,
                          size: 14, color: Color(0xFF38BDF8)),
                      label: Text(strings.scrollUp,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white)),
                    ),
                    TextButton.icon(
                      onPressed: () =>
                          _sendDataMessage({'type': 'wheel', 'deltaY': 180}),
                      icon: const Icon(Icons.arrow_downward,
                          size: 14, color: Color(0xFF38BDF8)),
                      label: Text(strings.scrollDown,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white)),
                    ),
                    TextButton.icon(
                      onPressed: _controlReady ? _showTextInputDialog : null,
                      icon: const Icon(Icons.keyboard_alt_outlined,
                          size: 16, color: Color(0xFF38BDF8)),
                      label: Text(strings.enterTextBtn,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white)),
                    ),
                    if (!isOwner || widget.sessionData['session_kind'] == 'sos' || widget.isLink)
                      TextButton.icon(
                        onPressed: _showOperatorChatModal,
                        icon: Badge(
                          isLabelVisible: _unreadChatCount > 0,
                          label: Text('$_unreadChatCount'),
                          child: const Icon(Icons.chat_bubble_outline,
                              size: 16, color: Color(0xFF38BDF8)),
                        ),
                        label: Text(
                          _unreadChatCount > 0
                              ? '${strings.chatTitle} ($_unreadChatCount)'
                              : strings.chatTitle,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white),
                        ),
                      ),
                  ],
                ),
              ),
            ),
    );
  }
}
