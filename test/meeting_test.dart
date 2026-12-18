import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/models/meeting.dart';

void main() {
  const id = 'f7e43bb6-2300-480b-b78a-3ef5dd4b7dbd';
  final key = 'k' * 43;
  final ticket = 't' * 43;
  final path = '/meet/$id#$key';
  final base = Uri.parse('https://example.org');
  final guest = base.resolve(path);
  final response = {'path': path, 'id': id, 'title': 'Demo', 'ticket': ticket};

  test('only share the exact invitation, restrict the proof to this origin',
      () {
    expect(MeetingLaunch.accepts(base, guest), isTrue);
    final entry = MeetingLaunch.fromJson(base, response);
    expect(entry.invitation, guest);
    expect(entry.browserUri.fragment, '$key.$ticket');
    for (final url in [
      guest.replace(host: 'example.org.fake'),
      guest.replace(userInfo: 'admin'),
      guest.replace(scheme: 'http'),
      guest.replace(port: 8888),
      guest.replace(query: 'token=123'),
      guest.replace(fragment: 'bad'),
      guest.replace(path: '/admin'),
      entry.browserUri,
    ]) {
      expect(MeetingLaunch.accepts(base, url), isFalse, reason: '$url');
    }
    expect(
        () => MeetingLaunch.fromJson(
            base, {...response, 'path': '//evil.test$path'}),
        throwsFormatException);
    expect(
        () => MeetingLaunch.fromJson(base, response,
            expected: guest.replace(fragment: ticket)),
        throwsFormatException);
    expect(() => MeetingLaunch.fromJson(base, {...response, 'id': 'other'}),
        throwsFormatException);
  });

  test('meeting requests do not follow redirects', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final api = ApiClient(baseUrl: base, token: 'device');
    var requests = 0;
    server.listen((req) async {
      requests++;
      await req.drain<void>();
      expect(req.uri.path, isNot('/other'));
      await req.response.redirect(Uri.parse('$base/other'), status: 307);
    });
    await expectLater(
        api.joinMeeting(Uri.parse('$base$path')), throwsA(isA<ApiException>()));
    await expectLater(
        api.createMeeting('Demo', id), throwsA(isA<ApiException>()));
    expect(requests, 2);
  });

  test('launch via device session does not send tokens in the request URI',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final api =
        ApiClient(baseUrl: 'http://127.0.0.1:${server.port}', token: 'device');
    final calls = <String>[];
    server.listen((req) async {
      calls.add(req.uri.path);
      expect(req.uri.hasQuery, isFalse);
      expect(req.headers.value('Authorization'), 'Bearer device');
      if (req.method == 'GET') {
        expect(req.headers.value('X-Meeting-Key'), key);
      } else {
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        expect(body, {'request_id': id, 'title': 'Demo'});
      }
      req.response.write(jsonEncode(response));
      await req.response.close();
    });
    final launch = await api.createMeeting('Demo', id);
    final joined = await api.joinMeeting(launch.invitation);
    expect(joined.invitation, launch.invitation);
    expect(joined.browserUri.fragment, '$key.$ticket');
    await expectLater(api.joinMeeting(guest), throwsFormatException);
    expect(calls, [
      '/apps/chat/api/v1/conferences',
      '/apps/chat/api/v1/conferences/$id/identity'
    ]);
  });
}
