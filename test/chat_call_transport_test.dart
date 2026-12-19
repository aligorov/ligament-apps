import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/services/call_session_manager.dart';
import 'package:ligament_authenticator/services/chat_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'a lost websocket cancels setup and never replays WebRTC events on reconnect',
      () async {
    final service = ChatService.instance;
    final manager = CallSessionManager.instance;
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <WebSocket>[];
    final routeIds = <String?>[];
    final received = <Map<String, dynamic>>[];
    final ready = Completer<void>();
    final reconnected = Completer<void>();
    final delivered = Completer<void>();
    final candidateSent = Completer<void>();
    final hungUp = Completer<void>();
    final permissions = Completer<bool>();
    const native = MethodChannel('ligament/callkit');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(native, (call) async {
      if (call.method == 'ensurePermissions') return await permissions.future;
      return null;
    });
    const media = MethodChannel('FlutterWebRTC.Method');
    const events = [
      'FlutterWebRTC.Event',
      'FlutterWebRTC/Texture1',
      'FlutterWebRTC/Texture2',
      'FlutterWebRTC/peerConnectionEventtest-pc'
    ];
    var texture = 0;
    for (final name in events) {
      messenger.setMockMethodCallHandler(
          MethodChannel(name), (call) async => null);
    }
    messenger.setMockMethodCallHandler(
        media,
        (call) async => switch (call.method) {
              'createVideoRenderer' => {'textureId': ++texture},
              'getUserMedia' => {'streamId': 'local-stream'},
              'createPeerConnection' => {'peerConnectionId': 'test-pc'},
              'createOffer' => {'type': 'offer', 'sdp': 'v=0\r\n'},
              _ => null,
            });
    service.resetForTest();
    addTearDown(() async {
      service.disconnectWebSocket();
      if (!permissions.isCompleted) permissions.complete(false);
      manager.endCall(notifyPeer: false);
      await manager.disposeRenderers();
      for (final name in events) {
        messenger.setMockMethodCallHandler(MethodChannel(name), null);
      }
      messenger.setMockMethodCallHandler(media, null);
      messenger.setMockMethodCallHandler(native, null);
      for (final socket in sockets) {
        await socket.close();
      }
      await server.close(force: true);
      HttpOverrides.global = overrides;
    });
    server.listen((req) async {
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.write('[]');
        await req.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(req);
      sockets.add(socket);
      routeIds.add(req.uri.queryParameters['ws_client']);
      socket.listen((raw) {
        final event = jsonDecode(raw as String) as Map<String, dynamic>;
        received.add(event);
        if (event['type'] == 'presence.set' && !ready.isCompleted) {
          ready.complete();
        }
        if (event['type'] == 'room.join' && !reconnected.isCompleted) {
          reconnected.complete();
        }
        if (event['target_id'] == 'fresh-peer') {
          switch (event['payload']['type']) {
            case 'offer':
              delivered.complete();
            case 'candidate':
              candidateSent.complete();
            case 'hangup':
              hungUp.complete();
          }
        }
      });
    });
    final client =
        ApiClient(baseUrl: 'http://127.0.0.1:${server.port}', token: 'test');
    service.connectWebSocket(client);
    expect(service.sendWebRTCSignal('old-peer', 'room', {'type': 'offer'}),
        isFalse);
    service.sendWs({'type': 'presence.set'});
    await ready.future.timeout(const Duration(seconds: 5));
    final lost = Completer<void>();
    manager.startCall(
        chatId: 'room',
        chatTitle: 'Alex',
        targetUserId: 'old-peer',
        isVideo: false,
        onSignalingUnavailable: lost.complete);
    expect(manager.status, CallStatus.calling);
    await sockets.single.close();
    await lost.future.timeout(const Duration(seconds: 5));
    expect(manager.status, CallStatus.idle);
    permissions.complete(true);
    for (final signal in ['offer', 'candidate', 'hangup']) {
      expect(service.sendWebRTCSignal('old-peer', 'room', {'type': signal}),
          isFalse);
    }
    service.sendWs({'type': 'room.join', 'chat_id': 'room'});
    await reconnected.future.timeout(const Duration(seconds: 5));
    expect(routeIds, hasLength(2));
    expect(routeIds.first, matches(RegExp(r'^[a-f0-9]{32}$')));
    expect(routeIds.last, routeIds.first);
    manager.startCall(
        chatId: 'room',
        chatTitle: 'Alex',
        targetUserId: 'fresh-peer',
        isVideo: false);
    final freshId = manager.currentCallId;
    expect(freshId, isNotEmpty);
    await delivered.future.timeout(const Duration(seconds: 5));
    await messenger.handlePlatformMessage(
      'FlutterWebRTC/peerConnectionEventtest-pc',
      const StandardMethodCodec().encodeSuccessEnvelope({
        'event': 'onCandidate',
        'candidate': {
          'candidate': 'candidate-1',
          'sdpMid': '0',
          'sdpMLineIndex': 0
        },
      }),
      (_) {},
    );
    await candidateSent.future.timeout(const Duration(seconds: 5));
    manager.endCall();
    await hungUp.future.timeout(const Duration(seconds: 5));
    expect(
        received.take(2).map((e) => e['type']), ['presence.set', 'room.join']);
    final signals = received.skip(2);
    expect(signals.map((e) => e['payload']['type']),
        ['offer', 'candidate', 'hangup']);
    for (final event in signals) {
      expect(event['type'], 'webrtc.signal');
      expect(event['target_id'], 'fresh-peer');
      expect(event['chat_id'], 'room');
      expect(event['payload']['call_id'], freshId);
    }
  });

  test('Chat fetches ICE before peers and restarts without adding public STUN',
      () async {
    final manager = CallSessionManager.instance;
    manager.endCall(notifyPeer: false);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const native = MethodChannel('ligament/callkit');
    const media = MethodChannel('FlutterWebRTC.Method');
    const events = [
      'FlutterWebRTC.Event',
      'FlutterWebRTC/Texture1',
      'FlutterWebRTC/Texture2',
      'FlutterWebRTC/peerConnectionEventfresh-pc',
    ];
    for (final name in events) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(native,
        (call) async => call.method == 'ensurePermissions' ? true : null);
    var texture = 0;
    final configurations = <Map<String, dynamic>>[];
    messenger.setMockMethodCallHandler(media, (call) async {
      switch (call.method) {
        case 'createVideoRenderer':
          return {'textureId': ++texture};
        case 'getUserMedia':
          return {'streamId': 'local-stream'};
        case 'createPeerConnection':
          final args = call.arguments as Map;
          configurations.add(Map<String, dynamic>.from(args['configuration'] as Map));
          return {'peerConnectionId': 'fresh-pc'};
        case 'setConfiguration':
          final args = call.arguments as Map;
          configurations.add(Map<String, dynamic>.from(args['configuration'] as Map));
          return null;
        case 'createOffer':
          return {'type': 'offer', 'sdp': 'v=0\r\n'};
        default:
          return null;
      }
    });
    addTearDown(() async {
      manager.endCall(notifyPeer: false);
      manager.onFetchIceServers = null;
      manager.setConfiguredIceServers([]);
      await manager.disposeRenderers();
      for (final name in events) {
        messenger.setMockMethodCallHandler(MethodChannel(name), null);
      }
      messenger.setMockMethodCallHandler(media, null);
      messenger.setMockMethodCallHandler(native, null);
    });
    var fetches = 0;
    final fresh = <Map<String, dynamic>>[
      {
        'urls': ['turns:relay.example.test:443?transport=tcp'],
        'username': 'fresh-subject',
        'credential': 'fresh-credential',
      }
    ];
    manager.setConfiguredIceServers([
      {
        'urls': ['stun:old.example.test:3478']
      }
    ]);
    manager.onFetchIceServers = () async => ++fetches == 1 ? fresh : [];
    final offered = Completer<void>();
    manager.onSendSignal = (_, __, signal) {
      if (signal['type'] == 'offer' && !offered.isCompleted) offered.complete();
      return true;
    };
    manager.startCall(
        chatId: 'room',
        chatTitle: 'ICE',
        targetUserId: 'peer',
        isVideo: false);
    await offered.future.timeout(const Duration(seconds: 5));
    expect(fetches, 1);
    expect(configurations.single['iceServers'], fresh);

    await messenger.handlePlatformMessage(
        'FlutterWebRTC/peerConnectionEventfresh-pc',
        const StandardMethodCodec().encodeSuccessEnvelope(
            {'event': 'peerConnectionState', 'state': 'connected'}),
        (_) {});
    await Future<void>.delayed(Duration.zero);
    expect(manager.status, CallStatus.connected);
    await manager.performIceRestart();
    expect(fetches, 2);
    expect(configurations.last['iceServers'], isEmpty);
    expect(configurations.last['bundlePolicy'], 'max-bundle');
    expect(configurations.last['sdpSemantics'], 'unified-plan');
  });
}
