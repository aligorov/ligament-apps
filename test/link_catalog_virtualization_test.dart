import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/screens/link_catalog_screen.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:provider/provider.dart';

class _CatalogAuthState extends ChangeNotifier implements AuthState {
  _CatalogAuthState(this.linkHosts);

  @override
  final List<Map<String, dynamic>> linkHosts;

  @override
  Map<String, dynamic>? currentUser;

  @override
  bool linkFeatureAvailable = true;

  @override
  bool linkHostsLoading = false;

  @override
  String? linkHostsError;

  @override
  String get localeCode => 'ru';

  @override
  bool get isRu => true;

  @override
  bool get isLinkAdmin => false;

  @override
  bool get isLinkOperator => false;

  @override
  Future<void> loadLinkHosts() async {
    refreshes++;
  }

  int refreshes = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final interactive in [false, true]) {
    testWidgets('console picker with active username = $interactive',
        (tester) async {
      final host = <String, dynamic>{
        'id': 'agent',
        'hostname': 'CONSOLE-TEST',
        'ad_ou': 'QA',
        'group_name': 'Lab',
        'is_online': true,
        'os_family': 'windows',
        'console_allowed': true,
        'console_profile': 'work',
        'allow_display_privacy': true,
        'allow_display_standby': true,
        if (interactive) 'interactive_username': 'user',
      };
      final auth = _CatalogAuthState([host]);
      await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
        value: auth,
        child: const MaterialApp(home: LinkCatalogScreen()),
      ));
      await tester.pump();
      for (final label in ['QA', 'Lab']) {
        await tester.tap(find.text(label).first);
        await tester.pumpAndSettle();
      }
      Future<void> open() async {
        await tester.tap(find.text('Подключить'));
        await tester.pumpAndSettle();
        if (interactive) {
          expect(find.text('Режим подключения к ПК'), findsOneWidget);
          await tester.tap(find.textContaining('В консоль Winlogon'));
          await tester.pumpAndSettle();
        }
        expect(find.text('Физические экраны'), findsOneWidget);
        expect(find.text('Без изменений'), findsOneWidget);
        expect(find.text('Скрыть изображение'), findsOneWidget);
        expect(find.text('Режим ожидания'), findsOneWidget);
        expect(find.textContaining('Ctrl+Alt+F11'), findsNothing);
      }

      await open();
      for (final name in ['Скрыть изображение', 'Режим ожидания']) {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
        expect(find.textContaining('Ctrl+Alt+F11'), findsOneWidget);
      }
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(find.text('Подключить'), findsOneWidget);
      await open();
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      host['active_session'] = {
        'status': 'active',
        'operator_username': 'alice'
      };
      final refreshes = auth.refreshes;
      await tester.tap(find.text('Подключить'));
      await tester.pumpAndSettle();
      expect(find.textContaining('alice'), findsOneWidget);
      await tester.tap(find.text('Проверить снова'));
      await tester.pumpAndSettle();
      expect(auth.refreshes, refreshes + 1);
      expect(find.text('Режим подключения к ПК'), findsNothing);
      expect(find.text('Физические экраны'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      auth.dispose();
    });
  }
  testWidgets('nonempty stale inventory exposes error and unknown status',
      (tester) async {
    final auth = _CatalogAuthState([
      {
        'hostname': 'STALE-PC',
        'ad_ou': 'OU=IT-Corp',
        'group_name': 'Test',
        'is_online': null,
        'os_family': 'windows',
      }
    ])
      ..linkHostsError = 'network_unavailable';
    await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
      value: auth,
      child: const MaterialApp(home: LinkCatalogScreen()),
    ));
    await tester.pump();
    expect(find.text('Не удалось обновить каталог. Доступность ПК неизвестна.'),
        findsOneWidget);
    await tester.tap(find.text('IT-Corp'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test'));
    await tester.pumpAndSettle();
    expect(find.text('Неизвестно'), findsOneWidget);
    expect(find.text('Онлайн'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    auth.dispose();
  });
  testWidgets('OU and group host rows are lazily rendered by SliverList',
      (tester) async {
    final hosts = List<Map<String, dynamic>>.generate(
      1000,
      (index) => <String, dynamic>{
        'hostname': 'HOST-${index.toString().padLeft(4, '0')}',
        'ad_ou': 'OU=Finance',
        'group_name': 'Workstations',
        'is_online': true,
        'os_family': 'windows',
      },
      growable: false,
    );
    final auth = _CatalogAuthState(hosts);
    await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
      value: auth,
      child: const MaterialApp(home: LinkCatalogScreen()),
    ));
    await tester.pump();
    if (Platform.isMacOS) {
      expect(find.text('Добавить ПК'), findsOneWidget);
    }

    await tester.tap(find.text('Finance'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Workstations'));
    await tester.pumpAndSettle();

    expect(find.text('HOST-0000'), findsOneWidget);
    expect(find.text('HOST-0999'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    auth.dispose();
  });
}
