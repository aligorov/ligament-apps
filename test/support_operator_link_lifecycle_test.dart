import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:file/memory.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/models/link_display.dart';
import 'package:ligament_authenticator/screens/support_operator_screen.dart';
import 'package:ligament_authenticator/screens/link_catalog_screen.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/services/debug_log_service.dart';
import 'package:ligament_authenticator/services/link_host_session.dart';
import 'package:ligament_authenticator/widgets/link_file_manager_dialog.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _sessionId = '10000000-0000-4000-8000-000000000001';
const _secondSessionId = '10000000-0000-4000-8000-000000000002';
const _params = {
  'encodings': [],
  'headerExtensions': [],
  'codecs': [],
  'rtcp': {'cname': 'test', 'reducedSize': true},
};

Map<String, dynamic> _track(String kind) => {
      'id': '$kind-track',
      'label': kind,
      'kind': kind,
      'enabled': true,
    };

Map<String, dynamic> _receiver(String kind) => {
      'receiverId': '$kind-receiver',
      'track': _track(kind),
      'rtpParameters': _params,
    };

Map<String, dynamic> _signal(String type, Map<String, dynamic> payload) => {
      'type': type,
      'payload': {'type': type, ...payload},
    };

class _DirectoryProvider extends PathProviderPlatform {
  _DirectoryProvider(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getDownloadsPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

// Retain the real logger and its sanitization without fsync latency or real
// file futures escaping the widget's fake-async zone. Keep downloads in memory.
final class _LogFiles extends IOOverrides {
  _LogFiles(String path, {FileSystemStyle? style})
      : files = MemoryFileSystem(
          style: style ??
              (Platform.isWindows
                  ? FileSystemStyle.windows
                  : FileSystemStyle.posix),
        ) {
    root = files.path.normalize(path);
    files.directory(files.path.join(root, 'logs')).createSync(recursive: true);
  }
  late final String root;
  final MemoryFileSystem files;

  bool enabled = false;
  String get logPath => files.path.join(root, 'logs', 'app-debug.log');

  Future<Object?> diagnostics(MethodCall call) async {
    final path = logPath;

    if (call.method == 'getState') {
      return {'enabled': enabled, 'path': path};
    }
    if (call.method == 'setEnabled') {
      enabled = call.arguments as bool;
      return {'enabled': enabled, 'path': path};
    }
    if (call.method == 'write') {
      if (!enabled) return false;
      final entry = Map<String, Object?>.from(call.arguments as Map);
      final fields = <String>[
        'event=${entry['event']}',
        'level=${entry['level']}',
        if (entry['error_type'] != null) 'error_type=${entry['error_type']}',
        if (entry['error_code'] != null) 'error_code=${entry['error_code']}',
        if (entry['os_error'] != null) 'os_error=${entry['os_error']}',
        if (entry['context'] != null) '${entry['context']}',
      ];
      files
          .file(path)
          .writeAsStringSync('${fields.join(' ')}\n', mode: FileMode.append);
      return true;
    }
    throw StateError('Unexpected diagnostics method ${call.method}');
  }

  @override
  Directory createDirectory(String path) {
    if (path == Platform.environment['HOME'] ||
        path == Platform.environment['USERPROFILE'] ||
        path == '/') {
      return files.directory(files.path.join(root, 'transfer'));
    }
    final local = files.path.normalize(path);
    if (local == root || files.path.isWithin(root, local)) {
      return files.directory(local);
    }
    return super.createDirectory(path);
  }

  @override
  File createFile(String path) {
    final local = files.path.normalize(path);
    return files.path.isWithin(root, local)
        ? files.file(local)
        : super.createFile(path);
  }
}

class _Picker extends FilePicker {
  File? selection;
  int opened = 0;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    opened++;
    final f = selection;
    if (f == null) return null;
    return FilePickerResult([
      PlatformFile(
        name: f.uri.pathSegments.last,
        size: f.lengthSync(),
        path: f.path,
      )
    ]);
  }
}

class _PendingCandidate {
  _PendingCandidate(this.sessionId, this.signal);
  final String sessionId;
  final Map<String, dynamic> signal;
  final done = Completer<void>();
}

class _Api extends ApiClient {
  _Api() : super(baseUrl: 'https://operator.test');
  final request = Completer<Map<String, dynamic>>();
  final candidates = <_PendingCandidate>[];
  final closes = <String>[];
  final audit = <Map<String, dynamic>>[];
  final chats = <String, String>{};

  @override
  Future<void> sendSupportChatMessage({
    required String sessionId,
    required String text,
    String? senderName,
    String? clientId,
  }) async {
    chats[clientId!] = text;
  }

  @override
  Future<void> recordLinkSessionAudit(
    String sessionId, {
    required String event,
    required Map<String, dynamic> detail,
    String result = 'ok',
  }) async {
    audit.add(
        {'session_id': sessionId, 'event': event, 'result': result, ...detail});
  }

  final otherSignals = <Map<String, dynamic>>[];
  final inbound = <Map<String, dynamic>>[];
  final polledSessions = <String>[];
  final heldPolls = <Completer<Map<String, dynamic>>>[];
  Completer<void>? closeResult;
  Completer<Map<String, dynamic>>? pollResult;
  int polls = 0;
  int heartbeats = 0;
  int legacyEnds = 0;
  int requests = 0;
  final routes = <List<String?>>[];
  final hosts = <Map<String, dynamic>>[];
  int supportRequests = 0;
  final supportResult = Completer<Map<String, dynamic>>();

  @override
  Future<List<Map<String, dynamic>>> getLinkHosts() async => hosts;

  @override
  Future<Map<String, dynamic>> connectToSupport({
    required String sessionId,
    String? adminName,
  }) {
    supportRequests++;
    return supportResult.future;
  }

  int activeCandidates = 0;
  int maxActiveCandidates = 0;
  bool holdCandidates = true;

  @override
  Future<List<Map<String, dynamic>>> getLinkIceServers() async => [];

  @override
  Future<List<Map<String, dynamic>>> getSupportMessages(String id) async => [];

  @override
  Future<Map<String, dynamic>> requestLinkSession({
    required String agentId,
    String accessMode = 'view',
    String? clientSdp,
    String? resolution,
    String? actionId,
    String? sessionKind,
    String? stepUpToken,
  }) {
    routes.add([agentId, sessionKind, accessMode]);
    requests++;
    return requests == 1
        ? request.future
        : Future.value({'session_id': _secondSessionId});
  }

  @override
  Future<Map<String, dynamic>> startSOSSession({
    required String requestId,
    required String sessionId,
    required String clientSdp,
    String accessMode = 'control',
  }) {
    requests++;
    return request.future;
  }

  @override
  Future<void> sendLinkSessionSignal({
    required String sessionId,
    required Map<String, dynamic> signal,
  }) async {
    if (signal['type'] != 'candidate') {
      otherSignals.add(signal);
      return;
    }
    final pending = _PendingCandidate(sessionId, signal);
    candidates.add(pending);
    activeCandidates++;
    if (activeCandidates > maxActiveCandidates) {
      maxActiveCandidates = activeCandidates;
    }
    try {
      if (holdCandidates) await pending.done.future;
    } finally {
      activeCandidates--;
    }
  }

  @override
  Future<Map<String, dynamic>> getLinkSessionSignals(
      {required String sessionId, int after = 0}) async {
    polls++;
    polledSessions.add(sessionId);
    if (pollResult != null) {
      heldPolls.add(pollResult!);
      return pollResult!.future;
    }
    final signals = List<Map<String, dynamic>>.from(inbound);
    inbound.clear();
    return {'next_cursor': polls, 'signals': signals};
  }

  @override
  Future<void> heartbeatLinkSession(String id) async => heartbeats++;

  @override
  Future<void> closeLinkSession(String id) {
    closes.add(id);
    return closeResult?.future ?? Future<void>.value();
  }

  @override
  Future<void> endSupportSession({required String sessionId}) async =>
      legacyEnds++;

  @override
  Future<void> endSupportSessionAsOperator({required String sessionId}) async =>
      legacyEnds++;
}

// Exercise the screen's production handlers through flutter_webrtc's actual
// event decoding, without exposing State internals or copying its algorithms.
class _Native {
  final calls = <MethodCall>[];
  final channels = <String>[];
  final errors = <String>{};
  Completer<void>? localDescriptionGate;
  int peers = 0;
  int? frames;
  int buffered = 0;
  String clipboard = '';
  Completer<void>? readGate;
  final platformCalls = <MethodCall>[];
  final windowCalls = <MethodCall>[];
  List<Map<String, dynamic>> sent(String type) => calls
      .where((c) => c.method == 'dataChannelSend')
      .map((c) => jsonDecode((c.arguments as Map)['data'] as String)
          as Map<String, dynamic>)
      .where((m) => m['type'] == type)
      .toList();

  Future<void> receive(Map<String, dynamic> data) => emit(dataEvents, {
        'event': 'dataChannelReceiveMessage',
        'id': 1,
        'type': 'text',
        'data': jsonEncode(data)
      });
  String get peerId => 'peer-$peers';
  String get peerEvents => 'FlutterWebRTC/peerConnectionEvent$peerId';
  int dataChannels = 0;
  String get dataEvents =>
      'FlutterWebRTC/dataChannelEvent${peerId}dc$dataChannels';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void eventChannel(String name) {
    channels.add(name);
    messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
  }

  void install() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platformCalls.add(call);
      if (call.method == 'Clipboard.getData') {
        if (readGate != null) await readGate!.future;
        return {'text': clipboard};
      }
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    eventChannel('FlutterWebRTC.Event');
    eventChannel('xyz.luan/audioplayers.global/events');
    messenger.setMockMethodCallHandler(
        const MethodChannel('xyz.luan/audioplayers'), (call) async {
      if (call.method == 'create') {
        final id = (call.arguments as Map)['playerId'];
        eventChannel('xyz.luan/audioplayers/events/$id');
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('xyz.luan/audioplayers.global'), (_) async => null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('FlutterWebRTC.Method'), (call) async {
      calls.add(call);
      if (errors.contains(call.method)) {
        throw PlatformException(
            code: 'test_failure', message: 'test-only failure');
      }
      switch (call.method) {
        case 'createVideoRenderer':
          eventChannel('FlutterWebRTC/Texture7');
          return {'textureId': 7};
        case 'createPeerConnection':
          peers++;
          eventChannel(peerEvents);
          return {'peerConnectionId': peerId};
        case 'addTransceiver':
          final kind = (call.arguments as Map)['mediaType'] as String;
          return {
            'direction': 'recvonly',
            'mid': '0',
            'transceiverId': kind,
            'sender': {
              'senderId': kind,
              'track': {},
              'rtpParameters': _params,
              'ownsTrack': false
            },
            'receiver': _receiver(kind),
          };
        case 'createDataChannel':
          dataChannels++;
          eventChannel(dataEvents);
          return {'id': dataChannels, 'flutterId': 'dc$dataChannels'};
        case 'createOffer':
          return {'sdp': 'v=0\r\n', 'type': 'offer'};
        case 'setLocalDescription':
          await localDescriptionGate?.future;
          return null;
        case 'getStats':
          if (frames != null) {
            frames = frames! + 1;
            return {
              'stats': [
                {
                  'id': 'v1',
                  'type': 'inbound-rtp',
                  'timestamp': frames,
                  'values': {
                    'kind': 'video',
                    'framesDecoded': frames,
                  }
                },
              ]
            };
          }
          return {'stats': []};
        case 'getSources':
          return {'sources': []};
        case 'dataChannelGetBufferedAmount':
          return {'bufferedAmount': buffered};
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(const MethodChannel('window_manager'),
        (call) async {
      windowCalls.add(call);
      return call.method == 'getBounds'
          ? {'x': 0.0, 'y': 0.0, 'width': 440.0, 'height': 720.0}
          : null;
    });
  }

  Future<void> emit(String channel, Map<String, dynamic> event) async {
    final done = Completer<void>();
    // ignore: deprecated_member_use
    messenger.handlePlatformMessage(
        channel,
        const StandardMethodCodec().encodeSuccessEnvelope(event),
        (_) => done.complete());
    await done.future;
  }

  Future<void> candidate(int index, {String? channel}) =>
      emit(channel ?? peerEvents, {
        'event': 'onCandidate',
        'candidate': {
          'candidate': 'candidate-$index',
          'sdpMid': '0',
          'sdpMLineIndex': 0
        },
      });

  Future<void> pc(String state) =>
      emit(peerEvents, {'event': 'peerConnectionState', 'state': state});

  Future<void> dataState(String state) => emit(dataEvents, {
        'event': 'dataChannelStateChanged',
        'id': 1,
        'state': state,
      });

  Future<void> track(String kind, {bool includeAudio = false}) =>
      emit(peerEvents, {
        'event': 'onTrack',
        'track': _track(kind),
        'receiver': _receiver(kind),
        'streams': [
          {
            'streamId': 'remote',
            'ownerTag': peerId,
            'audioTracks':
                includeAudio || kind == 'audio' ? [_track('audio')] : [],
            'videoTracks': kind == 'video' ? [_track('video')] : [],
          }
        ],
      });

  int count(String method) =>
      calls.where((call) => call.method == method).length;

  void uninstall() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    for (final name in [
      'FlutterWebRTC.Method',
      'window_manager',
      ...channels
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Api api;
  late _Native native;
  late AuthState auth;
  late Directory directory;
  late PathProviderPlatform originalDirectoryProvider;
  late IOOverrides? originalIoOverrides;
  final logs = DebugLogService.instance;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('operator-link-tests-');
    originalDirectoryProvider = PathProviderPlatform.instance;
    originalIoOverrides = IOOverrides.current;
    final disk = _LogFiles(directory.path);
    IOOverrides.global = disk;
    if (Platform.isWindows) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('com.ligament/diagnostics'),
              disk.diagnostics);
    }
    PathProviderPlatform.instance = _DirectoryProvider(directory.path);
    await logs.setEnabled(true);
    await logs.flush();
  });

  tearDownAll(() async {
    await logs.setEnabled(false);
    await logs.flush();
    if (Platform.isWindows) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('com.ligament/diagnostics'), null);
    }
    PathProviderPlatform.instance = originalDirectoryProvider;
    IOOverrides.global = originalIoOverrides;
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await logs.flush();
    await File(logs.path!).writeAsString('');
  });

  tearDown(() async {
    native.uninstall();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('xyz.luan/audioplayers'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('xyz.luan/audioplayers.global'), null);
    await logs.flush();
  });

  Future<void> pumpSteps(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      // EventChannel cancellation also uses real-zone futures. Let those
      // complete without advancing the fake poll/heartbeat deadlines.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
  }

  Future<void> mount(WidgetTester tester,
      {Map<String, dynamic> data = const {},
      Size size = const Size(1600, 1000),
      LinkDisplayMode initial = LinkDisplayMode.normal}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
      value: auth,
      child: MaterialApp(
          home: SupportOperatorScreen(
        sessionId: 'link_synthetic-agent',
        isLink: true,
        ownerMode: true,
        linkAgentId: 'agent',
        initialDisplay: initial,
        sessionData: data,
      )),
    ));
    await pumpSteps(tester);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
    await pumpSteps(tester);
    expect(tester.takeException(), isNull);
  }

  Future<void> end(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.call_end));
    // Only finish the dialog animation: the waiting screen has an infinite
    // progress animation and pumpAndSettle would advance its 120s deadline.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(ElevatedButton)));
    await pumpSteps(tester);
  }

  Future<void> flushLogs(WidgetTester tester) async {
    // File I/O completes on the real event loop, but record() continuations
    // belong to the widget test's fake zone. Drive both until the queue drains.
    // End on a real-zone future so tearDown/next setUp can also await flush().
    await tester.runAsync(() async => logs.record('test.drain'));
    var flushed = false;
    unawaited(logs.flush().then((_) => flushed = true));
    final watch = Stopwatch()..start();
    while (!flushed && watch.elapsed < const Duration(seconds: 5)) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    expect(flushed, isTrue, reason: 'Diagnostic writes did not drain');
  }

  Future<String> logContent(WidgetTester tester) async {
    await flushLogs(tester);
    return (await tester.runAsync(() => File(logs.path!).readAsString()))!;
  }

  void lifecycleTest(String description, WidgetTesterCallback body) {
    testWidgets(description, (tester) async {
      // Completers must be created in this fake-async zone, not setUp's real
      // zone; otherwise pump() cannot advance request completion callbacks.
      api = _Api();
      native = _Native()..install();
      auth = AuthState()..api = api;
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await body(tester);
      } finally {
        // Always cancel screen timers and release every deliberately held
        // request, including on an assertion failure before unmount().
        await tester.pumpWidget(const SizedBox.shrink());
        api.holdCandidates = false;
        if (!api.request.isCompleted) {
          api.request.complete({'session_id': _sessionId});
        }
        for (final candidate in api.candidates) {
          if (!candidate.done.isCompleted) candidate.done.complete();
        }
        for (final poll in api.heldPolls) {
          if (!poll.isCompleted) poll.complete({'signals': []});
        }
        if (api.closeResult != null && !api.closeResult!.isCompleted) {
          api.closeResult!.complete();
        }
        if (native.localDescriptionGate != null &&
            !native.localDescriptionGate!.isCompleted) {
          native.localDescriptionGate!.complete();
        }
        await tester.pump(const Duration(milliseconds: 600));
        await pumpSteps(tester);
        await flushLogs(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  lifecycleTest(
      'Link UI memory paths preserve Windows drive and mixed separators',
      (tester) async {
    final disk = _LogFiles(r'C:\Users\tester\AppData\Local\Temp\link',
        style: FileSystemStyle.windows);
    final folder =
        disk.createDirectory(r'C:\Users\tester\AppData\Local\Temp\link\logs');
    expect(folder.existsSync(), isTrue);
    final file = disk.createFile(
        r'C:\Users\tester\AppData\Local\Temp\link/logs\app-debug.log');
    file.writeAsStringSync('event=test.safe');
    expect(disk.files.file(disk.logPath).readAsStringSync(), 'event=test.safe');
  });

  lifecycleTest(
      'Link UI memory download rename uses the selected native filesystem',
      (tester) async {
    for (final style in [FileSystemStyle.posix, FileSystemStyle.windows]) {
      final windows = style == FileSystemStyle.windows;
      final disk = _LogFiles(windows ? r'C:\scratch\link' : '/scratch/link',
          style: style);
      final folder = disk.files
          .directory(disk.files.path.join(disk.root, 'transfer'))
        ..createSync();
      final part = disk.createFile('${folder.path}/remote.txt.part')
        ..writeAsBytesSync([0, 1, 2, 3]);
      final destination =
          windows ? '${folder.path}\\remote.txt' : '${folder.path}/remote.txt';
      await part.rename(destination);
      final completed = disk.createFile('${folder.path}/remote.txt');
      expect(completed.existsSync(), isTrue);
      expect(completed.readAsBytesSync(), [0, 1, 2, 3]);
      expect(folder.listSync().where((file) => file.path.endsWith('.part')),
          isEmpty);
      expect(folder.listSync(), hasLength(1));
    }
  });

  lifecycleTest(
      'Link UI native diagnostics retains sanitized lifecycle entries',
      (tester) async {
    final disk = _LogFiles(r'C:\Users\tester\AppData\Local\Temp\link',
        style: FileSystemStyle.windows);
    const channel = MethodChannel('test/link_native_diagnostics');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, disk.diagnostics);
    final service = DebugLogService(channel: channel, nativeWindows: true);
    await service.setEnabled(true);
    service.record('operator.candidate.local', fields: {
      'http_status': 409,
      'reason': 'recorder_queue_overflow',
      'token': 'secret'
    });
    await service.flush();
    expect(service.available, isTrue);
    expect(service.path, disk.logPath);
    final content = disk.files.file(disk.logPath).readAsStringSync();
    expect(content, contains('event=operator.candidate.local'));
    expect(content, contains('http_status=409'));
    expect(content, contains('reason=recorder_queue_overflow'));
    expect(content, isNot(contains('secret')));
    await service.setEnabled(false);
    service.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> connect(
    WidgetTester tester, {
    String mode = 'control',
    bool mobile = false,
    bool file = false,
    bool clipboard = false,
    LinkDisplayMode initial = LinkDisplayMode.normal,
  }) async {
    if (mobile) {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    }
    native.frames = 0;
    await mount(tester,
        size: mobile ? const Size(390, 844) : const Size(2600, 1100),
        initial: initial,
        data: {'session_kind': 'console', 'access_mode': mode});
    api.request.complete({
      'session_id': _sessionId,
      'session_kind': 'console',
      'access_type': 'unattended',
      'access_mode': mode,
      'dlp_settings': {
        'allow_display_privacy': true,
        'allow_display_standby': true,
        'allow_file_transfer': file,
        'allow_clipboard_in': clipboard,
        'allow_clipboard_out': clipboard,
      },
    });
    await pumpSteps(tester);
    await native.pc('connected');
    await native.track('video', includeAudio: true);
    await native.dataState('open');
    await pumpSteps(tester);
    expect(native.sent('display_set'), isEmpty);
    await native.emit('FlutterWebRTC/Texture7', {
      'event': 'didTextureChangeVideoSize',
      'width': 1920,
      'height': 1080,
    });
    await native
        .emit('FlutterWebRTC/Texture7', {'event': 'didFirstFrameRendered'});
    await pumpSteps(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(native.sent('screen_list'), isNotEmpty);
  }

  Future<void> press(WidgetTester tester, Finder finder) async {
    expect(finder, findsOneWidget);
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> displayState(
      WidgetTester tester, int id, String mode, String phase) async {
    await native.receive({
      'type': 'display_state',
      'command_id': id,
      'mode': mode,
      'phase': phase
    });
    await pumpSteps(tester);
  }

  Future<void> choose(WidgetTester tester, IconData icon, String value) async {
    await press(tester, find.byIcon(icon));
    await press(
        tester,
        find.byWidgetPredicate(
            (w) => w is PopupMenuItem<String> && w.value == value));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Finder menuEntry(String value) => find
      .byWidgetPredicate((w) => w is PopupMenuItem<String> && w.value == value);

  Future<void> dismissMenu(WidgetTester tester,
      {required bool keyboard}) async {
    if (keyboard) {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    } else {
      await tester.tapAt(const Offset(2, 2));
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(PopupMenuItem<String>), findsNothing);
    for (final type in [
      'key_down',
      'key_up',
      'hotkey',
      'reboot',
      'display_set',
      'mouse_down'
    ]) {
      expect(native.sent(type), isEmpty, reason: type);
    }
  }

  lifecycleTest(
      'Link UI desktop marks only current quality and dismisses safely',
      (tester) async {
    await connect(tester);
    for (final value in ['balanced', 'best', 'low']) {
      if (value != 'balanced') await choose(tester, Icons.high_quality, value);
      final before = native.sent('video_quality').length;
      for (final keyboard in [false, true]) {
        await press(tester, find.byIcon(Icons.high_quality));
        expect(
            find.descendant(
                of: menuEntry(value), matching: find.byIcon(Icons.check)),
            findsOneWidget);
        expect(
            find.descendant(
                of: find.byType(PopupMenuItem<String>),
                matching: find.byIcon(Icons.check)),
            findsOneWidget);
        await dismissMenu(tester, keyboard: keyboard);
        expect(native.sent('video_quality'), hasLength(before));
      }
    }
  });

  lifecycleTest('Link UI desktop traverses every shortcut and cancels',
      (tester) async {
    await connect(tester);
    await press(tester, find.byIcon(Icons.keyboard));
    await dismissMenu(tester, keyboard: false);
    await press(tester, find.byIcon(Icons.keyboard));
    final entries = tester
        .widgetList<PopupMenuItem<String>>(find.byType(PopupMenuItem<String>))
        .map((item) => item.value!)
        .toSet();
    expect(entries, hasLength(14));
    final seen = <String>{};
    for (var i = 0; i < entries.length + 1; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      final focused = FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<PopupMenuItem<String>>();
      if (focused != null) seen.add(focused.value!);
    }
    expect(seen, entries);
    await dismissMenu(tester, keyboard: true);
    await tester.tap(find.byType(InteractiveViewer));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(native.sent('key_down').single['key'], 'Escape');
    expect(native.sent('key_up').single['key'], 'Escape');
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    lifecycleTest('Link UI $platform mobile menus and landscape cancellation',
        (tester) async {
      await connect(tester, mobile: true, file: true);
      debugDefaultTargetPlatformOverride = platform;
      for (final size in [const Size(390, 844), const Size(844, 390)]) {
        tester.view.physicalSize = size;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await press(tester, find.byIcon(Icons.more_vert));
        for (final key in [
          'display',
          'quality_balanced',
          'quality_best',
          'quality_economy',
          'screenshot',
          'stats',
          'reboot',
          'files'
        ]) {
          final entry = menuEntry(key);
          await tester.ensureVisible(entry);
          await tester.pump();
          expect(entry.hitTestable(), findsOneWidget, reason: key);
          expect(tester.widget<PopupMenuItem<String>>(entry).enabled, isTrue,
              reason: key);
        }
        await dismissMenu(tester, keyboard: false);
        await press(tester, find.byIcon(Icons.keyboard_command_key));
        expect(find.byType(PopupMenuItem<String>), findsNWidgets(9));
        await dismissMenu(tester, keyboard: true);
        expect(native.sent('video_quality'), isEmpty);
      }
    });
  }

  lifecycleTest('Link UI desktop confirms the monitor before mapping input',
      (tester) async {
    await connect(tester);
    await native.receive({
      'type': 'screen_list',
      'selected_id': '1',
      'screens': [
        {'id': '1', 'name': 'LCD-1'},
        {'id': '2', 'name': 'LCD-2'},
      ]
    });
    await pumpSteps(tester);
    final list = find.byType(DropdownButton<String>);
    DropdownButton<String> current() => tester.widget(list);
    expect(current().value, '1');
    await press(tester, list);
    await press(tester, find.text('LCD-2').last);
    expect(native.sent('switch_screen').single['screen_id'], '2');
    expect(current().value, '1');
    expect(current().onChanged, isNull);
    await native.receive({'type': 'screen_switch_failed', 'screen_id': '2'});
    await pumpSteps(tester);
    expect(find.textContaining('не подтвердил переключение'), findsOneWidget);
    expect(current().value, '1');
    for (final target in ['2', '1']) {
      await press(tester, list);
      await press(tester, find.text('LCD-$target').last);
      await native.receive({'type': 'screen_switched', 'screen_id': target});
      await pumpSteps(tester);
      expect(current().value, target);
      expect(current().onChanged, isNotNull);
    }
    final before = native.sent('screen_list').length;
    await press(tester, find.byIcon(Icons.refresh));
    expect(native.sent('screen_list'), hasLength(before + 1));
  });

  lifecycleTest(
      'Link UI desktop waits for input block and unblock acknowledgements',
      (tester) async {
    await connect(tester);
    final display = find.byIcon(Icons.desktop_windows_outlined);
    bool enabled() =>
        tester
            .widget<IconButton>(
                find.ancestor(of: display, matching: find.byType(IconButton)))
            .onPressed !=
        null;
    for (final block in [true, false]) {
      await press(tester, find.byIcon(block ? Icons.lock_open : Icons.lock));
      expect(native.sent('block_input').last['blocked'], block);
      expect(find.byIcon(Icons.hourglass_top), findsOneWidget);
      expect(enabled(), isFalse);
      await native.receive({'type': 'block_input_ack', 'blocked': block});
      await pumpSteps(tester);
      expect(enabled(), !block);
    }
    await press(tester, find.byIcon(Icons.lock_open));
    await tester.pump(const Duration(seconds: 6));
    expect(native.sent('block_input').last['blocked'], false);
    expect(find.textContaining('не подтвердил блокировку'), findsOneWidget);
  });

  lifecycleTest(
      'Link UI errors and late unlocks do not clear a confirmed input lock',
      (tester) async {
    await connect(tester);
    await press(tester, find.byIcon(Icons.lock_open));
    final first = native.sent('block_input').last['request_id'];
    await native.receive(
        {'type': 'block_input_ack', 'request_id': first, 'blocked': true});
    await pumpSteps(tester);
    expect(find.byIcon(Icons.lock), findsOneWidget);
    await native
        .receive({'type': 'input_error', 'reason': 'shortcut_unavailable'});
    await pumpSteps(tester);
    expect(find.byIcon(Icons.lock), findsOneWidget);
    expect(find.textContaining('Ctrl+Alt+Del'), findsOneWidget);
    await press(tester, find.byIcon(Icons.lock));
    final second = native.sent('block_input').last['request_id'];
    expect(first, isA<int>());
    expect(second, isNot(first));
    await native.receive(
        {'type': 'block_input_ack', 'request_id': first, 'blocked': false});
    await pumpSteps(tester);
    expect(find.byIcon(Icons.hourglass_top), findsOneWidget);
    await native.receive({
      'type': 'block_input_ack',
      'request_id': second,
      'blocked': false,
      'error': 'input_rejected'
    });
    await pumpSteps(tester);
    expect(find.byIcon(Icons.lock), findsOneWidget);
    await press(tester, find.byIcon(Icons.lock));
    expect(native.sent('block_input').last['blocked'], false);
    await native.receive({'type': 'block_input_ack', 'blocked': false});
    await pumpSteps(tester);
    expect(find.byIcon(Icons.lock_open), findsOneWidget);
  });

  lifecycleTest('Link UI timed out lock cannot enable displays until unlock',
      (tester) async {
    await connect(tester);
    await press(tester, find.byIcon(Icons.lock_open));
    final first = native.sent('block_input').last['request_id'];
    await tester.pump(const Duration(seconds: 6));
    await pumpSteps(tester);
    final second = native.sent('block_input').last['request_id'];
    expect(first, isNot(second));
    bool enabled() =>
        tester
            .widget<IconButton>(find.ancestor(
                of: find.byIcon(Icons.desktop_windows_outlined),
                matching: find.byType(IconButton)))
            .onPressed !=
        null;
    expect(enabled(), isFalse);
    await native.receive(
        {'type': 'block_input_ack', 'request_id': first, 'blocked': true});
    await pumpSteps(tester);
    expect(enabled(), isFalse);
    await native.receive(
        {'type': 'block_input_ack', 'request_id': second, 'blocked': false});
    await pumpSteps(tester);
    expect(enabled(), isTrue);
  });

  for (final mobile in [false, true]) {
    final device = mobile ? 'mobile' : 'desktop';
    lifecycleTest(
        'Link UI $device quality menu, stats, control and restart confirmation',
        (tester) async {
      await connect(tester, mobile: mobile);
      for (final entry
          in {'best': 4000000, 'balanced': 2500000, 'low': 800000}.entries) {
        final key = entry.key;
        await choose(tester, mobile ? Icons.more_vert : Icons.high_quality,
            mobile ? 'quality_${key == 'low' ? 'economy' : key}' : key);
        final sent = native.sent('video_quality').last;
        expect(sent['quality'], key);
        expect(sent['bitrate'], entry.value);
      }
      if (mobile) {
        await choose(tester, Icons.more_vert, 'stats');
      } else {
        await press(tester, find.byIcon(Icons.speed));
      }
      await pumpSteps(tester);
      expect(find.byIcon(Icons.analytics_outlined), findsOneWidget);
      await press(tester, find.text('Закрыть'));
      for (final confirm in [false, true]) {
        if (mobile) {
          await choose(tester, Icons.more_vert, 'reboot');
        } else {
          await press(tester, find.byTooltip('Перезагрузить ПК'));
        }
        expect(find.byType(AlertDialog), findsOneWidget);
        await press(
            tester,
            confirm
                ? find.descendant(
                    of: find.byType(AlertDialog),
                    matching: find.byType(ElevatedButton))
                : find.text('Отмена'));
        expect(native.sent('reboot'), hasLength(confirm ? 1 : 0));
      }
    });

    lifecycleTest('Link UI $device shortcuts deliver exact command names once',
        (tester) async {
      await connect(tester, mobile: mobile);
      final keys = mobile
          ? [
              'win_space',
              'tab',
              'esc',
              'alt_tab',
              'win_key',
              'win_d',
              'ctrl_alt_del',
              'task_mgr',
              'alt_f4'
            ]
          : [
              'win_space',
              'alt_shift',
              'ctrl_shift',
              'win_key',
              'win_r',
              'win_e',
              'win_x',
              'win_d',
              'win_l',
              'ctrl_alt_del',
              'task_mgr',
              'alt_tab',
              'alt_f4',
              'esc'
            ];
      for (final key in keys) {
        await choose(
            tester, mobile ? Icons.keyboard_command_key : Icons.keyboard, key);
        if (key == 'tab') {
          expect(native.sent('key_down').single['key'], 'Tab');
          expect(native.sent('key_up').single['key'], 'Tab');
        } else {
          expect(native.sent('hotkey').last['action'], key);
        }
      }
      if (!mobile) await press(tester, find.byTooltip('Ctrl+Alt+Del'));
      expect(native.sent('hotkey').map((m) => m['action']), [
        ...keys.where((k) => k != 'tab'),
        if (!mobile) 'ctrl_alt_del',
      ]);
    });
  }

  lifecycleTest('Link UI mobile standby transition and restore from panel',
      (tester) async {
    await connect(tester, mobile: true);
    await choose(tester, Icons.more_vert, 'display');
    await press(tester, find.text('Режим ожидания'));
    await press(tester, find.text('Применить'));
    expect(native.sent('display_set').single['mode'], 'standby');
    await displayState(tester, 1, 'standby', 'active');
    await tester.pump(const Duration(seconds: 2));
    await pumpSteps(tester);
    expect(find.textContaining('экраны спят'), findsOneWidget);
    await press(tester, find.text('Вернуть изображение'));
    await displayState(tester, 2, 'normal', 'normal');
    expect(native.sent('display_set').last['mode'], 'normal');
    expect(find.text('Вернуть изображение'), findsNothing);
  });

  lifecycleTest(
      'Link UI desktop and bottom bar input, text submit, enter and cancel',
      (tester) async {
    await connect(tester);
    final keyboard = find.byIcon(Icons.keyboard_alt_outlined);
    expect(keyboard, findsNWidgets(2));
    await press(tester, find.byIcon(Icons.touch_app).first);
    expect(find.byIcon(Icons.mouse), findsNWidgets(2));
    await press(tester, find.byIcon(Icons.mouse).last);
    expect(find.byIcon(Icons.touch_app), findsNWidgets(2));
    for (final icon in [Icons.arrow_upward, Icons.arrow_downward]) {
      await press(tester, find.byIcon(icon));
    }
    expect(native.sent('wheel').map((m) => m['deltaY']), [-180, 180]);
    await press(tester, keyboard.first);
    for (final key in [
      'Enter',
      'Tab',
      'Esc',
      'Backspace',
      'Win+R',
      'Диспетчер задач'
    ]) {
      await press(tester, find.text(key));
    }
    for (final dir in ['down', 'up']) {
      expect(native.sent('key_$dir').map((m) => m['key']),
          ['Enter', 'Tab', 'Escape', 'Backspace']);
    }
    expect(
        native.sent('hotkey').map((m) => m['action']), ['win_r', 'task_mgr']);
    await tester.enterText(find.byType(TextField), 'sample 1');
    await press(tester, find.byIcon(Icons.send));
    await press(tester, keyboard.last);
    await tester.enterText(find.byType(TextField), 'Пример 2');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle(const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate, const Duration(seconds: 3));
    await press(tester, keyboard.last);
    await tester.enterText(find.byType(TextField), 'discard');
    await press(tester, find.text('Отмена'));
    expect(native.sent('text_input').map((m) => m['text']),
        ['sample 1', 'Пример 2']);
  });

  lifecycleTest(
      'Link UI clipboard policy, toggle, request, size boundary and paused control',
      (tester) async {
    await connect(tester, clipboard: true);
    const menu = Icons.content_paste;
    await press(tester, find.byIcon(Icons.assignment_turned_in));
    native.clipboard = 'first';
    await tester.pump(const Duration(seconds: 1));
    expect(native.sent('clipboard_set'), isEmpty);
    await choose(tester, menu, 'send');
    expect(native.sent('clipboard_set').single['text'], 'first');
    await native.receive({'type': 'clipboard_data', 'text': 'ignored'});
    await pumpSteps(tester);
    expect(native.clipboard, 'first');
    await choose(tester, menu, 'get');
    expect(native.sent('clipboard_get'), hasLength(1));
    await native.receive({'type': 'clipboard_data', 'text': 'received'});
    await pumpSteps(tester);
    expect(native.clipboard, 'received');
    for (final len in [65535, 65536, 65537]) {
      native.clipboard = 's' * len;
      await choose(tester, menu, 'send');
    }
    expect(
        native.sent('clipboard_set').map((m) => (m['text'] as String).length),
        [5, 65535, 65536]);
    native.clipboard = 'sync';
    await choose(tester, menu, 'toggle_auto');
    expect(native.sent('clipboard_set').last['text'], 'sync');
    await native.receive({'type': 'clipboard_data', 'text': 'x' * 65537});
    await pumpSteps(tester);
    expect(native.clipboard, 'sync');
    await press(tester, find.byIcon(Icons.sports_esports));
    await native.receive({'type': 'clipboard_data', 'text': 'while paused'});
    await pumpSteps(tester);
    expect(native.clipboard, 'sync');
    await press(tester, find.byIcon(Icons.visibility).first);
    await press(tester, find.byIcon(Icons.assignment_turned_in));
    expect(find.byIcon(Icons.assignment_outlined), findsOneWidget);
    await choose(tester, menu, 'toggle_auto');
    expect(find.byIcon(Icons.assignment_turned_in), findsOneWidget);
  });

  lifecycleTest(
      'Link UI view mode rejects granted display, clipboard, hotkeys and files',
      (tester) async {
    await connect(tester,
        mode: 'view',
        file: true,
        clipboard: true,
        initial: LinkDisplayMode.privacy);
    expect(find.byIcon(Icons.desktop_windows_outlined), findsNothing);
    expect(find.byIcon(Icons.sports_esports), findsNothing);
    expect(native.sent('display_set'), isEmpty);
    await native.receive({'type': 'clipboard_data', 'text': 'unexpected'});
    await pumpSteps(tester);
    expect(native.clipboard, isEmpty);
    for (final icon in [Icons.keyboard, Icons.content_paste]) {
      final btn = tester.widget<PopupMenuButton<String>>(find.ancestor(
          of: find.byIcon(icon),
          matching: find.byType(PopupMenuButton<String>)));
      expect(btn.enabled, isFalse);
    }
    for (final icon in [
      Icons.lock_open,
      Icons.security,
      Icons.keyboard_alt_outlined
    ]) {
      expect(
          tester
              .widget<IconButton>(find.ancestor(
                  of: find.byIcon(icon), matching: find.byType(IconButton)))
              .onPressed,
          isNull);
    }
    await choose(tester, Icons.high_quality, 'low');
    expect(native.sent('video_quality').single['quality'], 'low');
  });

  lifecycleTest(
      'Link UI desktop chat quick phrases, confirm, enter, history and close',
      (tester) async {
    await connect(tester);
    await press(tester, find.byTooltip('Чат с пользователем'));
    await pumpSteps(tester);
    for (final label in [
      'Здравствуйте!',
      'сохраните',
      'перезагрузить систему',
      'устранена'
    ]) {
      await press(tester, find.textContaining(label).first);
      expect(native.sent('chat_message').last['text'], contains(label));
    }
    await tester.enterText(find.byType(TextField), 'custom button');
    await press(tester, find.byIcon(Icons.send));
    await tester.enterText(find.byType(TextField), 'custom enter');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await pumpSteps(tester);
    expect(native.sent('chat_message'), hasLength(6));
    expect(api.chats.values, native.sent('chat_message').map((m) => m['text']));
    await press(tester, find.byIcon(Icons.close).last);
    await press(tester, find.byIcon(Icons.chat_bubble_outline).last);
    await pumpSteps(tester);
    expect(find.text('custom enter'), findsOneWidget);
    await press(tester, find.byIcon(Icons.close).last);
    expect(find.byType(TextField), findsNothing);
  });

  lifecycleTest('Link UI desktop fit, zoom, full screen and remote audio',
      (tester) async {
    await connect(tester);
    double scale() => tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    await press(tester, find.byIcon(Icons.fit_screen));
    await press(tester, find.byIcon(Icons.aspect_ratio));
    expect(scale(), 1);
    await press(tester, find.byIcon(Icons.zoom_in));
    expect(scale(), 1.25);
    await press(tester, find.byIcon(Icons.zoom_out));
    expect(scale(), 1);
    await press(tester, find.byIcon(Icons.fullscreen));
    await press(tester, find.byIcon(Icons.fullscreen_exit));
    expect(native.windowCalls.where((c) => c.method == 'setFullScreen').length,
        greaterThanOrEqualTo(2));
    await press(tester, find.byIcon(Icons.volume_up));
    await press(tester, find.byIcon(Icons.volume_off));
    expect(find.byIcon(Icons.volume_up), findsOneWidget);
  });

  lifecycleTest(
      'Link UI mobile orientation, zoom, toolbar, click, scroll, text and chat',
      (tester) async {
    await connect(tester, mobile: true);
    for (final icon in [
      Icons.screen_rotation,
      Icons.screen_lock_landscape,
      Icons.fit_screen,
      Icons.zoom_in,
      Icons.aspect_ratio,
      Icons.visibility_off_outlined,
      Icons.tune,
      Icons.touch_app,
      Icons.mouse,
      Icons.arrow_upward,
      Icons.arrow_downward,
      Icons.keyboard_alt_outlined
    ]) {
      await press(tester, find.byIcon(icon));
    }
    expect(
        native.platformCalls
            .where((c) => c.method == 'SystemChrome.setPreferredOrientations')
            .map((c) => (c.arguments as List).length),
        containsAllInOrder([2, 4]));
    expect(native.sent('wheel').map((m) => m['deltaY']), [-200, 200]);
    await press(tester, find.text('Отмена'));
    await press(tester, find.byIcon(Icons.chat_bubble_outline));
    await pumpSteps(tester);
    expect(find.byType(TextField), findsOneWidget);
    await press(tester, find.byIcon(Icons.close).last);
  });

  for (final mobile in [true, false]) {
    lifecycleTest(
        'Link UI initial standby, cancel end and close once mobile=$mobile',
        (tester) async {
      await connect(tester, mobile: mobile, initial: LinkDisplayMode.standby);
      expect(native.sent('display_set').single['mode'], 'standby');
      await displayState(tester, 1, 'standby', 'active');
      await tester.pump(const Duration(seconds: 2));
      await pumpSteps(tester);
      await press(tester, find.byIcon(Icons.call_end));
      await press(tester, find.text('Отмена'));
      expect(api.closes, isEmpty);
      if (mobile) {
        await end(tester);
      } else {
        await press(tester, find.byIcon(Icons.call_end));
        await press(
            tester,
            find.descendant(
                of: find.byType(AlertDialog),
                matching: find.byIcon(Icons.lock)));
        await tester.pump(const Duration(milliseconds: 400));
        await pumpSteps(tester);
        expect(native.sent('hotkey').single['action'], 'win_l');
      }
      await unmount(tester);
      expect(api.closes, [_sessionId]);
      expect(native.sent('display_set').map((m) => m['mode']),
          ['standby', 'normal']);
    });
  }

  for (final mobile in [true, false]) {
    lifecycleTest(
        'Link UI back restores screen and closes active session mobile=$mobile',
        (tester) async {
      await connect(tester, mobile: mobile, initial: LinkDisplayMode.privacy);
      await displayState(tester, 1, 'privacy', 'active');
      await tester.pump(const Duration(seconds: 2));
      await press(tester, find.byIcon(Icons.arrow_back).first);
      await tester.pump(const Duration(milliseconds: 600));
      await pumpSteps(tester);
      expect(find.byType(SupportOperatorScreen), findsNothing);
      expect(api.closes, [_sessionId]);
      expect(native.sent('display_set').map((m) => m['mode']),
          ['privacy', 'normal']);
    });

    lifecycleTest('Link UI synthetic screenshot writes PNG mobile=$mobile',
        (tester) async {
      await connect(tester, mobile: mobile);
      final fs = (IOOverrides.current! as _LogFiles).files;
      List<File> files() => fs
          .directory((IOOverrides.current! as _LogFiles).root)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.png'))
          .toList();
      final before = files().length;
      if (mobile) {
        await choose(tester, Icons.more_vert, 'screenshot');
      } else {
        await press(tester, find.byIcon(Icons.camera_alt_outlined));
      }
      for (var i = 0; i < 60 && files().length == before; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(files(), hasLength(before + 1));
      final png = files().last.readAsBytesSync();
      expect(png.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
      expect(png.length, greaterThan(100));
    });
  }

  lifecycleTest('Link UI mouse, drag, double click, wheel and letterbox',
      (tester) async {
    await connect(tester);
    final area = tester.getRect(find.byType(InteractiveViewer));
    final center = area.center;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: center);
    await mouse.moveTo(center);
    await tester.pump(const Duration(milliseconds: 40));
    for (var i = 0; i < 2; i++) {
      await mouse.down(center);
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 55));
    }
    await mouse.down(center);
    await mouse.moveTo(center + const Offset(88, 10));
    await tester.pump(const Duration(milliseconds: 42));
    await mouse.up();
    for (final delta in [-120.0, 120.0]) {
      await tester.sendEventToBinding(PointerScrollEvent(
          kind: PointerDeviceKind.mouse,
          position: center,
          scrollDelta: Offset(0, delta)));
    }
    await pumpSteps(tester);
    expect(native.sent('wheel').map((m) => m['deltaY']), [-120, 120]);
    expect(native.sent('mouse_down').map((m) => m['button']), [0, 0, 0]);
    expect(native.sent('mouse_down').first['x'], closeTo(0.5, 0.001));
    expect(native.sent('mouse_down').first['y'], closeTo(0.5, 0.001));
    expect(native.sent('mouse_move').last['x'], greaterThan(0.5));
    expect(native.sent('mouse_up').last['x'], greaterThan(0.5));
    await mouse.down(area.centerLeft + const Offset(10, 0));
    await mouse.up();
    await mouse.removePointer();
    await pumpSteps(tester);
    expect(native.sent('mouse_down'), hasLength(3));
    expect(native.sent('mouse_up'), hasLength(3));
  });

  lifecycleTest('Link UI keyboard Unicode, shortcuts and focus release',
      (tester) async {
    await connect(tester, clipboard: true);
    await tester.tap(find.byType(InteractiveViewer));
    await tester.pump();
    for (final pair in {
      LogicalKeyboardKey.keyA: 'a',
      LogicalKeyboardKey.keyF: 'а',
      LogicalKeyboardKey.digit4: '4'
    }.entries) {
      await tester.sendKeyEvent(pair.key, character: pair.value);
    }
    expect(native.sent('key_down').map((m) => m['char']), ['a', 'а', '4']);
    expect(native.sent('key_up').map((m) => m['char']), ['a', 'а', '4']);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pump(const Duration(milliseconds: 150));
    expect(native.sent('clipboard_get'), hasLength(1));
    await native.receive({'type': 'clipboard_data', 'text': 'lab-remote'});
    await pumpSteps(tester);
    expect(native.clipboard, 'lab-remote');
    native.clipboard = 'lab-local';
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(native.sent('clipboard_set').single['text'], 'lab-local');
    expect(native.sent('key_down').where((m) => m['keyCode'] == 0x56),
        hasLength(1));
    final mouse = await tester.startGesture(
        tester.getCenter(find.byType(InteractiveViewer)),
        kind: PointerDeviceKind.mouse);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    final keys = native.sent('key_up').length;
    final buttons = native.sent('mouse_up').length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    final keysOnBlur = native.sent('key_up').length;
    final upsOnBlur = native.sent('mouse_up').length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await mouse.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(keysOnBlur, keys + 1);
    expect(upsOnBlur, buttons + 1);
    expect(native.sent('mouse_up'), hasLength(buttons + 1));
  });

  lifecycleTest('Link UI text input handles 0, 4096, and 4097 code units',
      (tester) async {
    await connect(tester);
    for (final count in [0, 4097, 4096]) {
      await press(tester, find.byIcon(Icons.keyboard_alt_outlined).first);
      await tester.enterText(find.byType(TextField), 'Ж' * count);
      await press(tester, find.byIcon(Icons.send));
      if (count == 4097) expect(find.textContaining('4096'), findsOneWidget);
      if (find.text('Отмена').evaluate().isNotEmpty) {
        await press(tester, find.text('Отмена'));
      }
    }
    expect(native.sent('text_input').single['text'], 'Ж' * 4096);
  });

  lifecycleTest('Link UI mobile zoom and pan do not click the remote desktop',
      (tester) async {
    await connect(tester, mobile: true);
    final view = find.byType(InteractiveViewer);
    final controller =
        tester.widget<InteractiveViewer>(view).transformationController!;
    final center = tester.getCenter(view);
    await press(tester, find.byIcon(Icons.fit_screen));
    final left = await tester.startGesture(center - const Offset(30, 0));
    final right = await tester.startGesture(center + const Offset(30, 0));
    for (final dx in [50.0, 70.0, 95.0]) {
      await left.moveTo(center - Offset(dx, 0));
      await right.moveTo(center + Offset(dx, 0));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await right.up();
    await left.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.value.getMaxScaleOnAxis(), greaterThan(1));
    final before = controller.value.clone();
    await tester.dragFrom(center, const Offset(-55, 0));
    await tester.pump(const Duration(milliseconds: 550));
    expect(controller.value, isNot(before));
    expect(native.sent('mouse_down'), isEmpty);
    expect(native.sent('mouse_up'), isEmpty);
    await tester.tapAt(center);
    await tester.pump();
    expect(native.sent('mouse_down'), hasLength(1));
    expect(native.sent('mouse_up'), hasLength(1));
    await press(tester, find.byIcon(Icons.zoom_in));
    expect(controller.value.getMaxScaleOnAxis(), closeTo(1920 / 390, 0.01));
    await press(tester, find.byIcon(Icons.aspect_ratio));
    expect(controller.value.getMaxScaleOnAxis(), 1);
  });

  lifecycleTest(
      'Link UI incoming chat deduplicates on reopen and marks visible messages read',
      (tester) async {
    await connect(tester);
    Map<String, dynamic> chat(int id) => {
          'type': 'chat_message',
          'sender': 'user',
          'sender_name': 'Lab',
          'text': 'message-$id',
          'id': 'id-$id',
          'client_id': 'c-$id',
          'timestamp': id * 1000
        };
    await native.receive(chat(1));
    await pumpSteps(tester);
    await native.dataState('closed');
    await native.dataState('open');
    await native.receive(chat(1));
    await pumpSteps(tester);
    expect(
        tester
            .widgetList<Badge>(find.byType(Badge))
            .any((b) => b.isLabelVisible),
        isTrue);
    await press(tester, find.byTooltip('Чат с пользователем'));
    await native.receive(chat(2));
    await pumpSteps(tester);
    expect(find.text('message-1'), findsOneWidget);
    expect(find.text('message-2'), findsOneWidget);
    await press(tester, find.byIcon(Icons.close).last);
    expect(
        tester
            .widgetList<Badge>(find.byType(Badge))
            .any((b) => b.isLabelVisible),
        isFalse);
    expect(native.sent('chat_ack').map((m) => m['id']),
        containsAll(['id-1', 'id-2']));
  });

  Directory scratch() {
    final fs = (IOOverrides.current! as _LogFiles).files;
    final root = fs.directory(
        fs.path.join((IOOverrides.current! as _LogFiles).root, 'transfer'));
    if (root.existsSync()) root.deleteSync(recursive: true);
    return root..createSync(recursive: true);
  }

  Future<void> listRemote(WidgetTester tester) async {
    await native.receive({
      'type': 'fs_list_ack',
      'req_id': native.sent('fs_list').last['req_id'],
      'ok': true,
      'path': '/LigamentSupport',
      'parent': '/',
      'entries': [
        {'name': 'remote.txt', 'size': 4}
      ],
      'is_final': true,
    });
    await pumpSteps(tester);
    await tester.pump(const Duration(milliseconds: 550));
  }

  lifecycleTest('Link UI files disabled by policy or by closed channel',
      (tester) async {
    await connect(tester);
    final f = find.byTooltip('Передача файлов запрещена');
    expect(f, findsOneWidget);
    await tester.tap(f);
    await tester.pump();
    expect(native.sent('fs_list'), isEmpty);
    expect(find.byType(LinkFileManagerDialog), findsNothing);
  });

  lifecycleTest('Link UI files mobile drawer, portrait and landscape manager',
      (tester) async {
    final root = scratch();
    File('${root.path}/local.txt').writeAsStringSync('synthetic');
    await connect(tester, mobile: true, file: true);
    await choose(tester, Icons.more_vert, 'files');
    await press(tester, find.text('Файловый менеджер'));
    await listRemote(tester);
    expect(find.text('local.txt'), findsOneWidget);
    expect(find.text('remote.txt'), findsOneWidget);
    tester.view.physicalSize = const Size(844, 390);
    await pumpSteps(tester);
    expect(find.byTooltip('Скачать на локальный ПК'), findsOneWidget);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pump();
    await press(tester, find.byTooltip('Закрыть').last);
    await press(tester, find.byIcon(Icons.close).last);
    expect(find.byIcon(Icons.upload_file), findsNothing);
    expect(native.sent('file_start'), isEmpty);
  });

  lifecycleTest(
      'Link UI files mobile picker, cancel a busy upload, retry, acknowledge empty file',
      (tester) async {
    final root = scratch();
    final picker = _Picker();
    FilePicker.platform = picker;
    await connect(tester, mobile: true, file: true);
    await choose(tester, Icons.more_vert, 'files');
    await press(tester, find.byIcon(Icons.upload_file));
    expect(picker.opened, 1);
    expect(native.sent('file_start'), isEmpty);
    picker.selection = File('${root.path}/unit.txt')
      ..writeAsStringSync('a' * 65537);
    native.buffered = 3000000;
    await press(tester, find.byIcon(Icons.upload_file));
    await pumpSteps(tester);
    final start = native.sent('file_start').single;
    expect(FlutterLinkHostPeer.isValidInput(start), isTrue);
    expect(native.sent('file_chunk'), hasLength(1));
    await press(tester, find.byIcon(Icons.cancel));
    native.buffered = 0;
    await pumpSteps(tester);
    expect(
        native.sent('file_reject').single['transfer_id'], start['transfer_id']);
    expect(native.sent('file_end'), isEmpty);
    expect(native.sent('file_chunk'), hasLength(1));
    await native.receive(
        {'type': 'file_ack', 'ok': true, 'transfer_id': start['transfer_id']});
    await pumpSteps(tester);
    expect(find.textContaining('отмен', findRichText: true), findsWidgets);
    picker.selection = File('${root.path}/empty.txt')..writeAsStringSync('');
    await press(tester, find.byIcon(Icons.upload_file));
    await pumpSteps(tester);
    final empty = native.sent('file_start').last;
    expect(empty['size'], 0);
    expect(FlutterLinkHostPeer.isValidInput(empty), isTrue);
    expect(native.sent('file_end').single['transfer_id'], empty['transfer_id']);
    await native.receive(
        {'type': 'file_ack', 'transfer_id': empty['transfer_id'], 'ok': true});
    await pumpSteps(tester);
    expect(
        api.audit.where(
            (a) => a['event'] == 'link.file_transfer' && a['result'] == 'ok'),
        hasLength(1));
    await press(tester, find.byIcon(Icons.close).last);
  });

  lifecycleTest(
      'Link UI files desktop manager upload, reopen, ack, and download cancellation',
      (tester) async {
    final root = scratch();
    File('${root.path}/local.txt').writeAsStringSync('synthetic');
    await connect(tester, file: true);
    await press(tester, find.byTooltip('Файловый менеджер'));
    await listRemote(tester);
    await press(tester, find.text('local.txt'));
    await press(tester, find.byTooltip('Отправить на удалённый ПК'));
    await pumpSteps(tester);
    final start = native.sent('file_start').single;
    expect(start['dest_dir'], '/LigamentSupport');
    expect(
        utf8.decode(
            base64Decode(native.sent('file_chunk').single['data'] as String)),
        'synthetic');
    expect(native.sent('file_end').single['checksum'], start['checksum']);
    expect(find.text('Отмена'), findsNothing);
    await press(tester, find.byTooltip('Закрыть').last);
    await press(tester, find.byTooltip('Файловый менеджер'));
    await listRemote(tester);
    expect(native.sent('file_start'), hasLength(1));
    await native.receive(
        {'type': 'file_ack', 'transfer_id': start['transfer_id'], 'ok': true});
    await pumpSteps(tester);
    await listRemote(tester);
    expect(find.textContaining('Файл успешно передан'), findsOneWidget);
    for (final cancel in [true, false]) {
      await press(tester, find.text('remote.txt').last);
      await press(tester, find.byTooltip('Скачать на локальный ПК'));
      final id = native.sent('fs_download_start').last['transfer_id'];
      await native.receive({
        'type': 'file_start',
        'filename': 'remote.txt',
        'transfer_id': id,
        'size': 4,
        'total_chunks': 2
      });
      await native.receive({
        'type': 'file_chunk',
        'transfer_id': id,
        'chunk_index': 0,
        'data': base64Encode([0, 1])
      });
      await pumpSteps(tester);
      if (cancel) {
        await press(tester, find.text('Отмена'));
        expect(native.sent('file_reject').single['transfer_id'], id);
      }
      await native.receive({
        'type': 'file_chunk',
        'transfer_id': id,
        'chunk_index': 1,
        'data': base64Encode([2, 3])
      });
      await native.receive({'type': 'file_end', 'transfer_id': id});
      await pumpSteps(tester);
      expect(root.listSync().any((f) => f.path.endsWith('.part')), isFalse);
      final file = File('${root.path}/remote.txt');
      expect(file.existsSync(), !cancel);
      if (!cancel) expect(file.readAsBytesSync(), [0, 1, 2, 3]);
    }
    expect(native.sent('file_ack').where((m) => m['ok'] == true), hasLength(1));
    await press(tester, find.byTooltip('Закрыть').last);
  });

  for (final route in [
    ('row', 'link', 'control', LinkDisplayMode.normal, true, true),
    ('options', 'console', 'control', LinkDisplayMode.privacy, true, true),
    ('details', 'console', 'control', LinkDisplayMode.standby, false, true),
    ('row', 'console', 'control', LinkDisplayMode.normal, false, true),
    ('row', 'link', 'control', LinkDisplayMode.normal, false, false),
    ('row', 'console', 'view', LinkDisplayMode.normal, true, true),
  ]) {
    lifecycleTest(
        'Link UI join $route opens one session and requests the selected access',
        (tester) async {
      final (entry, kind, mode, display, user, console) = route;
      tester.view.physicalSize = const Size(1660, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      api.hosts.add({
        'id': 'agent',
        'hostname': 'QA-Windows',
        'is_online': true,
        'os_family': 'windows',
        'console_allowed': console,
        'console_profile': mode == 'view' ? 'view' : 'work',
        'allow_display_privacy': true,
        'allow_display_standby': true,
        'ad_ou': 'Testing',
        'group_name': 'Lab',
        if (user) 'interactive_username': 'tester',
      });
      auth.token = 'local';
      auth.currentUser = {'id': 'tester', 'link_admin': true};
      await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
          value: auth, child: const MaterialApp(home: LinkCatalogScreen())));
      await pumpSteps(tester);
      for (final name in ['Testing', 'Lab']) {
        expect(find.text(name), findsWidgets,
            reason: tester
                .widgetList<Text>(find.byType(Text))
                .map((w) => w.data)
                .join('/'));
        await press(tester, find.text(name).first);
        await pumpSteps(tester);
      }
      if (entry == 'row') {
        final position = tester.getCenter(find.text('Подключить'));
        await tester.tapAt(position);
        await tester.tapAt(position);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      } else {
        await press(tester, find.byTooltip('Опции'));
        await press(
            tester,
            find.text(
                entry == 'options' ? 'Подключиться к ПК' : 'Сведения о ПК'));
        if (entry == 'details') {
          await press(
              tester,
              find.descendant(
                  of: find.byType(AlertDialog),
                  matching: find.text('Подключить')));
        }
      }
      await pumpSteps(tester);
      if (user && console) {
        expect(find.byType(AlertDialog), findsOneWidget);
        await press(
            tester,
            find.textContaining(
                kind == 'link' ? 'К рабочему столу' : 'В консоль Winlogon'));
      }
      if (kind == 'console' && mode == 'control') {
        expect(find.text('Физические экраны'), findsOneWidget);
        if (display != LinkDisplayMode.normal) {
          await press(
              tester,
              find.text(display == LinkDisplayMode.privacy
                  ? 'Скрыть изображение'
                  : 'Режим ожидания'));
        }
        await press(tester, find.text('Подключиться'));
      }
      await pumpSteps(tester);
      final screen = tester
          .widget<SupportOperatorScreen>(find.byType(SupportOperatorScreen));
      expect(screen.initialDisplay, display);
      expect(api.routes, [
        ['agent', kind, mode]
      ]);
      expect(native.sent('display_set'), isEmpty);
      api.request.complete({
        'session_id': _sessionId,
        'session_kind': kind,
        'access_mode': mode,
        'access_type': 'unattended',
        'dlp_settings': {
          'allow_display_privacy': true,
          'allow_display_standby': true
        }
      });
      await pumpSteps(tester);
      await native.pc('connected');
      await native.track('video');
      await native.dataState('open');
      await pumpSteps(tester);
      expect(native.sent('display_set'), isEmpty);
      await native
          .emit('FlutterWebRTC/Texture7', {'event': 'didFirstFrameRendered'});
      await pumpSteps(tester);
      if (display == LinkDisplayMode.normal) {
        expect(native.sent('display_set'), isEmpty);
      } else {
        expect(native.sent('display_set').single['mode'], display.name);
      }
      await unmount(tester);
      expect(api.closes, [_sessionId]);
    });
  }

  lifecycleTest(
      'Link UI chat only opens the same chat and serializes both access buttons',
      (tester) async {
    tester.view.physicalSize = const Size(2560, 1160);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
        value: auth,
        child: const MaterialApp(
            home: SupportOperatorScreen(
          sessionId: _sessionId,
          sessionData: {},
          isChatOnly: true,
        ))));
    await pumpSteps(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await press(tester, find.byIcon(Icons.close).last);
    await press(tester, find.textContaining('Открыть окно чата'));
    expect(find.byType(TextField), findsOneWidget);
    await press(tester, find.byIcon(Icons.close).last);
    expect(find.byIcon(Icons.desktop_windows_outlined), findsNothing);
    final first = find.text('Запросить экран (2FA)');
    final second = find.textContaining('Запросить доступ к экрану');
    await press(tester, first);
    await press(tester, second);
    api.supportResult.completeError(ApiException(503, 'unavailable'));
    await pumpSteps(tester);
    expect(api.supportRequests, 1);
    expect(native.peers, 0);
    expect(native.sent('display_set'), isEmpty);
    await press(tester, second);
    expect(api.supportRequests, 2);
  });

  for (final stage in ['no track', 'no frame']) {
    lifecycleTest(
        'Link UI retry $stage keeps input disabled and opens exactly one new connection',
        (tester) async {
      api.request.complete({'session_id': _sessionId});
      await mount(tester);
      api.inbound
          .add(_signal('session_answer', {'accepted': true, 'sdp': 'answer'}));
      await tester.pump(const Duration(milliseconds: 550));
      await pumpSteps(tester);
      await native.pc('connected');
      await native.dataState('open');
      if (stage == 'no frame') {
        await native.track('video');
        await native.emit('FlutterWebRTC/Texture7', {
          'event': 'didTextureChangeVideoSize',
          'width': 1920,
          'height': 1080
        });
      }
      await pumpSteps(tester);
      await tester.pump(const Duration(seconds: 21));
      await pumpSteps(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
      expect(native.sent('key_down'), isEmpty);
      final retry = find.widgetWithIcon(ElevatedButton, Icons.refresh);
      expect(retry, findsOneWidget);
      await press(tester, retry);
      await pumpSteps(tester);
      expect(api.requests, 2);
      expect(api.closes, [_sessionId]);
      expect(native.sent('display_set'), isEmpty);
    });
  }

  lifecycleTest('Link UI retry a closed data channel while video continues',
      (tester) async {
    await connect(tester);
    await native.dataState('closed');
    await pumpSteps(tester);
    expect(find.text('ВВОД НЕДОСТУПЕН'), findsOneWidget);
    await press(tester, find.text('Повторить'));
    await pumpSteps(tester);
    expect(api.requests, 1);
    expect(api.otherSignals.where((m) => m['type'] == 'ice_restart'),
        hasLength(1));
    expect(native.count('createDataChannel'), 2);
    await tester.tap(find.byType(InteractiveViewer));
    await tester.pump();
    expect(native.sent('mouse_down'), isEmpty);
    await native.dataState('open');
    await pumpSteps(tester);
    expect(find.text('ВВОД НЕДОСТУПЕН'), findsNothing);
    await tester.tap(find.byType(InteractiveViewer));
    await tester.pump();
    expect(native.sent('mouse_down'), hasLength(1));
  });

  for (final retry in [true, false]) {
    lifecycleTest(
        'Link UI termination dialog close or retry=$retry after host stop',
        (tester) async {
      await connect(tester, initial: LinkDisplayMode.privacy);
      await native.receive(
          {'type': 'session_terminated', 'reason': 'host_media_failed'});
      await pumpSteps(tester);
      expect(api.closes, [_sessionId]);
      expect(native.sent('display_set').last['mode'], 'normal');
      await press(tester, find.text(retry ? 'Повторить' : 'Закрыть'));
      await pumpSteps(tester);
      expect(api.requests, retry ? 2 : 1);
      expect(native.sent('display_set').where((m) => m['mode'] == 'privacy'),
          hasLength(1));
      if (retry) {
        expect(
            tester
                .widget<SupportOperatorScreen>(
                    find.byType(SupportOperatorScreen))
                .initialDisplay,
            LinkDisplayMode.normal);
      }
    });
  }

  for (final blur in [false, true]) {
    lifecycleTest('Link UI slow clipboard preserves key order, blur=$blur',
        (tester) async {
      await connect(tester, clipboard: true);
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pump();
      native.clipboard = 'delayed paste';
      final held = native.readGate = Completer<void>();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(
          native.sent('key_down').where((m) => m['keyCode'] == 0x56), isEmpty);
      if (blur) {
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
      }
      held.complete();
      await pumpSteps(tester);
      if (blur) {
        await tester.pump(const Duration(seconds: 1));
        expect(native.sent('clipboard_set'), isEmpty);
        native.clipboard = 'after resume';
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await pumpSteps(tester);
        expect(native.sent('clipboard_set').single['text'], 'after resume');
      }
      final sent = native.calls
          .where((c) => c.method == 'dataChannelSend')
          .map((c) => jsonDecode((c.arguments as Map)['data'] as String) as Map)
          .where((m) =>
              ['clipboard_set', 'key_down', 'key_up'].contains(m['type']))
          .map((m) => m['type']);
      expect(
          sent,
          blur
              ? ['key_down', 'key_up', 'clipboard_set']
              : ['key_down', 'clipboard_set', 'key_down', 'key_up', 'key_up']);
    });
  }

  for (final size in [const Size(320, 568), const Size(844, 390)]) {
    lifecycleTest('Link UI mobile restore and end reachable at 200% $size',
        (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await connect(tester, mobile: true, initial: LinkDisplayMode.standby);
      tester.view.physicalSize = size;
      await pumpSteps(tester);
      expect(find.byIcon(Icons.call_end).hitTestable(), findsOneWidget);
      await native.receive({
        'type': 'display_state',
        'command_id': 1,
        'mode': 'normal',
        'phase': 'failed',
        'reason': 'interrupted'
      });
      await pumpSteps(tester);
      await press(tester, find.text('Вернуть изображение'));
      expect(native.sent('display_set').last['mode'], 'normal');
      await displayState(tester, 2, 'normal', 'normal');
      expect(find.byIcon(Icons.call_end).hitTestable(), findsOneWidget);
      await unmount(tester);
    });
  }

  lifecycleTest(
      'Link UI desktop display request waits for confirmation, video and restore',
      (tester) async {
    await connect(tester);
    await press(tester, find.byIcon(Icons.desktop_windows_outlined));
    await press(tester, find.text('Скрыть изображение'));
    await press(tester, find.text('Применить'));
    expect(native.sent('display_set').single,
        {'type': 'display_set', 'mode': 'privacy', 'command_id': 1});
    expect(find.textContaining('Ввод приостановлен'), findsOneWidget);
    await displayState(tester, 1, 'privacy', 'active');
    expect(find.textContaining('Ввод приостановлен'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await pumpSteps(tester);
    expect(find.textContaining('показано уведомление'), findsOneWidget);
    await press(tester, find.text('Вернуть изображение'));
    expect(native.sent('display_set').last['mode'], 'normal');
    await displayState(tester, 2, 'normal', 'normal');
    expect(find.text('Вернуть изображение'), findsNothing);
    expect(
        api.audit
            .where((m) => m['event'] == 'link.display')
            .map((m) => m['result']),
        ['pending', 'active', 'restoring', 'normal']);
    await unmount(tester);
    expect(native.sent('display_set'), hasLength(2));
  });

  lifecycleTest(
      '48 queued candidates do not block poll or heartbeat; late ICE stays ordered and bounded',
      (tester) async {
    await mount(tester);
    expect(api.requests, 1);
    for (var i = 0; i < 48; i++) {
      await native.candidate(i);
    }
    api.request.complete({'session_id': _sessionId});
    await pumpSteps(tester);
    expect(api.polls, greaterThan(0));
    expect(api.candidates, hasLength(1));
    await native.candidate(48);
    await tester.pump(const Duration(seconds: 20));
    expect(api.heartbeats, 1);
    for (var i = 0; i < 49; i++) {
      expect(
          api.candidates[i].signal['candidate']['candidate'], 'candidate-$i');
      expect(api.candidates[i].sessionId, _sessionId);
      api.candidates[i].done.complete();
      await pumpSteps(tester);
    }
    expect(api.candidates, hasLength(49));
    expect(api.maxActiveCandidates, 1);
    await unmount(tester);
    expect(api.closes, [_sessionId]);
  });

  lifecycleTest(
      'host Recorder stop wins over closed DTLS/disconnected ICE and late 409',
      (tester) async {
    await mount(tester);
    for (var i = 0; i < 48; i++) {
      await native.candidate(i);
    }
    api.request.complete({'session_id': _sessionId});
    await pumpSteps(tester);
    api.inbound
        .add(_signal('session_answer', {'accepted': true, 'sdp': 'answer'}));
    await tester.pump(const Duration(milliseconds: 500));
    await native.pc('connected');
    api.pollResult = Completer<Map<String, dynamic>>();
    await native.dataState('closed');
    await native.pc('disconnected');
    await pumpSteps(tester);
    api.pollResult!.complete({
      'next_cursor': 20,
      'signals': [
        _signal('candidate', {
          'candidate': {
            'candidate': 'remote',
            'sdpMid': '0',
            'sdpMLineIndex': 0
          }
        }),
        _signal('session_terminate', {'reason': 'recorder_queue_overflow'}),
      ]
    });
    await pumpSteps(tester);
    expect(find.textContaining('Recorder'), findsOneWidget);
    expect(native.count('addCandidate'), 0);
    api.candidates.single.done.completeError(ApiException(409, 'ended'));
    await tester.pump(const Duration(seconds: 3));
    await pumpSteps(tester);
    expect(native.count('createOffer'), 1);
    expect(native.count('restartIce'), 0);
    expect(api.otherSignals.where((signal) => signal['type'] == 'ice_restart'),
        isEmpty);
    expect(api.candidates, hasLength(1));
    expect(api.closes, [_sessionId]);
    final content = await logContent(tester);
    expect(content, contains('reason=recorder_queue_overflow'));
    expect(content, contains('event=operator.candidate.local'));
    expect(content, contains('http_status=409'));
    await unmount(tester);
    expect(api.closes, [_sessionId]);
  });

  lifecycleTest('terminal candidate rejection blocks late ICE until host stop',
      (tester) async {
    api.request.complete({'session_id': _sessionId});
    await mount(tester);
    final poll = Completer<Map<String, dynamic>>();
    api.pollResult = poll;
    await tester.pump(const Duration(milliseconds: 500));
    await native.candidate(0);
    await native.candidate(1);
    api.candidates.single.done.completeError(ApiException(409, 'ended'));
    await pumpSteps(tester);
    await native.candidate(2);
    await pumpSteps(tester);
    expect(api.candidates, hasLength(1));
    expect(api.closes, isEmpty);
    poll.complete({
      'signals': [
        _signal('session_terminate', {'reason': 'recorder_queue_overflow'}),
      ]
    });
    await pumpSteps(tester);
    expect(find.textContaining('Recorder'), findsOneWidget);
    await unmount(tester);
    expect(api.closes, [_sessionId]);
  });

  lifecycleTest(
      'retry isolates pending candidate drains and polls from the old attempt',
      (tester) async {
    await mount(tester);
    await native.candidate(0);
    await native.candidate(1);
    api.request.complete({'session_id': _sessionId});
    await pumpSteps(tester);
    await native.track('video');
    await pumpSteps(tester);
    final oldPoll = Completer<Map<String, dynamic>>();
    api.pollResult = oldPoll;
    await tester.pump(const Duration(seconds: 15));
    final newPoll = Completer<Map<String, dynamic>>();
    api.pollResult = newPoll;
    await tester.tap(find.widgetWithIcon(ElevatedButton, Icons.refresh));
    await pumpSteps(tester);
    expect(api.requests, 2);
    expect(api.polledSessions.last, _secondSessionId);
    expect(api.closes, [_sessionId]);
    await native.candidate(2);
    await native.candidate(3);
    await pumpSteps(tester);
    expect(api.candidates, hasLength(2));
    expect(api.candidates.last.sessionId, _secondSessionId);
    api.candidates.first.done.complete();
    oldPoll.complete({
      'signals': [
        _signal('session_terminate', {'reason': 'recorder_queue_overflow'}),
      ]
    });
    await pumpSteps(tester);
    final polls = api.polls;
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.polls, polls,
        reason: 'Old finally must not unlock the new poll');
    expect(find.textContaining('Recorder'), findsNothing);
    expect(api.candidates, hasLength(2));
    api.candidates[1].done.complete();
    await pumpSteps(tester);
    expect(api.candidates, hasLength(3));
    expect(api.candidates[2].signal['candidate']['candidate'], 'candidate-3');
    expect(api.candidates[2].sessionId, _secondSessionId);
    api.candidates[2].done.complete();
    newPoll.complete({'signals': []});
    await pumpSteps(tester);
    await unmount(tester);
    expect(api.closes, [_sessionId, _secondSessionId]);
  });

  lifecycleTest('host termination cancels an in-flight ICE restart',
      (tester) async {
    api.request.complete({'session_id': _sessionId});
    api.inbound
        .add(_signal('session_answer', {'accepted': true, 'sdp': 'answer'}));
    await mount(tester);
    await native.pc('connected');
    native.localDescriptionGate = Completer<void>();
    await native.pc('disconnected');
    await tester.pump(const Duration(seconds: 2));
    await pumpSteps(tester);
    expect(native.count('createOffer'), 2);
    api.inbound.add(
        _signal('session_terminate', {'reason': 'recorder_queue_overflow'}));
    await tester.pump(const Duration(milliseconds: 500));
    await pumpSteps(tester);
    expect(find.textContaining('Recorder'), findsOneWidget);
    native.localDescriptionGate!.complete();
    await tester.pump(const Duration(seconds: 3));
    await pumpSteps(tester);
    expect(native.count('createOffer'), 2);
    expect(native.count('restartIce'), 0);
    expect(api.otherSignals.where((signal) => signal['type'] == 'ice_restart'),
        isEmpty);
    expect(api.closes, [_sessionId]);
    await unmount(tester);
  });

  lifecycleTest(
      'end timeout, termination, cleanup and dispose share one close future',
      (tester) async {
    api.request.complete({'session_id': _sessionId});
    api.closeResult = Completer<void>();
    await mount(tester);
    await end(tester);
    expect(api.closes, [_sessionId]);
    await tester.pump(const Duration(seconds: 3));
    await pumpSteps(tester);
    await unmount(tester);
    expect(api.closes, [_sessionId]);
    expect(api.legacyEnds, 0);
    api.closeResult!.completeError(ApiException(409, 'ended'));
    await pumpSteps(tester);
    expect(tester.takeException(), isNull);
  });

  for (final claimedSOS in [false, true]) {
    lifecycleTest(
        'failed creation never uses legacy support${claimedSOS ? ' and releases claimed SOS once' : ''}',
        (tester) async {
      await mount(tester,
          data: claimedSOS
              ? {'sos_request_id': 'request', 'sos_session_id': _sessionId}
              : {});
      api.request.completeError(ApiException(403, 'creation_failed'));
      await pumpSteps(tester);
      await end(tester);
      await unmount(tester);
      expect(api.closes, claimedSOS ? [_sessionId] : isEmpty);
      expect(api.legacyEnds, 0);
      expect(native.count('peerConnectionClose'), 1,
          reason: native.calls.map((call) => call.method).join(', '));
      expect(native.count('peerConnectionDispose'), 1);
    });
  }

  lifecycleTest(
      'late successful creation after dispose releases its real session without signaling',
      (tester) async {
    await mount(tester);
    await native.candidate(0);
    await unmount(tester);
    api.request.complete({'session_id': _sessionId});
    await pumpSteps(tester);
    expect(api.closes, [_sessionId]);
    expect(api.legacyEnds, 0);
    expect(api.candidates, isEmpty);
    expect(api.polls, 0);
    expect(api.heartbeats, 0);
    expect(tester.takeException(), isNull);
  });

  lifecycleTest(
      'onTrack is not PC connected; desktop skips iOS audio and catches asynchronous volume/disposal failures',
      (tester) async {
    api.request.complete({'session_id': _sessionId});
    await mount(tester);
    native.errors
        .addAll({'setVolume', 'videoRendererDispose', 'peerConnectionDispose'});
    await native.track('audio');
    await native.track('video', includeAudio: true);
    await pumpSteps(tester);
    expect(native.count('ensureAudioSession'), 0);
    expect(native.count('setVolume'), greaterThanOrEqualTo(2));
    var content = await logContent(tester);
    expect(content, contains('connected=false'));
    expect(content, isNot(contains('connected=true')));
    expect(content, contains('phase=remote_audio_volume'));
    await native.pc('connected');
    await pumpSteps(tester);
    content = await logContent(tester);
    expect(content, contains('pc_state=RTCPeerConnectionStateConnected'));
    await unmount(tester);
    content = await logContent(tester);
    expect(content, contains('phase=renderer_dispose'));
    expect(content, contains('phase=peer_dispose'));
    expect(native.count('dataChannelClose'), 1);
    expect(native.count('peerConnectionDispose'), 1);
  });
}
