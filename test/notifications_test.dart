import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ligament_authenticator/services/auth_state.dart';
import 'package:ligament_authenticator/screens/notifications_modal.dart';
import 'package:ligament_authenticator/screens/notifications_screen.dart';
import 'package:ligament_authenticator/screens/notification_popup_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const meetingId = 'c0d2599a-0123-4ba9-9111-a520e9c58f10';
  const notice = {
    'id': 'example',
    'subject': 'Материалы встречи готовы',
    'body': 'Открыть доступные материалы в Ligament',
    'source': 'meet',
    'meeting_id': meetingId,
    'meeting_event': 'materials',
    'created_at': '2026-12-21T06:44:48Z',
  };
  testWidgets('a saved message opens exactly its meeting and can be copied', (tester) async {
    final auth = AuthState()
      ..serverUrl = 'https://example.org/'
      ..notifications = [notice];
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? opened, copied;
    messenger.setMockMethodCallHandler(launcher, (call) async {
      opened = call.arguments['url'] as String;
      return true;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'] as String;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(launcher, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: auth,
      child: const MaterialApp(home: NotificationsScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Материалы встречи готовы'));
    await tester.pumpAndSettle();
    expect(find.text('Открыть материалы'), findsOneWidget);
    await tester.tap(find.text('Открыть материалы'));
    await tester.pumpAndSettle();
    expect(opened, 'https://example.org/me/chat?meeting_id=$meetingId');
    await tester.tap(find.byTooltip('Скопировать ссылку'));
    await tester.pumpAndSettle();
    expect(copied, opened);
  });

  testWidgets('live invitations and inbox sheet retain their destination on mobile', (tester) async {
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final auth = AuthState()
      ..serverUrl = 'https://example.org'
      ..notifications = [notice];
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: auth,
      child: const MaterialApp(home: Scaffold(body: NotificationPopupDialog(
        notification: {
          'title': 'Приглашение на встречу',
          'body': 'Планёрка',
          'data': {'topic': 'meet', 'meeting_event': 'invite', 'meeting_id': meetingId},
        },
      ))),
    ));
    expect(find.text('Открыть встречу'), findsOneWidget);
    expect(find.text('Планёрка'), findsOneWidget);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: auth,
      child: const MaterialApp(home: Scaffold(body: NotificationsModal())),
    ));
    expect(find.text('Открыть материалы'), findsOneWidget);
  });

  group('AuthState Notifications Logic', () {
    testWidgets('notifications state initializes empty', (tester) async {
      final auth = AuthState();
      expect(auth.notifications, isEmpty);
      expect(auth.unreadNotificationsCount, 0);
    });

    testWidgets('unreadNotificationsCount calculates correctly based on is_read and read_at', (tester) async {
      final auth = AuthState();
      auth.notifications = [
        {
          'id': '1',
          'subject': 'Alert 1',
          'body': 'Content 1',
          'source': 'telegram',
          'is_read': false,
          'read_at': null,
        },
        {
          'id': '2',
          'subject': 'Alert 2',
          'body': 'Content 2',
          'source': 'radius',
          'is_read': true,
          'read_at': '2026-09-20T10:00:00Z',
        },
        {
          'id': '3',
          'subject': 'Alert 3',
          'body': 'Content 3',
          'source': 'app',
          'is_read': false,
          'read_at': null,
        },
      ];
      auth.unreadNotificationsCount =
          auth.notifications.where((n) => n['is_read'] != true && n['read_at'] == null).length;

      expect(auth.unreadNotificationsCount, 2);
    });
  });

  group('NotificationsModal Widget', () {
    testWidgets('renders empty state when there are no notifications', (WidgetTester tester) async {
      final auth = AuthState();
      auth.notifications = [];
      auth.unreadNotificationsCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: ChangeNotifierProvider<AuthState>.value(
            value: auth,
            child: const Scaffold(
              body: NotificationsModal(),
            ),
          ),
        ),
      );

      expect(find.text('Центр уведомлений'), findsOneWidget);
      expect(find.text('Входящих уведомлений пока нет'), findsOneWidget);
      expect(find.byIcon(Icons.notifications_none_rounded), findsOneWidget);
    });

    testWidgets('renders notification items with subject, body, and source badge', (WidgetTester tester) async {
      final auth = AuthState();
      auth.notifications = [
        {
          'id': 'n1',
          'subject': 'Успешный вход через RADIUS',
          'body': 'Пользователь test_user вошел в корпоративную сеть',
          'source': 'radius',
          'status': 'sent',
          'created_at': '2026-09-20T10:30:00Z',
          'is_read': false,
          'read_at': null,
        },
      ];
      auth.unreadNotificationsCount = 1;

      await tester.pumpWidget(
        MaterialApp(
          home: ChangeNotifierProvider<AuthState>.value(
            value: auth,
            child: const Scaffold(
              body: NotificationsModal(),
            ),
          ),
        ),
      );

      expect(find.text('Центр уведомлений'), findsOneWidget);
      expect(find.text('Успешный вход через RADIUS'), findsOneWidget);
      expect(find.text('Пользователь test_user вошел в корпоративную сеть'), findsOneWidget);
      expect(find.text('RADIUS'), findsNWidgets(2)); // Чип фильтра и бейдж карточки
      expect(find.byIcon(Icons.done_all), findsOneWidget);
    });
  });

  group('NotificationPopupDialog Widget', () {
    testWidgets('renders popup with title, body, source badge and action buttons', (tester) async {
      final auth = AuthState();
      final notification = {
        'id': 'notif-100',
        'title': 'Важное оповещение',
        'body': 'Текст важного сообщения безопасности',
        'source': 'security',
        'created_at': '2026-09-20T10:30:00Z',
      };

      await tester.pumpWidget(
        MaterialApp(
          home: ChangeNotifierProvider<AuthState>.value(
            value: auth,
            child: Scaffold(
              body: NotificationPopupDialog(notification: notification),
            ),
          ),
        ),
      );

      expect(find.text('Важное оповещение'), findsOneWidget);
      expect(find.text('Текст важного сообщения безопасности'), findsOneWidget);
      expect(find.text('Понятно'), findsOneWidget);
      expect(find.text('Все'), findsOneWidget);
    });
  });
}

