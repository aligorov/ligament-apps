import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/services/link_host_recorder.dart';
import 'package:ligament_authenticator/services/link_host_session.dart';
import 'package:ligament_authenticator/services/link_spool_storage.dart';

List<int> _extractSeqs(Map<String, dynamic> batch) => [
      for (final frame in (batch['frames'] as List? ?? [])) frame['seq'] as int,
      for (final event in (batch['events'] as List? ?? [])) event['seq'] as int,
    ]..sort();

LinkRecorderBatchAck _makeAck(Map<String, dynamic> batch) =>
    LinkRecorderBatchAck(
      ackHighWatermarkSeq: _extractSeqs(batch)
          .fold<int>(0, (high, seq) => seq > high ? seq : high),
      firstFrameAcked: true,
      leaseExpiresAt: DateTime.now().add(const Duration(seconds: 45)),
    );

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('a revoked host stops collecting and never retries the refused batch',
      () async {
    for (final code in [401, 403, 410]) {
      var attempts = 0;
      var stopped = 0;
      final rec = LinkHostRecorder(
          sessionId: 'refused',
          config: const LinkRecordingConfig(enabled: true, spoolEnabled: false),
          onAccessRevoked: () => stopped++,
          sendBatch: (batch) async {
            attempts++;
            throw LinkRecorderHttpException(
                statusCode: code,
                code: 'disabled',
                server: 'localhost',
                route: 'batch',
                requestId: 1);
          });
      rec.start();
      rec.enqueueFrame(frameKind: 'keyframe', payload: Uint8List.fromList([2]));
      expect(await rec.flushAndVerifyHealth(), isFalse);
      expect(rec.acceptingFrames, isFalse);
      expect(stopped, 1);
      final seq = rec.nextSeq;
      rec.enqueueFrame(frameKind: 'periodic', payload: Uint8List.fromList([5]));
      expect(rec.nextSeq, seq);
      expect(await rec.stop(), isFalse);
      expect(attempts, 1);
    }
  });

  test('SOS uses the current device and waits for matching Core permission',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const id = '550e8400-e29b-41d4-a716-446655440000';
    final origin = 'http://127.0.0.1:${server.port}';
    final client = ApiClient(baseUrl: origin, token: 'device-fixture');
    var status = 200;
    var changeDevice = false;
    final response = <String, dynamic>{
      'session_id': id,
      'enabled': true,
      'epoch': 2,
      'high_watermark_seq': 43,
      'mandatory': true,
      'failure_policy': 'strict',
      'effective_mode': 'record_only',
      'profile': 'balanced',
      'ingest_url': 'https://ignored.invalid/batch',
      'ingest_token': 'ignored',
    };
    server.listen((r) async {
      expect(r.method, 'POST');
      expect(r.uri.path, '/api/v1/link/sessions/$id/recorder/start');
      expect(r.headers.value('authorization'), 'Bearer device-fixture');
      await r.drain<void>();
      if (changeDevice) client.token = 'different';
      r.response.statusCode = status;
      r.response.write(jsonEncode(response));
      await r.response.close();
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      Future<Map<String, dynamic>> start() => client.startSupportRecording(id);
      final config = LinkRecordingConfig.fromWire(await start());
      expect(config.isActive, isTrue);
      expect(config.isStrict, isTrue);
      expect(config.requireFirstFrame, isTrue);
      expect(
          config.ingestUrl, '$origin/api/v1/link/sessions/$id/recorder/batch');
      expect(config.ingestToken, 'device-fixture');
      expect(config.epoch, 2);
      expect(config.highWatermarkSeq, 43);
      final original = <String, dynamic>{
        'enabled': true,
        'mandatory': true,
        'failure_policy': 'strict',
        'epoch': 1,
        'high_watermark_seq': 10,
        'refresh_policy': true,
        'ingest_url': config.ingestUrl,
        'ingest_token': config.ingestToken,
      };
      final current = await resolveHostRecording(id, original);
      expect(current.epoch, 2);
      expect(current.highWatermarkSeq, 43);
      expect(current.ingestUrl, config.ingestUrl);
      await expectLater(
          resolveHostRecording('different', original), throwsFormatException);
      for (final entry in <String, dynamic>{
        'session_id': 'unrelated',
        'effective_mode': 'unknown',
        'epoch': 0,
        'mandatory': 'false',
        'failure_policy': 'unknown',
        'high_watermark_seq': -1,
      }.entries) {
        final prior = response[entry.key];
        response[entry.key] = entry.value;
        await expectLater(start(), throwsFormatException);
        response[entry.key] = prior;
      }
      response['enabled'] = false;
      expect((await start())['ingest_token'], isNull);
      response['unavailable'] = true;
      response['retryable'] = true;
      final unavailable = await start();
      await expectLater(
          resolveHostRecording(id, original), throwsA(isA<Exception>()));
      expect(unavailable['retryable'], isTrue);
      expect(LinkRecordingConfig.fromWire(unavailable).isActive, isFalse);
      status = 502;
      await expectLater(start(), throwsA(isA<ApiException>()));
      status = 200;
      response['enabled'] = true;
      response.remove('unavailable');
      changeDevice = true;
      await expectLater(start(), throwsFormatException);
    }, _LoopbackHttpOverrides());
  });

  test('strict screen admission waits for an image from this host', () async {
    final rec = LinkHostRecorder(
      sessionId: 'restarted',
      config: const LinkRecordingConfig(
          enabled: true,
          epoch: 2,
          highWatermarkSeq: 45,
          mandatory: true,
          requireFirstFrame: true,
          failurePolicy: 'strict',
          spoolEnabled: false),
      sendBatch: (batch) async => _makeAck(batch),
    );
    rec.start();
    rec.captureUnavailable('primary');
    await rec.flushAndVerifyHealth();
    expect(rec.firstFrameAcked, isFalse);
    expect(await rec.confirmFirstScreenFrame(), isFalse);
    rec.enqueueFrame(
        frameKind: 'keyframe', payload: Uint8List.fromList([1, 2, 3]));
    expect(await rec.confirmFirstScreenFrame(), isTrue);
    expect(rec.ackedSeq, rec.nextSeq);
    expect(await rec.stop(), isTrue);
  });

  test(
      'End-to-End: network stall causes spooling to disk; session continues and drains spool on network recovery',
      () async {
    final violations = <String>[];
    final uploadedBatches = <Map<String, dynamic>>[];
    var networkAvailable = false;

    final tempDir = await Directory.systemTemp.createTemp('e2e_spool_');
    final spool = LinkSpoolStorage(
      sessionId: '550e8400-e29b-41d4-a716-446655440000',
      storageDir: tempDir,
    );

    try {
      final recorder = LinkHostRecorder(
        sessionId: '550e8400-e29b-41d4-a716-446655440000',
        config: const LinkRecordingConfig(
          enabled: true,
          mandatory: true,
          failurePolicy: 'resilient',
          maxQueueBytes: 4096, // Compact RAM queue to test spilling
          maxAckLag: Duration(seconds: 15),
        ),
        spool: spool,
        onMandatoryViolation: violations.add,
        sendBatch: (batch) async {
          if (!networkAvailable) {
            throw const SocketException('Connection refused / network lag');
          }
          uploadedBatches
              .add(jsonDecode(jsonEncode(batch)) as Map<String, dynamic>);
          return _makeAck(batch);
        },
      );

      recorder.start();

      // 1. Generate frames and inputs while network is DOWN
      for (var i = 0; i < 400; i++) {
        recorder.observeControlInput({'type': 'wheel', 'deltaY': i});
        recorder.enqueueFrame(
          frameKind: 'activity',
          payload: Uint8List.fromList(List.filled(30, i % 256)),
        );
      }

      // Try flushing while network is down - should not terminate session
      final flushResultDuringStall = await recorder.flushAndVerifyHealth();
      expect(flushResultDuringStall, isTrue,
          reason: 'flush in resilient mode returns true even with network lag');
      expect(violations, isEmpty,
          reason: 'session must NOT be rejected in resilient mode');

      // Verify that data was written to disk spool
      expect(await spool.hasPending(), isTrue,
          reason: 'spool must hold chunks on disk');
      final spooledFiles = await spool.getPendingBatches();
      expect(spooledFiles.length, greaterThan(0));

      // 2. RESTORE NETWORK
      networkAvailable = true;

      // 3. Trigger flush cycle - it must drain disk spool first, then live queue
      final flushResultAfterRecovery = await recorder.flushAndVerifyHealth();
      expect(flushResultAfterRecovery, isTrue);
      expect(uploadedBatches.length, greaterThan(0),
          reason: 'spooled chunks must be uploaded to server');

      // Verify spool has drained on disk
      expect(await spool.hasPending(), isFalse,
          reason: 'spool files must be deleted after server ACK');

      // 4. Clean stop
      final stopSuccess = await recorder.stop(reason: 'session_ended');
      expect(stopSuccess, isTrue);
      expect(violations, isEmpty);
    } finally {
      await spool.clear();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });
  test('a partial disk ACK blocks subsequent disk and live batches', () async {
    final dir = await Directory.systemTemp.createTemp('recorder_prefix_');
    const session = '550e8400-e29b-41d4-a716-446655440000';
    final spool = LinkSpoolStorage(sessionId: session, storageDir: dir);
    addTearDown(spool.clear);
    final sent = <List<int>>[];
    var online = false;
    var partial = 0;
    final recorder = LinkHostRecorder(
      sessionId: session,
      config: const LinkRecordingConfig(
        enabled: true,
        mandatory: true,
        failurePolicy: 'resilient',
        maxQueueBytes: 18000,
        maxAckLag: Duration(seconds: 45),
      ),
      spool: spool,
      sendBatch: (batch) async {
        final seqs = _extractSeqs(batch);
        sent.add(seqs);
        if (!online) {
          return LinkRecorderBatchAck(
            ackHighWatermarkSeq: partial,
            firstFrameAcked: true,
            leaseExpiresAt: DateTime.now().add(const Duration(minutes: 1)),
          );
        }
        return _makeAck(batch);
      },
    );
    for (var i = 0; i < 120; i++) {
      recorder.enqueueFrame(
          frameKind: 'activity', payload: Uint8List.fromList([i]));
      recorder.observeControlInput({'type': 'wheel', 'deltaY': i});
    }
    await recorder.flushAndVerifyHealth();
    final files = await spool.getPendingBatches();
    expect(files.length, greaterThanOrEqualTo(2));
    expect(sent.length, 1);
    expect(recorder.firstFrameAcked, isFalse);
    expect(recorder.ackedSeq, 0);
    recorder.observeControlInput({'type': 'wheel', 'deltaY': 512});
    partial = sent.single.last - 1;
    await recorder.flushAndVerifyHealth();
    expect(sent.length, 2);
    expect(sent.first, sent.last);
    expect(recorder.firstFrameAcked, isFalse);
    expect((await spool.getPendingBatches()).length, files.length);
    online = true;
    await recorder.flushAndVerifyHealth();
    expect(sent.skip(2).expand((seqs) => seqs).toList(),
        List.generate(recorder.nextSeq, (i) => i + 1));
    expect(recorder.firstFrameAcked, isTrue);
    expect(await spool.hasPending(), isFalse);
    expect(recorder.queuedBytes, 0);
  });

  test('failed disk write leaves the entire prefix available in memory',
      () async {
    final dir = await Directory.systemTemp.createTemp('recorder_io_');
    const session = '550e8400-e29b-41d4-a716-446655440001';
    final spool = LinkSpoolStorage(
      sessionId: session,
      storageDir: dir,
      freeBytesChecker: () =>
          throw const FileSystemException('disk unavailable'),
    );
    addTearDown(spool.clear);
    final delivered = <int>[];
    final recorder = LinkHostRecorder(
      sessionId: session,
      spool: spool,
      config: const LinkRecordingConfig(
        enabled: true,
        mandatory: true,
        failurePolicy: 'resilient',
        maxQueueBytes: 4096,
      ),
      sendBatch: (batch) async {
        delivered.addAll(_extractSeqs(batch));
        return _makeAck(batch);
      },
    );
    for (var i = 0; i < 50; i++) {
      recorder.observeControlInput({'type': 'wheel', 'deltaY': i});
    }
    await recorder.flushAndVerifyHealth();
    await recorder.flushAndVerifyHealth();
    expect(delivered, List.generate(recorder.nextSeq, (i) => i + 1));
    expect(recorder.queuedBytes, 0);
  });

  test(
      'after restart the sealed prefix precedes new frames and is never overwritten',
      () async {
    final dir = await Directory.systemTemp.createTemp('recorder_resume_');
    const id = '550e8400-e29b-41d4-a716-446655440000';
    final old = LinkSpoolStorage(sessionId: id, storageDir: dir);
    addTearDown(old.clear);
    final batch = {
      'session_id': id,
      'epoch': 2,
      'frames': [
        {'seq': 12}
      ],
      'events': [
        {'seq': 11}
      ],
    };
    await old.writeBatch(1, batch);
    final restored = LinkSpoolStorage(sessionId: id, storageDir: dir);
    await expectLater(restored.writeBatch(1, {'seq': 13}),
        throwsA(isA<FileSystemException>()));
    expect(
        await restored.readBatch((await restored.getPendingBatches()).single),
        batch);
    final wire = <int>[];
    final rec = LinkHostRecorder(
      sessionId: id,
      config: const LinkRecordingConfig(
          enabled: true, epoch: 2, highWatermarkSeq: 10),
      spool: LinkSpoolStorage(sessionId: id, storageDir: dir),
      sendBatch: (value) async {
        wire.addAll(_extractSeqs(value));
        return _makeAck(value);
      },
    );
    rec.start();
    rec.enqueueFrame(frameKind: 'keyframe', payload: Uint8List.fromList([9]));
    expect(await rec.stop(), isTrue);
    expect(wire, [11, 12, 13, 14]);
    expect(await dir.exists(), isFalse);
  });

  test('a changing screen is retained above the half-full queue threshold',
      () async {
    final frames = <String>[];
    final rec = LinkHostRecorder(
        sessionId: 'busy',
        config: const LinkRecordingConfig(
            enabled: true, spoolEnabled: false, maxQueueBytes: 8192),
        sendBatch: (batch) async {
          for (final f in batch['frames'] as List) {
            frames.add(f['payload_base64'] as String);
          }
          return _makeAck(batch);
        });
    rec.start();
    final first = Uint8List(3100);
    final second = Uint8List.fromList([1, 2, 3]);
    expect(rec.enqueueFrame(frameKind: 'periodic', payload: first), isTrue);
    expect(rec.isThrottled, isTrue);
    expect(rec.enqueueFrame(frameKind: 'periodic', payload: second), isTrue);
    expect(rec.enqueueFrame(frameKind: 'periodic', payload: second), isTrue);
    expect(await rec.stop(), isTrue);
    expect(frames, [base64Encode(first), base64Encode(second)]);
  });

  test(
      'an unavailable screen is marked once per gap and recovery keeps the first image',
      () async {
    final kinds = <String>[];
    final rec = LinkHostRecorder(
      sessionId: 'gap',
      config: const LinkRecordingConfig(enabled: true),
      sendBatch: (batch) async {
        for (final frame in batch['frames'] as List) {
          kinds.add(frame['frame_kind'] as String);
        }
        return _makeAck(batch);
      },
    );
    rec.start();
    rec.enqueueFrame(frameKind: 'periodic', payload: Uint8List.fromList([9]));
    rec.captureUnavailable('primary');
    rec.captureUnavailable('primary');
    rec.enqueueFrame(frameKind: 'periodic', payload: Uint8List.fromList([9]));
    expect(await rec.stop(), isTrue);
    expect(kinds, ['periodic', 'capture_unavailable', 'periodic']);
  });

  test(
      'completion requires a real ACK and a repeated stop retries only completion',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const id = '550e8400-e29b-41d4-a716-446655440000';
    var completions = 0;
    var batches = 0;
    server.listen((req) async {
      expect(req.uri.path, '/complete');
      expect(req.headers.value('authorization'), 'Bearer sample');
      final data = jsonDecode(await utf8.decoder.bind(req).join());
      expect(data['epoch'], 2);
      completions++;
      if (completions == 1) req.response.statusCode = 502;
      req.response.write(jsonEncode({
        'ok': completions != 2,
        'session_id': id,
        'epoch': completions == 3 ? 3 : 2,
      }));
      await req.response.close();
    });
    final rec = LinkHostRecorder(
      sessionId: id,
      config: LinkRecordingConfig(
          enabled: true,
          epoch: 2,
          ingestUrl: 'http://127.0.0.1:${server.port}/batch',
          ingestToken: 'sample'),
      sendBatch: (batch) async {
        batches++;
        return _makeAck(batch);
      },
    );
    LinkHostRecorder.closeSharedClient();
    addTearDown(LinkHostRecorder.closeSharedClient);
    await HttpOverrides.runWithHttpOverrides(() async {
      rec.start();
      expect(await rec.stop(), isFalse);
      expect(rec.isTailFlushed, isFalse);
      expect(await rec.stop(), isFalse);
      expect(await rec.stop(), isFalse);
      expect(await rec.stop(), isTrue);
      expect(await rec.stop(), isTrue);
    }, _LoopbackHttpOverrides());
    expect(completions, 4);
    expect(batches, 1);
  });

  test('HTTP ACK must belong to the submitted session and epoch', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = _LoopbackHttpOverrides().createHttpClient(null);
    addTearDown(() => client.close(force: true));
    final batch = {'session_id': 'session-a', 'epoch': 7};
    var changes = <String, dynamic>{};
    server.listen((r) async {
      await r.drain();
      r.response.write(jsonEncode({
        ...batch,
        'ack_high_watermark_seq': 1,
        'first_frame_acked': true,
        'lease_expires_at':
            DateTime.now().add(const Duration(seconds: 30)).toIso8601String(),
        'lease_ttl_ms': 30000,
        ...changes,
      }));
      await r.response.close();
    });
    Future<LinkRecorderBatchAck> send() =>
        LinkHostRecorder.defaultHttpSendBatch(
          'http://127.0.0.1:${server.port}/batch',
          'test',
          batch,
          client: client,
        );
    expect((await send()).ackHighWatermarkSeq, 1);
    for (final delta in <Map<String, dynamic>>[
      {'session_id': 'session-b'},
      {'epoch': 8},
      {'status': 'buffered_locally'},
      {'ack_high_watermark_seq': 1.5},
    ]) {
      changes = delta;
      await expectLater(send(), throwsFormatException);
    }
  });
}
