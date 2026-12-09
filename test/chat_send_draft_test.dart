import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/screens/chat_screen.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/services/chat_service.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('retry keeps the forum reply, request ID, and newer draft',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(ChatService.instance.resetForTest);

    final client = _ChatApi();
    final auth = AuthState()..api = client;
    await tester.pumpWidget(ChangeNotifierProvider<AuthState>(
      create: (_) => auth,
      child: const MaterialApp(home: ChatScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('Вопрос по теме'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ответить'));
    await tester.pumpAndSettle();

    Finder composer() => find.widgetWithText(
          TextField,
          'Сообщение в Проект...',
        );
    final sendButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == 'Отправить (Enter)',
    );
    await tester.enterText(composer(), '  Ответ на запрос  ');
    await tester.tap(sendButton);
    await tester.pump();
    final first = client.requests.single;
    expect(first.chat, 'forum-1');
    expect(first.topic, 11);
    expect(first.reply, 7);
    expect(first.body, 'Ответ на запрос');
    expect(first.id, isNotEmpty);
    expect(tester.widget<IconButton>(sendButton).onPressed, isNull);

    await tester.tap(find.text('Другая тема').first);
    await tester.pumpAndSettle();
    final otherComposer = find.widgetWithText(
      TextField,
      'Сообщение в Другая тема...',
    );
    await tester.enterText(otherComposer, 'В другой теме');
    client.responses.first.completeError(ApiException(503, 'retry_later'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(otherComposer).controller?.text,
        'В другой теме');
    await tester.tap(find.text('Проект').first);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(composer()).controller?.text,
        '  Ответ на запрос  ');
    expect(find.text('Вопрос по теме'), findsNWidgets(2));

    // Let the failure notification leave the composer before retrying.
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(sendButton).onPressed, isNotNull);
    await tester.tap(sendButton);
    await tester.pump();
    expect(client.requests, [first, first]);
    await tester.enterText(composer(), 'Следующее сообщение');
    client.completeLastRequest();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(composer()).controller?.text,
        'Следующее сообщение');
    expect(find.text('Ответ на запрос'), findsOneWidget);
  });

  testWidgets('failed edit keeps the chosen message and the replacement text',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(ChatService.instance.resetForTest);

    final client = _ChatApi();
    final auth = AuthState()
      ..api = client
      ..currentUser = {'username': 'alice'};
    await tester.pumpWidget(ChangeNotifierProvider<AuthState>(
      create: (_) => auth,
      child: const MaterialApp(home: ChatScreen()),
    ));
    await tester.pumpAndSettle();
    final composer = find.widgetWithText(TextField, 'Сообщение в Проект...');
    await tester.enterText(composer, 'Черновик до редактирования');
    await tester.longPress(find.text('Вопрос по теме'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Редактировать'));
    await tester.pumpAndSettle();

    await tester.enterText(composer, 'Изменение, которое отменили');
    await tester.tap(find.byTooltip('Отменить редактирование'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(composer).controller?.text,
        'Черновик до редактирования');
    expect(client.edits, isEmpty);

    await tester.longPress(find.text('Вопрос по теме'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Редактировать'));
    await tester.pumpAndSettle();

    final sendButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == 'Отправить (Enter)',
    );
    await tester.enterText(composer, 'Исправленный вопрос');
    await tester.tap(sendButton);
    await tester.pumpAndSettle();
    expect(find.text('Редактирование сообщения'), findsOneWidget);
    expect(tester.widget<TextField>(composer).controller?.text,
        'Исправленный вопрос');
    expect(client.requests, isEmpty);

    client.failEdit = false;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(sendButton);
    await tester.pumpAndSettle();
    expect(client.edits, [
      (chat: 'forum-1', message: 7, body: 'Исправленный вопрос'),
      (chat: 'forum-1', message: 7, body: 'Исправленный вопрос'),
    ]);
    expect(find.text('Редактирование сообщения'), findsNothing);
    expect(tester.widget<TextField>(composer).controller?.text,
        'Черновик до редактирования');
    expect(find.text('Исправленный вопрос'), findsOneWidget);
  });
}

typedef _Request = ({
  String chat,
  int topic,
  int? reply,
  String body,
  String id
});

class _ChatApi extends ApiClient {
  _ChatApi() : super(baseUrl: '');

  final requests = <_Request>[];
  final responses = <Completer<Map<String, dynamic>>>[];
  final edits = <({String chat, int message, String body})>[];
  bool failEdit = true;

  @override
  Future<List<Map<String, dynamic>>> getChats() async => [
        {
          'id': 'forum-1',
          'title': 'Рабочий форум',
          'kind': 'forum',
          'is_forum': true
        },
      ];

  @override
  Future<List<Map<String, dynamic>>> getChatTopics(String chatId) async => [
        {'id': 11, 'chat_id': chatId, 'title': 'Проект'},
        {'id': 12, 'chat_id': chatId, 'title': 'Другая тема'},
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
      topicId == 11
          ? [
              {
                'id': 7,
                'chat_id': chatId,
                'topic_id': topicId,
                'sender_id': 'alice',
                'sender_name': 'Алиса',
                'body': 'Вопрос по теме',
                'kind': 'text',
              }
            ]
          : [];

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
  }) {
    requests.add((
      chat: chatId,
      topic: topicId,
      reply: replyToId,
      body: body,
      id: clientMsgId!,
    ));
    final response = Completer<Map<String, dynamic>>();
    responses.add(response);
    return response.future;
  }

  @override
  Future<Map<String, dynamic>> editChatMessage(
    String chatId,
    int messageId, {
    required String body,
  }) async {
    edits.add((chat: chatId, message: messageId, body: body));
    if (failEdit) throw ApiException(503, 'retry_later');
    return {
      'id': messageId,
      'chat_id': chatId,
      'topic_id': 11,
      'sender_id': 'alice',
      'body': body,
      'kind': 'text',
    };
  }

  void completeLastRequest() {
    final request = requests.last;
    responses.last.complete({
      'id': 8,
      'chat_id': request.chat,
      'topic_id': request.topic,
      'sender_id': 'bob',
      'body': request.body,
      'kind': 'text',
      'client_msg_id': request.id,
    });
  }
}
