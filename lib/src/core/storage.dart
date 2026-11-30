/// Files of the SDK: the session, the saved context, the installation id
/// and the outbox.
///
/// Each key is one file in the directory that native code gives
/// (`native.getStorageDir()`), which is out of device backups. Without
/// the plugin (a unit test, an unsupported platform), the values are
/// kept in memory, or in the directory that a test sets.
///
/// A write goes to a temporary file first and then replaces the file with
/// a rename. A process that ends during the write then leaves the old
/// file, not half of a new one. Only the outbox is written with fsync: it
/// is the only copy of the data that it holds.
///
/// A write is synchronous ([SdkStorage.set]) or runs on the I/O threads
/// ([SdkStorage.setAsync]). A synchronous write blocks the UI isolate, so
/// only the way to the background uses it, where the OS can end the app
/// at once. Each key has a write version: a write that started later
/// always wins, also when an earlier asynchronous write ends after it.
library;

import 'dart:convert';
import 'dart:io';

import 'guard.dart';
import 'logger.dart';

/// Native code writes files of its own in the same directory (the
/// pending crash and the last exit time). The SDK keys and their
/// temporary names (`<key>.<version>.tmp`) never use those names, and the
/// SDK never lists or cleans the directory, so it cannot remove them.

/// Keys whose file is written with fsync.
const Set<String> _durableKeys = {'outbox'};

String? _dir;
String? _testDir;
final Map<String, String> _memory = {};

/// The newest write version of each key.
final Map<String, int> _versions = {};

/// Values of asynchronous writes that have not reached the file yet. A
/// read gives them, so a read just after a write sees that write.
final Map<String, String> _pending = {};

/// Asynchronous writes that have not ended, for tests.
final Set<Future<void>> _inFlight = {};

int _nextVersion(String key) {
  final v = (_versions[key] ?? 0) + 1;
  _versions[key] = v;
  return v;
}

/// Sets the directory. Call it once at init, before other calls.
Future<void> initStorage(Future<String?> Function() storageDir) async {
  if (_testDir != null) {
    _dir = _testDir;
    return;
  }
  final dir = await storageDir();
  if (dir == null || dir.isEmpty) return;
  try {
    Directory(dir).createSync(recursive: true);
    _dir = dir;
  } catch (e) {
    logger.debug('storage directory is not usable', e);
  }
}

/// Test hook: the directory to use without the plugin, or null for
/// memory only. It applies at once.
void setStorageDirForTest(String? dir) {
  _testDir = dir;
  _dir = dir;
}

/// Test hook: forget the directory and the values in memory. Files stay,
/// as on a new start of the app.
void resetStorage() {
  _dir = _testDir;
  _memory.clear();
  _pending.clear();
  _versions.clear();
}

/// Test hook: waits until the asynchronous writes end.
Future<void> storageIdle() async {
  while (_inFlight.isNotEmpty) {
    await Future.wait(_inFlight.toList());
  }
}

String _path(String key) => '$_dir${Platform.pathSeparator}$key';

/// The storage of the SDK.
class SdkStorage {
  const SdkStorage();

  String? get(String key) {
    final dir = _dir;
    if (dir == null) return _memory[key];
    final pending = _pending[key];
    if (pending != null) return pending;
    try {
      final f = File(_path(key));
      if (!f.existsSync()) return null;
      return f.readAsStringSync();
    } catch (e) {
      logger.debug('storage read failed', e);
      return null;
    }
  }

  /// Writes now. True when the value is on disk.
  bool set(String key, String value) {
    final v = _nextVersion(key);
    _pending.remove(key);
    final dir = _dir;
    if (dir == null) {
      _memory[key] = value;
      return true;
    }
    final tmp = File('${_path(key)}.$v.tmp');
    try {
      final raf = tmp.openSync(mode: FileMode.writeOnly);
      try {
        raf.writeStringSync(value);
        if (_durableKeys.contains(key)) raf.flushSync();
      } finally {
        raf.closeSync();
      }
      tmp.renameSync(_path(key));
      return true;
    } catch (e) {
      logger.debug('storage write failed', e);
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {
        // Nothing more to do; the old file stays.
      }
      return false;
    }
  }

  /// Writes on the I/O threads, so a large value does not block the UI
  /// isolate.
  void setAsync(String key, String value) {
    final v = _nextVersion(key);
    final dir = _dir;
    if (dir == null) {
      _memory[key] = value;
      return;
    }
    _pending[key] = value;
    final path = _path(key);
    final durable = _durableKeys.contains(key);
    late final Future<void> work;
    work = sdkZone
        .run(() async {
          final tmp = File('$path.$v.tmp');
          try {
            final raf = await tmp.open(mode: FileMode.writeOnly);
            try {
              await raf.writeString(value);
              if (durable) await raf.flush();
            } finally {
              await raf.close();
            }
            // A later write (sync or async) owns the file now.
            if (_versions[key] != v) {
              await tmp.delete();
              return;
            }
            // The rename is synchronous, so no write can start between the
            // version check and the rename.
            tmp.renameSync(path);
            if (_versions[key] == v) _pending.remove(key);
          } catch (e) {
            logger.debug('storage write failed', e);
            if (_versions[key] == v) _pending.remove(key);
            try {
              if (tmp.existsSync()) tmp.deleteSync();
            } catch (_) {
              // Nothing more to do; the old file stays.
            }
          }
        })
        .whenComplete(() => _inFlight.remove(work));
    _inFlight.add(work);
    guardFuture(work);
  }

  void remove(String key) {
    _nextVersion(key);
    _pending.remove(key);
    final dir = _dir;
    if (dir == null) {
      _memory.remove(key);
      return;
    }
    try {
      final f = File(_path(key));
      if (f.existsSync()) f.deleteSync();
    } catch (e) {
      logger.debug('storage remove failed', e);
    }
  }

  /// The JSON value of [key], or null when there is none or it is not
  /// JSON. The file can be from another SDK version, or damaged.
  Object? getJson(String key) {
    final raw = get(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  bool setJson(String key, Object? value) {
    final String raw;
    try {
      raw = jsonEncode(value);
    } catch (_) {
      return false;
    }
    return set(key, raw);
  }

  /// [setJson] on the I/O threads ([setAsync]).
  void setJsonAsync(String key, Object? value) {
    final String raw;
    try {
      raw = jsonEncode(value);
    } catch (_) {
      return;
    }
    setAsync(key, raw);
  }
}

const SdkStorage storage = SdkStorage();
