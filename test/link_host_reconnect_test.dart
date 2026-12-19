import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/services/link_host_session.dart';

void main() {
  testWidgets('Link recovery cancels its previous failure deadline',
      (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const native = MethodChannel('FlutterWebRTC.Method');
    const events =
        MethodChannel('FlutterWebRTC/peerConnectionEventreconnect-peer');
    const generalEvents = MethodChannel('FlutterWebRTC.Event');
    final nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(generalEvents, (_) async => null);
    messenger.setMockMethodCallHandler(native, (call) async {
      nativeCalls.add(call);
      switch (call.method) {
        case 'createPeerConnection':
          return {'peerConnectionId': 'reconnect-peer'};
        case 'getDesktopSources':
          return {
            'sources': [
              {
                'id': 'screen',
                'name': 'Test screen',
                'type': 'screen',
                'thumbnailSize': {'width': 1, 'height': 1}
              }
            ]
          };
        case 'getDisplayMedia':
        case 'getUserMedia':
          return {'streamId': 'display', 'audioTracks': [], 'videoTracks': []};
        case 'getSources':
          return {'sources': []};
        case 'getTransceivers':
          return {'transceivers': []};
        case 'createAnswer':
          return {'type': 'answer', 'sdp': 'v=0\r\n'};
        default:
          return null;
      }
    });
    var failures = 0;
    var connected = 0;
    final host = FlutterLinkHostPeer(onConnected: () => connected++);
    addTearDown(() async {
      await host.close();
      messenger.setMockMethodCallHandler(native, null);
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(generalEvents, null);
    });
    await host.start(
        offerSdp: 'v=0\r\n',
        iceServers: [],
        allowControl: false,
        onCandidate: (_) {},
        onFailure: () => failures++);
    Future<void> state(String state) async {
      await messenger.handlePlatformMessage(
          'FlutterWebRTC/peerConnectionEventreconnect-peer',
          const StandardMethodCodec().encodeSuccessEnvelope(
              {'event': 'peerConnectionState', 'state': state}),
          (_) {});
      await tester.pump();
    }

    await state('connected');
    await state('disconnected');
    await tester.pump(const Duration(milliseconds: 500));
    await state('connected');
    await tester.pump(const Duration(seconds: 61));
    expect(failures, 0);
    expect(connected, 1);

    nativeCalls.clear();
    final fresh = <Map<String, dynamic>>[
      {
        'urls': ['turns:relay.example.test:443?transport=tcp'],
        'username': 'fresh-subject',
        'credential': 'fresh-password',
      }
    ];
    await host.renegotiateOffer('v=0\r\n', iceServers: fresh);
    expect(nativeCalls.take(2).map((call) => call.method),
        ['setConfiguration', 'setRemoteDescription']);
    final arguments = nativeCalls.first.arguments as Map;
    final configuration = arguments['configuration'] as Map;
    expect(configuration['iceServers'], fresh);
    expect(configuration['sdpSemantics'], 'unified-plan');

    await state('disconnected');
    await tester.pump(const Duration(seconds: 61));
    expect(failures, 1, reason: 'An unrecovered disconnect still times out');
  });
}
