import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as aead;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:ffi/ffi.dart';
import 'debug_log_service.dart';

/// Ошибка превышения дисковой квоты спулинга записей.
class LinkSpoolQuotaExceededException implements Exception {
  const LinkSpoolQuotaExceededException({
    required this.message,
    required this.currentBytes,
    required this.maxBytes,
  });

  final String message;
  final int currentBytes;
  final int maxBytes;

  @override
  String toString() =>
      'LinkSpoolQuotaExceededException: $message (used: $currentBytes, max: $maxBytes)';
}

/// Локальное дисковое хранилище-спулер (WAL) для сессий Link Recorder.
/// Используется в режиме failure_policy=resilient для непрерывной фиксации
/// кадров при сетевых задержках или недоступности сервера Recorder.
///
/// Новые пакеты защищены AES-256-GCM. Ключ хранится отдельно в системном
/// хранилище, чтобы после перезапуска можно было подтвердить старые пакеты.
class LinkSpoolStorage {
  LinkSpoolStorage({
    required this.sessionId,
    int epoch = 1,
    Directory? storageDir,
    this.maxSpoolBytes = 1024 * 1024 * 1024, // 1 GB по умолчанию
    this.minFreeDiskBytes = 500 * 1024 * 1024, // 500 MB Safety Floor
    Uint8List? sessionKey,
    this.freeBytesChecker,
    DebugLogService? debugLog,
  })  : _debugLog = debugLog ?? DebugLogService.instance,
        storageDir = storageDir ??
            _resolveDefaultDirectory(
                epoch > 1 ? '$sessionId-e$epoch' : sessionId),
        _providedKey = sessionKey;

  final String sessionId;
  final Directory storageDir;
  final int maxSpoolBytes;
  final int minFreeDiskBytes;
  final FutureOr<int?> Function()? freeBytesChecker;
  final Uint8List? _providedKey;
  late Uint8List _sessionKey;
  final DebugLogService _debugLog;
  static const _vault = FlutterSecureStorage(
    mOptions: MacOsOptions(useDataProtectionKeyChain: false),
  );
  static final _cipher = aead.AesGcm.with256bits();
  static const _magic = [0x4c, 0x52, 0x53, 0x50, 0x02]; // LRSP v2
  static String _keyName(Directory dir) =>
      'recorder.spool.${sha256.convert(utf8.encode(dir.absolute.path))}';

  int _currentSpoolBytes = 0;
  int _pendingCount = 0;
  bool _initialized = false;
  DateTime? _lastDiskCheck;
  int? _cachedFreeBytes;

  int get currentSpoolBytes => _currentSpoolBytes;
  bool get hasPendingChunks => _pendingCount > 0;

  static Uint8List _generateSessionKey() {
    final rng = Random.secure();
    return Uint8List.fromList(List<int>.generate(32, (_) => rng.nextInt(256)));
  }

  static Directory _resolveDefaultDirectory(String sessionId) {
    if (Platform.isWindows) {
      final programData =
          Platform.environment['ProgramData'] ?? r'C:\ProgramData';
      return Directory('$programData\\Ligament\\Spool\\$sessionId');
    }
    return Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}Ligament${Platform.pathSeparator}Spool${Platform.pathSeparator}$sessionId');
  }

  static Directory resolveBaseSpoolDirectory() {
    if (Platform.isWindows) {
      final programData =
          Platform.environment['ProgramData'] ?? r'C:\ProgramData';
      return Directory('$programData\\Ligament\\Spool');
    }
    return Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}Ligament${Platform.pathSeparator}Spool');
  }

  /// Удаляет осиротевшие каталоги спулов сессий, созданные ранее указанного возраста (по умолчанию 24ч).
  /// Защищает от утечки свободного места при аварийных падениях процесса хоста.
  static Future<int> purgeOrphanedSpools({
    Directory? baseDir,
    Duration maxAge = const Duration(hours: 24),
  }) async {
    final targetBase = baseDir ?? resolveBaseSpoolDirectory();
    var purgedCount = 0;
    try {
      if (await targetBase.exists()) {
        final threshold = DateTime.now().subtract(maxAge);
        await for (final entity in targetBase.list(followLinks: false)) {
          if (entity is Directory) {
            try {
              final stat = await entity.stat();
              if (stat.modified.isBefore(threshold)) {
                await _vault.delete(key: _keyName(entity));
                await entity.delete(recursive: true);
                purgedCount++;
              }
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    return purgedCount;
  }

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    if (!await storageDir.exists()) await storageDir.create(recursive: true);
    if (await FileSystemEntity.type(storageDir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FileSystemException('Invalid recording spool directory');
    }
    await _hardenDirectoryPermissions(storageDir);
    final keyFile =
        File('${storageDir.path}${Platform.pathSeparator}.session.key');
    final keyType =
        await FileSystemEntity.type(keyFile.path, followLinks: false);
    await _recalculateBytes();
    if (keyType != FileSystemEntityType.notFound &&
        keyType != FileSystemEntityType.file) {
      throw const FileSystemException('Invalid recording key file');
    }
    final legacy = keyType == FileSystemEntityType.file
        ? await keyFile.readAsBytes()
        : null;
    final name = _keyName(storageDir);
    final stored = await _vault.read(key: name);
    final recovered =
        stored == null ? legacy ?? _providedKey : base64Decode(stored);
    if (recovered == null && _pendingCount > 0) {
      throw const FileSystemException(
          'Missing key for unconfirmed recording batches');
    }
    _sessionKey = recovered == null
        ? _generateSessionKey()
        : Uint8List.fromList(recovered);
    if (_sessionKey.length != 32 ||
        (legacy != null && !listEquals(legacy, _sessionKey)) ||
        (_providedKey != null && !listEquals(_providedKey, _sessionKey))) {
      throw const FileSystemException('Recording spool key mismatch');
    }
    if (stored == null) {
      final encoded = base64Encode(_sessionKey);
      await _vault.write(key: name, value: encoded);
      if (await _vault.read(key: name) != encoded) {
        throw const FileSystemException('Recording key storage unavailable');
      }
    }
    if (legacy != null) await keyFile.delete();
    _initialized = true;
  }

  static Future<void> _hardenDirectoryPermissions(Directory dir) async {
    final ProcessResult result;
    if (Platform.isWindows) {
      final identity =
          await Process.run('whoami', ['/user', '/fo', 'csv', '/nh'])
              .timeout(const Duration(seconds: 2));
      final sid = RegExp(r'S-\d+(?:-\d+)+')
          .firstMatch(identity.stdout.toString())
          ?.group(0);
      if (identity.exitCode != 0 || sid == null) {
        throw const FileSystemException('Recording host identity unavailable');
      }
      result = await Process.run('icacls', [
        dir.path,
        '/inheritance:r',
        for (final id in {'S-1-5-18', 'S-1-5-32-544', sid}) ...[
          '/grant:r',
          '*$id:(OI)(CI)F',
        ],
      ]).timeout(const Duration(seconds: 2));
    } else if (Platform.isLinux || Platform.isMacOS) {
      result = await Process.run('chmod', ['0700', dir.path])
          .timeout(const Duration(seconds: 2));
    } else {
      return;
    }
    if (result.exitCode != 0) {
      throw const FileSystemException(
          'Recording directory permissions unavailable');
    }
  }

  Future<void> releaseConfirmedKey() async {
    if (!_initialized || _pendingCount != 0 || !await storageDir.exists()) {
      return;
    }
    if (!await storageDir.list(followLinks: false).isEmpty) return;
    await _vault.delete(key: _keyName(storageDir));
    _sessionKey.fillRange(0, _sessionKey.length, 0);
    _initialized = false;
    await storageDir.delete();
  }

  Future<void> _recalculateBytes() async {
    var total = 0;
    var count = 0;
    await for (final entity in storageDir.list(followLinks: false)) {
      if (entity.path.endsWith('.spool')) {
        if (entity is! File) {
          throw const FileSystemException('Invalid spool batch');
        }
        total += await entity.length();
        count++;
      } else if (entity is File && entity.path.endsWith('.tmp')) {
        // Only a sealed, atomically renamed batch is eligible for delivery.
        await entity.delete();
      }
    }
    _currentSpoolBytes = total;
    _pendingCount = count;
  }

  Future<bool> hasPending() async {
    await _ensureInitialized();
    return _pendingCount > 0;
  }

  Future<List<File>> getPendingBatches() async {
    await _ensureInitialized();
    final files = <File>[];
    await for (final entity in storageDir.list(followLinks: false)) {
      if (!entity.path.endsWith('.spool')) continue;
      if (entity is! File) {
        throw const FileSystemException('Invalid spool batch');
      }
      files.add(entity);
    }
    if (files.length != _pendingCount) {
      throw const FileSystemException('Unconfirmed recording queue changed');
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  Future<Uint8List> _seal(Uint8List plaintext, String name) async {
    final box = await _cipher.encrypt(plaintext,
        secretKey: aead.SecretKey(_sessionKey),
        aad: utf8.encode('recorder-v2|$sessionId|$name'));
    return (BytesBuilder(copy: false)
          ..add(_magic)
          ..add(box.concatenation()))
        .takeBytes();
  }

  Future<Uint8List?> _open(Uint8List sealed, String name) async {
    if (sealed.length >= _magic.length &&
        listEquals(Uint8List.sublistView(sealed, 0, _magic.length), _magic)) {
      final box = aead.SecretBox.fromConcatenation(
        Uint8List.sublistView(sealed, _magic.length),
        nonceLength: _cipher.nonceLength,
        macLength: _cipher.macAlgorithm.macLength,
        copy: false,
      );
      final bytes = await _cipher.decrypt(box,
          secretKey: aead.SecretKey(_sessionKey),
          aad: utf8.encode('recorder-v2|$sessionId|$name'));
      return Uint8List.fromList(bytes);
    }
    // Read-only compatibility for pending batches sealed by older clients.
    if (sealed.length < 48) return null; // 16 байт IV + 32 байта HMAC
    final iv = Uint8List.sublistView(sealed, 0, 16);
    final tag = Uint8List.sublistView(sealed, 16, 48);
    final ciphertext = Uint8List.sublistView(sealed, 48);

    final expectedTag =
        Hmac(sha256, _sessionKey).convert([...iv, ...ciphertext]).bytes;
    var diff = 0;
    for (var i = 0; i < 32; i++) {
      diff |= tag[i] ^ expectedTag[i];
    }
    if (diff != 0) return null; // Поврежденный или поддельный чанк

    return _cryptPayload(_sessionKey, iv, ciphertext);
  }

  static Uint8List _cryptPayload(Uint8List key, Uint8List iv, Uint8List input) {
    final out = Uint8List(input.length);
    var block = 0;
    var offset = 0;
    final counter = Uint8List(4);
    final hmac = Hmac(sha256, key);

    while (offset < input.length) {
      counter.buffer.asByteData().setUint32(0, block, Endian.big);
      var streamBlock = hmac.convert([...iv, ...counter]).bytes;
      final stretched = <int>[...streamBlock];
      for (var j = 0; j < 7; j++) {
        streamBlock = sha256.convert(streamBlock).bytes;
        stretched.addAll(streamBlock);
      }
      final sz = min(stretched.length, input.length - offset);
      for (var i = 0; i < sz; i++) {
        out[offset + i] = input[offset + i] ^ stretched[i];
      }
      offset += sz;
      block++;
    }
    return out;
  }

  static int? _getWindowsFreeBytes(String path) {
    if (!Platform.isWindows) return null;
    try {
      final lib = ffi.DynamicLibrary.open('kernel32.dll');
      final fn = lib.lookupFunction<
          ffi.Int32 Function(ffi.Pointer<Utf16>, ffi.Pointer<ffi.Uint64>,
              ffi.Pointer<ffi.Uint64>, ffi.Pointer<ffi.Uint64>),
          int Function(
              ffi.Pointer<Utf16>,
              ffi.Pointer<ffi.Uint64>,
              ffi.Pointer<ffi.Uint64>,
              ffi.Pointer<ffi.Uint64>)>('GetDiskFreeSpaceExW');
      final dirPtr = path.toNativeUtf16();
      final freeCallerPtr = calloc<ffi.Uint64>();
      final totalBytesPtr = calloc<ffi.Uint64>();
      final totalFreeBytesPtr = calloc<ffi.Uint64>();
      try {
        final ok = fn(dirPtr, freeCallerPtr, totalBytesPtr, totalFreeBytesPtr);
        if (ok != 0) {
          return freeCallerPtr.value;
        }
      } finally {
        calloc.free(dirPtr);
        calloc.free(freeCallerPtr);
        calloc.free(totalBytesPtr);
        calloc.free(totalFreeBytesPtr);
      }
    } catch (_) {}
    return null;
  }

  Future<int?> _checkFreeDiskSpace() async {
    if (freeBytesChecker != null) {
      return await freeBytesChecker!();
    }
    final now = DateTime.now();
    if (_lastDiskCheck != null &&
        now.difference(_lastDiskCheck!) < const Duration(seconds: 3)) {
      return _cachedFreeBytes;
    }
    _lastDiskCheck = now;
    int? free;
    if (Platform.isWindows) {
      free = _getWindowsFreeBytes(storageDir.path);
    } else if (Platform.isLinux || Platform.isMacOS) {
      try {
        final res = await Process.run('df', ['-k', storageDir.path])
            .timeout(const Duration(seconds: 1));
        if (res.exitCode == 0) {
          final lines = res.stdout.toString().trim().split('\n');
          if (lines.length >= 2) {
            final parts = lines[1].split(RegExp(r'\s+'));
            if (parts.length >= 4) {
              final freeKb = int.tryParse(parts[3]);
              if (freeKb != null) free = freeKb * 1024;
            }
          }
        }
      } catch (_) {}
    }
    _cachedFreeBytes = free;
    return free;
  }

  Future<void> writeBatch(
      int batchIndex, Map<String, dynamic> batchData) async {
    await _ensureInitialized();
    final jsonStr = jsonEncode(batchData);
    final rawBytes = utf8.encode(jsonStr);
    final seqStr = batchIndex.toString().padLeft(8, '0');
    final batchName = 'batch_$seqStr.spool';
    final encryptedBytes = await _seal(Uint8List.fromList(rawBytes), batchName);

    final availableFree = await _checkFreeDiskSpace();
    if (availableFree != null &&
        availableFree - encryptedBytes.length < minFreeDiskBytes) {
      _debugLog.record('recorder.spool.disk_floor_reached', fields: {
        'session_id': sessionId,
        'available_bytes': availableFree,
        'min_floor_bytes': minFreeDiskBytes,
      });
      throw LinkSpoolQuotaExceededException(
        message:
            'Disk safety floor reached: available disk space is low ($availableFree bytes < $minFreeDiskBytes bytes)',
        currentBytes: _currentSpoolBytes,
        maxBytes: maxSpoolBytes,
      );
    }

    if (_currentSpoolBytes + encryptedBytes.length > maxSpoolBytes) {
      _debugLog.record('recorder.spool.quota_exceeded', fields: {
        'session_id': sessionId,
        'current_bytes': _currentSpoolBytes,
        'needed_bytes': encryptedBytes.length,
        'max_bytes': maxSpoolBytes,
      });
      throw LinkSpoolQuotaExceededException(
        message: 'Spool disk quota reached',
        currentBytes: _currentSpoolBytes,
        maxBytes: maxSpoolBytes,
      );
    }

    final nonce = Random.secure().nextInt(1 << 32);
    final tmpFile = File(
        '${storageDir.path}${Platform.pathSeparator}batch_$seqStr.$nonce.tmp');
    final targetFile =
        File('${storageDir.path}${Platform.pathSeparator}$batchName');

    if (await targetFile.exists()) {
      throw const FileSystemException(
          'Unconfirmed recording batch already exists');
    }
    await tmpFile.create(exclusive: true);
    try {
      await tmpFile.writeAsBytes(encryptedBytes, flush: true);
      await tmpFile.rename(targetFile.path);
    } catch (_) {
      if (await tmpFile.exists()) await tmpFile.delete();
      rethrow;
    }

    _currentSpoolBytes += encryptedBytes.length;
    _pendingCount++;
    _debugLog.record('recorder.spool.write', fields: {
      'session_id': sessionId,
      'batch_seq': batchIndex,
      'bytes': encryptedBytes.length,
      'total_spool_bytes': _currentSpoolBytes,
    });
  }

  Future<Map<String, dynamic>?> readBatch(File file) async {
    try {
      await _ensureInitialized();
      if (!await file.exists()) return null;
      final sealedBytes = await file.readAsBytes();
      final decryptedBytes =
          await _open(sealedBytes, file.uri.pathSegments.last);
      if (decryptedBytes == null) {
        _debugLog.record('recorder.spool.tampered_or_invalid', fields: {
          'session_id': sessionId,
          'file': file.path,
        });
        return null;
      }
      final content = utf8.decode(decryptedBytes);
      final decoded = jsonDecode(content);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      return null;
    } catch (error) {
      _debugLog.record('recorder.spool.read_failed', error: error, fields: {
        'session_id': sessionId,
        'file': file.path,
      });
      return null;
    }
  }

  Future<void> removeBatch(File file) async {
    final len = await file.length();
    await file.delete();
    _currentSpoolBytes =
        (_currentSpoolBytes - len).clamp(0, 0x7fffffffffffffff);
    if (_pendingCount > 0) _pendingCount--;
  }

  Future<void> clear() async {
    if (await storageDir.exists()) {
      await storageDir.delete(recursive: true);
    }
    await _vault.delete(key: _keyName(storageDir));
    if (_initialized) _sessionKey.fillRange(0, _sessionKey.length, 0);
    _currentSpoolBytes = 0;
    _pendingCount = 0;
    _initialized = false;
  }
}
