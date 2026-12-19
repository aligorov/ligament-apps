import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/models/ice_server_config.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/services/call_session_manager.dart';
import 'package:ligament_authenticator/services/support_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final previousOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  tearDownAll(() => HttpOverrides.global = previousOverrides);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  const oldServers = <Map<String, dynamic>>[
    {
      'urls': ['turns:old.example.test:443?transport=tcp'],
      'username': '1:expired-subject',
      'credential': 'old-credential',
    }
  ];

  Future<ApiClient> serve(
      Future<void> Function(HttpRequest) handleRequest) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen(handleRequest);
    return ApiClient(
        baseUrl: 'http://127.0.0.1:${server.port}', token: 'device-token');
  }

  AuthState authenticated(ApiClient api) {
    final auth = AuthState()
      ..api = api
      ..token = 'device-token'
      ..currentUser = {'username': 'audit-user'};
    auth.iceServers = List.of(oldServers);
    auth.support.setIceServers(List.of(oldServers));
    CallSessionManager.instance.setConfiguredIceServers(List.of(oldServers));
    addTearDown(() {
      CallSessionManager.instance.onFetchIceServers = null;
      CallSessionManager.instance.setConfiguredIceServers([]);
      auth.telemetry.stopReporting();
      auth.ws.disconnect();
    });
    return auth;
  }

  test('new peer fetches current credentials despite a nonempty expired cache',
      () async {
    var requests = 0;
    final client = await serve((request) async {
      requests++;
      expect(request.uri.path, '/api/v1/app/ice-servers');
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'ice_servers': [
          {
            'urls': ['turns:current.example.test:443?transport=tcp'],
            'username': 'fresh-$requests',
            'credential': 'fresh-credential',
          }
        ]
      }));
      await request.response.close();
    });
    final auth = authenticated(client);
    final fetch = CallSessionManager.instance.onFetchIceServers!;

    expect((await fetch()).single['username'], 'fresh-1');
    expect((await fetch()).single['username'], 'fresh-2');
    expect(requests, 2);
    expect(auth.iceServers.single['username'], 'fresh-2');
    expect(auth.support.effectiveIceServers.single['username'], 'fresh-2');
    expect(CallSessionManager.instance.configuredIceServers.single['username'],
        'fresh-2');
  });

  test('successful empty response clears every ICE configuration', () async {
    final client = await serve((request) async {
      request.response.write('{"ice_servers":[]}');
      await request.response.close();
    });
    final auth = authenticated(client);

    expect(await CallSessionManager.instance.onFetchIceServers!(), isEmpty);
    expect(auth.iceServers, isEmpty);
    expect(auth.support.effectiveIceServers, isEmpty);
    expect(CallSessionManager.instance.configuredIceServers, isEmpty);
  });

  test('configuration failure differs from an authoritative empty response',
      () async {
    final client = await serve((request) async {
      request.response.statusCode = 503;
      request.response.write('{}');
      await request.response.close();
    });
    final auth = authenticated(client);

    await expectLater(CallSessionManager.instance.onFetchIceServers!(),
        throwsA(isA<ApiException>()));
    expect(auth.iceServers, oldServers);
  });

  test('stale credential response cannot update a different Core session',
      () async {
    final ready = Completer<void>();
    final release = Completer<void>();
    final client = await serve((request) async {
      ready.complete();
      await release.future;
      request.response.write(jsonEncode({'ice_servers': oldServers}));
      await request.response.close();
    });
    final auth = authenticated(client);
    final fetching = CallSessionManager.instance.onFetchIceServers!();
    final stale = expectLater(fetching, throwsStateError);
    await ready.future;
    auth.api = ApiClient(baseUrl: 'https://new.example.test', token: 'new');
    auth.token = 'new';
    auth.iceServers = [];
    release.complete();
    await stale;

    expect(auth.iceServers, isEmpty);
  });

  test('Support accepts an authoritative empty ICE list', () {
    final service = SupportService();
    service.setIceServers(List.of(oldServers));
    service.setIceServers([]);
    expect(service.effectiveIceServers, isEmpty);
  });

  test('changing Core clears ICE in AuthState, Support and Chat', () async {
    final auth = authenticated(
        ApiClient(baseUrl: 'https://old.example.test', token: 'device-token'));
    await auth.setServerUrl('https://new.example.test');

    expect(auth.iceServers, isEmpty);
    expect(auth.support.effectiveIceServers, isEmpty);
    expect(CallSessionManager.instance.configuredIceServers, isEmpty);
    expect(auth.api!.baseUrl, 'https://new.example.test');
  });

  test('decoder preserves secure TURN, IPv6 and STUN server choices', () {
    expect(
        decodeIceServers([
          {
            'urls': ['turns:[2001:db8::2]:443?transport=tcp'],
            'username': 'subject',
            'credential': 'credential',
          },
          {'urls': 'stun:stun.example.test:3478'},
          {'urls': 'stuns:stun.example.test:443'},
        ]),
        [
          {
            'urls': ['turns:[2001:db8::2]:443?transport=tcp'],
            'username': 'subject',
            'credential': 'credential',
          },
          {
            'urls': ['stun:stun.example.test:3478']
          },
          {
            'urls': ['stuns:stun.example.test:443']
          },
        ]);
  });

  test('decoder rejects invalid configuration as a whole', () {
    for (final value in <Object?>[
      null,
      [42],
      [
        {'urls': 'https://invalid.example.test'}
      ],
      [
        {'urls': 'stun:example.test:65536'}
      ],
      [
        {'urls': 'turns:example.test:443?transport=udp'}
      ],
      [
        {'urls': 'turn:example.test:3478'}
      ],
      [
        {
          'urls': 'turn:example.test:3478',
          'username': 'subject',
          'credential': {'set': true}
        }
      ],
      [
        {'urls': 'stun:valid.example.test:3478'},
        {'urls': []},
      ],
    ]) {
      expect(() => decodeIceServers(value), throwsFormatException);
    }
  });
}
