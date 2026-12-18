import 'dart:convert';
import 'dart:io';
import 'package:flutter_webrtc/flutter_webrtc.dart' show StatsReport;
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/services/call_session_manager.dart';

void main() {
  test('only outgoing audio bytes confirm recording transport', () {
    final unrelated = [
      StatsReport(
          'in', 'inbound-rtp', 1, {'kind': 'audio', 'bytesReceived': 100}),
      StatsReport('out', 'outbound-rtp', 1, {'kind': 'video', 'bytesSent': 42}),
      StatsReport('absent', 'outbound-rtp', 1, {'kind': 'audio'}),
    ];
    expect(recordingBytesSent(unrelated), isNull);
    expect(
        recordingBytesSent([
          ...unrelated,
          StatsReport('mic', 'outbound-rtp', 1,
              {'mediaType': 'audio', 'bytesSent': '52'}),
          StatsReport(
              'mic2', 'outbound-rtp', 1, {'kind': 'audio', 'bytesSent': 18}),
        ]),
        70);
  });
  test(
      'recording distinguishes old Chat, access, stale interval and network failure',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = ApiClient(baseUrl: 'http://127.0.0.1:${server.port}');
    int status = 405;
    String body = 'Method Not Allowed';
    server.listen((req) async {
      await req.drain<void>();
      req.response.statusCode = status;
      req.response.write(body);
      await req.response.close();
    });

    Future<void> check(Future<Object> result, RecordingIssue? issue) async {
      try {
        await result;
        fail('recording request should fail');
      } on ApiException catch (e) {
        expect(RecordingIssue.fromError(e), issue);
        expect(e.toString(), isNot(contains('secret')));
      }
    }

    await check(client.readCallRecording('abc'), RecordingIssue.incompatible);
    status = 403;
    body = '{"error":"secret"}';
    await check(client.sendCallRecordOffer('interval', sdp: 'sdp'),
        RecordingIssue.denied);
    body = '{"error":"recording_disabled"}';
    await check(client.toggleCallRecording('abc', record: true),
        RecordingIssue.disabled);
    body = '{"error":"recording_unavailable"}';
    await check(client.sendCallRecordOffer('interval', sdp: 'sdp'),
        RecordingIssue.inactive);
    status = 502;
    body = '{"error":"chat_recording_unsupported"}';
    await check(client.sendCallRecordOffer('interval', sdp: 'sdp'),
        RecordingIssue.incompatible);
    body = '{"error":"recorder_call_failed"}';
    await check(client.sendCallRecordOffer('interval', sdp: 'sdp'), null);
    status = 401;
    await check(client.readCallRecording('abc'), RecordingIssue.unauthorized);
    status = 404;
    body = '{"error":"call_not_found"}';
    expect((await client.readCallRecording('abc')).enabled, isFalse);
    status = 200;
    body = jsonEncode({
      'call_id': 'abc',
      'is_recorded': true,
      'recorder_session_id': 'session'
    });
    expect((await client.readCallRecording('abc')).intervalId, 'session');
    expect(ApiClient.debugRoute('/apps/chat/api/v1/calls/secret/record/offer'),
        '/apps/chat/api/v1/calls/{id}/record/offer');
  });
}
