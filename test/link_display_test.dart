import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/models/link_display.dart';
import 'package:ligament_authenticator/models/link_session_policy.dart';
import 'package:ligament_authenticator/services/link_display_controller.dart';
import 'package:ligament_authenticator/services/link_display_host.dart';
import 'package:ligament_authenticator/services/link_host_session.dart';
import 'package:ligament_authenticator/widgets/link_display_controls.dart';

const _both = LinkDisplayPermissions(privacy: true, standby: true);
const _flags = {'allow_display_privacy': true, 'allow_display_standby': true};
const _console = <String, dynamic>{
  'session_kind': 'console',
  'access_type': 'unattended',
  'access_mode': 'control',
  'desktop_scope': 'system_console',
  'dlp': _flags,
  'dlp_settings': _flags,
};

Map<String, dynamic> _set(int id, String mode) =>
    {'type': 'display_set', 'command_id': id, 'mode': mode};

void main() {
  for (final width in [360.0, 1024.0]) {
    testWidgets('display picker fits width $width, honors individual grants',
        (tester) async {
      tester.view.physicalSize = Size(width, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      LinkDisplayMode? result;
      for (final mode in LinkDisplayMode.values) {
        final permissions = LinkDisplayPermissions(
          privacy: mode != LinkDisplayMode.standby,
          standby: mode != LinkDisplayMode.privacy,
        );
        await tester.pumpWidget(MaterialApp(
          theme: width == 360 ? ThemeData.dark() : ThemeData.light(),
          home: Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                        onPressed: () async {
                          result = await chooseLinkDisplay(context,
                              permissions: permissions,
                              ru: false,
                              connecting: true);
                        },
                        child: const Text('Open'),
                      ))),
        ));
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text('Hide the desktop'),
            permissions.privacy ? findsOneWidget : findsNothing);
        expect(find.text('Display standby'),
            permissions.standby ? findsOneWidget : findsNothing);
        final name = switch (mode) {
          LinkDisplayMode.normal => 'No change',
          LinkDisplayMode.privacy => 'Hide the desktop',
          LinkDisplayMode.standby => 'Display standby',
        };
        await tester.ensureVisible(find.text(name));
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connect'));
        await tester.pumpAndSettle();
        expect(result, mode);
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets(
      'restore and explicit continue remain accessible on a narrow screen',
      (tester) async {
    tester.view.physicalSize = const Size(320, 550);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final sent = <Map<String, dynamic>>[];
    final c = LinkDisplayController(
        send: (msg) {
          sent.add(msg);
          return true;
        },
        audit: (_) {},
        decodedFrames: () async => null)
      ..configure(_both)
      ..select(LinkDisplayMode.privacy);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ListenableBuilder(
                listenable: c,
                builder: (context, child) =>
                    LinkDisplayNotice(controller: c, ru: true)))));
    await tester.tap(find.text('Вернуть изображение'));
    await tester.pump();
    expect(sent.last, _set(2, 'normal'));
    expect(find.textContaining('Возвращаем изображение'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    expect(find.textContaining('не подтверждён'), findsOneWidget);
    await tester.tap(find.text('Продолжить без скрытия'));
    await tester.pump();
    expect(c.pauseInput, isFalse);
    expect(find.text('Вернуть изображение'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
  });
  test('only console control grants access on both sides', () {
    expect(LinkSessionPolicy.fromOffer(_console).display.privacy, isTrue);
    expect(
        LinkDisplayPermissions.session(_console, host: false).standby, isTrue);
    for (final patch in [
      {'session_kind': 'link'},
      {'session_kind': 'sos'},
      {'session_kind': 'rdp'},
      {'session_kind': null},
      {'access_mode': 'view'},
      {'access_type': 'attended'},
      {'dlp': null, 'dlp_settings': null},
      {
        'dlp': {'allow_display_privacy': 'true'},
        'dlp_settings': []
      },
    ]) {
      final session = {..._console, ...patch};
      expect(LinkSessionPolicy.fromOffer(session).display.available, isFalse);
      expect(LinkDisplayPermissions.session(session, host: false).available,
          isFalse);
    }
    for (final scope in ['interactive', '', null]) {
      expect(
          LinkSessionPolicy.fromOffer({..._console, 'desktop_scope': scope})
              .display
              .available,
          isFalse);
    }
    for (final profile in ['work', 'maintenance', 'view', 'invalid', null]) {
      final grants = LinkDisplayPermissions.catalog(
          {..._flags, 'console_profile': profile, 'console_allowed': true});
      expect(grants.available, profile == 'work' || profile == 'maintenance');
    }
    expect(LinkDisplayPermissions.catalog(_flags).available, isFalse);
  });

  test('display commands cannot be forwarded as input over signaling', () {
    final policy = LinkSessionPolicy.fromOffer(_console);
    for (final input in [
      _set(1, 'privacy'),
      _set(2, 'standby'),
      {'type': 'display_heartbeat', 'command_id': 2},
    ]) {
      expect(policy.allows(input, allowControl: true), isFalse);
      expect(FlutterLinkHostPeer.isValidInput(input), isFalse);
    }
  });

  test(
      'host enforces a single grant, recording barrier, types and replay order',
      () {
    final operations = <int>[];
    final reports = <Map<String, dynamic>>[];
    final host = LinkDisplayHost(
      permissions: const LinkDisplayPermissions(privacy: true),
      send: reports.add,
      command: (op) {
        operations.add(op);
        return op;
      },
      onLocalExit: () => fail('unexpected exit'),
    );
    addTearDown(() {
      unawaited(host.close());
    });
    for (final id in [null, '1', -1, 0, 1.5, 0x80000000]) {
      host.receive({..._set(1, 'privacy'), 'command_id': id}, ready: true);
    }
    host.receive(_set(1, 'unknown'), ready: true);
    expect(reports, isEmpty);
    host.receive(_set(1, 'standby'), ready: true);
    expect(reports.last['reason'], 'denied');
    host.receive(_set(2, 'privacy'), ready: false);
    expect(reports.last['reason'], 'recorder');
    expect(operations, isEmpty);
    host.receive(_set(3, 'privacy'), ready: true);
    host.receive(_set(3, 'standby'), ready: true);
    host.receive(_set(2, 'normal'), ready: true);
    expect(operations, [1]);
    expect(reports.last['phase'], 'active');
    expect(reports.last['mode'], 'privacy');
    host.receive({'type': 'display_heartbeat', 'command_id': 2}, ready: true);
    expect(operations, [1]);
    host.receive(_set(4, 'normal'), ready: false);
    host.receive(_set(4, 'normal'), ready: false);
    expect(operations, [1, 0]);
    expect(host.busy, isFalse);
    expect(reports.last['phase'], 'normal');
  });

  testWidgets('busy rejection cannot replay after an interrupted mode',
      (tester) async {
    final operations = <int>[];
    final reports = <Map<String, dynamic>>[];
    final host = LinkDisplayHost(
      permissions: _both,
      send: reports.add,
      command: (op) {
        operations.add(op);
        return op == -1 ? -3 : op;
      },
      onLocalExit: () => fail('unexpected exit'),
    );
    addTearDown(() {
      unawaited(host.close());
    });
    host.receive(_set(1, 'privacy'), ready: true);
    host.receive(_set(2, 'standby'), ready: true);
    expect(reports.last['phase'], 'failed');
    final rejected = reports.last;
    expect(host.busy, isTrue);
    await tester.pump(const Duration(milliseconds: 220));
    expect(host.busy, isFalse);
    host.receive(_set(2, 'standby'), ready: true);
    expect(reports.last, rejected);
    expect(operations, [1, -1]);
    host.receive(_set(3, 'standby'), ready: true);
    expect(operations, [1, -1, 2]);
    await host.close();
  });

  testWidgets('automatic wake pauses input until the final local result',
      (tester) async {
    final reports = <Map<String, dynamic>>[];
    var status = 2;
    var exits = 0;
    final host = LinkDisplayHost(
      permissions: _both,
      send: reports.add,
      command: (_) => status,
      onLocalExit: () => exits++,
    );
    addTearDown(() {
      unawaited(host.close());
    });
    host.receive(_set(1, 'standby'), ready: true);
    expect(host.pauseInput, isFalse);
    status = 4;
    await tester.pump(const Duration(milliseconds: 600));
    expect(host.pauseInput, isTrue);
    expect(reports.map((r) => r['phase']), ['pending', 'active', 'restoring']);
    status = -2;
    await tester.pump(const Duration(milliseconds: 250));
    expect(exits, 1);
    expect(reports.last['reason'], 'localExit');
    expect(host.busy, isFalse);
  });

  for (final result in <int, String>{
    -1: 'unavailable',
    -2: 'localExit',
    -3: 'interrupted',
    -4: 'expired',
    -5: 'unconfirmed',
    -6: 'inputBlocked',
    -7: 'wakeUnconfirmed',
    -8: 'noConsole',
  }.entries) {
    testWidgets('native outcome ${result.value} clears the worker lease',
        (tester) async {
      final reports = <Map<String, dynamic>>[];
      var exits = 0;
      final host = LinkDisplayHost(
          permissions: _both,
          send: reports.add,
          onLocalExit: () => exits++,
          command: (op) => op == -1 ? result.key : 3);
      host.receive(_set(1, 'standby'), ready: true);
      expect(host.pauseInput, isTrue);
      await tester.pump(const Duration(milliseconds: 220));
      expect(reports.last['phase'], 'failed');
      expect(reports.last['reason'], result.value);
      expect(host.busy, isFalse);
      expect(exits, result.key == -2 ? 1 : 0);
      await host.close();
    });
  }

  for (final initial in [2, 3]) {
    testWidgets('host close waits for native wake from state $initial',
        (tester) async {
      var state = initial;
      final operations = <int>[];
      final reports = <Map<String, dynamic>>[];
      final host = LinkDisplayHost(
        permissions: _both,
        send: reports.add,
        onLocalExit: () => fail('unexpected exit'),
        command: (op) {
          operations.add(op);
          if (op == 0) state = 4;
          return state;
        },
      );
      host.receive(_set(1, 'standby'), ready: true);
      var finished = false;
      final closing = host.close();
      unawaited(closing.then((_) => finished = true));
      expect(identical(closing, host.close()), isTrue);
      expect(host.pauseInput, isTrue);
      expect(operations.where((op) => op == 0), hasLength(1));
      final sent = reports.length;
      host.receive(_set(2, 'privacy'), ready: true);
      host.receive({'type': 'display_heartbeat', 'command_id': 1}, ready: true);
      await tester.pump(const Duration(milliseconds: 300));
      expect(finished, isFalse);
      expect(reports, hasLength(sent));
      expect(operations.where((op) => op == 3), isEmpty);
      state = 0;
      await tester.pump(const Duration(milliseconds: 50));
      await closing;
      expect(finished, isTrue);
      final completedOps = operations.length;
      await tester.pump(const Duration(seconds: 4));
      expect(operations, hasLength(completedOps));
      host.receive(_set(3, 'standby'), ready: true);
      expect(operations, hasLength(completedOps));
    });
  }

  testWidgets('host close times out after a bounded native restore wait',
      (tester) async {
    final operations = <int>[];
    final host = LinkDisplayHost(
      permissions: _both,
      send: (_) {},
      onLocalExit: () => fail('unexpected exit'),
      command: (op) {
        operations.add(op);
        return op == 2 ? 2 : 4;
      },
    );
    host.receive(_set(1, 'standby'), ready: true);
    var finished = false;
    final closing = host.close();
    unawaited(closing.then((_) => finished = true));
    await tester.pump(const Duration(milliseconds: 3499));
    expect(finished, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    await closing;
    expect(finished, isTrue);
    expect(operations.where((op) => op == 0), hasLength(1));
    final completedOps = operations.length;
    await tester.pump(const Duration(seconds: 4));
    expect(operations, hasLength(completedOps));
  });

  testWidgets('inactive host close sends no display command', (tester) async {
    final host = LinkDisplayHost(
      permissions: _both,
      send: (_) => fail('closed host must not send'),
      onLocalExit: () => fail('unexpected exit'),
      command: (_) => throw StateError('inactive native call'),
    );
    await host.close();
    host.receive(_set(1, 'privacy'), ready: true);
    await host.close();
  });

  for (final mode in [LinkDisplayMode.privacy, LinkDisplayMode.standby]) {
    testWidgets(
        '${mode.name}: two peers require fresh frames, restore once, ignore late ack',
        (tester) async {
      final operations = <int>[];
      final commands = <Map<String, dynamic>>[];
      final audit = <LinkDisplayReport>[];
      int frames = 20;
      int state = 0;
      late LinkDisplayController operator;
      final host = LinkDisplayHost(
          permissions: _both,
          send: (msg) => scheduleMicrotask(() => operator.receive(msg)),
          onLocalExit: () => fail('unexpected exit'),
          command: (op) {
            operations.add(op);
            if (op == 0 || op == 1 || op == 2) state = op;
            return state;
          });
      operator = LinkDisplayController(
        mode: mode,
        decodedFrames: () async => frames,
        send: (message) {
          commands.add(message);
          host.receive(message, ready: true);
          return true;
        },
        audit: audit.add,
      );
      operator.ready();
      expect(commands, isEmpty);
      operator.configure(_both);
      operator.ready();
      operator.ready();
      operator.select(LinkDisplayMode.standby);
      await tester.pump();
      expect(commands, [_set(1, mode.name)]);
      expect(operator.pauseInput, isTrue);
      await tester.pump(const Duration(seconds: 2));
      expect(operator.pauseInput, isTrue);
      frames++;
      await tester.pump(const Duration(seconds: 2));
      expect(operator.phase, LinkDisplayPhase.active);
      expect(operator.pauseInput, isFalse);
      expect(operations.where((op) => op == 3), hasLength(2));
      operator.restore();
      operator.restore();
      await tester.pump();
      expect(commands.last, _set(2, 'normal'));
      operator.receive(
          LinkDisplayReport(1, mode, LinkDisplayPhase.active).toJson());
      expect(operator.visible, isFalse);
      expect(state, 0);
      expect(audit.map((r) => r.phase.name),
          ['pending', 'active', 'restoring', 'normal']);
      operator.dispose();
      await host.close();
      expect(operations.where((op) => op == 0), hasLength(1));
    });
  }

  testWidgets(
      'a frozen stream requests restore then requires explicit continuation',
      (tester) async {
    final messages = <Map<String, dynamic>>[];
    final controller = LinkDisplayController(
      send: (message) {
        messages.add(message);
        return true;
      },
      decodedFrames: () async => 42,
      audit: (_) {},
    )
      ..configure(_both)
      ..select(LinkDisplayMode.standby);
    controller.receive(const LinkDisplayReport(
            1, LinkDisplayMode.standby, LinkDisplayPhase.active)
        .toJson());
    for (var n = 0; n < 4; n++) {
      await tester.pump(const Duration(seconds: 2));
      controller.receive(const LinkDisplayReport(
              1, LinkDisplayMode.standby, LinkDisplayPhase.active)
          .toJson());
    }
    expect(messages.last, _set(2, 'normal'));
    controller.receive(const LinkDisplayReport(
            2, LinkDisplayMode.normal, LinkDisplayPhase.normal)
        .toJson());
    expect(controller.reason, LinkDisplayReason.videoLost);
    expect(controller.pauseInput, isTrue);
    controller.continueNormally();
    expect(controller.pauseInput, isFalse);
    expect(controller.visible, isFalse);
    controller.dispose();
  });

  testWidgets('loss of control stops renewal and reconnect never replays',
      (tester) async {
    final commands = <Map<String, dynamic>>[];
    final controller = LinkDisplayController(
      send: (message) {
        commands.add(message);
        return true;
      },
      decodedFrames: () async => 10,
      audit: (_) {},
      mode: LinkDisplayMode.privacy,
    )
      ..configure(_both)
      ..ready();
    controller.disconnect();
    controller.configure(_both);
    controller.ready();
    controller.receive(const LinkDisplayReport(
            1, LinkDisplayMode.privacy, LinkDisplayPhase.active)
        .toJson());
    await tester.pump(const Duration(seconds: 14));
    expect(commands, [_set(1, 'privacy')]);
    expect(controller.reason, LinkDisplayReason.channelLost);
    expect(controller.pauseInput, isTrue);
    controller.dispose();
    expect(commands.last, _set(2, 'normal'));
  });

  testWidgets('lost acknowledgement restores once, no implicit success',
      (tester) async {
    final commands = <Map<String, dynamic>>[];
    final controller = LinkDisplayController(
      send: (message) {
        commands.add(message);
        return true;
      },
      decodedFrames: () async => 10,
      audit: (_) {},
    )
      ..configure(_both)
      ..select(LinkDisplayMode.privacy);
    await tester.pump(const Duration(seconds: 12));
    expect(commands.last, _set(2, 'normal'));
    await tester.pump(const Duration(seconds: 6));
    expect(controller.reason, LinkDisplayReason.wakeUnconfirmed);
    expect(controller.pauseInput, isTrue);
    controller.dispose();
  });

  testWidgets(
      'permissions changed before connection, no command until explicit choice',
      (tester) async {
    final controller = LinkDisplayController(
      mode: LinkDisplayMode.privacy,
      send: (_) => fail('no command authorized'),
      decodedFrames: () async => 10,
      audit: (_) {},
    )
      ..configure(const LinkDisplayPermissions(standby: true))
      ..ready();
    expect(controller.reason, LinkDisplayReason.denied);
    expect(controller.pauseInput, isTrue);
    controller.continueNormally();
    controller.ready();
    expect(controller.visible, isFalse);
    controller.dispose();
  });
}
