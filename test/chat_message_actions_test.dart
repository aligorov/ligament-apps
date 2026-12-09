import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/screens/chat_screen.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/services/chat_service.dart';
import 'package:provider/provider.dart';

const _sourceChatId = 'source-room';
const _targetChatId = 'destination-forum';
const _sourceTitle = 'Группа проекта';
const _targetTitle = 'Форум команды';
const _firstTopicTitle = 'Итоги недели';
const _closedTopicTitle = 'Закрытая тема';
const _ownMessage = 'Моё рабочее сообщение';
const _otherMessage = 'Сообщение коллеги';
const _displayName = 'Алиса Совпадение';
const _attachmentName = 'Смета.pdf';

void main() {
  testWidgets('secondary click copies the selected message of a namesake', (
    tester,
  ) async {
    await _openChat(tester, _MessageApi());
    final copiedTexts = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        final arguments = call.arguments;
        if (arguments is Map<Object?, Object?>) {
          final value = arguments['text'];
          if (value is String) copiedTexts.add(value);
        }
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await _rightClickMessage(tester, _otherMessage);
    expect(find.text('Ответить'), findsOneWidget);
    expect(find.text('Переслать'), findsOneWidget);
    expect(find.text('Редактировать'), findsNothing);
    await tester.tap(find.text('Копировать текст'));
    await tester.pumpAndSettle();

    expect(copiedTexts, [_otherMessage]);
    expect(find.text('Текст скопирован'), findsOneWidget);
  });

  testWidgets('touch long press replies to the selected message', (
    tester,
  ) async {
    final api = _MessageApi();
    await _openChat(tester, api, width: 390);

    await tester.longPress(find.text(_otherMessage));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ответить'));
    await tester.pumpAndSettle();

    final composer = _composer();
    final editable = find.descendant(
      of: composer,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    await tester.enterText(composer, 'Ответ коллеге');
    await tester.tap(find.byTooltip('Отправить (Enter)'));
    await tester.pumpAndSettle();

    final request = api.sent.single;
    expect(request.chat, _sourceChatId);
    expect(request.topic, 0);
    expect(request.reply, 22);
    expect(request.forward, isNull);
    expect(request.body, 'Ответ коллеге');
  });

  testWidgets('visible message menu applies an edit to the authored message', (
    tester,
  ) async {
    final api = _MessageApi();
    await _openChat(tester, api);

    await _openMessageMenu(tester, 11);
    await tester.tap(find.text('Редактировать'));
    await tester.pumpAndSettle();

    expect(tester.widget<TextField>(_composer()).controller?.text, _ownMessage);
    await tester.enterText(_composer(), 'Исправленный текст');
    await tester.tap(find.byTooltip('Отправить (Enter)'));
    await tester.pumpAndSettle();

    expect(api.edits, [
      (chat: _sourceChatId, message: 11, body: 'Исправленный текст'),
    ]);
    expect(api.sent, isEmpty);
    expect(find.text('Исправленный текст'), findsOneWidget);
  });

  testWidgets('same display name grants only personal deletion', (
    tester,
  ) async {
    final api = _MessageApi();
    await _openChat(tester, api);

    await _rightClickMessage(tester, _otherMessage);
    await _chooseDelete(tester);
    expect(find.text('Удалить для всех'), findsNothing);
    await _confirmDelete(tester);

    expect(api.deletions, [
      (chat: _sourceChatId, message: 22, forEveryone: false),
    ]);
    expect(find.text(_otherMessage), findsNothing);
  });

  testWidgets('a moderator must opt in to deletion for everyone', (
    tester,
  ) async {
    final api = _MessageApi(sourceRole: 'moderator');
    await _openChat(tester, api);

    await _rightClickMessage(tester, _otherMessage);
    await _chooseDelete(tester);
    final everyone = find.widgetWithText(CheckboxListTile, 'Удалить для всех');
    expect(tester.widget<CheckboxListTile>(everyone).value, isFalse);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(api.deletions, isEmpty);
    expect(find.text(_otherMessage), findsOneWidget);

    await _rightClickMessage(tester, _otherMessage);
    await _chooseDelete(tester);
    await tester.tap(everyone);
    await tester.pumpAndSettle();
    await _confirmDelete(tester);

    expect(api.deletions, [
      (chat: _sourceChatId, message: 22, forEveryone: true),
    ]);
  });

  testWidgets('forwarding a file to a forum topic reuses the request on retry',
      (
    tester,
  ) async {
    final api = _MessageApi()..failNextForward = true;
    await _openChat(tester, api);

    expect(find.text(_attachmentName), findsOneWidget);
    await _openMessageMenu(tester, 23);
    expect(find.text('Копировать текст'), findsNothing);
    await tester.tap(find.text('Переслать'));
    await tester.pumpAndSettle();
    final search = find.byWidgetPredicate(
      (widget) =>
          widget is TextField &&
          widget.decoration?.hintText?.startsWith('Поиск диалога') == true,
    );
    expect(search, findsOneWidget);
    await tester.enterText(search, 'команды');
    await tester.pumpAndSettle();
    final target = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text(_targetTitle),
    );
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(api.sent, isEmpty);
    expect(find.text(_closedTopicTitle), findsNothing);
    await tester.tap(find.text(_firstTopicTitle));
    await tester.pumpAndSettle();

    final sent = api.sent.single;
    expect(sent.chat, _targetChatId);
    expect(sent.topic, 41);
    expect(sent.forward, 23);
    expect(sent.reply, isNull);
    expect(sent.id, isNotEmpty);
    expect(find.text(_firstTopicTitle), findsOneWidget);

    await tester.tap(find.text(_firstTopicTitle));
    await tester.pumpAndSettle();
    expect(api.sent, [sent, sent]);
  });
}

Finder _composer() => find.widgetWithText(TextField, 'Напишите сообщение...');

Future<void> _openChat(
  WidgetTester tester,
  _MessageApi api, {
  double width = 1280,
}) async {
  tester.view.physicalSize = Size(width, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(ChatService.instance.resetForTest);
  await tester.pumpWidget(
    ChangeNotifierProvider<AuthState>(
      create: (_) => AuthState()
        ..api = api
        ..currentUser = {'username': 'alice', 'display_name': _displayName},
      child: const MaterialApp(home: ChatScreen()),
    ),
  );
  await tester.pumpAndSettle();
  if (find.text(_otherMessage).evaluate().isEmpty) {
    await tester.tap(find.text(_sourceTitle).first);
    await tester.pumpAndSettle();
  }
  expect(find.text(_otherMessage), findsOneWidget);
}

Future<void> _openMessageMenu(WidgetTester tester, int messageId) async {
  final menu = find.byKey(ValueKey('message-actions-$messageId'));
  expect(menu, findsOneWidget);
  await tester.tap(menu);
  await tester.pumpAndSettle();
}

Future<void> _rightClickMessage(WidgetTester tester, String body) async {
  await tester.tap(
    find.text(body),
    buttons: kSecondaryMouseButton,
    kind: PointerDeviceKind.mouse,
  );
  await tester.pumpAndSettle();
}

Future<void> _chooseDelete(WidgetTester tester) async {
  await tester.tap(find.text('Удалить'));
  await tester.pumpAndSettle();
  expect(find.text('Удалить сообщение?'), findsOneWidget);
}

Future<void> _confirmDelete(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(TextButton, 'Удалить'));
  await tester.pumpAndSettle();
}

class _MessageApi extends ApiClient {
  _MessageApi({this.sourceRole = 'member'}) : super(baseUrl: '');

  final String sourceRole;
  bool failNextForward = false;
  final sent = <({
    String chat,
    int topic,
    String body,
    int? reply,
    int? forward,
    String id,
  })>[];
  final edits = <({String chat, int message, String body})>[];
  final deletions = <({String chat, int message, bool forEveryone})>[];

  @override
  Future<List<Map<String, dynamic>>> getChats() async => [
        {
          'id': _sourceChatId,
          'title': _sourceTitle,
          'kind': 'group',
          'my_role': sourceRole
        },
        {
          'id': _targetChatId,
          'title': _targetTitle,
          'kind': 'forum',
          'is_forum': true,
          'my_role': 'member',
        },
      ];

  @override
  Future<List<Map<String, dynamic>>> getChatTopics(String chatId) async => [
        {'id': 41, 'chat_id': chatId, 'title': _firstTopicTitle},
        {
          'id': 42,
          'chat_id': chatId,
          'title': _closedTopicTitle,
          'is_closed': true
        },
      ];

  @override
  Future<List<Map<String, dynamic>>> getChatContacts() async => [];

  @override
  Future<List<Map<String, dynamic>>> getChatPresences() async => [];

  @override
  Future<void> markChatRead(String chatId, int topicId, int lastReadId) async {}

  @override
  Future<List<Map<String, dynamic>>> getChatMessages(
    String chatId, {
    int topicId = 0,
    int beforeId = 0,
    int limit = 50,
  }) async =>
      chatId != _sourceChatId || beforeId > 0
          ? []
          : [
              _fixtureMessage(chatId, 11, 'alice', _ownMessage),
              _fixtureMessage(chatId, 22, 'another-alice', _otherMessage),
              _fixtureMessage(chatId, 23, 'another-alice', 'Вложение')
                ..['kind'] = 'file'
                ..['attachments'] = [
                  {
                    'id': 'attachment-23',
                    'name': _attachmentName,
                    'size': 2048
                  },
                ],
            ];

  @override
  Future<Map<String, dynamic>> sendChatMessage(
    String chatId, {
    int topicId = 0,
    required String body,
    String kind = 'text',
    int? replyToId,
    int? forwardMessageId,
    int? secretTtl,
    Map<String, dynamic>? metadata,
    List<String>? attachments,
    String? clientMsgId,
  }) async {
    sent.add((
      chat: chatId,
      topic: topicId,
      body: body,
      reply: replyToId,
      forward: forwardMessageId,
      id: clientMsgId ?? '',
    ));
    if (forwardMessageId != null && failNextForward) {
      failNextForward = false;
      throw ApiException(503, 'retry_later');
    }
    return _fixtureMessage(chatId, 30, 'alice', body)
      ..['topic_id'] = topicId
      ..['client_msg_id'] = clientMsgId;
  }

  @override
  Future<Map<String, dynamic>> editChatMessage(
    String chatId,
    int messageId, {
    required String body,
  }) async {
    edits.add((chat: chatId, message: messageId, body: body));
    return _fixtureMessage(chatId, messageId, 'alice', body);
  }

  @override
  Future<void> deleteChatMessage(
    String chatId,
    int messageId, {
    bool forEveryone = false,
  }) async {
    deletions.add((chat: chatId, message: messageId, forEveryone: forEveryone));
  }

  Map<String, dynamic> _fixtureMessage(
    String chatId,
    int messageId,
    String username,
    String body,
  ) =>
      {
        'id': messageId,
        'chat_id': chatId,
        'sender_id': username,
        'sender_name': _displayName,
        'kind': 'text',
        'body': body,
      };
}
