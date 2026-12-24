import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/widgets/step_up_auth_dialog.dart';
import 'package:provider/provider.dart';

class _Verification extends ApiClient {
  _Verification() : super(baseUrl: 'https://verification.test');
  bool hasPasskey = true;
  int ttl = 15;
  String status = 'pending';
  final devices = <String>[];
  final cancelled = <String>[];
  int polls = 0;
  Completer<Map<String, dynamic>>? reply;
  Completer<void>? gate;
  final methods = <String>[];
  @override
  Future<Map<String, dynamic>> getLinkStepUpOptions() async => {
        'client_ip': '192.0.2.77',
        'has_totp': true,
        'has_passkey': hasPasskey,
        'devices': [
          {
            'id': 'tablet',
            'name': 'QA tablet',
            'is_online': true,
            'platform': 'android'
          }
        ],
      };
  @override
  Future<Map<String, dynamic>> beginLinkStepUpPush(
      String targetDeviceId) async {
    devices.add(targetDeviceId);
    return {
      'challenge_id': 'local-${devices.length}',
      'number_match': '41',
      'expires_in_seconds': ttl
    };
  }

  @override
  Future<Map<String, dynamic>> pollLinkStepUpPush(String challengeId) async {
    polls++;
    if (reply != null) return reply!.future;
    return {
      'status': status,
      if (status == 'approved') 'stepup_token': 'synthetic'
    };
  }

  @override
  Future<void> cancelLinkStepUpPush(String challengeId) async {
    cancelled.add(challengeId);
  }

  @override
  Future<Map<String, dynamic>> verifyLinkStepUp(
      {String? totpCode, bool? passkey}) async {
    methods.add(passkey == true ? 'local' : 'code');
    await gate?.future;
    return {'ok': true, 'stepup_token': 'synthetic'};
  }
}

class _LocalPrompt {
  bool accept = false;
  Future<bool> isDeviceSupported() async => true;
  Future<bool> authenticate(
          {required String localizedReason, required Object options}) async =>
      accept;
}

void main() {
  late _Verification api;
  late _LocalPrompt prompt;
  late List<String?> results;
  Future<void> pump(WidgetTester t) async {
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    await t.pump();
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await pump(t);
  }

  Future<void> open(WidgetTester t, {bool small = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = small ? const Size(390, 844) : const Size(1024, 900);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final auth = AuthState()..api = api;
    await t.pumpWidget(ChangeNotifierProvider<AuthState>.value(
        value: auth,
        child: MaterialApp(
            home: Scaffold(
          body: Builder(
              builder: (ctx) => TextButton(
                  onPressed: () async {
                    results.add(await StepUpVerificationDialog.show(ctx,
                        localAuth: prompt));
                  },
                  child: const Text('Open'))),
        ))));
    await tap(t, find.text('Open'));
    expect(find.text('QA tablet'), findsOneWidget);
  }

  setUp(() {
    api = _Verification();
    prompt = _LocalPrompt();
    results = [];
  });

  testWidgets(
      'MFA push selection, no parallel polling, change method and reject stale response',
      (t) async {
    api.reply = Completer<Map<String, dynamic>>();
    await open(t, small: true);
    await tap(t, find.text('QA tablet'));
    expect(find.text('41'), findsOneWidget);
    expect(api.devices, ['tablet']);
    await t.pump(const Duration(seconds: 4));
    expect(api.polls, 1);
    await tap(t, find.textContaining('Выбрать другой способ'));
    expect(api.cancelled, ['local-1']);
    api.reply!.complete({'status': 'approved', 'stepup_token': 'late'});
    await pump(t);
    expect(results, isEmpty);
    await tap(t, find.text('Отмена'));
    expect(results, [null]);
  });

  for (final outcome in ['denied', 'expired', 'timeout', 'approved']) {
    testWidgets('MFA push $outcome ends waiting', (t) async {
      if (outcome == 'timeout') {
        api.ttl = 1;
      } else {
        api.status = outcome;
      }
      await open(t);
      await tap(t, find.text('QA tablet'));
      await t.pump(const Duration(seconds: 2));
      await pump(t);
      expect(find.text('41'), findsNothing);
      if (outcome == 'timeout') expect(api.cancelled, ['local-1']);
      if (outcome == 'approved') {
        expect(results, ['synthetic']);
      } else {
        expect(
            find.textContaining(outcome == 'denied' ? 'отклонён' : 'истекло'),
            findsOneWidget);
        expect(results, isEmpty);
        await tap(t, find.text('Отмена'));
      }
    });
  }

  for (final enter in [true, false]) {
    testWidgets(
        'MFA code empty, change, validate and single submission enter=$enter',
        (t) async {
      api.hasPasskey = false;
      api.gate = Completer<void>();
      await open(t, small: true);
      expect(find.byIcon(Icons.fingerprint), findsNothing);
      await tap(t, find.byIcon(Icons.pin));
      await tap(t, find.text('Подтвердить кодом'));
      expect(api.methods, isEmpty);
      await t.enterText(find.byType(TextField), '123');
      await tap(t, find.textContaining('Выбрать другой способ'));
      await tap(t, find.byIcon(Icons.pin));
      expect(t.widget<TextField>(find.byType(TextField)).controller!.text,
          isEmpty);
      await t.enterText(find.byType(TextField), '123456');
      if (enter) {
        await t.testTextInput.receiveAction(TextInputAction.done);
        await pump(t);
      } else {
        await tap(t, find.text('Подтвердить кодом'));
      }
      await t.tap(find.textContaining('Выбрать другой способ'));
      expect(api.methods, ['code']);
      expect(results, isEmpty);
      api.gate!.complete();
      await pump(t);
      expect(results, ['synthetic']);
    });
  }
  testWidgets('MFA local prompt cancel and approval require server result',
      (t) async {
    await open(t);
    await tap(t, find.byIcon(Icons.fingerprint));
    expect(api.methods, isEmpty);
    expect(results, isEmpty);
    prompt.accept = true;
    await tap(t, find.byIcon(Icons.fingerprint));
    expect(api.methods, ['local']);
    expect(results, ['synthetic']);
  });

  testWidgets(
      'MFA fails closed when authorization disappears during verification',
      (t) async {
    await open(t);
    t.element(find.byType(StepUpVerificationDialog)).read<AuthState>().api =
        null;
    prompt.accept = true;
    await tap(t, find.byIcon(Icons.fingerprint));
    expect(results, isEmpty);
    await tap(t, find.byIcon(Icons.pin));
    await t.enterText(find.byType(TextField), '123456');
    await tap(t, find.text('Подтвердить кодом'));
    expect(results, isEmpty);
    expect(api.methods, isEmpty);
    await tap(t, find.text('Отмена'));
    expect(results, [null]);
  });
}
