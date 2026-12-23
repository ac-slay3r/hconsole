import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'local_voice_clone_sample.dart';

/// One saved reference in Android app-private, no-backup storage.
class LocalVoiceCloneStore {
  LocalVoiceCloneStore({Future<Directory> Function()? rootProvider})
    : _rootProvider = rootProvider ?? _androidRoot;

  static const _channel = MethodChannel('hermes/local_voice_clone');
  static const _referenceName = 'reference.wav';
  static const _stageName = '.reference.pending';

  // Serialize access across store instances in the app isolate so a second
  // instance cannot remove staging during a save or race explicit removal.
  static Future<void> _tail = Future<void>.value();

  final Future<Directory> Function() _rootProvider;

  static Future<Directory> _androidRoot() async {
    final path = await _channel.invokeMethod<String>('getNoBackupRoot');
    if (path == null || !path.startsWith('/')) {
      throw StateError('Private voice storage is unavailable.');
    }
    return Directory(path);
  }

  Future<Directory> root() => _ordered(_openRoot);

  Future<Uint8List?> loadReference() => _ordered(() async {
    final dir = await _openRoot();
    final file = _file(dir, _referenceName);
    if (!await file.exists()) return null;
    return LocalVoiceCloneSample.importFile(file);
  });

  Future<void> saveReference(Uint8List wav) async {
    // Snapshot and validate before queueing I/O; callers own their input bytes.
    final validated = LocalVoiceCloneSample.canonicalWav(wav);
    await _ordered(() async {
      final dir = await _openRoot();
      final stage = _file(dir, _stageName);
      try {
        await stage.writeAsBytes(validated, flush: true);
        // Same-directory rename on Android atomically replaces the old file.
        await stage.rename(_file(dir, _referenceName).path);
      } finally {
        await _deleteIfPresent(stage);
      }
    });
  }

  Future<void> removeReference() => _ordered(() async {
    final dir = await _openRoot();
    await _deleteIfPresent(_file(dir, _referenceName));
  });

  Future<Directory> _openRoot() async {
    final dir = await _rootProvider();
    await dir.create(recursive: true);
    // An interrupted commit can leave staging behind, never a saved sample.
    await _deleteIfPresent(_file(dir, _stageName));
    return dir;
  }

  static File _file(Directory dir, String name) =>
      File.fromUri(dir.uri.resolve(name));

  static Future<void> _deleteIfPresent(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.notFound) await file.delete();
  }

  static Future<T> _ordered<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
