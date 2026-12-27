import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ligament_authenticator/services/link_transfer_root.dart';

void main() {
  const root = LinkTransferRoot.root;
  late Directory home;
  late Directory downloads;
  late LinkTransferRoot files;
  String join(String dir, String name) => dir + Platform.pathSeparator + name;
  late String localRoot;
  final blocked = throwsA(isA<LinkFileError>());
  setUp(() {
    home = Directory.systemTemp.createTempSync('link-exchange-');
    downloads = Directory(join(home.path, 'Downloads'));
    files = LinkTransferRoot(downloads);
    localRoot = join(downloads.path, 'LigamentSupport');
  });
  tearDown(() => home.deleteSync(recursive: true));

  test('virtual paths never expose home or directories above the exchange',
      () async {
    expect(await files.list(root), isEmpty);
    expect(LinkTransferRoot.parent(root), isEmpty);
    expect(LinkTransferRoot.parent('$root/Папка'), root);
    files.mkdir(root, 'Папка');
    final part = files.beginUpload('$root/Папка', 'a.txt');
    part.writeAsStringSync('original');
    expect((await files.list(root)).single['name'], 'Папка');
    expect(await files.list('$root/Папка'), isEmpty);
    expect(
        () => files.openDownload(
            '$root/${part.path.split(Platform.pathSeparator).last}'),
        blocked);
    files.finishUpload(part, '$root/Папка', 'a.txt');
    final second = files.beginUpload('$root/Папка', 'a.txt')
      ..writeAsStringSync('copy');
    files.finishUpload(second, '$root/Папка', 'a.txt');
    expect((await files.list('$root/Папка')).map((e) => e['name']),
        ['a (1).txt', 'a.txt']);
    final handle = files.openDownload('$root/Папка/a.txt');
    try {
      expect(String.fromCharCodes(handle.readSync(32)), 'original');
    } finally {
      handle.closeSync();
    }
    expect(() => files.delete(root), blocked);
    expect(() => files.delete('$root/Папка'), blocked);
    files.delete('$root/Папка/a.txt');
    files.delete('$root/Папка/a (1).txt');
    files.delete('$root/Папка');
    expect(await files.list(root), isEmpty);
  });

  test('invalid path forms are denied by every operation', () async {
    for (final path in [
      '',
      '/',
      home.path,
      localRoot,
      '/LigamentSupport-2',
      '../files',
      r'C:\Users',
      r'\\?\C:\',
      r'\\host\share',
      '$root/..',
      '$root/./test',
      '$root//test',
      '$root/../test',
      '$root/dir\\..\\elsewhere',
      '$root/test:stream',
      '$root/CON.txt',
      '$root/aux.',
      '$root/space ',
      '$root/NUL',
      '$root/LPT1.doc',
      '$root/\u0000',
      '$root/.link-part-abc'
    ]) {
      expect(LinkTransferRoot.validPath(path), isFalse, reason: path);
      expect(() => files.mkdir(path, 'folder'), blocked);
      expect(() => files.openDownload(path), blocked);
      expect(() => files.delete(path), blocked);
      expect(() => files.beginUpload(path, 'a.txt'), blocked);
      await expectLater(files.list(path), blocked);
    }
    for (final name in [
      '..',
      'a/../../b',
      'x\\y',
      'NUL.txt',
      'AUX',
      'a:stream',
      'bad.',
      '.link-part-x'
    ]) {
      expect(() => files.mkdir(root, name), blocked);
      expect(() => files.beginUpload(root, name), blocked);
    }
    expect(downloads.existsSync(), isFalse);
    expect(
        LinkFileError.publicCode(
            const FileSystemException('test', '/private/ignore')),
        'filesystem_error');
  });

  if (Platform.isWindows) {
    test('Windows junctions never act as transfer directories', () async {
      final external = Directory(join(home.path, 'outside'))..createSync();
      final original = File(join(external.path, 'test.txt'))
        ..writeAsStringSync('unchanged');
      files.mkdir(root, 'incoming');
      final part = files.beginUpload('$root/incoming', 'new.txt');
      final redirected = join(localRoot, 'incoming');
      Directory(redirected).deleteSync();
      // dart:io uses directory junctions on Windows with absolute targets.
      final junction = Link(redirected)..createSync(external.absolute.path);
      try {
        expect(await files.list(root), isEmpty);
        await expectLater(files.list('$root/incoming'), blocked);
        expect(() => files.openDownload('$root/incoming/test.txt'), blocked);
        expect(() => files.delete('$root/incoming/test.txt'), blocked);
        expect(() => files.mkdir('$root/incoming', 'folder'), blocked);
        expect(() => files.finishUpload(part, '$root/incoming', 'new.txt'),
            blocked);
        expect(original.readAsStringSync(), 'unchanged');
        expect(external.listSync(), hasLength(1));
      } finally {
        junction.deleteSync();
        files.discardUpload(part);
      }
    });
  }

  test('refuses links, including dangling links and changes during upload',
      () async {
    final outside = File(join(home.path, 'outside.txt'))
      ..writeAsStringSync('outside');
    files.mkdir(root, 'share');
    final part = files.beginUpload('$root/share', 'copy.txt')
      ..writeAsStringSync('sample');
    final dest = join(localRoot, 'share');
    Directory(dest).deleteSync();
    Link(dest).createSync(home.path);
    Link(join(localRoot, 'alias')).createSync(outside.path);
    Link(join(localRoot, 'dangling')).createSync(join(home.path, 'absent.txt'));
    expect(await files.list(root), isEmpty);
    await expectLater(files.list('$root/share'), blocked);
    expect(() => files.openDownload('$root/alias'), blocked);
    expect(() => files.openDownload('$root/share/outside.txt'), blocked);
    expect(() => files.mkdir('$root/share', 'folder'), blocked);
    expect(() => files.beginUpload('$root/share', 'new.txt'), blocked);
    expect(() => files.finishUpload(part, '$root/share', 'copy.txt'), blocked);
    expect(() => files.finishUpload(part, root, 'dangling'), blocked);
    expect(() => files.delete('$root/alias'), blocked);
    expect(() => files.delete('$root/share/outside.txt'), blocked);
    files.discardUpload(part);
    expect(outside.readAsStringSync(), 'outside');
    expect(File(join(home.path, 'copy.txt')).existsSync(), false);
    expect(File(join(home.path, 'absent.txt')).existsSync(), false);
  }, skip: Platform.isWindows ? 'requires symlink privileges' : false);

  test('does not adopt a linked Downloads directory or exchange root',
      () async {
    final target = Directory(join(home.path, 'outside'))..createSync();
    final alias = Link(downloads.path)..createSync(target.path);
    await expectLater(files.list(root), blocked);
    alias.deleteSync();
    downloads.createSync();
    Link(localRoot).createSync(target.path);
    await expectLater(files.list(root), blocked);
    expect(() => files.beginUpload(root, 'new.txt'), blocked);
    expect(target.listSync(), isEmpty);
  }, skip: Platform.isWindows ? 'requires symlink privileges' : false);
}
