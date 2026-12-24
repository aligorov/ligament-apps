import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/models/link_enrollment_credential.dart';
import 'package:ligament_authenticator/screens/apps_screen.dart';
import 'package:ligament_authenticator/screens/link_catalog_screen.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:provider/provider.dart';

class _Auth extends AuthState {
  @override
  Future<void> loadAllowedApps() async {}
}

class _Inventory extends ApiClient {
  _Inventory() : super(baseUrl: 'https://inventory.test');
  Map<String, dynamic> host = {
    'id': 'unit',
    'hostname': 'LAB-023',
    'owner_username': 'inventory-owner',
    'interactive_username': 'desktop-user',
    'ad_ou': 'Office',
    'ou_target': 'OU=Office,DC=example,DC=test',
    'group_name': 'Accounting',
    'os_family': 'windows',
    'os_version': '11',
    'local_ips': ['192.0.2.18', '2001:db8::18'],
    'public_ip': '203.0.113.17',
    'fingerprint': 'fixture-public-id',
    'agent_version': '1.2.3',
    'tags': ['testing-tag'],
    'is_online': true,
    'console_allowed': true,
    'console_profile': 'work',
    'can_archive': true,
    'unattended_enabled': false,
  };
  int loads = 0;
  int enroll = 0;
  bool empty = false;
  bool failGroup = false;
  bool noOperators = false;
  Completer<void>? saving;
  bool failHost = false;
  ApiException? failure;
  Completer<void>? held;
  final unattended = <bool>[];
  final archives = <String>[];
  final targets = <String>[];
  final saved = <Map<String, dynamic>>[];

  @override
  Future<List<Map<String, dynamic>>> getLinkHosts() async {
    loads++;
    if (held != null) await held!.future;
    if (failure != null) throw failure!;
    return empty ? [] : [Map.of(host)];
  }

  @override
  Future<LinkEnrollmentCredential> createLinkEnrollmentCredential() async {
    enroll++;
    return LinkEnrollmentCredential(
        token: 'expired', expiresAt: DateTime.utc(2000));
  }

  @override
  Future<Map<String, dynamic>> updateLinkHost(String agentId,
      {bool? unattendedEnabled}) async {
    unattended.add(unattendedEnabled!);
    if (failHost) throw ApiException(503, 'offline');
    host['unattended_enabled'] = unattendedEnabled;
    return Map.of(host);
  }

  @override
  Future<void> archiveLinkHost(String agentId, {required String reason}) async {
    archives.add('$agentId/$reason');
    empty = true;
  }

  @override
  Future<Map<String, dynamic>> getLinkGroupAccess(
      {required String type, required String target}) async {
    targets.add('$type/$target');
    if (failGroup) throw ApiException(503, 'offline');
    return {
      'operators': noOperators
          ? []
          : [
              <String, dynamic>{
                'operator_user_id': 'op',
                'username': 'tech',
                'display_name': 'Tester',
                'has_access': false,
                'allow_unattended': false
              }
            ]
    };
  }

  @override
  Future<void> updateLinkGroupAccess(
      {required String type,
      required String target,
      required List<Map<String, dynamic>> rules}) async {
    saved.add({'type': type, 'target': target, ...rules.single});
    if (saving != null) await saving!.future;
  }
}

void main() {
  late _Inventory api;
  late _Auth auth;
  late List<String> clipboard;
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
      'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
      (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]),
    );
    api = _Inventory();
    auth = _Auth()
      ..api = api
      ..token = 'unit'
      ..rdpFeatureAvailable = false
      ..currentUser = {'id': 'admin', 'link_admin': true};
    clipboard = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    auth.dispose();
  });
  Future<void> tap(WidgetTester t, Finder finder) async {
    expect(finder, findsOneWidget);
    await t.ensureVisible(finder);
    await t.pump();
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  Future<void> mount(WidgetTester t,
      {bool apps = false,
      bool expand = true,
      double scale = 1,
      Size size = const Size(1400, 940)}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(ChangeNotifierProvider<AuthState>.value(
        value: auth,
        child: MaterialApp(
            builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
            home: apps ? const AppsScreen() : const LinkCatalogScreen())));
    await t.pumpAndSettle();
    if (expand) {
      for (final label in ['Office', 'Accounting']) {
        await tap(t, find.text(label).first);
      }
    }
  }

  Future<void> options(WidgetTester t, String option) async {
    await tap(t, find.byTooltip('Опции'));
    await tap(t, find.text(option));
  }

  for (final size in [const Size(320, 568), const Size(844, 390)]) {
    testWidgets('CAT narrow catalog, details and close at 200% $size',
        (t) async {
      api.host['owner_user_id'] = 'admin';
      api.host['owner_display_name'] = 'User with long name';
      api.host['interactive_username'] = 'very.long.windows.account.name';
      await mount(t, size: size, scale: 2);
      await options(t, 'Сведения о ПК');
      expect(find.byTooltip('Копировать'), findsNWidgets(5));
      await tap(t, find.text('Закрыть'));
      await tap(t, find.text('Подключить').first);
      expect(find.text('Режим подключения к ПК'), findsOneWidget);
      await t.tapAt(const Offset(1, 1));
      await t.pumpAndSettle();
      expect(find.text('Режим подключения к ПК'), findsNothing);
      expect(find.text('Подключить'), findsOneWidget);
    });
  }

  for (final size in [const Size(320, 568), const Size(844, 390)]) {
    testWidgets('CAT narrow group access and archive cancel at 200% $size',
        (t) async {
      await mount(t, size: size, scale: 2);
      await tap(t, find.byTooltip('Доступ операторов'));
      await tap(t, find.byType(Switch));
      await tap(t, find.byIcon(Icons.shield_outlined).last);
      await tap(t, find.text('Отмена'));
      expect(api.saved, isEmpty);
      await options(t, 'Удалить из LINK');
      await tap(t, find.text('Отмена'));
      expect(api.archives, isEmpty);
    });

    testWidgets('CAT narrow long busy name and network refresh at 200% $size',
        (t) async {
      auth.perimeter = 'external';
      auth.clientIp = '2001:db8:ffff:ffff:ffff:ffff:ffff:ffff';
      api.host['active_session'] = {
        'status': 'active',
        'operator_username': 'very-long-operator-username-at-office'
      };
      await mount(t, size: size, scale: 2);
      final before = api.loads;
      await tap(t, find.text('Подключить'));
      expect(find.text('ПК уже занят'), findsOneWidget);
      await tap(t, find.text('Проверить снова'));
      expect(api.loads, before + 1);
      expect(find.text('Режим подключения к ПК'), findsNothing);
    });
  }

  for (final state in [false, null]) {
    testWidgets(
        'CAT empty values do not expose copy or connection online=$state',
        (t) async {
      api.host.addAll({
        'hostname': '  ',
        'public_ip': '   ',
        'fingerprint': '   ',
        'local_ips': <String>[],
        'is_online': state
      });
      await mount(t);
      final button = find.ancestor(
          of: find.text('Подключить'),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton));
      expect(t.widget<OutlinedButton>(button).onPressed, isNull);
      await tap(t, find.byTooltip('Опции'));
      expect(find.text('Подключиться к ПК'), findsNothing);
      await tap(t, find.text('Сведения о ПК'));
      expect(find.byTooltip('Копировать'), findsNothing);
      expect(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.text('Подключить')),
          findsNothing);
      await tap(t, find.text('Закрыть'));
      expect(clipboard, isEmpty);
    });
  }

  testWidgets('CAT clipboard rejection and hidden empty fields', (t) async {
    await mount(t);
    await options(t, 'Сведения о ПК');
    for (final value in [
      'LAB-023',
      'windows 11',
      'desktop-user',
      '1.2.3',
      'В сети'
    ]) {
      expect(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.text(value)),
          findsWidgets);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        throw PlatformException(code: 'clipboard_denied');
      }
      return null;
    });
    await tap(t, find.byTooltip('Копировать').first);
    expect(find.textContaining('Не удалось скопировать'), findsOneWidget);
    expect(find.textContaining('Скопировано в буфер'), findsNothing);
    expect(clipboard, isEmpty);
  });

  testWidgets('CAT unnamed folders still open and close, visible counts update',
      (t) async {
    api.host.remove('ad_ou');
    api.host.remove('ou_target');
    api.host.remove('group_name');
    await mount(t, expand: false);
    expect(find.byTooltip('Доступ операторов'), findsNothing);
    for (final label in ['Без подразделения', 'Без группы']) {
      await tap(t, find.text(label));
    }
    expect(find.text('LAB-023'), findsOneWidget);
    expect(find.text('1 онлайн · 1 ПК'), findsOneWidget);
    expect(find.text('1 ПК'), findsOneWidget);
    await tap(t, find.text('Без группы'));
    expect(find.text('LAB-023'), findsNothing);
    await tap(t, find.text('Без подразделения'));
    expect(find.text('Без группы'), findsNothing);
  });

  for (final external in [true, false]) {
    testWidgets('CAT received network status external=$external', (t) async {
      auth.perimeter = external ? 'external' : 'internal';
      auth.clientIp = '192.0.2.87';
      await mount(t);
      expect(
          find.textContaining(
              external ? 'Внешний периметр' : 'Корпоративная сеть'),
          findsOneWidget);
      expect(find.textContaining('192.0.2.87'), findsOneWidget);
    });
  }

  for (final failed in [true, false]) {
    testWidgets('GRP cannot save a failed or empty load, failed=$failed',
        (t) async {
      api.failGroup = failed;
      api.noOperators = !failed;
      await mount(t);
      await tap(t, find.byTooltip('Доступ операторов'));
      final button = find.ancestor(
          of: find.text('Сохранить'),
          matching: find.byWidgetPredicate((w) => w is FilledButton));
      expect(t.widget<FilledButton>(button).onPressed, isNull);
      expect(find.byType(Switch), findsNothing);
      await tap(t, find.text('Отмена'));
      expect(api.saved, isEmpty);
    });
  }

  testWidgets('GRP saving locks the draft and retry keeps the operator',
      (t) async {
    await mount(t);
    await tap(t, find.byTooltip('Доступ операторов'));
    await tap(t, find.byType(Switch));
    api.saving = Completer<void>();
    await t.tap(find.text('Сохранить'));
    await t.pump();
    expect(api.saved, hasLength(1));
    expect(t.widget<Switch>(find.byType(Switch)).onChanged, isNull);
    final close = find.ancestor(
        of: find.byIcon(Icons.close).last,
        matching: find.byWidgetPredicate((w) => w is IconButton));
    expect(t.widget<IconButton>(close).onPressed, isNull);
    await t.tap(find.text('Сохранить'));
    await t.binding.handlePopRoute();
    await t.pump();
    expect(find.byType(Switch), findsOneWidget);
    api.saving!.completeError(ApiException(503, 'offline'));
    api.saving = null;
    await t.pumpAndSettle();
    expect(api.saved, hasLength(1));
    expect(t.widget<Switch>(find.byType(Switch)).value, isTrue);
    expect(
        find.descendant(
            of: find.byType(Dialog),
            matching: find.textContaining('Ошибка сохранения')),
        findsOneWidget);
    await tap(t, find.text('Сохранить'));
    expect(api.saved, hasLength(2));
    expect(api.saved.last, api.saved.first);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('GRP unattended needs access and resets with access', (t) async {
    await mount(t);
    await tap(t, find.byTooltip('Доступ операторов'));
    final icon = find.byIcon(Icons.shield_outlined).last;
    IconButton shield() => t.widget<IconButton>(find.ancestor(
        of: icon,
        matching: find.byWidgetPredicate((widget) => widget is IconButton)));
    expect(shield().onPressed, isNull);
    await tap(t, find.byType(Switch));
    expect(shield().onPressed, isNotNull);
    await tap(t, icon);
    await tap(t, find.byType(Switch));
    expect(shield().onPressed, isNull);
    await tap(t, find.text('Сохранить'));
    expect(api.saved.single['has_access'], false);
    expect(api.saved.single['allow_unattended'], false);
  });

  testWidgets('WIN catalog caption minimize, maximize, restore, close',
      (t) async {
    const channel = MethodChannel('window_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final actions = <String>[];
    bool maximized = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isMaximized') return maximized;
      actions.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> event(String name) async {
      maximized = name == 'maximize';
      final done = Completer<void>();
      // ignore: deprecated_member_use
      messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall('onEvent', {'eventName': name})),
          (_) => done.complete());
      await done.future;
      await t.pump();
    }

    await mount(t);
    await tap(t, find.byTooltip('Свернуть'));
    await event('restore');
    expect(find.text('Подключить'), findsOneWidget);
    await tap(t, find.byTooltip('Развернуть'));
    await event('maximize');
    t.view.physicalSize = const Size(1920, 1080);
    await t.pump();
    await tap(t, find.byTooltip('Опции'));
    expect(find.text('Сведения о ПК'), findsOneWidget);
    await t.tapAt(const Offset(4, 4));
    await t.pumpAndSettle();
    await tap(t, find.byTooltip('Восстановить'));
    await event('unmaximize');
    t.view.physicalSize = const Size(1400, 940);
    await t.pump();
    expect(find.text('Подключить'), findsOneWidget);
    await tap(t, find.byTooltip('Закрыть'));
    expect(actions, ['minimize', 'maximize', 'unmaximize', 'close']);
  });

  for (final status in ['active', 'requested', 'connecting']) {
    testWidgets('JOIN busy $status cancel, retry and preserve operator',
        (t) async {
      api.host['active_session'] = {
        'status': status,
        'operator_username': 'test-operator'
      };
      await mount(t);
      final before = api.loads;
      await tap(t, find.text('Подключить'));
      expect(find.text('ПК уже занят'), findsOneWidget);
      await tap(t, find.text('Отмена'));
      expect(api.loads, before);
      await tap(t, find.text('Подключить'));
      await tap(t, find.text('Проверить снова'));
      expect(api.loads, before + 1);
      expect(find.text('Режим подключения к ПК'), findsNothing);
      expect(find.text('Физические экраны'), findsNothing);
    });
  }

  testWidgets('CAT services refresh, open inventory and back', (t) async {
    await mount(t, apps: true, expand: false);
    expect(api.loads, 1);
    await tap(t, find.byIcon(Icons.refresh_rounded));
    expect(api.loads, 2);
    await tap(t, find.byKey(const ValueKey('apps-open-link-catalog')));
    expect(api.loads, 3);
    await tap(t, find.byTooltip('Назад'));
    expect(find.byType(LinkCatalogScreen), findsNothing);
    expect(find.byType(AppsScreen), findsOneWidget);
  });

  testWidgets('CAT search every advertised field and close the folders',
      (t) async {
    await mount(t, expand: false);
    for (final term in [
      'LAB-023',
      'inventory-owner',
      'desktop-user',
      'Office',
      'DC=example',
      'Accounting',
      '192.0.2.18',
      '2001:db8',
      'Windows',
      '1.2.3',
      'testing-tag'
    ]) {
      await t.enterText(find.byType(TextField), term);
      await t.pumpAndSettle();
      expect(find.byTooltip('Опции'), findsOneWidget, reason: term);
    }
    await t.enterText(find.byType(TextField), 'absent');
    await t.pumpAndSettle();
    expect(find.text('Совпадений нет'), findsOneWidget);
    await tap(t, find.byIcon(Icons.close));
    for (final label in ['Office', 'Accounting', 'Accounting', 'Office']) {
      await tap(t, find.text(label).first);
    }
    expect(find.text('LAB-023'), findsNothing);
    expect(find.text('Accounting'), findsNothing);
  });

  testWidgets('CAT overlapping reload, pause, resume and expired enrollment',
      (t) async {
    await mount(t);
    final refresh = find.byTooltip('Обновить каталог');
    api.held = Completer<void>();
    await t.tap(refresh);
    await t.pump();
    await t.tap(refresh);
    expect(api.loads, 2);
    api.held!.complete();
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump(const Duration(seconds: 30));
    expect(api.loads, 2);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(api.loads, 3);
    await t.pump(const Duration(seconds: 15));
    await t.pumpAndSettle();
    expect(api.loads, 4);
    await tap(t, find.text('Добавить ПК'));
    expect(api.enroll, 1);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(api.loads, 4);
  });

  testWidgets('CAT every copy button, both closes and connect entry points',
      (t) async {
    await mount(t);
    await options(t, 'Сведения о ПК');
    final buttons = find.byTooltip('Копировать');
    expect(buttons, findsNWidgets(5));
    for (var i = 0; i < 5; i++) {
      await tap(t, buttons.at(i));
    }
    expect(find.text('Скопировано в буфер обмена'), findsWidgets);
    expect(clipboard, [
      'LAB-023',
      '192.0.2.18',
      '2001:db8::18',
      '203.0.113.17',
      'fixture-public-id'
    ]);
    await tap(
        t,
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byTooltip('Закрыть')));
    await options(t, 'Сведения о ПК');
    await tap(t, find.text('Закрыть'));
    await options(t, 'Сведения о ПК');
    await tap(
        t,
        find.descendant(
            of: find.byType(AlertDialog), matching: find.text('Подключить')));
    expect(find.text('Режим подключения к ПК'), findsOneWidget);
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    await options(t, 'Подключиться к ПК');
    expect(find.text('Режим подключения к ПК'), findsOneWidget);
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(find.text('Режим подключения к ПК'), findsNothing);
  });

  testWidgets(
      'CAT toggle, undo failed change, cancel archive and confirm reason',
      (t) async {
    await mount(t);
    for (final prefix in ['Включить', 'Выключить']) {
      await options(t, '$prefix Unattended доступ');
    }
    api.failHost = true;
    await options(t, 'Включить Unattended доступ');
    expect(api.unattended, [true, false, true]);
    expect(auth.linkHosts.single['unattended_enabled'], false);
    for (final confirm in [false, true]) {
      await options(t, 'Удалить из LINK');
      await t.enterText(find.byType(TextField).last, '  lab archive  ');
      await tap(t, find.text(confirm ? 'Подтвердить' : 'Отмена'));
      expect(api.archives, confirm ? ['unit/lab archive'] : <String>[]);
    }
    expect(find.text('Зачисленных компьютеров пока нет.'), findsOneWidget);
    api.failure = ApiException(503, 'test outage');
    await tap(t, find.byTooltip('Обновить каталог'));
    expect(find.textContaining('Не удалось загрузить каталог'), findsOneWidget);
    api.failure = ApiException(402, 'license');
    await tap(t, find.byTooltip('Обновить каталог'));
    expect(find.textContaining('не включена в лицензии'), findsOneWidget);
  });

  testWidgets(
      'GRP targeted OU only, retry, two toggles, both cancel buttons and save',
      (t) async {
    await mount(t);
    final buttons = find.byTooltip('Доступ операторов');
    expect(buttons, findsOneWidget);
    expect(
        find.byKey(const ValueKey('folder-access-Accounting')), findsNothing);
    api.failGroup = true;
    await tap(t, buttons.first);
    expect(api.targets.single, 'ou/OU=Office,DC=example,DC=test');
    api.failGroup = false;
    await tap(t, find.text('Повторить'));
    await tap(t, find.byType(Switch));
    await tap(t, find.byIcon(Icons.shield_outlined).last);
    await tap(t, find.text('Отмена'));
    await tap(t, buttons.last);
    expect(api.targets.last, 'ou/OU=Office,DC=example,DC=test');
    await tap(t, find.byType(Switch));
    await tap(t, find.byIcon(Icons.close).last);
    expect(api.saved, isEmpty);
    await tap(t, buttons.last);
    expect(t.widget<Switch>(find.byType(Switch)).value, isFalse);
    await tap(t, find.byType(Switch));
    await tap(t, find.byIcon(Icons.shield_outlined).last);
    await tap(t, find.text('Сохранить'));
    expect(api.saved.single, {
      'type': 'ou',
      'target': 'OU=Office,DC=example,DC=test',
      'operator_user_id': 'op',
      'has_access': true,
      'allow_unattended': true
    });
  });
}
