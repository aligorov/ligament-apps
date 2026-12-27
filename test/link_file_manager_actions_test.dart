import 'dart:async';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:file/memory.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/services/link_host_session.dart';
import 'package:ligament_authenticator/widgets/link_file_manager_dialog.dart';

final class _Scratch extends IOOverrides {
  final fs = MemoryFileSystem();
  bool missing = false;
  String normalized(String path) => path.replaceAll(r'\', '/');
  @override
  Directory createDirectory(String path) {
    if (missing) return fs.directory('/missing');
    final local = normalized(path);
    if (local == '/' || local.startsWith('/work')) return fs.directory(local);
    return fs.directory('/work');
  }

  @override
  File createFile(String path) => fs.file(normalized(path));
}

void main() {
  late _Scratch disk;
  late StreamController<Map<String, dynamic>> replies;
  late List<Map<String, dynamic>> commands;
  late List<String> transfers;
  late IOOverrides? previous;
  bool ready = true;
  setUp(() {
    disk = _Scratch();
    disk.fs.directory('/work/projects').createSync(recursive: true);
    disk.fs.file('/work/local.txt').writeAsStringSync('synthetic');
    disk.fs.file('/work/projects/demo.txt').writeAsStringSync('example');
    previous = IOOverrides.current;
    IOOverrides.global = disk;
    replies = StreamController<Map<String, dynamic>>.broadcast();
    commands = [];
    transfers = [];
    ready = true;
  });
  tearDown(() async {
    IOOverrides.global = previous;
    await replies.close();
  });

  Future<void> pump(WidgetTester t) async {
    await t.pump();
    await t.pump(const Duration(milliseconds: 390));
    await t.pump(const Duration(milliseconds: 100));
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.tap(finder);
    await pump(t);
  }

  Future<void> twice(WidgetTester t, String text) async {
    await t.tap(find.text(text));
    await t.pump(const Duration(milliseconds: 80));
    await t.tap(find.text(text));
    await pump(t);
  }

  Future<void> open(WidgetTester t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1440, 980);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (ctx) => TextButton(
                      child: const Text('Open'),
                      onPressed: () => showDialog<void>(
                          context: ctx,
                          builder: (_) => LinkFileManagerDialog(
                                fsStream: replies.stream,
                                sendDataMessage: (msg) {
                                  expect(FlutterLinkHostPeer.isValidInput(msg),
                                      isTrue,
                                      reason:
                                          'Worker must accept ${msg['type']}');
                                  if (!ready) return false;
                                  commands.add(msg);
                                  return true;
                                },
                                onUploadFile: (file, path) async =>
                                    transfers.add('up ${file.path} $path'),
                                onDownloadFile: (file, path) =>
                                    transfers.add('down $file $path'),
                              )),
                    )))));
    await tap(t, find.text('Open'));
    expect(commands.single['type'], 'fs_list');
  }

  Future<void> reply(WidgetTester t,
      {String? id,
      String path = '/LigamentSupport',
      String? error,
      bool last = true}) async {
    replies.add({
      'type': 'fs_list_ack',
      'req_id': id ?? commands.last['req_id'],
      'path': path,
      'parent': '/outside', // The client derives the parent from the virtual path.
      'entries': [
        {'is_dir': true, 'name': 'docs'},
        {'name': 'remote.txt', 'size': 78}
      ],
      'drives': ['/LigamentSupport', '/disk2'],
      'is_final': last,
      'page': 0,
      'total_pages': last ? 1 : 2,
      if (error != null) 'error': error
    });
    await pump(t);
  }

  test(
      'FILE memory paths accept native Windows joins without changing identity',
      () {
    disk.createDirectory(r'/work\local-dir').createSync();
    expect(disk.fs.directory('/work/local-dir').existsSync(), isTrue);
    expect(disk.createDirectory(r'\work\projects').existsSync(), isTrue);
    expect(disk.createFile(r'\work\projects\demo.txt').readAsStringSync(),
        'example');
    expect(disk.createDirectory(r'/work\projects').path, '/work/projects');
  });

  testWidgets(
      'FILE browse local and remote folders, refresh drives, upload and download selection',
      (t) async {
    await open(t);
    await reply(t);
    expect(find.text('local.txt'), findsOneWidget);
    await twice(t, 'projects');
    expect(find.text('demo.txt'), findsOneWidget);
    await tap(t, find.byTooltip('Вверх').first);
    await tap(t, find.byTooltip('Обновить').first);
    await tap(t, find.text('local.txt'));
    await tap(t, find.byTooltip('Отправить на удалённый ПК'));
    await tap(t, find.text('remote.txt'));
    await tap(t, find.byTooltip('Скачать на локальный ПК'));
    expect(transfers,
        ['up /work/local.txt /LigamentSupport', 'down /LigamentSupport/remote.txt /work']);
    await twice(t, 'docs');
    expect(commands.last['path'], '/LigamentSupport/docs');
    await reply(t, path: '/LigamentSupport/docs');
    await tap(t, find.byTooltip('Вверх').last);
    expect(commands.last['path'], '/LigamentSupport');
    await reply(t);
    await tap(t, find.byTooltip('Обновить').last);
    expect(commands.last['path'], '/LigamentSupport');
    await reply(t);
    expect(find.text('/disk2'), findsNothing);
    final up = find.ancestor(of: find.byIcon(Icons.arrow_upward).last,
        matching: find.byType(IconButton));
    expect(t.widget<IconButton>(up).onPressed, isNull);
    if (!Platform.isWindows) {
      await tap(t, find.text('/').first);
      expect(find.text('work'), findsOneWidget);
    }
    await tap(t, find.byTooltip('Закрыть'));
    expect(find.byType(LinkFileManagerDialog), findsNothing);
  });

  testWidgets('FILE rejects remote drive paths and unrequested roots', (t) async {
    await open(t);
    await reply(t, path: '/outside');
    expect(find.textContaining('invalid_path'), findsOneWidget);
    expect(find.text('/disk2'), findsNothing);
    expect(find.text('remote.txt'), findsNothing);
  });

  testWidgets(
      'FILE create and delete dialogs send exactly the approved worker command',
      (t) async {
    await open(t);
    await reply(t);
    for (final remote in [false, true]) {
      for (final ok in [false, true]) {
        final button = find.byTooltip('Новая папка');
        await tap(t, remote ? button.last : button.first);
        await t.enterText(
            find.byType(TextField), remote ? 'remote-dir' : 'local-dir');
        await tap(t, find.text(ok ? 'Создать' : 'Отмена'));
        if (!remote) {
          expect(disk.fs.directory('/work/local-dir').existsSync(), ok);
        }
        expect(commands.where((m) => m['type'] == 'fs_mkdir'),
            hasLength(remote && ok ? 1 : 0));
      }
    }
    expect(commands.last['path'], '/LigamentSupport');
    expect(commands.last['name'], 'remote-dir');
    replies.add({
      'type': 'fs_action_ack',
      'action': 'mkdir',
      'ok': true,
      'req_id': commands.last['req_id']
    });
    await pump(t);
    expect(commands.last['type'], 'fs_list');
    await reply(t);
    await tap(t, find.text('remote.txt'));
    for (final ok in [false, true]) {
      await tap(t, find.byIcon(Icons.delete_outline));
      await tap(
          t,
          find
              .descendant(
                  of: find.byType(AlertDialog),
                  matching: find.text(ok ? 'Удалить' : 'Отмена'))
              .last);
      expect(commands.where((m) => m['type'] == 'fs_delete'),
          hasLength(ok ? 1 : 0));
    }
    expect(commands.last['path'], '/LigamentSupport/remote.txt');
  });

  for (final remote in [false, true]) {
    testWidgets(
        'FILE duplicate folder is visible on the ${remote ? 'remote' : 'local'} side',
        (t) async {
      await open(t);
      await reply(t);
      final button = find.byTooltip('Новая папка');
      await tap(t, remote ? button.last : button.first);
      await t.enterText(find.byType(TextField), remote ? 'docs' : 'projects');
      await tap(t, find.text('Создать'));
      if (remote) {
        expect(commands.last['type'], 'fs_mkdir');
        replies.add({
          'type': 'fs_action_ack',
          'action': 'mkdir',
          'ok': false,
          'error': 'folder_exists',
          'req_id': commands.last['req_id']
        });
        await pump(t);
      }
      expect(find.text('Папка уже существует'), findsOneWidget);
      expect(commands.where((m) => m['type'] == 'fs_list'), hasLength(1));
      expect(disk.fs.file('/work/projects/demo.txt').readAsStringSync(),
          'example');
    });
  }

  testWidgets(
      'FILE retry local errors, reject stale lists, time out partial pages and retry destination',
      (t) async {
    disk.missing = true;
    await open(t);
    await reply(t);
    expect(
        find.textContaining('Ошибка чтения локальной папки'), findsOneWidget);
    disk.missing = false;
    await tap(t, find.text('Обновить'));
    await tap(t, find.text('local.txt'));
    final first = commands.last['req_id'] as String;
    await twice(t, 'docs');
    await reply(t, id: first, path: '/old');
    expect(find.text('/old'), findsNothing);
    await reply(t, error: 'directory_not_found');
    expect(find.textContaining('directory_not_found'), findsOneWidget);
    final up = find.ancestor(
        of: find.byIcon(Icons.arrow_forward),
        matching: find.byType(ElevatedButton));
    expect(t.widget<ElevatedButton>(up).onPressed, isNull);
    await tap(t, find.text('Обновить'));
    expect(commands.last['path'], '/LigamentSupport/docs');
    await reply(t, path: '/LigamentSupport/docs', last: false);
    await t.pump(const Duration(seconds: 9));
    expect(find.textContaining('Таймаут'), findsOneWidget);
    ready = false;
    await tap(t, find.text('Обновить'));
    expect(find.textContaining('Канал передачи данных не активен'),
        findsOneWidget);
    ready = true;
    await tap(t, find.text('Обновить'));
    await reply(t, path: '/LigamentSupport/docs');
    expect(t.widget<ElevatedButton>(up).onPressed, isNotNull);
  });
}
