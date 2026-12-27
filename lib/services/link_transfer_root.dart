import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:path_provider/path_provider.dart';

class LinkFileError implements Exception {
  const LinkFileError(this.code);
  final String code;

  static String publicCode(Object error) =>
      error is LinkFileError ? error.code : 'filesystem_error';
}

/// The wire path is virtual on every platform. No host paths or drive letters
/// are accepted from the peer, including when a new upload is committed.
class LinkTransferRoot {
  LinkTransferRoot(Directory downloads) : _downloads = downloads.absolute;

  final Directory _downloads;
  static const root = '/LigamentSupport';
  static const _pending = '.link-part-';
  static const _invalid = LinkFileError('invalid_path');
  static final _unsafe = RegExp(r'[\x00-\x1f\x7f<>:"/\\|?*]');
  static final _device = RegExp(
    r'^(?:con|prn|aux|nul|clock\$|conin\$|conout\$|com[0-9¹²³]|lpt[0-9¹²³])(?: *\.|$)',
    caseSensitive: false,
  );
  static final _getAttributes = ffi.DynamicLibrary.open('kernel32.dll')
      .lookupFunction<ffi.Uint32 Function(ffi.Pointer<Utf16>),
          int Function(ffi.Pointer<Utf16>)>('GetFileAttributesW');

  static Future<LinkTransferRoot> forUser() async {
    final downloads = await getDownloadsDirectory();
    if (downloads == null || !downloads.isAbsolute) {
      throw const LinkFileError('storage_unavailable');
    }
    return LinkTransferRoot(downloads);
  }

  static bool validName(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      name == name.trim() &&
      !name.endsWith('.') &&
      !name.toLowerCase().startsWith(_pending) &&
      !_unsafe.hasMatch(name) &&
      !_device.hasMatch(name) &&
      utf8.encode(name).length <= 255;

  static bool validPath(String path) =>
      path == root ||
      (path.length <= 4096 &&
          path.startsWith('$root/') &&
          path.substring(root.length + 1).split('/').every(validName));

  static String parent(String path) {
    if (!validPath(path)) throw _invalid;
    return path == root ? '' : path.substring(0, path.lastIndexOf('/'));
  }

  static String _join(String dir, String name) =>
      dir + Platform.pathSeparator + name;

  static FileSystemEntityType _type(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return type;
    if (type != FileSystemEntityType.directory &&
        type != FileSystemEntityType.file) {
      throw _invalid;
    }
    if (Platform.isWindows) {
      final ptr = path.toNativeUtf16();
      try {
        // Includes junctions, mount points and other reparse points.
        final flags = _getAttributes(ptr);
        if (flags == 0xffffffff || (flags & 0x400) != 0) throw _invalid;
      } finally {
        malloc.free(ptr);
      }
    }
    return type;
  }

  static String _canonicalPath(FileSystemEntity entity) {
    final actual = entity.resolveSymbolicLinksSync();
    if (!Platform.isWindows) return actual;
    // Windows may return an extended drive path. Never convert UNC, device
    // or other namespaces into local paths by blindly removing the prefix.
    final local = actual.startsWith(r'\\?\') ? actual.substring(4) : actual;
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(local)) throw _invalid;
    return local;
  }

  static void _checkCanonical(FileSystemEntity entity) {
    final actual = _canonicalPath(entity);
    if (Platform.isWindows
        ? actual.toLowerCase() != entity.path.toLowerCase()
        : actual != entity.path) {
      throw _invalid;
    }
  }

  Directory _directory(String path) {
    if (!validPath(path)) throw _invalid;
    if (_type(_downloads.path) == FileSystemEntityType.notFound) {
      _downloads.createSync();
    }
    if (_type(_downloads.path) != FileSystemEntityType.directory) {
      throw _invalid;
    }
    final base = _canonicalPath(_downloads);
    var dir = Directory(_join(base, 'LigamentSupport'));
    if (_type(dir.path) == FileSystemEntityType.notFound) dir.createSync();
    if (_type(dir.path) != FileSystemEntityType.directory) throw _invalid;
    _checkCanonical(dir);
    if (path == root) return dir;
    for (final name in path.substring(root.length + 1).split('/')) {
      dir = Directory(_join(dir.path, name));
      if (_type(dir.path) != FileSystemEntityType.directory) {
        throw const LinkFileError('directory_not_found');
      }
      _checkCanonical(dir);
    }
    return dir;
  }

  FileSystemEntity _entry(String path) {
    final base = parent(path);
    if (base.isEmpty) throw _invalid;
    final local = _join(_directory(base).path, path.split('/').last);
    final type = _type(local);
    if (type == FileSystemEntityType.notFound) {
      throw const LinkFileError('not_found');
    }
    final entity =
        type == FileSystemEntityType.directory ? Directory(local) : File(local);
    _checkCanonical(entity);
    return entity;
  }

  Future<List<Map<String, dynamic>>> list(String path) async {
    final dir = _directory(path);
    final entries = <Map<String, dynamic>>[];
    await for (final item in dir.list(followLinks: false)) {
      final name = item.path.split(Platform.pathSeparator).last;
      if (!validName(name) || item is Link) continue;
      try {
        final entity = _entry('$path/$name');
        final stat = entity.statSync();
        entries.add({
          'name': name,
          'is_dir': entity is Directory,
          'size': entity is Directory ? 0 : stat.size,
          'modified': stat.modified.millisecondsSinceEpoch,
        });
      } on LinkFileError {
        continue;
      } on FileSystemException {
        continue; // An entry disappeared or is no longer accessible.
      }
    }
    entries.sort((a, b) {
      if (a['is_dir'] != b['is_dir']) return a['is_dir'] == true ? -1 : 1;
      return (a['name'] as String)
          .toLowerCase()
          .compareTo((b['name'] as String).toLowerCase());
    });
    return entries;
  }

  RandomAccessFile openDownload(String path) {
    final entry = _entry(path);
    if (entry is! File) throw _invalid;
    return entry.openSync();
  }

  void mkdir(String path, String name) {
    if (!validName(name)) throw _invalid;
    final dir = Directory(_join(_directory(path).path, name));
    if (_type(dir.path) != FileSystemEntityType.notFound) {
      throw const LinkFileError('folder_exists');
    }
    dir.createSync();
  }

  void delete(String path) {
    final entry = _entry(path);
    if (entry is Directory && entry.listSync(followLinks: false).isNotEmpty) {
      throw const LinkFileError('directory_not_empty');
    }
    entry.deleteSync();
  }

  // Keep the staging file on the same filesystem, with a reserved name that
  // cannot be listed, opened, removed or chosen as a destination by the peer.
  File beginUpload(String path, String name) {
    if (!validName(name)) throw _invalid;
    _directory(path);
    final random = Random.secure();
    final suffix =
        base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
    return File(_join(_directory(root).path, _pending + suffix))
      ..createSync(exclusive: true);
  }

  void _verifyPart(File part) {
    final base = _join(_directory(root).path, _pending);
    if (!part.path.startsWith(base) ||
        part.path.substring(base.length).contains(Platform.pathSeparator) ||
        _type(part.path) != FileSystemEntityType.file) {
      throw _invalid;
    }
    _checkCanonical(part);
  }

  void discardUpload(File part) {
    _verifyPart(part);
    part.deleteSync();
  }

  void finishUpload(File part, String path, String name) {
    _verifyPart(part);
    if (!validName(name)) throw _invalid;
    final dir = _directory(path);
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    if (Platform.isWindows) {
      File('${part.path}:Zone.Identifier')
          .writeAsStringSync('[ZoneTransfer]\r\nZoneId=3\r\n');
    }
    for (var i = 0; i < 1000; i++) {
      final candidate = i == 0 ? name : '$stem ($i)$ext';
      if (!validName(candidate)) throw _invalid;
      final dest = File(_join(dir.path, candidate));
      if (_type(dest.path) != FileSystemEntityType.notFound) continue;
      // Reserve even a dangling link's name without overwriting it.
      dest.createSync(exclusive: true);
      try {
        part.renameSync(dest.path);
      } catch (_) {
        dest.deleteSync();
        rethrow;
      }
      return;
    }
    throw const LinkFileError('name_conflict');
  }
}
