import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/screens/chat_screen.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/services/chat_service.dart';
import 'package:provider/provider.dart';

const _search = ValueKey('chat-dialog-search');
const _existing = ValueKey('chat-dialog-existing');
const _forum = ValueKey('chat-dialog-forum');
const _newContact = ValueKey('chat-search-contact-elena_new');
const _contactTitle = 'Елена Артёмова Отдел корпоративных коммуникаций';

void main() {
  testWidgets('meeting creation follows server access and fits narrow screens',
      (tester) async {
    final api = await _pumpChat(tester, width: 360);
    const action = 'Создать видеовстречу';
    final menu = find.byTooltip('Действия со списком диалогов');
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text(action), findsNothing);
    api.allowMeeting = true;
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
    expect(find.text('Тема встречи'), findsOneWidget);
    expect(find.textContaining('До 30 участников'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(find.text('Тема встречи'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide sidebar uses available space and search spans filters',
      (tester) async {
    final api = await _pumpChat(tester, width: 1440);
    final sidebar = find.byKey(const ValueKey('chat-dialog-sidebar'));
    final panel = tester.getRect(sidebar);
    expect(panel.width, greaterThan(390));
    final chatName = tester.widget<Text>(find.descendant(
      of: find.byKey(_existing),
      matching: find.text(_contactTitle),
    ));
    expect(chatName.maxLines, 2);
    _expectFiltersInside(tester, panel);

    await tester.tap(find.text('Форумы (1)'));
    await tester.pumpAndSettle();
    expect(find.byKey(_existing), findsNothing);
    expect(find.byKey(_forum), findsOneWidget);

    await tester.enterText(find.byKey(_search), '  @ELENA_EXISTING  ');
    await tester.pumpAndSettle();
    expect(find.byKey(_existing), findsOneWidget);
    expect(find.byKey(_forum), findsNothing);
    expect(find.byKey(const ValueKey('chat-search-contact-elena_existing')),
        findsNothing);
    expect(find.byKey(_newContact), findsNothing);

    final before = api.openedDialogs.length;
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(api.openedDialogs.length, before + 1);
    expect(api.openedDialogs.last, 'existing');
    expect(api.createdFor, isEmpty);

    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(find.byKey(_forum), findsOneWidget);
    expect(find.byKey(_existing), findsNothing);

    await tester.enterText(find.byKey(_search), 'несуществующий диалог');
    await tester.pumpAndSettle();
    expect(find.text('Диалоги и сотрудники не найдены'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(_forum), findsOneWidget);
    expect(find.text('Диалоги и сотрудники не найдены'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow layout wraps all filters and opens the exact account',
      (tester) async {
    final api = await _pumpChat(tester, width: 360);
    _expectFiltersInside(tester, const Rect.fromLTWH(0, 0, 360, 780));
    expect(
      tester.getTopLeft(find.text('Непрочитанные (1)')).dy,
      greaterThan(tester.getTopLeft(find.text('Все (2)')).dy),
    );

    await tester.enterText(find.byKey(_search), 'елена артемова');
    await tester.pumpAndSettle();
    expect(find.byKey(_existing), findsOneWidget);
    expect(find.byKey(_newContact), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-search-contact-elena_existing')),
        findsNothing);

    api.pendingCreate = Completer<void>();
    await tester.tap(find.byKey(_newContact));
    await tester.pump();
    await tester.tap(find.byKey(_newContact));
    await tester.pump();
    expect(api.createdFor, ['elena_new']);
    api.pendingCreate!.complete();
    await tester.pumpAndSettle();
    expect(api.openedDialogs.last, 'created-elena_new');
    expect(api.createdFor, ['elena_new']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop new chat opens centered and can find an existing dialog',
      (tester) async {
    final api = await _pumpChat(tester, width: 1440);
    await tester.tap(find.byTooltip('Новый чат'));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('new-chat-contact-search'));
    expect(find.ancestor(of: search, matching: find.byType(Dialog)),
        findsOneWidget);
    final position = tester.getCenter(search);
    expect(position.dx, closeTo(720, 2));
    expect(position.dy, lessThan(390));

    await tester.enterText(search, '@ELENA_EXISTING');
    await tester.pumpAndSettle();
    expect(find.text('@elena_new · Не в сети'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(api.openedDialogs.last, 'existing');
    expect(api.createdFor, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact desktop keeps the dialog panel and forum topics usable',
      (tester) async {
    final api = await _pumpChat(tester, width: 720);
    final sidebar = find.byKey(const ValueKey('chat-dialog-sidebar'));
    _expectFiltersInside(tester, tester.getRect(sidebar));
    expect(find.byTooltip('Аудиозвонок'), findsOneWidget);
    expect(find.byTooltip('Видеозвонок'), findsOneWidget);

    await tester.tap(find.byKey(_forum));
    await tester.pumpAndSettle();
    expect(find.text('Темы форума'), findsNothing);
    expect(find.text('💬 Общая'), findsOneWidget);

    await tester.tap(find.text('Отчёты'));
    await tester.pumpAndSettle();
    expect(api.openedTopics, contains(('forum', 8)));
    expect(find.text('📝 Отчёты'), findsOneWidget);
    await tester.tap(find.byTooltip('Действия с чатом'));
    await tester.pumpAndSettle();
    expect(find.text('Темы форума'), findsOneWidget);
    expect(find.text('Участники и права'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

void _expectFiltersInside(WidgetTester tester, Rect panel) {
  for (final label in [
    'Все (2)',
    'Личные (1)',
    'Форумы (1)',
    'Непрочитанные (1)'
  ]) {
    final bounds = tester.getRect(find.text(label));
    expect(panel.contains(bounds.topLeft), isTrue, reason: label);
    expect(panel.contains(bounds.bottomRight), isTrue, reason: label);
  }
}

Future<_SidebarApi> _pumpChat(WidgetTester tester,
    {required double width}) async {
  tester.view.physicalSize = Size(width, 780);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(ChatService.instance.resetForTest);

  final api = _SidebarApi();
  await tester.pumpWidget(ChangeNotifierProvider<AuthState>(
    create: (_) => AuthState()
      ..api = api
      ..currentUser = {'username': 'viewer'},
    child: const MaterialApp(home: ChatScreen()),
  ));
  await tester.pumpAndSettle();
  return api;
}

class _SidebarApi extends ApiClient {
  _SidebarApi() : super(baseUrl: '');

  bool allowMeeting = false;

  @override
  Future<bool> meetingsEnabled() async => allowMeeting;

  final openedDialogs = <String>[];
  final openedTopics = <(String, int)>[];
  final createdFor = <String?>[];
  Completer<void>? pendingCreate;
  Map<String, dynamic>? _newChat;

  @override
  Future<List<Map<String, dynamic>>> getChats() async => [
        {
          'id': 'existing',
          'kind': 'direct',
          'title': 'Елена Артёмова',
          'peer_user_id': 'elena_existing',
        },
        {
          'id': 'forum',
          'kind': 'forum',
          'title': 'Обновления проекта',
          'is_forum': true,
          'unread_count': 2,
        },
        if (_newChat != null) _newChat!,
      ];

  @override
  Future<List<Map<String, dynamic>>> getChatContacts() async => [
        {
          'id': 'id-existing',
          'username': 'elena_existing',
          'display_name': _contactTitle,
        },
        {
          'id': 'id-new',
          'username': 'elena_new',
          'display_name': _contactTitle,
        },
      ];

  @override
  Future<List<Map<String, dynamic>>> getChatPresences() async => [];

  @override
  Future<List<Map<String, dynamic>>> getChatTopics(String chatId) async => [
        {
          'id': 7,
          'chat_id': chatId,
          'title': 'Общая',
          'icon_emoji': '💬',
          'is_general': true,
        },
        {
          'id': 8,
          'chat_id': chatId,
          'title': 'Отчёты',
          'icon_emoji': '📝',
        },
      ];

  @override
  Future<void> markChatRead(String chatId, int topicId, int lastReadId) async {}

  @override
  Future<List<Map<String, dynamic>>> getChatMessages(
    String chatId, {
    int topicId = 0,
    int beforeId = 0,
    int limit = 50,
  }) async {
    openedDialogs.add(chatId);
    if (topicId != 0) openedTopics.add((chatId, topicId));
    return [];
  }

  @override
  Future<Map<String, dynamic>> createChat({
    required String kind,
    String title = '',
    String description = '',
    bool isForum = false,
    String? targetUser,
    String? targetName,
    List<String> members = const [],
  }) async {
    createdFor.add(targetUser);
    await pendingCreate?.future;
    final chat = {
      'id': 'created-$targetUser',
      'kind': kind,
      'title': targetName,
      'peer_user_id': targetUser,
    };
    _newChat = chat;
    return chat;
  }
}
