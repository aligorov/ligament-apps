import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import '../api/client.dart' show ApiException;
import '../models/call_recording.dart';
import 'alert_service.dart';
import 'call_audio_route_service.dart';
import 'call_kit_service.dart';
import 'call_sound_player.dart';
import 'chat_service.dart';
import 'debug_log_service.dart';

enum CallStatus {
  idle,
  calling,
  ringing,
  incoming,
  connected,
  offline,
  ended,
}

enum CallDisplayMode {
  hidden,
  fullscreen,
  pip,
}

enum RecordingAudio { off, connecting, unconfirmed, sending, retrying, unavailable }

// A first direct offer with a UDP route need not wait for a slow STUN
// server. Preserve the complete candidate window for TURN and retries.
bool canOfferRecorderEarly(
    List<Map<String, dynamic>> servers, String sdp, int retries) {
  if (retries != 0) return false;
  for (final server in servers) {
    final urls = server['urls'] ?? server['url'];
    for (final url in urls is List ? urls : [urls]) {
      final value = url.toString().trim().toLowerCase();
      if (value.startsWith('turn:') || value.startsWith('turns:')) return false;
    }
  }
  return RegExp(r'^a=candidate:\S+ 1 udp .+ typ (host|srflx)\b',
          multiLine: true, caseSensitive: false)
      .hasMatch(sdp);
}

int? recordingBytesSent(Iterable<StatsReport> reports, {String kind = 'audio'}) {
  int? total;
  for (final report in reports) {
    final values = report.values;
    if (report.type != 'outbound-rtp' ||
        (values['kind'] ?? values['mediaType']) != kind) {
      continue;
    }
    final bytes = int.tryParse(values['bytesSent'].toString());
    if (bytes != null && bytes >= 0) total = (total ?? 0) + bytes;
  }
  return total;
}

enum RecordingIssue {
  incompatible('Для записи обновите Ligament Chat и Core на сервере'),
  disabled('Запись звонков отключена администратором'),
  unavailable('Сервер записи недоступен'),
  unauthorized('Для записи войдите в Ligament заново'),
  denied('Сервер отклонил доступ к записи звонка'),
  inactive('Сервер не подтвердил активную запись этого звонка');

  final String message;
  const RecordingIssue(this.message);

  static RecordingIssue? fromError(Object error) {
    if (error is! ApiException) return null;
    if (error.statusCode == 405 || error.code == 'chat_recording_unsupported') {
      return RecordingIssue.incompatible;
    }
    return switch (error.code) {
      'recording_disabled' => RecordingIssue.disabled,
      'link_recorder_unavailable' => RecordingIssue.unavailable,
      'recording_unavailable' || 'call_not_found' || 'recording_cancelled' ||
      'call_not_active' || 'call_already_ended' => RecordingIssue.inactive,
      _ => switch (error.statusCode) {
        401 => RecordingIssue.unauthorized,
        403 => RecordingIssue.denied,
        404 || 409 || 410 => RecordingIssue.inactive,
        _ => null,
      },
    };
  }
}

/// Глобальный менеджер сессии вызова (Audio/Video WebRTC).
/// Обеспечивает непрерывность звонка при смене экранов и переход в PiP.
class CallSessionManager extends ChangeNotifier {
  static final CallSessionManager instance = CallSessionManager._();

  CallSessionManager._() {
    AlertService.instance.onAcceptCall = () {
      acceptIncomingCall();
    };
    AlertService.instance.onDeclineCall = () {
      rejectIncomingCall();
    };

    CallKitService.instance.onCallAccepted = (uuid) {
      if (uuid.isNotEmpty && uuid.toLowerCase() != _currentCallId.toLowerCase()) return;
      acceptIncomingCall();
    };
    CallKitService.instance.onCallEnded = (uuid) {
      if (uuid.isNotEmpty && uuid.toLowerCase() != _currentCallId.toLowerCase()) return;
      if (_status == CallStatus.incoming) {
        rejectIncomingCall();
      } else if (_status != CallStatus.idle) {
        endCall(notifyPeer: true);
      }
    };
    CallKitService.instance.onCallMuted = (muted) {
      if (_isMuted != muted) {
        toggleMute();
      }
    };
    CallKitService.instance.onAudioRouteChanged = (isSpeaker) {
      _audioRoute.updateSpeakerFromNative(isSpeaker);
      notifyListeners();
    };
    CallKitService.instance.onAudioSessionActivated = () {
      if (_status != CallStatus.idle) {
        unawaited(_audioRoute.configureSession(isVideo: _isVideo));
        unawaited(_audioRoute.applyRouting(isVideo: _isVideo, forceSpeaker: _audioRoute.isSpeaker));
        _enableAudioTracks();
      }
    };
  }
  factory CallSessionManager() => instance;

  String _currentCallId = '';
  // Legacy offers may only have a locally generated CallKit UUID.
  String _signalingCallId = '';
  bool _callKitReported = false;
  bool _isAcceptingCall = false;
  String get currentCallId => _currentCallId;

  String _generateCallId() {
    final rnd = math.Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // v4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // RFC 4122
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20, 32)}';
  }

  CallStatus _status = CallStatus.idle;
  CallDisplayMode _displayMode = CallDisplayMode.hidden;
  String _chatId = '';
  String _chatTitle = '';
  String _targetUserId = '';
  String _callerName = '';
  bool _isVideo = false;
  bool _isMuted = false;
  bool _isCameraOff = false;
  bool _isScreenSharing = false;
  int _durationSeconds = 0;
  Timer? _callTimer;
  Timer? _ringTimeout;
  Timer? _reconnectTimer;

  final CallAudioRouteService _audioRoute = CallAudioRouteService.instance;
  final CallSoundPlayer _sound = CallSoundPlayer.instance;

  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  MediaStream? _screenStream;
  MediaStreamTrack? _cameraVideoTrack;
  String? _selectedAudioDeviceId;
  String? _selectedVideoDeviceId;
  final List<RTCIceCandidate> _remoteIceCandidateQueue = [];
  bool _remoteDescriptionSet = false;
  String _pendingOfferSdp = '';

  RTCVideoRenderer? _localRenderer;
  RTCVideoRenderer? _remoteRenderer;
  Future<void>? _initializingRenderers;

  bool _pendingAcceptOnOffer = false;
  String _localSdp = '';
  String _remoteSdp = '';
  String get localSdp => _localSdp;
  String get remoteSdp => _remoteSdp;

  @visibleForTesting
  void setSdpForTesting({required String local, required String remote}) {
    _localSdp = local;
    _remoteSdp = remote;
  }

  /// Набор из 64 легко различимых эмодзи для E2E верификации безопасности (SAS fingerprint, 24-бит энтропии)
  static const List<String> fingerprintEmojiPalette = [
    '🐱', '🐶', '🦊', '🐼', '🐨', '🦁', '🐸', '🐙',
    '🦋', '🐢', '🐬', '🐳', '🦉', '🦅', '🐝', '🐞',
    '🚀', '✈️', '🚢', '🚂', '🚲', '⛵', '🛸', '🚁',
    '🍕', '🍔', '🍓', '🍉', '🍋', '🍒', '🥑', '🥐',
    '☕', '🍵', '🧁', '🍩', '🍫', '🍿', '🍯', '🍎',
    '🎸', '🎹', '🥁', '🎺', '🎨', '🎬', '🎮', '🎲',
    '🌟', '🌙', '☀️', '🌈', '🔥', '⚡', '❄️', '🌊',
    '💎', '🏆', '🎯', '🔔', '🔑', '🔒', '🧭', '🍀',
  ];

  static String? extractDtlsFingerprint(String sdp) {
    if (sdp.isEmpty) return null;
    final match = RegExp(
      r'a=fingerprint:\s*sha-256\s+([0-9a-fA-F:]+)',
      caseSensitive: false,
    ).firstMatch(sdp);
    return match?.group(1)?.trim();
  }

  /// Возвращает 4 эмодзи-верификатора соединения на основе SHA-256 хэша взаимных DTLS-фингерпринтов
  List<String> get callFingerprintEmojis {
    final localFp = extractDtlsFingerprint(_localSdp);
    final remoteFp = extractDtlsFingerprint(_remoteSdp);
    if (localFp == null || remoteFp == null) return const [];

    final sorted = [localFp.toLowerCase(), remoteFp.toLowerCase()]..sort();
    final combined = '${sorted[0]}:${sorted[1]}';
    final hashBytes = sha256.convert(utf8.encode(combined)).bytes;

    return [
      fingerprintEmojiPalette[hashBytes[0] % fingerprintEmojiPalette.length],
      fingerprintEmojiPalette[hashBytes[1] % fingerprintEmojiPalette.length],
      fingerprintEmojiPalette[hashBytes[2] % fingerprintEmojiPalette.length],
      fingerprintEmojiPalette[hashBytes[3] % fingerprintEmojiPalette.length],
    ];
  }

  final List<Map<String, dynamic>> _outgoingCandidateBatch = [];
  Timer? _candidateBatchTimer;
  bool _isRestartingIce = false;

  void _queueOutgoingCandidate(RTCIceCandidate candidate) {
    if (candidate.candidate == null || _targetUserId.isEmpty) return;
    _outgoingCandidateBatch.add({
      'candidate': candidate.candidate,
      'sdpMid': candidate.sdpMid,
      'sdpMLineIndex': candidate.sdpMLineIndex,
    });
    _candidateBatchTimer?.cancel();
    _candidateBatchTimer = Timer(const Duration(milliseconds: 60), _flushOutgoingCandidates);
  }

  void _flushOutgoingCandidates() {
    _candidateBatchTimer?.cancel();
    _candidateBatchTimer = null;
    if (_outgoingCandidateBatch.isEmpty || _targetUserId.isEmpty) return;

    final candidates = List<Map<String, dynamic>>.from(_outgoingCandidateBatch);
    _outgoingCandidateBatch.clear();

    if (candidates.length == 1) {
      _sendCurrentSignal({
        'type': 'candidate',
        'candidate': candidates[0],
      });
    } else {
      _sendCurrentSignal({
        'type': 'candidates',
        'candidates': candidates,
      });
    }
  }

  /// Оптимизация параметров кодека Opus в SDP (In-band Forward Error Correction и DTX)
  /// для устойчивости к потерям пакетов до 25% в нестабильных мобильных сетях.
  static String optimizeOpusSdp(String sdp) {
    if (sdp.isEmpty) return sdp;

    // Находим payload type кодека Opus в SDP (по умолчанию 111)
    final opusPtMatches = RegExp(r'a=rtpmap:(\d+)\s+opus/48000', caseSensitive: false).allMatches(sdp);
    final opusPts = opusPtMatches.map((m) => m.group(1)!).toSet();

    return sdp.replaceAllMapped(
      RegExp(r'(a=fmtp:(\d+)\s+)(.*?)(?=\r\n|\n|$)', caseSensitive: false),
      (match) {
        final prefix = match.group(1)!;
        final pt = match.group(2)!;
        final params = match.group(3)!;

        final isOpus = opusPts.contains(pt) ||
            (opusPts.isEmpty && (params.contains('useinbandfec') || params.contains('minptime')));
        if (!isOpus) return match.group(0)!;

        var updated = params;

        // 1. useinbandfec=1
        if (!updated.contains('useinbandfec=')) {
          updated += ';useinbandfec=1';
        } else if (updated.contains('useinbandfec=0')) {
          updated = updated.replaceAll('useinbandfec=0', 'useinbandfec=1');
        }

        // 2. usedtx=1
        if (!updated.contains('usedtx=')) {
          updated += ';usedtx=1';
        } else if (updated.contains('usedtx=0')) {
          updated = updated.replaceAll('usedtx=0', 'usedtx=1');
        }

        // 3. maxaveragebitrate=24000
        if (!updated.contains('maxaveragebitrate=')) {
          updated += ';maxaveragebitrate=24000';
        }

        // 4. stereo=0
        if (!updated.contains('stereo=')) {
          updated += ';stereo=0';
        }

        return '$prefix$updated';
      },
    );
  }

  /// Подготовка входящего вызова при push-оповещении или CallKit
  String prepareIncomingCall({
    required String chatId,
    required String callerName,
    required bool isVideo,
    String? callId,
    String callerId = '',
    int? expiresAt,
  }) {
    if (_status == CallStatus.idle) {
      final ringWindow = _ringWindow(expiresAt);
      if (ringWindow == Duration.zero) return '';
      _targetUserId = callerId;
      _signalingCallId = callId ?? '';
      _currentCallId = (callId != null && callId.isNotEmpty) ? callId : _generateCallId();
      _callKitReported = false;
      _isAcceptingCall = false;
      _chatId = chatId;
      _chatTitle = callerName;
      _callerName = callerName;
      _isVideo = isVideo;
      _isCameraOff = !isVideo;
      _status = CallStatus.incoming;
      _displayMode = CallDisplayMode.fullscreen;
      _ringTimeout?.cancel();
      _ringTimeout = Timer(ringWindow, () {
        if (_status == CallStatus.incoming || _pendingAcceptOnOffer) {
          rejectIncomingCall();
        }
      });
      notifyListeners();
    }
    if (!_callKitReported && _currentCallId.isNotEmpty) {
      _callKitReported = true;
      unawaited(CallKitService.instance.reportIncomingCall(
        uuid: _currentCallId,
        callerName: _callerName.isNotEmpty ? _callerName : callerName,
        hasVideo: _isVideo,
      ));
    }
    return _currentCallId;
  }

  void _enableAudioTracks() {
    try {
      if (_localStream != null) {
        for (final t in _localStream!.getAudioTracks()) {
          t.enabled = !_isMuted;
        }
      }
      if (_remoteStream != null) {
        for (final t in _remoteStream!.getAudioTracks()) {
          t.enabled = true;
          unawaited(Helper.setVolume(1.0, t).catchError((_) {}));
        }
      }
    } catch (_) {}
  }

  Future<List<Map<String, dynamic>>> _freshIceServers(
      [List<Map<String, dynamic>> passedServers = const []]) async {
    final fetch = onFetchIceServers;
    if (fetch != null) {
      final servers = await fetch();
      return List<Map<String, dynamic>>.from(servers);
    }
    return List<Map<String, dynamic>>.from(
        passedServers.isNotEmpty ? passedServers : _configuredIceServers);
  }

  /// Callback для отправки WebRTC сигналинга (offer, answer, candidate, hangup, rejected, busy)
  bool Function(String targetUserId, String chatId, Map<String, dynamic> payload)? onSendSignal;
  VoidCallback? _cancelUnsentOffer;

  void handleSignalingDisconnected() => _cancelUnsentOffer?.call();

  bool _sendCurrentSignal(Map<String, dynamic> payload) {
    return onSendSignal?.call(_targetUserId, _chatId, {
      ...payload,
      if (_signalingCallId.isNotEmpty) 'call_id': _signalingCallId,
    }) == true;
  }

  bool matchesCurrentSignal(String chatId, String peerId, String? callId) {
    if (_currentCallId.isEmpty || _chatId != chatId || peerId.isEmpty) return false;
    if (_targetUserId.isNotEmpty && _targetUserId != peerId) return false;
    // Older servers omit the ID on control signals.
    return callId == null || callId.isEmpty || callId == _signalingCallId;
  }

  /// Динамическая конфигурация ICE-серверов с сервера 2FA
  List<Map<String, dynamic>> _configuredIceServers = [];

  void setConfiguredIceServers(List<Map<String, dynamic>> servers) {
    _configuredIceServers = List<Map<String, dynamic>>.from(servers);
  }

  List<Map<String, dynamic>> get configuredIceServers => _configuredIceServers;

  /// Callback для динамического запроса актуальных ICE-серверов у AuthState / 2FA API
  Future<List<Map<String, dynamic>>> Function()? onFetchIceServers;

  CallStatus get status => _status;
  CallDisplayMode get displayMode => _displayMode;
  String get chatId => _chatId;
  String get chatTitle => _chatTitle;
  String get targetUserId => _targetUserId;
  String get callerName => _callerName;
  bool get isVideo => _isVideo;
  bool get isMuted => _isMuted;
  bool get isCameraOff => _isCameraOff;
  bool get isScreenSharing => _isScreenSharing;
  int get durationSeconds => _durationSeconds;
  RTCVideoRenderer? get localRenderer => _localRenderer;
  RTCVideoRenderer? get remoteRenderer => _remoteRenderer;

  bool get isSpeakerphoneOn => _audioRoute.isSpeaker;
  bool get isMobileRoutingSupported => _audioRoute.isMobileRoutingSupported;

  String? _recorderSessionId;
  RTCPeerConnection? _recorderPeerConnection;
  int _recordingRevision = 0;
  int _peerRevision = 0;
  int _recordingRetries = 0;
  Timer? _recordingTimer;
  bool _recordingPending = false;
  bool _recordingFailed = false;
  RecordingAudio _recordingAudio = RecordingAudio.off;

  RecordingIssue? _recordingIssue;
  RecordingIssue? get recordingIssue => _recordingIssue;
  bool _recordingChecked = false;
  bool _mayRecord = false;
  bool _mandatoryRecording = false;
  bool _sendingVideo = false;
  bool get sendingRecordedVideo => _sendingVideo;
  bool get mandatoryRecording => _mandatoryRecording;
  bool get showRecordingButton => _mayRecord && !_mandatoryRecording;
  bool get canToggleRecording => showRecordingButton && !_recordingPending &&
      (isRecorded || _recordingIssue != RecordingIssue.incompatible);

  bool get isRecorded => _recorderSessionId != null;
  String? get recorderSessionId => _recorderSessionId;
  bool get recordingPending => _recordingPending;
  bool get recordingFailed => _recordingFailed;
  RecordingAudio get recordingAudio => _recordingAudio;

  Future<CallRecordingState> Function(String callId)? onReadRecording;
  Future<CallRecordingState> Function(String callId,
      {required bool record, bool isVideo})? onToggleRecording;
  Future<String> Function(String intervalId, {required String sdp})?
      onSendRecordOffer;

  Future<void> toggleSpeakerphone() async {
    await _audioRoute.toggleSpeaker(isVideo: _isVideo);
    notifyListeners();
  }

  String get formattedDuration {
    final m = (_durationSeconds ~/ 60).toString().padLeft(2, '0');
    final s = (_durationSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String? get selectedAudioDeviceId => _selectedAudioDeviceId;
  String? get selectedVideoDeviceId => _selectedVideoDeviceId;

  Map<String, dynamic> _buildAudioConstraints() => <String, dynamic>{
        'echoCancellation': true,
        'noiseSuppression': true,
        'autoGainControl': true,
        if (_selectedAudioDeviceId != null && _selectedAudioDeviceId!.isNotEmpty) ...{
          'deviceId': _selectedAudioDeviceId,
          'optional': [
            {'sourceId': _selectedAudioDeviceId},
          ],
        },
      };

  Map<String, dynamic> _buildVideoConstraints() => <String, dynamic>{
        'mandatory': <String, dynamic>{},
        if (_selectedVideoDeviceId != null && _selectedVideoDeviceId!.isNotEmpty)
          'deviceId': _selectedVideoDeviceId
        else
          'facingMode': 'user',
        'optional': [
          {'minWidth': 640},
          {'minHeight': 480},
          {'minFrameRate': 30},
          if (_selectedVideoDeviceId != null && _selectedVideoDeviceId!.isNotEmpty)
            {'sourceId': _selectedVideoDeviceId},
        ],
      };

  Future<void> setPreferredMediaDevices({
    String? audioDeviceId,
    String? videoDeviceId,
  }) async {
    final audioChanged = audioDeviceId != _selectedAudioDeviceId;
    final videoChanged = videoDeviceId != _selectedVideoDeviceId;
    _selectedAudioDeviceId = audioDeviceId;
    _selectedVideoDeviceId = videoDeviceId;

    if ((!audioChanged && !videoChanged) || _peerConnection == null || _localStream == null) {
      notifyListeners();
      return;
    }

    try {
      final senders = await _peerConnection!.getSenders();

      if (audioChanged) {
        final audioStream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': _buildAudioConstraints(),
          'video': false,
        });
        final newAudio = audioStream.getAudioTracks();
        if (newAudio.isNotEmpty) {
          final track = newAudio.first..enabled = !_isMuted;
          for (final s in senders) {
            if (s.track?.kind == 'audio') {
              await s.replaceTrack(track);
            }
          }
          for (final old in _localStream!.getAudioTracks()) {
            await _localStream!.removeTrack(old);
            try { await old.stop(); } catch (_) {}
          }
          await _localStream!.addTrack(track);
          if (isRecorded) {
            _disconnectRecorder();
            unawaited(_startRecordingPeer());
          }
        } else {
          _disposeStreamSafe(audioStream);
        }
      }

      if (videoChanged && _isVideo && !_isScreenSharing) {
        final videoStream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': false,
          'video': _buildVideoConstraints(),
        });
        final newVideo = videoStream.getVideoTracks();
        if (newVideo.isNotEmpty) {
          final track = newVideo.first..enabled = !_isCameraOff;
          for (final s in senders) {
            if (s.track?.kind == 'video') {
              await s.replaceTrack(track);
            }
          }
          for (final old in _localStream!.getVideoTracks()) {
            await _localStream!.removeTrack(old);
            try { await old.stop(); } catch (_) {}
          }
          await _localStream!.addTrack(track);
          _cameraVideoTrack = track;
          await _replaceRecorderVideo(track);
          if (_localRenderer != null && _localRenderer!.textureId != null) {
            _localRenderer!.srcObject = _localStream;
          }
        } else {
          _disposeStreamSafe(videoStream);
        }
      }
    } catch (e) {
      DebugLogService.instance.record('webrtc.switch_device.failed', error: e);
    }
    notifyListeners();
  }

  Future<MediaStream> _acquireUserMedia({required bool wantVideo}) async {
    final audioConstraints = _buildAudioConstraints();
    if (wantVideo) {
      try {
        return await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': audioConstraints,
          'video': _buildVideoConstraints(),
        });
      } catch (e) {
        DebugLogService.instance.record('webrtc.getUserMedia.video_fallback', error: e);
        _isVideo = false;
        _isCameraOff = true;
      }
    }
    return await navigator.mediaDevices.getUserMedia(<String, dynamic>{
      'audio': audioConstraints,
      'video': false,
    });
  }

  void _disposeStreamSafe(MediaStream? stream) {
    if (stream == null) return;
    try {
      for (final t in stream.getTracks()) {
        try {
          t.stop();
        } catch (_) {}
      }
      stream.dispose();
    } catch (_) {}
  }

  /// Старт исходящего вызова
  void startCall({
    required String chatId,
    required String chatTitle,
    required bool isVideo,
    required String targetUserId,
    VoidCallback? onSignalingUnavailable,
    List<Map<String, dynamic>> iceServers = const [],
  }) {
    if (_status != CallStatus.idle &&
        _status != CallStatus.ended &&
        _status != CallStatus.offline) {
      return;
    }

    if (targetUserId.trim().isEmpty || chatId.trim().isEmpty) return;
    if (onSendSignal == null) {
      onSignalingUnavailable?.call();
      return;
    }

    _chatId = chatId;
    _chatTitle = chatTitle;
    _targetUserId = targetUserId;
    _callerName = chatTitle;
    _isVideo = isVideo;
    _isMuted = false;
    _isCameraOff = !isVideo;
    _isScreenSharing = false;
    _durationSeconds = 0;
    _status = CallStatus.calling;
    _displayMode = CallDisplayMode.fullscreen;
    _remoteDescriptionSet = false;
    _remoteIceCandidateQueue.clear();
    _isAcceptingCall = false;
    _audioRoute.prepareDefaultRoute(isVideo: isVideo);

    final callId = _generateCallId();
    _currentCallId = callId;
    _signalingCallId = callId;
    _cancelUnsentOffer = () {
      if (_currentCallId != callId) return;
      endCall(notifyPeer: false);
      onSignalingUnavailable?.call();
    };
    unawaited(CallKitService.instance.startOutgoingCall(
      uuid: callId,
      recipientName: _callerName,
      hasVideo: isVideo,
    ));

    _ringTimeout?.cancel();
    // Стандарт индустрии: 55 секунд дозвона (с учетом Doze mode и push-пробуждения)
    _ringTimeout = Timer(const Duration(seconds: 55), () {
      if (_currentCallId == callId &&
          (_status == CallStatus.calling || _status == CallStatus.ringing)) {
        endCall(notifyPeer: true);
      }
    });

    notifyListeners();

    unawaited(_initAndStartWebRTC(
      callId: callId,
      isVideo: isVideo,
      iceServers: iceServers,
    ));
  }

  Future<void> _initAndStartWebRTC({
    required String callId,
    required bool isVideo,
    required List<Map<String, dynamic>> iceServers,
  }) async {
    bool isStillActive() => _status != CallStatus.idle && _currentCallId == callId;

    try {
      final hasPerm = await CallKitService.instance.ensurePermissions(hasVideo: isVideo);
      if (!isStillActive()) return;
      if (!hasPerm) {
        DebugLogService.instance.record('webrtc.start.permission_denied');
        endCall(notifyPeer: false);
        return;
      }

      try {
        await initRenderers();
      } catch (_) {}
      if (!isStillActive()) return;

      await _audioRoute.configureSession(isVideo: _isVideo);
      if (!isStillActive()) return;

      final stream = await _acquireUserMedia(wantVideo: isVideo);
      if (!isStillActive()) {
        _disposeStreamSafe(stream);
        return;
      }
      _localStream = stream;

      if (_localRenderer != null && _localRenderer!.textureId != null) {
        try {
          _localRenderer!.srcObject = _localStream;
        } catch (_) {}
      }

      await _audioRoute.applyRouting(isVideo: _isVideo, forceSpeaker: _audioRoute.isSpeaker);
      if (!isStillActive()) return;

      unawaited(_sound.startRingback(isVideo: _isVideo));

      final effectiveServers = await _freshIceServers(iceServers);
      if (!isStillActive()) return;

      final configuration = <String, dynamic>{
        'iceServers': effectiveServers,
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'max-bundle',
      };

      final pc = await createPeerConnection(configuration);
      if (!isStillActive()) {
        try {
          await pc.close();
        } catch (_) {}
        return;
      }
      _peerConnection = pc;

      for (final track in stream.getTracks()) {
        if (!isStillActive()) return;
        await pc.addTrack(track, stream);
      }
      if (!isStillActive()) return;

      pc.onIceCandidate = (candidate) {
        if (!isStillActive()) return;
        _queueOutgoingCandidate(candidate);
      };

      pc.onTrack = (event) async {
        if (!isStillActive()) return;
        MediaStream? remote;
        if (event.streams.isNotEmpty) {
          remote = event.streams[0];
        } else {
          _remoteStream ??= await createLocalMediaStream('remote_stream');
          remote = _remoteStream;
        }
        if (!isStillActive()) return;

        if (event.track.kind == 'video') {
          if (remote != null && !remote.getVideoTracks().any((t) => t.id == event.track.id)) {
            try {
              await remote.addTrack(event.track);
            } catch (_) {}
          }
          _remoteStream = remote;
          if (_remoteRenderer != null && _remoteRenderer!.textureId != null) {
            try {
              _remoteRenderer!.srcObject = null;
              _remoteRenderer!.srcObject = _remoteStream;
            } catch (_) {}
          }
        } else if (event.track.kind == 'audio') {
          event.track.enabled = true;
          try {
            await Helper.setVolume(1.0, event.track);
          } catch (_) {}
          if (remote != null && !remote.getAudioTracks().any((t) => t.id == event.track.id)) {
            try {
              await remote.addTrack(event.track);
            } catch (_) {}
          }
          _remoteStream = remote;
          if (_remoteRenderer != null &&
              _remoteRenderer!.textureId != null &&
              _remoteRenderer!.srcObject == null) {
            try {
              _remoteRenderer!.srcObject = _remoteStream;
            } catch (_) {}
          }
        }
        notifyListeners();
      };

      pc.onIceConnectionState = (state) {
        if (!isStillActive()) return;
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          _reconnectTimer?.cancel();
          _reconnectTimer = null;
        } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          DebugLogService.instance.record('webrtc.ice.failed');
        }
      };

      pc.onConnectionState = (state) {
        if (!isStillActive()) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _reconnectTimer?.cancel();
          _reconnectTimer = null;
          _ringTimeout?.cancel();
          _ringTimeout = null;
          unawaited(_sound.stopRingback());
          unawaited(_sound.stopRingtone());
          unawaited(CallKitService.instance.activateAudio(hasVideo: _isVideo));
          unawaited(_audioRoute.configureSession(isVideo: _isVideo));
          unawaited(_audioRoute.applyRouting(isVideo: _isVideo, forceSpeaker: _audioRoute.isSpeaker));
          _enableAudioTracks();
          unawaited(_sound.playConnect(isVideo: _isVideo));
          try {
            HapticFeedback.mediumImpact();
          } catch (_) {}
          _status = CallStatus.connected;
          if (_currentCallId.isNotEmpty) {
            unawaited(CallKitService.instance.reportConnected(uuid: _currentCallId));
          }
          _startDurationTimer();
          unawaited(syncRecording());
          notifyListeners();
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          endCall(notifyPeer: true);
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          if (_status == CallStatus.connected) {
            _reconnectTimer?.cancel();
            _reconnectTimer = Timer(const Duration(seconds: 25), () {
              if (isStillActive()) {
                endCall(notifyPeer: true);
              }
            });
            unawaited(performIceRestart());
          } else {
            endCall(notifyPeer: true);
          }
        }
      };

      final offer = await pc.createOffer();
      if (!isStillActive()) return;
      final optimizedSdp = optimizeOpusSdp(offer.sdp ?? '');
      final optimizedOffer = RTCSessionDescription(optimizedSdp, offer.type);
      await pc.setLocalDescription(optimizedOffer);
      if (!isStillActive()) return;
      _localSdp = optimizedSdp;

      final sent = _sendCurrentSignal({
        'type': 'offer',
        'sdp': optimizedSdp,
        'is_video': _isVideo,
        'caller_name': _callerName,
      });
      if (sent) {
        _cancelUnsentOffer = null;
      } else {
        handleSignalingDisconnected();
      }
    } catch (e) {
      DebugLogService.instance.record('webrtc.start.failed', error: e);
      if (isStillActive()) {
        endCall(notifyPeer: true);
      }
    }
  }

  /// Выполняет полноценный ICE Restart с генерацией нового SDP Offer и отправкой пиру
  Future<void> performIceRestart() async {
    final pc = _peerConnection;
    if (pc == null || _status != CallStatus.connected || _isRestartingIce) return;
    _isRestartingIce = true;
    try {
      final servers = await _freshIceServers();
      if (_peerConnection != pc || _status != CallStatus.connected) return;
      await pc.setConfiguration({...pc.getConfiguration, 'iceServers': servers});
      if (_peerConnection != pc || _status != CallStatus.connected) return;
      final offer = await pc.createOffer({'iceRestart': true});
      if (_peerConnection != pc || _status != CallStatus.connected) return;
      final optimizedSdp = optimizeOpusSdp(offer.sdp ?? '');
      final optimizedOffer = RTCSessionDescription(optimizedSdp, offer.type);
      await pc.setLocalDescription(optimizedOffer);
      if (_peerConnection != pc || _status != CallStatus.connected) return;
      _localSdp = optimizedSdp;

      if (_targetUserId.isNotEmpty) {
        _sendCurrentSignal({
          'type': 'offer',
          'sdp': optimizedSdp,
          'ice_restart': true,
          'caller_name': _callerName,
          'is_video': _isVideo,
        });
      }
    } catch (e) {
      DebugLogService.instance.record('webrtc.ice_restart.failed', error: e);
    } finally {
      _isRestartingIce = false;
    }
  }

  /// Обработка renegotiation / ICE restart оффера во время активного соединения
  Future<void> _handleOfferRenegotiation(Map<String, dynamic> offerPayload) async {
    final sdp = offerPayload['sdp'] as String? ?? '';
    final pc = _peerConnection;
    if (sdp.isEmpty || pc == null) return;
    try {
      final servers = await _freshIceServers();
      if (_peerConnection != pc) return;
      await pc.setConfiguration({...pc.getConfiguration, 'iceServers': servers});
      if (_peerConnection != pc) return;
      _remoteSdp = sdp;
      await pc.setRemoteDescription(
        RTCSessionDescription(sdp, 'offer'),
      );
      if (_peerConnection != pc) return;
      _remoteDescriptionSet = true;
      await _flushRemoteCandidates();

      final answer = await pc.createAnswer();
      if (_peerConnection != pc) return;
      final optimizedSdp = optimizeOpusSdp(answer.sdp ?? '');
      final optimizedAnswer = RTCSessionDescription(optimizedSdp, answer.type);
      await pc.setLocalDescription(optimizedAnswer);
      if (_peerConnection != pc || _status != CallStatus.connected) return;
      _localSdp = optimizedSdp;

      if (_targetUserId.isNotEmpty) {
        _sendCurrentSignal({
          'type': 'answer',
          'sdp': optimizedSdp,
          'ice_restart': true,
        });
      }
    } catch (e) {
      DebugLogService.instance.record('webrtc.renegotiation.failed', error: e);
    }
  }

  void _startRingingAlert() {
    try {
      AlertService.instance.triggerIncomingCallNotification(
        caller: _callerName,
        isVideo: _isVideo,
        chatId: _chatId,
      ).catchError((_) {});
    } catch (_) {}
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.iOS &&
            defaultTargetPlatform != TargetPlatform.android)) {
      unawaited(_sound.startRingtone());
    }
  }

  void _stopRingingAlert() {
    unawaited(_sound.stopRingtone());
    try {
      AlertService.instance.resetWindowPriority().catchError((_) {});
    } catch (_) {}
  }

  // Старые серверы не присылают дедлайн доставки.
  Duration _ringWindow(int? expiresAt) {
    const fallback = Duration(seconds: 55);
    if (expiresAt == null || expiresAt <= 0) return fallback;
    final remaining = Duration(milliseconds: expiresAt * 1000 - DateTime.now().millisecondsSinceEpoch);
    if (remaining.isNegative) return Duration.zero;
    return remaining < fallback ? remaining : fallback;
  }

  /// Обработка входящего вызова (offer)
  void handleIncomingOffer({
    required String fromUser,
    required String chatId,
    required Map<String, dynamic> offerPayload,
  }) {
    if (fromUser.isEmpty || chatId.isEmpty) return;
    final incomingCallId = offerPayload['call_id'] as String?;
    final sameCall = matchesCurrentSignal(chatId, fromUser, incomingCallId);
    if (offerPayload['ice_restart'] == true) {
      if (_status == CallStatus.connected && sameCall) {
        unawaited(_handleOfferRenegotiation(offerPayload));
      }
      return;
    }
    if (_status == CallStatus.connected && sameCall) return;
    final ringWindow = _ringWindow((offerPayload['expires_at'] as num?)?.toInt());
    if (ringWindow == Duration.zero) {
      if ((_status == CallStatus.incoming || _pendingAcceptOnOffer) && sameCall) {
        endCall(notifyPeer: false);
      }
      return;
    }

    final otherPeer = _chatId != chatId || (_targetUserId.isNotEmpty && _targetUserId != fromUser);
    final otherId = _signalingCallId.isNotEmpty && incomingCallId != null &&
        incomingCallId.isNotEmpty && incomingCallId != _signalingCallId;
    final busy = switch (_status) {
      CallStatus.idle => false,
      CallStatus.incoming => otherPeer || otherId,
      CallStatus.calling => otherPeer || (_pendingAcceptOnOffer && otherId),
      _ => true,
    };
    if (busy) {
      onSendSignal?.call(fromUser, chatId, {
        'type': 'busy',
        'device_busy': true,
        if (incomingCallId != null && incomingCallId.isNotEmpty) 'call_id': incomingCallId,
      });
      return;
    }

    if (_status == CallStatus.calling && !_pendingAcceptOnOffer) {
      // Разрешение WebRTC Glare: старший по userId (impolite) ждёт answer на свой offer;
      // младший (polite) сворачивает свой исходящий пир и принимает входящий вызов.
      final myId = ChatService.instance.currentUserId;
      if (myId.isNotEmpty && myId.compareTo(fromUser) > 0) {
        DebugLogService.instance.record('webrtc.glare.impolite_ignore', fields: {'peer': fromUser});
        return;
      }
      DebugLogService.instance.record('webrtc.glare.polite_yield', fields: {'peer': fromUser});
      _cancelUnsentOffer = null;
      _ringTimeout?.cancel();
      _ringTimeout = null;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _candidateBatchTimer?.cancel();
      _candidateBatchTimer = null;
      _outgoingCandidateBatch.clear();
      unawaited(_sound.stopRingback());
      _disposeStreamSafe(_localStream);
      _localStream = null;
      _disposeStreamSafe(_remoteStream);
      _remoteStream = null;
      try {
        _peerConnection?.close();
        _peerConnection = null;
      } catch (_) {}
      try {
        if (_localRenderer != null && _localRenderer!.textureId != null) {
          _localRenderer!.srcObject = null;
        }
      } catch (_) {}
      if (_currentCallId.isNotEmpty && _callKitReported) {
        unawaited(CallKitService.instance.endCall(uuid: _currentCallId));
        _callKitReported = false;
      }
      _resetRecording();
      _currentCallId = '';
      _signalingCallId = '';
      _pendingAcceptOnOffer = true;
      _status = CallStatus.incoming;
    }

    final wasAlreadyIncoming = _status == CallStatus.incoming;

    _chatId = chatId;
    _targetUserId = fromUser;
    final caller = offerPayload['caller_name'] as String?;
    _callerName = (caller != null && caller.trim().isNotEmpty) ? caller.trim() : fromUser;
    _chatTitle = _callerName;
    _isVideo = offerPayload['is_video'] == true ||
        offerPayload['is_video'] == 'true' ||
        offerPayload['is_video'] == 1;
    _isMuted = false;
    _isCameraOff = !_isVideo;
    _isScreenSharing = false;
    _displayMode = CallDisplayMode.fullscreen;
    _pendingOfferSdp = offerPayload['sdp'] as String? ?? '';
    _remoteDescriptionSet = false;
    _remoteIceCandidateQueue.clear();

    var callIdChanged = false;
    if (incomingCallId != null && incomingCallId.isNotEmpty) {
      callIdChanged = _currentCallId != incomingCallId;
      _currentCallId = incomingCallId;
      _signalingCallId = incomingCallId;
    } else if (_currentCallId.isEmpty) {
      _currentCallId = _generateCallId();
      _callKitReported = false;
      _isAcceptingCall = false;
    }

    _sendCurrentSignal({'type': 'ringing'});

    // Если пользователь уже ответил с нативного экрана CallKit до получения offer
    if (_pendingAcceptOnOffer) {
      _pendingAcceptOnOffer = false;
      _status = CallStatus.incoming;
      unawaited(acceptIncomingCall());
      return;
    }

    _status = CallStatus.incoming;
    _startRingingAlert();
    if (!_callKitReported || (wasAlreadyIncoming && callIdChanged)) {
      _callKitReported = true;
      unawaited(CallKitService.instance.reportIncomingCall(
        uuid: _currentCallId,
        callerName: _callerName,
        hasVideo: _isVideo,
      ));
    }

    _ringTimeout?.cancel();
    _ringTimeout = Timer(ringWindow, () {
      if (_status == CallStatus.incoming) {
        rejectIncomingCall();
      }
    });

    notifyListeners();
  }

  /// Принять входящий вызов
  Future<void> acceptIncomingCall({List<Map<String, dynamic>> iceServers = const []}) async {
    if (_isAcceptingCall || _status == CallStatus.connected || _status == CallStatus.idle) {
      return;
    }

    if (_currentCallId.isNotEmpty) {
      unawaited(CallKitService.instance.answerCall(uuid: _currentCallId, hasVideo: _isVideo));
    }
    unawaited(CallKitService.instance.activateAudio(hasVideo: _isVideo));

    if (_pendingOfferSdp.isEmpty) {
      _pendingAcceptOnOffer = true;
      _status = CallStatus.calling;
      notifyListeners();
      return;
    }
    _pendingAcceptOnOffer = false;
    _isAcceptingCall = true;

    final callId = _currentCallId;
    bool isStillActive() => _status != CallStatus.idle && _currentCallId == callId;

    _stopRingingAlert();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    _status = CallStatus.calling;
    _audioRoute.prepareDefaultRoute(isVideo: _isVideo);
    notifyListeners();

    try {
      final hasPerm = await CallKitService.instance.ensurePermissions(hasVideo: _isVideo);
      if (!isStillActive()) return;
      if (!hasPerm) {
        DebugLogService.instance.record('webrtc.accept.permission_denied');
        rejectIncomingCall();
        return;
      }

      try {
        await initRenderers();
      } catch (_) {}
      if (!isStillActive()) return;

      await _audioRoute.configureSession(isVideo: _isVideo);
      if (!isStillActive()) return;

      final stream = await _acquireUserMedia(wantVideo: _isVideo);
      if (!isStillActive()) {
        _disposeStreamSafe(stream);
        return;
      }
      _localStream = stream;

      if (_localRenderer != null && _localRenderer!.textureId != null) {
        try {
          _localRenderer!.srcObject = _localStream;
        } catch (_) {}
      }

      await _audioRoute.applyRouting(isVideo: _isVideo, forceSpeaker: _audioRoute.isSpeaker);
      if (!isStillActive()) return;

      final effectiveServers = await _freshIceServers(iceServers);
      if (!isStillActive()) return;

      final configuration = <String, dynamic>{
        'iceServers': effectiveServers,
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'max-bundle',
      };

      final pc = await createPeerConnection(configuration);
      if (!isStillActive()) {
        try {
          await pc.close();
        } catch (_) {}
        return;
      }
      _peerConnection = pc;

      for (final track in stream.getTracks()) {
        if (!isStillActive()) return;
        await pc.addTrack(track, stream);
      }
      if (!isStillActive()) return;

      pc.onIceCandidate = (candidate) {
        if (!isStillActive()) return;
        _queueOutgoingCandidate(candidate);
      };

      pc.onTrack = (event) async {
        if (!isStillActive()) return;
        MediaStream? remote;
        if (event.streams.isNotEmpty) {
          remote = event.streams[0];
        } else {
          _remoteStream ??= await createLocalMediaStream('remote_stream');
          remote = _remoteStream;
        }
        if (!isStillActive()) return;

        if (event.track.kind == 'video') {
          if (remote != null && !remote.getVideoTracks().any((t) => t.id == event.track.id)) {
            try {
              await remote.addTrack(event.track);
            } catch (_) {}
          }
          _remoteStream = remote;
          if (_remoteRenderer != null && _remoteRenderer!.textureId != null) {
            try {
              _remoteRenderer!.srcObject = null;
              _remoteRenderer!.srcObject = _remoteStream;
            } catch (_) {}
          }
        } else if (event.track.kind == 'audio') {
          event.track.enabled = true;
          try {
            await Helper.setVolume(1.0, event.track);
          } catch (_) {}
          if (remote != null && !remote.getAudioTracks().any((t) => t.id == event.track.id)) {
            try {
              await remote.addTrack(event.track);
            } catch (_) {}
          }
          _remoteStream = remote;
          if (_remoteRenderer != null &&
              _remoteRenderer!.textureId != null &&
              _remoteRenderer!.srcObject == null) {
            try {
              _remoteRenderer!.srcObject = _remoteStream;
            } catch (_) {}
          }
        }
        notifyListeners();
      };

      pc.onIceConnectionState = (state) {
        if (!isStillActive()) return;
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          _reconnectTimer?.cancel();
          _reconnectTimer = null;
        } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          DebugLogService.instance.record('webrtc.ice.failed');
        }
      };

      pc.onConnectionState = (state) {
        if (!isStillActive()) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _reconnectTimer?.cancel();
          _reconnectTimer = null;
          _status = CallStatus.connected;
          if (_currentCallId.isNotEmpty) {
            unawaited(CallKitService.instance.reportConnected(uuid: _currentCallId));
          }
          _startDurationTimer();
          unawaited(syncRecording());
          unawaited(_sound.stopRingtone());
          unawaited(CallKitService.instance.activateAudio(hasVideo: _isVideo));
          unawaited(_audioRoute.configureSession(isVideo: _isVideo));
          unawaited(_audioRoute.applyRouting(isVideo: _isVideo, forceSpeaker: _audioRoute.isSpeaker));
          _enableAudioTracks();
          unawaited(_sound.playConnect(isVideo: _isVideo));
          try {
            HapticFeedback.mediumImpact();
          } catch (_) {}
          notifyListeners();
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          endCall(notifyPeer: true);
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          if (_status == CallStatus.connected) {
            _reconnectTimer?.cancel();
            _reconnectTimer = Timer(const Duration(seconds: 25), () {
              if (isStillActive()) {
                endCall(notifyPeer: true);
              }
            });
            unawaited(performIceRestart());
          } else {
            endCall(notifyPeer: true);
          }
        }
      };

      _remoteSdp = _pendingOfferSdp;
      await pc.setRemoteDescription(
        RTCSessionDescription(_pendingOfferSdp, 'offer'),
      );
      if (!isStillActive()) return;
      _remoteDescriptionSet = true;
      await _flushRemoteCandidates();
      if (!isStillActive()) return;

      final answer = await pc.createAnswer();
      if (!isStillActive()) return;
      final optimizedSdp = optimizeOpusSdp(answer.sdp ?? '');
      final optimizedAnswer = RTCSessionDescription(optimizedSdp, answer.type);
      await pc.setLocalDescription(optimizedAnswer);
      if (!isStillActive()) return;
      _localSdp = optimizedSdp;

      _sendCurrentSignal({
        'type': 'answer',
        'sdp': optimizedSdp,
      });

      if (_status != CallStatus.connected) {
        _status = CallStatus.calling;
      }
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('webrtc.accept.failed', error: e);
      if (isStillActive()) {
        endCall(notifyPeer: true);
      }
    } finally {
      _isAcceptingCall = false;
    }
  }

  /// Отклонить входящий вызов
  void rejectIncomingCall() {
    if (_currentCallId.isNotEmpty) {
      unawaited(CallKitService.instance.endCall(uuid: _currentCallId));
    }
    _stopRingingAlert();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    if (_targetUserId.isNotEmpty) {
      _sendCurrentSignal({'type': 'rejected'});
    }
    endCall(notifyPeer: false);
  }

  /// Подтверждение доставки вызова (абонент найден, на устройстве идут гудки)
  void handleRinging({int? expiresAt}) {
    if (_status == CallStatus.calling || _status == CallStatus.ringing) {
      if (expiresAt != null) {
        final callId = _currentCallId;
        _ringTimeout?.cancel();
        _ringTimeout = Timer(_ringWindow(expiresAt), () {
          if (_currentCallId == callId && _status == CallStatus.ringing) endCall(notifyPeer: false);
        });
      }
      _status = CallStatus.ringing;
      notifyListeners();
    }
  }

  /// Абонент не в сети / не подключен к серверу
  void handleOffline() {
    _stopRingingAlert();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    unawaited(_sound.stopRingback());
    unawaited(_sound.playEnd(isVideo: _isVideo));
    _status = CallStatus.offline;
    notifyListeners();
    Timer(const Duration(seconds: 3), () {
      if (_status == CallStatus.offline) {
        endCall(notifyPeer: false);
      }
    });
  }

  /// Абонент занят
  void handleBusy() {
    final callId = _currentCallId;
    _stopRingingAlert();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    unawaited(_sound.stopRingback());
    unawaited(_sound.playBusy(isVideo: _isVideo));
    try {
      HapticFeedback.heavyImpact();
    } catch (_) {}
    _status = CallStatus.ended;
    notifyListeners();
    Timer(const Duration(milliseconds: 2500), () {
      if (_currentCallId == callId && _status == CallStatus.ended) endCall(notifyPeer: false);
    });
  }

  /// Отмена входящего вызова (отменено звонящим, таймаут, либо отвечено на другом устройстве)
  void handleCancel({String reason = ''}) {
    _cancelUnsentOffer = null;
    _resetRecording();
    if (_currentCallId.isNotEmpty) {
      unawaited(CallKitService.instance.endCall(uuid: _currentCallId));
      _currentCallId = '';
    }
    _callKitReported = false;
    _isAcceptingCall = false;

    final wasActive = _status == CallStatus.connected ||
        _status == CallStatus.calling ||
        _status == CallStatus.ringing;

    _stopRingingAlert();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _callTimer?.cancel();
    _callTimer = null;
    _candidateBatchTimer?.cancel();
    _candidateBatchTimer = null;
    _outgoingCandidateBatch.clear();
    _isRestartingIce = false;

    unawaited(_sound.stopRingback());
    unawaited(_sound.stopRingtone());
    if (wasActive && reason != 'answered_elsewhere') {
      unawaited(_sound.playEnd(isVideo: _isVideo));
    }
    unawaited(_audioRoute.reset());

    _disposeStreamSafe(_localStream);
    _localStream = null;

    _disposeStreamSafe(_screenStream);
    _screenStream = null;
    _cameraVideoTrack = null;

    _disposeStreamSafe(_remoteStream);
    _remoteStream = null;

    try {
      _peerConnection?.close();
      _peerConnection = null;
    } catch (_) {}

    try {
      if (_localRenderer != null && _localRenderer!.textureId != null) {
        _localRenderer!.srcObject = null;
      }
    } catch (_) {}
    try {
      if (_remoteRenderer != null && _remoteRenderer!.textureId != null) {
        _remoteRenderer!.srcObject = null;
      }
    } catch (_) {}

    _remoteDescriptionSet = false;
    _remoteIceCandidateQueue.clear();
    _pendingOfferSdp = '';
    _pendingAcceptOnOffer = false;
    _localSdp = '';
    _remoteSdp = '';
    _status = CallStatus.idle;
    _displayMode = CallDisplayMode.hidden;
    _targetUserId = '';
    _signalingCallId = '';
    _chatId = '';
    _chatTitle = '';
    _callerName = '';
    _durationSeconds = 0;
    _isMuted = false;
    _isCameraOff = false;
    _isScreenSharing = false;
    notifyListeners();
  }

  /// Получение SDP answer от вызываемого абонента
  Future<void> handleAnswer(String sdp) async {
    final pc = _peerConnection;
    if (pc == null) return;
    try {
      _remoteSdp = sdp;
      await pc.setRemoteDescription(
        RTCSessionDescription(sdp, 'answer'),
      );
      if (_peerConnection != pc) return;
      _remoteDescriptionSet = true;
      await _flushRemoteCandidates();
      _ringTimeout?.cancel();
      _ringTimeout = null;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      unawaited(_sound.stopRingback());
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('webrtc.answer.failed', error: e);
    }
  }

  /// Получение ICE-кандидата
  Future<void> handleRemoteCandidate(Map<String, dynamic> candMap) async {
    final candStr = candMap['candidate'] as String?;
    if (candStr == null || candStr.isEmpty) return;

    final candidate = RTCIceCandidate(
      candStr,
      candMap['sdpMid'] as String? ?? '',
      (candMap['sdpMLineIndex'] as num?)?.toInt() ?? 0,
    );

    if (_peerConnection != null && _remoteDescriptionSet) {
      try {
        await _peerConnection!.addCandidate(candidate);
      } catch (e) {
        DebugLogService.instance.record('webrtc.candidate.failed', error: e);
      }
    } else {
      _remoteIceCandidateQueue.add(candidate);
    }
  }

  Future<void> _flushRemoteCandidates() async {
    final pc = _peerConnection;
    if (pc == null || !_remoteDescriptionSet) return;
    final candidates = List<RTCIceCandidate>.from(_remoteIceCandidateQueue);
    _remoteIceCandidateQueue.clear();
    for (final cand in candidates) {
      if (_peerConnection != pc) return;
      try {
        await pc.addCandidate(cand);
      } catch (_) {}
    }
  }

  void _startDurationTimer() {
    _callTimer?.cancel();
    _durationSeconds = 0;
    _callTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      _durationSeconds++;
      notifyListeners();
    });
  }

  void setPip(bool pip) {
    if (_status == CallStatus.idle) return;
    _displayMode = pip ? CallDisplayMode.pip : CallDisplayMode.fullscreen;
    notifyListeners();
  }

  void toggleMute() {
    _isMuted = !_isMuted;
    if (_localStream != null) {
      for (final track in _localStream!.getAudioTracks()) {
        track.enabled = !_isMuted;
      }
    }
    if (_currentCallId.isNotEmpty) {
      unawaited(CallKitService.instance.setMuted(uuid: _currentCallId, muted: _isMuted));
    }
    notifyListeners();
  }

  void toggleCamera() {
    _isCameraOff = !_isCameraOff;
    if (_localStream != null) {
      for (final track in _localStream!.getVideoTracks()) {
        track.enabled = !_isCameraOff;
      }
    }
    notifyListeners();
  }

  Future<void> toggleScreenShare() async {
    final pc = _peerConnection;
    if (pc == null) return;

    if (!_isScreenSharing) {
      try {
        final screenStream = await navigator.mediaDevices.getDisplayMedia(<String, dynamic>{
          'video': true,
        });
        final screenTracks = screenStream.getVideoTracks();
        if (screenTracks.isEmpty) {
          _disposeStreamSafe(screenStream);
          return;
        }
        final screenTrack = screenTracks.first;
        final senders = await pc.getSenders();
        RTCRtpSender? videoSender;
        for (final s in senders) {
          if (s.track?.kind == 'video') {
            videoSender = s;
            break;
          }
        }
        if (videoSender == null) {
          _disposeStreamSafe(screenStream);
          DebugLogService.instance.record('webrtc.screen_share.no_video_sender');
          return;
        }
        _cameraVideoTrack ??= videoSender.track ??
            (_localStream != null && _localStream!.getVideoTracks().isNotEmpty
                ? _localStream!.getVideoTracks().first
                : null);
        await videoSender.replaceTrack(screenTrack);
        _screenStream = screenStream;
        _isScreenSharing = true;
        await _replaceRecorderVideo(screenTrack);
        try {
          if (_localRenderer != null && _localRenderer!.textureId != null) {
            _localRenderer!.srcObject = screenStream;
          }
        } catch (_) {}
        screenTrack.onEnded = () {
          if (_isScreenSharing) {
            unawaited(toggleScreenShare());
          }
        };
        notifyListeners();
      } catch (e) {
        DebugLogService.instance.record('webrtc.screen_share.start_failed', error: e);
      }
      return;
    }

    try {
      final senders = await pc.getSenders();
      final restoreTrack = _cameraVideoTrack ??
          (_localStream != null && _localStream!.getVideoTracks().isNotEmpty
              ? _localStream!.getVideoTracks().first
              : null);
      if (restoreTrack != null) {
        restoreTrack.enabled = !_isCameraOff;
        for (final s in senders) {
          if (s.track?.kind == 'video') {
            await s.replaceTrack(restoreTrack);
            break;
          }
        }
      }
    } catch (e) {
      DebugLogService.instance.record('webrtc.screen_share.stop_failed', error: e);
    }
    _disposeStreamSafe(_screenStream);
    _screenStream = null;
    try {
      if (_localRenderer != null && _localRenderer!.textureId != null) {
        _localRenderer!.srcObject = _localStream;
      }
    } catch (_) {}
    _isScreenSharing = false;
    await _replaceRecorderVideo(_cameraVideoTrack);
    notifyListeners();
  }

  Future<void> switchCamera() async {
    if (_localStream != null) {
      final videoTracks = _localStream!.getVideoTracks();
      if (videoTracks.isNotEmpty) {
        await Helper.switchCamera(videoTracks.first);
        notifyListeners();
      }
    }
  }

  Future<void> toggleRecording() async {
    final call = _currentCallId;
    final toggle = onToggleRecording;
    if (call.isEmpty || toggle == null || !canToggleRecording) return;
    if (_status != CallStatus.connected && !isRecorded) return;
    final revision = ++_recordingRevision;
    final start = !isRecorded;
    _recordingPending = true;
    _recordingFailed = false;
    if (start) _recordingIssue = null;
    notifyListeners();
    try {
      final read = onReadRecording;
      if (start && read != null && !_recordingChecked) {
        final actual = await read(call);
        if (call != _currentCallId || revision != _recordingRevision) return;
        _recordingChecked = true;
        if (actual.enabled || !actual.canRecord || actual.mandatory) {
          handleRecordingState(actual, reconciled: true);
          return;
        }
      }
      final result = await toggle(call, record: start, isVideo: _isVideo || _isScreenSharing);
      if (call != _currentCallId || revision != _recordingRevision) return;
      if (result.callId != call || result.enabled != start) {
        throw const FormatException('Unexpected recording state');
      }
      handleRecordingState(result);
    } catch (e) {
      if (call != _currentCallId || revision != _recordingRevision) return;
      _recordingFailed = true;
      if (start) _recordingIssue = RecordingIssue.fromError(e);
      DebugLogService.instance.record('call.recording.toggle_failed', error: e);
    } finally {
      if (call == _currentCallId) {
        _recordingPending = false;
        notifyListeners();
        if (_recordingFailed && _recordingIssue == null) unawaited(syncRecording());
      }
    }
  }

  // The websocket may have missed a stop while the call itself stayed live.
  Future<void> syncRecording() async {
    final call = _currentCallId;
    final read = onReadRecording;
    final revision = _recordingRevision;
    if (_status != CallStatus.connected || call.isEmpty || _recordingPending) return;
    if (read == null) {
      if (isRecorded) await _startRecordingPeer();
      return;
    }
    try {
      final state = await read(call);
      if (call != _currentCallId || revision != _recordingRevision) return;
      _recordingChecked = true;
      if (_recordingIssue == RecordingIssue.incompatible) _recordingIssue = null;
      handleRecordingState(state, reconciled: true);
    } catch (e) {
      if (call != _currentCallId || revision != _recordingRevision) return;
      DebugLogService.instance.record('call.recording.sync_failed', error: e);
      if (!_stopRejectedRecording(e) && isRecorded && _recorderPeerConnection == null) {
        _retryRecording();
      }
    }
  }

  void handleRecordingState(CallRecordingState state, {bool reconciled = false}) {
    if (_currentCallId.isEmpty || state.callId != _currentCallId ||
        _status == CallStatus.ended || _status == CallStatus.idle) {
      return;
    }
    final interval = state.intervalId;
    if (state.enabled && (interval == null || interval.isEmpty)) return;
    if (!state.enabled && interval != null && isRecorded && interval != _recorderSessionId) {
      return;
    }
    _recordingRevision++;
    _mayRecord = state.canRecord;
    _mandatoryRecording = state.mandatory;
    final next = state.enabled ? interval : null;
    if (state.failed || !reconciled || next != _recorderSessionId || state.mandatory) {
      _recordingFailed = state.failed;
    }
    if (next != _recorderSessionId) {
      _disconnectRecorder();
      _recordingRetries = 0;
      _recorderSessionId = next;
      if (_recordingIssue != RecordingIssue.incompatible) _recordingIssue = null;
      _recordingAudio = !isRecorded ? RecordingAudio.off :
          _recordingIssue == null ? RecordingAudio.connecting : RecordingAudio.unavailable;
    }
    if (isRecorded && _status == CallStatus.connected) {
      unawaited(_startRecordingPeer());
    }
    notifyListeners();
  }

  bool _stopRejectedRecording(Object error) {
    final issue = RecordingIssue.fromError(error);
    if (issue == null) return false;
    _disconnectRecorder();
    _recordingIssue = issue;
    _recordingChecked = false;
    if (isRecorded) _recordingAudio = RecordingAudio.unavailable;
    notifyListeners();
    return true;
  }

  void _retryRecording() {
    _disconnectRecorder();
    if (!isRecorded || _status != CallStatus.connected) return;
    if (_recordingRetries >= 3) {
      _recordingAudio = RecordingAudio.unavailable;
    } else {
      _recordingAudio = RecordingAudio.retrying;
      final delay = Duration(milliseconds: 1500 << _recordingRetries++);
      _recordingTimer = Timer(delay, () {
        _recordingTimer = null;
        unawaited(syncRecording());
      });
    }
    notifyListeners();
  }

  Future<void> _replaceRecorderVideo(MediaStreamTrack? track) async {
    final pc = _recorderPeerConnection;
    if (pc == null) return;
    try {
      for (final sender in await pc.getSenders()) {
        if (pc != _recorderPeerConnection) return;
        if (sender.track?.kind == 'video') {
          await sender.replaceTrack(track);
          return;
        }
      }
    } catch (_) {
      if (pc == _recorderPeerConnection) _retryRecording();
    }
  }

  Future<void> _startRecordingPeer() async {
    final id = _recorderSessionId;
    final send = onSendRecordOffer;
    final stream = _localStream;
    if (id == null || _status != CallStatus.connected || _recordingIssue != null ||
        _recorderPeerConnection != null || _recordingTimer != null) {
      return;
    }
    if (stream == null || send == null || stream.getAudioTracks().isEmpty) {
      _retryRecording();
      return;
    }

    final revision = ++_peerRevision;
    bool active() => revision == _peerRevision && id == _recorderSessionId;
    _recordingAudio = RecordingAudio.connecting;
    _recordingTimer = Timer(const Duration(seconds: 18), _retryRecording);
    notifyListeners();
    try {
      final servers = await _freshIceServers();
      if (!active()) return;
      final pc = await createPeerConnection({
        'iceServers': servers,
        'bundlePolicy': 'max-bundle',
      });
      if (!active()) {
        await _closeRecorder(pc);
        return;
      }
      _recorderPeerConnection = pc;
      var lastBytes = 0;
      var lastVideo = 0;
      var idle = 0;
      var generation = 0;
      Future<void> checkAudio(int current) async {
        int? sent;
        int? videoBytes;
        try {
          final reports = await pc.getStats().timeout(const Duration(seconds: 3));
          sent = recordingBytesSent(reports);
          videoBytes = recordingBytesSent(reports, kind: 'video');
        } catch (_) {
          // Native builds can lack outbound RTP statistics.
        }
        if (!active() || generation != current) return;
        var next = RecordingAudio.unconfirmed;
        if (_isMuted) {
          idle = 0;
        } else if (sent != null) {
          if (sent > lastBytes && stream.getAudioTracks().any((track) => track.enabled)) {
            _recordingRetries = 0;
            idle = 0;
            next = RecordingAudio.sending;
          } else if (++idle >= 6) {
            _retryRecording();
            return;
          }
        }
        if (sent != null) lastBytes = sent;
        final withVideo = videoBytes != null && videoBytes > lastVideo &&
            (_isScreenSharing || (_isVideo && !_isCameraOff));
        if (videoBytes != null) lastVideo = videoBytes;
        if (_recordingAudio != next || _sendingVideo != withVideo) {
          _sendingVideo = withVideo;
          _recordingAudio = next;
          notifyListeners();
        }
        _recordingTimer = Timer(const Duration(milliseconds: 1600), () {
          unawaited(checkAudio(current));
        });
      }

      pc.onConnectionState = (state) {
        if (!active()) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _recordingTimer?.cancel();
          _recordingTimer = null;
          _recordingAudio = RecordingAudio.unconfirmed;
          unawaited(checkAudio(++generation));
          notifyListeners();
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          generation++;
          _recordingTimer?.cancel();
          _recordingAudio = RecordingAudio.retrying;
          _recordingTimer = Timer(const Duration(seconds: 5), _retryRecording);
          notifyListeners();
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          _retryRecording();
        }
      };

      for (final track in stream.getAudioTracks()) {
        await pc.addTrack(track, stream);
        if (!active()) return;
      }
      final source = _isScreenSharing ? _screenStream : stream;
      if (source != null && source.getVideoTracks().isNotEmpty) {
        await pc.addTrack(source.getVideoTracks().first, source);
        if (!active()) return;
      }
      final offer = await pc.createOffer();
      if (!active()) return;
      final gathered = Completer<void>();
      pc.onIceGatheringState = (state) {
        if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
            !gathered.isCompleted) {
          gathered.complete();
        }
      };
      final sdp = optimizeOpusSdp(offer.sdp ?? '');
      await pc.setLocalDescription(RTCSessionDescription(sdp, offer.type));
      if (!active()) return;
      if (pc.iceGatheringState != RTCIceGatheringState.RTCIceGatheringStateComplete) {
        await gathered.future.timeout(const Duration(milliseconds: 350), onTimeout: () {});
        if (!active()) return;
        if (!gathered.isCompleted) {
          final partial = await pc.getLocalDescription();
          if (!active()) return;
          if (!canOfferRecorderEarly(servers, partial?.sdp ?? '', _recordingRetries)) {
            await gathered.future.timeout(const Duration(milliseconds: 1650), onTimeout: () {});
          }
        }
      }
      if (!active()) return;
      final local = await pc.getLocalDescription();
      if (!active()) return;
      final answer = await send(id, sdp: local?.sdp ?? sdp);
      if (!active()) return;
      await pc.setRemoteDescription(RTCSessionDescription(answer, 'answer'));
    } catch (e) {
      if (!active()) return;
      DebugLogService.instance.record('call.recording.start_failed', error: e);
      if (!_stopRejectedRecording(e)) _retryRecording();
    }
  }

  void _disconnectRecorder() {
    _sendingVideo = false;
    _peerRevision++;
    _recordingTimer?.cancel();
    _recordingTimer = null;
    final pc = _recorderPeerConnection;
    _recorderPeerConnection = null;
    if (pc != null) unawaited(_closeRecorder(pc));
  }

  Future<void> _closeRecorder(RTCPeerConnection pc) async {
    pc.onConnectionState = null;
    pc.onIceGatheringState = null;
    try {
      await pc.close();
    } catch (_) {}
    try {
      await pc.dispose();
    } catch (_) {}
  }

  void _resetRecording() {
    _mayRecord = false;
    _mandatoryRecording = false;
    _recordingRevision++;
    _disconnectRecorder();
    _recorderSessionId = null;
    _recordingRetries = 0;
    _recordingPending = false;
    _recordingFailed = false;
    _recordingIssue = null;
    _recordingChecked = false;
    _recordingAudio = RecordingAudio.off;
  }

  void endCall({bool notifyPeer = true}) {
    final offerWasPending = _cancelUnsentOffer != null;
    _cancelUnsentOffer = null;
    _resetRecording();
    if (_currentCallId.isNotEmpty) {
      unawaited(CallKitService.instance.endCall(uuid: _currentCallId));
      _currentCallId = '';
    }
    _callKitReported = false;
    _isAcceptingCall = false;

    final wasActive = _status == CallStatus.connected ||
        _status == CallStatus.calling ||
        _status == CallStatus.ringing;

    _stopRingingAlert();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _callTimer?.cancel();
    _callTimer = null;
    _candidateBatchTimer?.cancel();
    _candidateBatchTimer = null;
    _outgoingCandidateBatch.clear();
    _isRestartingIce = false;

    unawaited(_sound.stopRingback());
    unawaited(_sound.stopRingtone());
    if (wasActive) {
      unawaited(_sound.playEnd(isVideo: _isVideo));
    }
    unawaited(_audioRoute.reset());

    if (notifyPeer && !offerWasPending && _targetUserId.isNotEmpty) {
      _sendCurrentSignal({'type': 'hangup'});
    }

    _disposeStreamSafe(_localStream);
    _localStream = null;

    _disposeStreamSafe(_screenStream);
    _screenStream = null;
    _cameraVideoTrack = null;

    _disposeStreamSafe(_remoteStream);
    _remoteStream = null;

    try {
      _peerConnection?.close();
      _peerConnection = null;
    } catch (_) {}

    try {
      if (_localRenderer != null && _localRenderer!.textureId != null) {
        _localRenderer!.srcObject = null;
      }
    } catch (_) {}
    try {
      if (_remoteRenderer != null && _remoteRenderer!.textureId != null) {
        _remoteRenderer!.srcObject = null;
      }
    } catch (_) {}

    _status = CallStatus.idle;
    _displayMode = CallDisplayMode.hidden;
    _chatId = '';
    _chatTitle = '';
    _targetUserId = '';
    _signalingCallId = '';
    _callerName = '';
    _durationSeconds = 0;
    _isScreenSharing = false;
    _remoteDescriptionSet = false;
    _remoteIceCandidateQueue.clear();
    _pendingOfferSdp = '';
    _pendingAcceptOnOffer = false;
    _localSdp = '';
    _remoteSdp = '';

    notifyListeners();
  }

  Future<void> initRenderers() async {
    if (_localRenderer != null &&
        _localRenderer!.textureId != null &&
        _remoteRenderer != null &&
        _remoteRenderer!.textureId != null) {
      return;
    }
    if (_initializingRenderers != null) {
      await _initializingRenderers;
      return;
    }
    final completer = Completer<void>();
    _initializingRenderers = completer.future;
    try {
      if (_localRenderer == null || _localRenderer!.textureId == null) {
        final local = RTCVideoRenderer();
        await local.initialize();
        _localRenderer = local;
      }
      if (_remoteRenderer == null || _remoteRenderer!.textureId == null) {
        final remote = RTCVideoRenderer();
        await remote.initialize();
        _remoteRenderer = remote;
      }
      notifyListeners();
    } finally {
      _initializingRenderers = null;
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
  }

  Future<void> disposeRenderers() async {
    final local = _localRenderer;
    _localRenderer = null;
    if (local != null) {
      try {
        if (local.textureId != null) {
          local.srcObject = null;
        }
        await local.dispose();
      } catch (_) {}
    }

    final remote = _remoteRenderer;
    _remoteRenderer = null;
    if (remote != null) {
      try {
        if (remote.textureId != null) {
          remote.srcObject = null;
        }
        await remote.dispose();
      } catch (_) {}
    }
  }
}
