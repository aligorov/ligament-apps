import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/services/call_session_manager.dart';
import 'package:ligament_authenticator/services/chat_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = '11111111-1111-4111-8111-111111111111';
  const second = 'abcdef12-2222-4222-8222-222222222222';
  const native = MethodChannel('ligament/callkit');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late CallSessionManager manager;
  final sent = <Map<String, Object?>>[];

  setUpAll(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    manager = CallSessionManager.instance;
    messenger.setMockMethodCallHandler(native, (_) async => true);
  });

  setUp(() {
    ChatService.instance.resetForTest();
    manager.endCall(notifyPeer: false);
    sent.clear();
    manager.onSendSignal = (peer, chat, payload) {
      sent.add({'to': peer, 'chat': chat, ...payload});
      return true;
    };
  });
  tearDown(() {
    manager.endCall(notifyPeer: false);
    manager.onSendSignal = null;
  });
  tearDownAll(() {
    messenger.setMockMethodCallHandler(native, null);
    debugDefaultTargetPlatformOverride = null;
  });

  void receive(String type,
      {String? id,
      String peer = 'alice',
      String chat = 'room',
      int? expiresAt}) {
    ChatService.instance.onWebSocketEvent({
      'type': 'webrtc.signal',
      'chat_id': chat,
      'target_id': peer,
      'payload': {
        'type': type,
        if (id != null) 'call_id': id,
        if (expiresAt != null) 'expires_at': expiresAt,
        if (type == 'offer') 'sdp': 'v=0\r\n',
      },
    });
  }

  for (final ending in ['rejected', 'hangup']) {
    test('ringing and local $ending carry the ID of the same offer', () {
      receive('offer', id: first);
      expect(manager.status, CallStatus.incoming);
      if (ending == 'rejected') {
        manager.rejectIncomingCall();
      } else {
        manager.endCall(notifyPeer: true);
      }
      expect(manager.status, CallStatus.idle);
      expect(sent, [
        {'to': 'alice', 'chat': 'room', 'type': 'ringing', 'call_id': first},
        {'to': 'alice', 'chat': 'room', 'type': ending, 'call_id': first},
      ]);
    });
  }

  test(
      'busy identifies the competing offer, including a repeat caller in the same room',
      () {
    receive('offer', id: first);
    for (final (peer, room) in [('alice', 'room'), ('carol', 'other')]) {
      receive('offer', id: second, peer: peer, chat: room);
      expect(sent.last, {
        'to': peer,
        'chat': room,
        'type': 'busy',
        'device_busy': true,
        'call_id': second
      });
      expect(manager.currentCallId, first);
      expect(manager.targetUserId, 'alice');
      expect(manager.status, CallStatus.incoming);
    }
    expect(sent.length, 3);
  });

  test(
      'late signals from a previous call, another room or another peer leave a new offer active',
      () {
    receive('offer', id: first);
    receive('hangup', id: first);
    receive('offer', id: second);
    for (final type in ['busy', 'offline', 'rejected', 'hangup', 'cancel']) {
      receive(type, id: first);
      receive(type, id: second, peer: 'carol');
      receive(type, id: second, chat: 'other');
      expect(manager.currentCallId, second, reason: type);
      expect(manager.status, CallStatus.incoming, reason: type);
    }
    receive('cancel', id: second);
    expect(manager.status, CallStatus.idle);
    expect(sent.map((signal) => signal['type']), ['ringing', 'ringing']);
  });

  test(
      'outgoing call rings only after an acknowledgement for its room, peer and ID',
      () {
    manager.startCall(
      chatId: 'room',
      chatTitle: 'Alice',
      targetUserId: 'alice',
      isVideo: false,
    );
    final id = manager.currentCallId;
    expect(id, isNotEmpty);
    receive('ringing', id: first);
    receive('ringing', id: id, peer: 'carol');
    receive('ringing', id: id, chat: 'other');
    expect(manager.status, CallStatus.calling);
    receive('ringing', id: id);
    expect(manager.status, CallStatus.ringing);
    receive('rejected', id: id);
    expect(manager.status, CallStatus.idle);
  });

  test(
      'an unidentified legacy offer uses a local native UUID and keeps it off the wire',
      () {
    receive('offer');
    expect(manager.currentCallId, isNotEmpty);
    expect(sent.single, {'to': 'alice', 'chat': 'room', 'type': 'ringing'});
    receive('cancel', peer: 'carol');
    receive('cancel', chat: 'other');
    expect(manager.status, CallStatus.incoming);
    manager.rejectIncomingCall();
    expect(sent.last, {'to': 'alice', 'chat': 'room', 'type': 'rejected'});
    receive('offer');
    receive('hangup');
    expect(manager.status, CallStatus.idle);
  });

  test(
      'expired offers are silent and only their own visible invitation can expire',
      () {
    final past = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 5;
    receive('offer', id: first, expiresAt: past);
    expect(sent, isEmpty);
    expect(manager.status, CallStatus.idle);
    receive('offer', id: second, expiresAt: past + 60);
    receive('offer', id: first, expiresAt: past);
    expect(manager.currentCallId, second);
    expect(manager.status, CallStatus.incoming);
    receive('offer', id: second, expiresAt: past);
    expect(manager.status, CallStatus.idle);
    expect(sent.map((signal) => signal['type']), ['ringing']);
  });

  Future<void> nativeEnd(String id) async {
    await messenger.handlePlatformMessage(
      native.name,
      native.codec.encodeMethodCall(MethodCall('onCallEnded', {'uuid': id})),
      (_) {},
    );
  }

  for (final legacy in [false, true]) {
    test(
        'delayed CallKit end ignores the old UUID when the next offer is ${legacy ? 'legacy' : 'identified'}',
        () async {
      receive('offer', id: first);
      receive('cancel', id: first);
      receive('offer', id: legacy ? null : second);
      final current = manager.currentCallId;
      await nativeEnd(first);
      expect(manager.currentCallId, current);
      expect(manager.status, CallStatus.incoming);
      expect(sent.length, 2);
      await nativeEnd(current.toUpperCase());
      expect(manager.status, CallStatus.idle);
      expect(sent.last, {
        'to': 'alice',
        'chat': 'room',
        'type': 'rejected',
        if (!legacy) 'call_id': second,
      });
    });
  }
}
