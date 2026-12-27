import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/api/client.dart';
import 'package:ligament_authenticator/models/chat_models.dart';
import 'package:ligament_authenticator/screens/chat_screen.dart';
import 'package:ligament_authenticator/services/alert_service.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/services/call_session_manager.dart';
import 'package:ligament_authenticator/services/chat_service.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final localNotificationCalls = <MethodCall>[];

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async => call.method == 'create' ? 'test-player' : null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers.global'),
      (call) async => null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dexterous.com/flutter/local_notifications'),
      (call) async {
        localNotificationCalls.add(call);
        return true;
      },
    );
  });

  setUp(() {
    localNotificationCalls.clear();
    ChatService.instance.resetForTest();
    CallSessionManager.instance.endCall(notifyPeer: false);
  });

  tearDown(() {
    ChatService.instance.resetForTest();
    CallSessionManager.instance.endCall(notifyPeer: false);
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('xyz.luan/audioplayers'), null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('xyz.luan/audioplayers.global'), null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('dexterous.com/flutter/local_notifications'), null);
  });

  group('ChatService notification & message deduplication', () {
    test('logout drops cached history and ignores a late secret response', () async {
      final service = ChatService.instance;
      final client = _PendingHistory();
      service.setCurrentUser('bob');
      service.setChatsForTest([ChatItem.fromJson(const {'id': 'room'})]);
      service.setMessagesForTest('room', 0, [
        ChatMessage.fromJson(const {'id': 1, 'chat_id': 'room', 'body': 'old', 'kind': 'secret'}),
      ]);
      final pending = service.loadMessages(client, 'room');
      service.disconnectWebSocket();
      service.setCurrentUser('another');
      client.history.complete([
        {'id': 2, 'chat_id': 'room', 'body': 'late', 'kind': 'secret'},
      ]);
      await pending;
      expect(service.chats, isEmpty);
      expect(service.getMessages('room', 0), isEmpty);
      expect(client.read, isFalse);
    });

    test('a token change on the same client drops history and ignores old replies', () async {
      final service = ChatService.instance;
      final client = _PendingHistory();
      service.setCurrentUser('bob');
      service.ensureConnected(client);
      service.setActiveChat('room');
      service.setChatsForTest([ChatItem.fromJson(const {'id': 'room'})]);
      final pending = service.loadMessages(client, 'room');
      service.ensureConnected(client);
      expect(service.chats, hasLength(1));
      client.token = 'new-fixture';
      service.ensureConnected(client, true);
      expect(service.chats, isEmpty);
      client.history.complete([
        {'id': 42, 'chat_id': 'room', 'kind': 'secret', 'body': 'old'},
      ]);
      await pending;
      expect(service.getMessages('room', 0), isEmpty);
      expect(client.read, isFalse);
    });

    test('leaving a topic before history arrives does not start secret expiry', () async {
      final service = ChatService.instance;
      for (final background in [true, false]) {
        final client = _PendingHistory();
        service.setForegroundState(true);
        service.setActiveChat('room', 7);
        final pending = service.loadMessages(client, 'room', topicId: 7);
        if (background) {
          service.setForegroundState(false);
        } else {
          service.setActiveChat('room', 8);
        }
        client.history.complete([
          {'id': 1, 'chat_id': 'room', 'topic_id': 7, 'kind': 'secret', 'body': 'private'},
        ]);
        await pending;
        expect(client.read, isFalse);
        expect(service.getMessages('room', 7), isEmpty);
      }
    });

    test('only live secrets remain in the open topic until expiry, a peer receipt or departure', () async {
      final service = ChatService.instance;
      final client = _PendingHistory();
      service.setCurrentUser('bob');
      service.setActiveChat('room');
      final now = DateTime.now().toUtc();
      Map<String, dynamic> secret(int id, int ttl) => {
        'id': id, 'sender_id': 'bob', 'chat_id': 'room', 'kind': 'secret',
        'body': 'private', 'secret_ttl_seconds': ttl, 'created_at': now.toIso8601String(),
      };
      client.history.complete([
        secret(1, 60), secret(2, 1), secret(3, 60), secret(4, 0),
        {...secret(5, 60), 'secret_read_at': now.toIso8601String()},
        {'id': 6, 'chat_id': 'room', 'kind': 'text', 'body': 'public'},
      ]);
      await service.loadMessages(client, 'room');
      Iterable<int> visible() => service.getMessages('room', 0).map((m) => m.id);
      expect(visible(), [6, 3, 2, 1]);
      service.onWebSocketEvent({
        'type': 'chat.read_pointer', 'chat_id': 'room',
        'payload': {'user_id': 'alice', 'last_read_id': 1},
      });
      expect(visible(), [6, 3, 2]);
      final expired = Completer<void>();
      void onChange() {
        if (!visible().contains(2) && !expired.isCompleted) expired.complete();
      }
      service.addListener(onChange);
      try {
        await expired.future.timeout(const Duration(seconds: 4));
      } finally {
        service.removeListener(onChange);
      }
      expect(visible(), [6, 3]);
      service.setActiveChat('room', 8);
      expect(visible(), [6]);
    });

    test('a secret notice refreshes visible history without showing its content in notifications', () async {
      final service = ChatService.instance;
      final client = _PendingHistory();
      service.ensureConnected(client);
      service.setCurrentUser('bob');
      service.setActiveChat('room');
      service.onWebSocketEvent({
        'type': 'chat.notify',
        'chat_id': 'room',
        'payload': {'kind': 'secret', 'message_id': 1},
      });
      expect(service.getMessages('room', 0), isEmpty);
      expect(client.requests, 1);
      client.history.complete([
        {'id': 1, 'chat_id': 'room', 'kind': 'secret', 'body': 'private',
         'secret_ttl_seconds': 60, 'created_at': DateTime.now().toUtc().toIso8601String()},
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(service.getMessages('room', 0).single.body, 'private');
      expect(client.read, isTrue);
      service.setForegroundState(false);
      expect(service.getMessages('room', 0), isEmpty);
      expect(localNotificationCalls.where((call) => call.method == 'show'), isEmpty);
    });

    test('deduplicates repeated chat.message WS events by id and ignores self unread increment', () async {
      final chat = ChatItem.fromJson(const {
        'id': 'chat-dedup',
        'kind': 'direct',
        'title': 'Alice',
        'peer_user_id': 'alice',
        'unread_count': 0,
        'my_role': 'member',
        'updated_at': '2026-11-12T10:00:00Z',
      });
      final service = ChatService.instance;
      service.setChatsForTest([chat]);
      service.setCurrentUser('bob');
      service.setActiveChat(null);

      final incomingEvent = {
        'type': 'chat.message',
        'payload': {
          'message': {
            'id': 501,
            'chat_id': 'chat-dedup',
            'topic_id': 0,
            'sender_id': 'alice',
            'sender_name': 'Alice',
            'client_msg_id': 'msg-501',
            'body': 'Привет!',
            'kind': 'text',
            'created_at': '2026-11-12T10:01:00Z',
          },
        },
      };

      // Повторное событие (из room broadcast + direct user_event) должно дедуплицироваться.
      service.onWebSocketEvent(incomingEvent);
      service.onWebSocketEvent(incomingEvent);

      expect(service.getMessages('chat-dedup', 0).length, 1);
      expect(service.chats.single.unreadCount, 1);
      expect(service.chats.single.peerUserId, 'alice');
      expect(service.chats.single.myRole, 'member');

      // Эхо собственного сообщения не должно увеличивать счётчик непрочитанных.
      service.onWebSocketEvent({
        'type': 'chat.message',
        'payload': {
          'message': {
            'id': 502,
            'chat_id': 'chat-dedup',
            'topic_id': 0,
            'sender_id': 'bob',
            'sender_name': 'Bob',
            'client_msg_id': 'msg-502',
            'body': 'Ответил',
            'kind': 'text',
            'created_at': '2026-11-12T10:02:00Z',
          },
        },
      });

      expect(service.getMessages('chat-dedup', 0).length, 2);
      expect(service.chats.single.unreadCount, 1);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      await pumpEventQueue(times: 20);
    });

    test('AlertService deduplicates identical chat notifications within 5s window', () async {
      const body = 'Пропущенный вызов тест';
      await AlertService.instance.init();

      final first = AlertService.instance.triggerChatUnreadNotification(
        title: 'Alice',
        body: body,
        chatId: 'chat-alert-1',
      );
      await AlertService.instance.triggerChatUnreadNotification(
        title: 'Alice',
        body: body,
        chatId: 'chat-alert-1',
      );
      await first;
      await AlertService.instance.triggerChatUnreadNotification(
        title: 'Bob',
        body: body,
        chatId: 'chat-alert-2',
      );

      final recipients = localNotificationCalls
          .where((call) => call.method == 'show')
          .map((call) => call.arguments as Map<Object?, Object?>)
          .where((args) => args['body'] == body)
          .map((args) => args['payload']);
      expect(recipients, unorderedEquals(['chat-alert-1', 'chat-alert-2']));
    });

    test('sendMessage does not duplicate message when WebSocket echo arrives before HTTP response', () async {
      final service = ChatService.instance;
      service.setCurrentUser('bob');
      final client = _ChatTestApiClient();

      // Имитируем ситуацию, когда сервер через WebSocket эхо присылает сообщение РАНЬШЕ,
      // чем завершится чтение ответа HTTP POST запроса
      client.onSendInvoked = () {
        service.onWebSocketEvent({
          'type': 'chat.message',
          'payload': {
            'message': {
              'id': 999,
              'chat_id': 'chat-race',
              'topic_id': 0,
              'sender_id': 'bob',
              'sender_name': 'Bob',
              'client_msg_id': 'cmsg_race_999',
              'body': 'Привет из гонки',
              'kind': 'text',
              'created_at': '2026-11-13T12:00:00Z',
            },
          },
        });
      };

      client.mockSendResponse = {
        'id': 999,
        'chat_id': 'chat-race',
        'topic_id': 0,
        'sender_id': 'bob',
        'sender_name': 'Bob',
        'client_msg_id': 'cmsg_race_999',
        'body': 'Привет из гонки',
        'kind': 'text',
        'created_at': '2026-11-13T12:00:00Z',
      };

      await service.sendMessage(
        client,
        'chat-race',
        topicId: 0,
        body: 'Привет из гонки',
        clientMsgId: 'cmsg_race_999',
      );

      final messages = service.getMessages('chat-race', 0);
      expect(messages.length, 1, reason: 'Сообщение должно отображаться ровно 1 раз без дубликатов');
      expect(messages.first.id, 999);
      expect(messages.first.body, 'Привет из гонки');
    });

    test('sendMessage does not duplicate message when WebSocket echo arrives after HTTP response', () async {
      final service = ChatService.instance;
      service.setCurrentUser('bob');
      final client = _ChatTestApiClient();

      client.mockSendResponse = {
        'id': 1000,
        'chat_id': 'chat-race-2',
        'topic_id': 0,
        'sender_id': 'bob',
        'sender_name': 'Bob',
        'client_msg_id': 'cmsg_race_1000',
        'body': 'Второе сообщение',
        'kind': 'text',
        'created_at': '2026-11-13T12:01:00Z',
      };

      await service.sendMessage(
        client,
        'chat-race-2',
        topicId: 0,
        body: 'Второе сообщение',
        clientMsgId: 'cmsg_race_1000',
      );

      // Теперь эхо из WebSocket приходит ПОСЛЕ завершения HTTP запроса
      service.onWebSocketEvent({
        'type': 'chat.message',
        'payload': {
          'message': {
            'id': 1000,
            'chat_id': 'chat-race-2',
            'topic_id': 0,
            'sender_id': 'bob',
            'sender_name': 'Bob',
            'client_msg_id': 'cmsg_race_1000',
            'body': 'Второе сообщение',
            'kind': 'text',
            'created_at': '2026-11-13T12:01:00Z',
          },
        },
      });

      final messages = service.getMessages('chat-race-2', 0);
      expect(messages.length, 1, reason: 'Сообщение должно оставаться ровно 1 раз');
      expect(messages.first.id, 1000);
    });

    test('getMessages defensively deduplicates messages with duplicate ids', () {
      final service = ChatService.instance;
      final msg1 = ChatMessage.fromJson({
        'id': 1001,
        'chat_id': 'chat-dupe-check',
        'topic_id': 0,
        'sender_id': 'bob',
        'sender_name': 'Bob',
        'client_msg_id': 'cmsg_1',
        'body': 'Тест дубля',
        'kind': 'text',
        'created_at': '2026-11-13T12:02:00Z',
      });
      final msg2 = ChatMessage.fromJson({
        'id': 1001,
        'chat_id': 'chat-dupe-check',
        'topic_id': 0,
        'sender_id': 'bob',
        'sender_name': 'Bob',
        'client_msg_id': 'cmsg_1',
        'body': 'Тест дубля',
        'kind': 'text',
        'created_at': '2026-11-13T12:02:00Z',
      });

      service.setMessagesForTest('chat-dupe-check', 0, [msg1, msg2]);
      final deduped = service.getMessages('chat-dupe-check', 0);
      expect(deduped.length, 1);
      expect(deduped.first.id, 1001);
    });

    test('markLocalRead preserves peerUserId/myRole and clears only read forum topic unread', () {
      final service = ChatService.instance;
      service.setChatsForTest([
        ChatItem(
          id: 'direct-1',
          kind: 'direct',
          title: 'Bob',
          unreadCount: 3,
          updatedAt: DateTime.utc(2026, 11, 14),
          peerUserId: 'bob',
          myRole: 'member',
        ),
        ChatItem(
          id: 'forum-1',
          kind: 'forum',
          title: 'Ops Forum',
          isForum: true,
          unreadCount: 5,
          updatedAt: DateTime.utc(2026, 11, 14),
          myRole: 'admin',
        ),
      ]);
      service.setTopicsForTest('forum-1', const [
        TopicItem(id: 10, chatId: 'forum-1', title: 'General', unreadCount: 2),
        TopicItem(id: 20, chatId: 'forum-1', title: 'Alerts', unreadCount: 3),
      ]);

      service.markLocalRead('direct-1');
      final direct = service.chats.firstWhere((c) => c.id == 'direct-1');
      expect(direct.unreadCount, 0);
      expect(direct.peerUserId, 'bob');
      expect(direct.myRole, 'member');

      service.markLocalRead('forum-1', topicId: 10);
      final forumAfterTopic = service.chats.firstWhere((c) => c.id == 'forum-1');
      expect(forumAfterTopic.unreadCount, 3);
      expect(forumAfterTopic.myRole, 'admin');
      final topics = service.getTopics('forum-1');
      expect(topics.firstWhere((t) => t.id == 10).unreadCount, 0);
      expect(topics.firstWhere((t) => t.id == 20).unreadCount, 3);

      // Calling markLocalRead with topicId=0 on a forum preserves remaining topic unreads
      service.markLocalRead('forum-1');
      expect(service.chats.firstWhere((c) => c.id == 'forum-1').unreadCount, 3);
    });

    test('onWebSocketEvent handles chat.read_pointer and chat.typing', () {
      final service = ChatService.instance;
      service.setCurrentUser('alice');
      service.setChatsForTest([
        ChatItem(
          id: 'forum-1',
          kind: 'forum',
          title: 'Ops Forum',
          isForum: true,
          unreadCount: 3,
          updatedAt: DateTime.utc(2026, 11, 14),
        ),
      ]);
      service.setTopicsForTest('forum-1', const [
        TopicItem(id: 20, chatId: 'forum-1', title: 'Alerts', unreadCount: 3),
      ]);

      // Peer read pointer advances
      service.onWebSocketEvent({
        'type': 'chat.read_pointer',
        'chat_id': 'direct-1',
        'topic_id': 0,
        'payload': {'user_id': 'bob', 'last_read_id': 42},
      });
      expect(service.getPeerReadPointer('direct-1', 0), 42);

      // Own read pointer sync clears local unread without setting peer read pointer
      service.onWebSocketEvent({
        'type': 'chat.read_pointer',
        'chat_id': 'forum-1',
        'topic_id': 20,
        'payload': {'user_id': 'alice', 'last_read_id': 50},
      });
      expect(service.getPeerReadPointer('forum-1', 20), 0);
      expect(service.chats.firstWhere((c) => c.id == 'forum-1').unreadCount, 0);

      // Typing event from peer shows up; self typing ignored; message clears peer typing
      service.onWebSocketEvent({
        'type': 'chat.typing',
        'chat_id': 'direct-1',
        'topic_id': 0,
        'payload': {'user_id': 'alice'},
      });
      expect(service.getTypingUser('direct-1', 0), isNull);

      service.onWebSocketEvent({
        'type': 'chat.typing',
        'chat_id': 'direct-1',
        'topic_id': 0,
        'payload': {'user_id': 'bob'},
      });
      expect(service.getTypingUser('direct-1', 0), 'bob');

      service.onWebSocketEvent({
        'type': 'chat.message',
        'chat_id': 'direct-1',
        'topic_id': 0,
        'payload': {
          'message': {
            'id': 43,
            'chat_id': 'direct-1',
            'topic_id': 0,
            'sender_id': 'bob',
            'sender_name': 'Bob',
            'client_msg_id': 'bob-43',
            'body': 'Привет!',
            'kind': 'text',
            'created_at': '2026-11-14T10:00:00Z',
          },
        },
      });
      expect(service.getTypingUser('direct-1', 0), isNull);
    });
  });

  group('Missed call link_call model & ChatScreen UI', () {
    test('ChatMessage parses link_call metadata for audio and video missed calls', () {
      final audioMissed = ChatMessage.fromJson({
        'id': 601,
        'chat_id': 'chat-direct-1',
        'topic_id': 0,
        'sender_id': 'alice',
        'sender_name': 'Alice',
        'client_msg_id': 'call_missed_audio_1',
        'body': '📞 Пропущенный звонок',
        'kind': 'link_call',
        'metadata': {'call_status': 'missed', 'is_video': false},
        'created_at': '2026-11-12T10:05:00Z',
      });
      final videoMissed = ChatMessage.fromJson({
        'id': 602,
        'chat_id': 'chat-direct-1',
        'topic_id': 0,
        'sender_id': 'alice',
        'sender_name': 'Alice',
        'client_msg_id': 'call_missed_video_1',
        'body': '📹 Пропущенный видеозвонок',
        'kind': 'link_call',
        'metadata': {'call_status': 'missed', 'is_video': true},
        'created_at': '2026-11-12T10:06:00Z',
      });

      expect(audioMissed.kind, 'link_call');
      expect(audioMissed.metadata['call_status'], 'missed');
      expect(audioMissed.metadata['is_video'], isFalse);
      expect(videoMissed.kind, 'link_call');
      expect(videoMissed.metadata['is_video'], isTrue);
    });

    for (final width in [430.0, 1280.0]) {
      testWidgets('call buttons require a direct peer and follow list updates at width $width', (tester) async {
        tester.view.physicalSize = Size(width, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final service = ChatService.instance;
        final manager = CallSessionManager.instance;
        ChatItem room(String kind, String peer) => ChatItem.fromJson({
          'id': 'tested-room', 'kind': kind, 'title': 'Alex', 'peer_user_id': peer,
        });
        service.setChatsForTest([room('direct', '')]);
        service.setMessagesForTest('tested-room', 0, [
          ChatMessage.fromJson({
            'id': 25, 'chat_id': 'tested-room', 'kind': 'link_call',
            'body': 'Пропущен', 'metadata': {'is_video': true},
          }),
        ]);
        await tester.pumpWidget(ChangeNotifierProvider<AuthState>.value(
          value: AuthState(),
          child: const MaterialApp(home: ChatScreen()),
        ));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Alex').first);
        await tester.pumpAndSettle();

        for (final chat in [
          room('direct', ''), room('direct', '  '), room('group', 'member'),
          room('forum', 'member'), room('channel', 'member'), room('saved', 'self'),
        ]) {
          service.setChatsForTest([chat]);
          await tester.pump();
          expect(find.byTooltip('Аудиозвонок'), findsNothing);
          expect(find.byTooltip('Видеозвонок'), findsNothing);
          expect(find.text('Перезвонить'), findsNothing);
        }

        final otherAlex = ChatItem.fromJson(const {
          'id': 'other-room', 'kind': 'direct', 'title': 'Alex', 'peer_user_id': 'other-alex',
        });
        service.setChatsForTest([otherAlex, room('direct', 'selected-alex')]);
        await tester.pump();
        if (width < 600) {
          const media = MethodChannel('FlutterWebRTC.Method');
          final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(media, (call) async =>
              call.method == 'getSources' ? {'sources': <Object>[]} : null);
          addTearDown(() => messenger.setMockMethodCallHandler(media, null));
          await tester.tap(find.byTooltip('Действия с чатом'));
          await tester.pumpAndSettle();
          expect(find.text('Удалить диалог'), findsOneWidget);
          await tester.tap(find.text('Настройки камеры/микрофона'));
          await tester.pumpAndSettle();
          expect(find.text('Настройки звонков'), findsOneWidget);
          await tester.tap(find.text('Готово'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.byTooltip('Аудиозвонок'));
        await tester.pump();
        expect(find.textContaining('Нет соединения с чатом'), findsOneWidget);
        expect(manager.status, CallStatus.idle);
        manager.onSendSignal = (target, chat, signal) => true;
        for (final (button, video) in [
          (find.byTooltip('Аудиозвонок'), false),
          (find.byTooltip('Видеозвонок'), true),
          (find.text('Перезвонить'), true),
        ]) {
          await tester.tap(button);
          expect(manager.targetUserId, 'selected-alex');
          expect(manager.chatId, 'tested-room');
          expect(manager.isVideo, video);
          manager.endCall(notifyPeer: false);
          await tester.pump();
        }
      });
    }

    testWidgets('ChatScreen renders missed link_call bubble and starts callback on tap', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final auth = AuthState();
      final directChat = ChatItem.fromJson(const {
        'id': 'chat-direct-1',
        'kind': 'direct',
        'title': 'Alice',
        'peer_user_id': 'alice',
        'unread_count': 0,
        'updated_at': '2026-11-12T10:05:00Z',
      });

      ChatService.instance.setChatsForTest([directChat]);
      ChatService.instance.setCurrentUser('bob');
      ChatService.instance.onWebSocketEvent({
        'type': 'chat.message',
        'payload': {
          'message': {
            'id': 701,
            'chat_id': 'chat-direct-1',
            'topic_id': 0,
            'sender_id': 'alice',
            'sender_name': 'Alice',
            'client_msg_id': 'call_missed_701',
            'body': '📞 Пропущенный звонок',
            'kind': 'link_call',
            'metadata': {'call_status': 'missed', 'is_video': false},
            'created_at': '2026-11-12T10:05:00Z',
          },
        },
      });

      await tester.pumpWidget(
        ChangeNotifierProvider<AuthState>.value(
          value: auth,
          child: const MaterialApp(
            home: ChatScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Выбираем диалог в левой панели, если на широком экране он ещё не выбран автоматически.
      if (find.text('📞 Пропущенный звонок').evaluate().isEmpty) {
        await tester.tap(find.text('Alice').first);
        await tester.pumpAndSettle();
      }

      expect(find.text('📞 Пропущенный звонок'), findsOneWidget);
      expect(find.byIcon(Icons.phone_missed_outlined), findsOneWidget);
      expect(find.text('Перезвонить'), findsOneWidget);

      CallSessionManager.instance.onSendSignal = (target, chatId, signal) => true;
      await tester.tap(find.text('Перезвонить'));
      await tester.pump();

      expect(CallSessionManager.instance.status, CallStatus.calling);
      expect(CallSessionManager.instance.chatId, 'chat-direct-1');
      expect(CallSessionManager.instance.targetUserId, 'alice');
      expect(CallSessionManager.instance.isVideo, isFalse);

      CallSessionManager.instance.endCall(notifyPeer: false);
      await tester.pump();
    });
  });
}

class _PendingHistory extends ApiClient {
  _PendingHistory() : super(baseUrl: '', token: 'fixture');

  final history = Completer<List<Map<String, dynamic>>>();
  bool read = false;
  int requests = 0;

  @override
  Future<List<Map<String, dynamic>>> getChatMessages(
    String chatId, {
    int topicId = 0,
    int beforeId = 0,
    int limit = 50,
  }) {
    requests++;
    return history.future;
  }

  @override
  Future<void> markChatRead(String chatId, int topicId, int lastReadId) async {
    read = true;
  }
}

class _ChatTestApiClient extends ApiClient {
  _ChatTestApiClient() : super(baseUrl: 'https://test.example', token: 'test-token');

  Map<String, dynamic>? mockSendResponse;
  void Function()? onSendInvoked;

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
    onSendInvoked?.call();
    return mockSendResponse ?? {
      'id': 777,
      'chat_id': chatId,
      'topic_id': topicId,
      'sender_id': 'bob',
      'sender_name': 'Bob',
      'client_msg_id': clientMsgId ?? 'test-msg-777',
      'body': body,
      'kind': kind,
      'created_at': DateTime.now().toIso8601String(),
    };
  }
}
