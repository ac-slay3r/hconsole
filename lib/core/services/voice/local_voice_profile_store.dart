import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'local_voice_clone_sample.dart';
import 'local_voice_profile.dart';

/// A library beneath the verified Android app-private no-backup root.
/// This store does not read or change the legacy clone or active selection.
class LocalVoiceProfileStore {
  LocalVoiceProfileStore({required this._rootProvider});

  static const maxProfiles = 12;
  static const maxNameLength = 64;
  static const maxTranscriptLength = 4000;

  static const _library = 'voice-profiles';
  static const _suffix = '.profile';
  static const _stage = '.profile.pending';
  // HVP1, big-endian JSON byte count, UTF-8 metadata, then canonical WAV.
  static const _magic = 0x48565031;
  static const _headerBytes = 8;
  static const _minWavBytes = 46;
  // Enough for UTF-8 and JSON escaping of the capped Dart strings.
  static const _maxMetadataBytes = 32 * 1024;
  static const _maxFileBytes =
      _headerBytes + _maxMetadataBytes + LocalVoiceCloneSample.maxWavBytes;
  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');
  static final _unsafeName = RegExp(r'[/\\\x00-\x1f\x7f-\x9f]');
  static const _readError = 'Could not read the saved voice profile.';
  static const _referenceError = 'Could not load the saved voice reference.';
  static const _saveError = 'Could not save the voice profile.';

  // Includes readers and every store instance in the app isolate. The fixed
  // staging file belongs to just one operation until its rename or cleanup.
  static Future<void> _tail = Future<void>.value();
  final Future<Directory> Function() _rootProvider;

  Future<List<LocalVoiceProfile>> listProfiles() =>
      _ordered(_readError, (dir) async {
        final profiles = <LocalVoiceProfile>[];
        await for (final id in _ids(dir)) {
          if (profiles.length == maxProfiles) throw StateError(_readError);
          profiles.add(await _read(dir, id, (profile, _, _) => profile));
        }
        profiles.sort((a, b) {
          final byName = a.name.compareTo(b.name);
          return byName == 0 ? a.id.compareTo(b.id) : byName;
        });
        return List.unmodifiable(profiles);
      });

  Future<LocalVoiceProfile> getProfile(String id) => _withId(
    id,
    _readError,
    (dir) => _read(dir, id, (profile, _, _) => profile),
  );

  Future<Uint8List> loadReference(String id) => _withId(
    id,
    _referenceError,
    (dir) => _read(dir, id, (_, file, size) => _readWav(file, size)),
  );

  Future<LocalVoiceProfile> createProfile({
    required String name,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  }) async {
    _validateMetadata(name, transcript, tuning);
    // Snapshot before queueing I/O; the caller may reuse its mutable buffer.
    final wav = LocalVoiceCloneSample.canonicalWav(reference);
    return _ordered(_saveError, (dir) async {
      final ids = await _ids(dir).take(maxProfiles).toSet();
      if (ids.length == maxProfiles) {
        throw const _LibraryLimit();
      }
      final random = Random.secure();
      String id;
      do {
        id = List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
      } while (ids.contains(id));
      final profile = LocalVoiceProfile(
        id: id,
        name: name,
        transcript: transcript,
        tuning: tuning,
      );
      await _write(dir, profile, wav, replacing: false);
      return profile;
    });
  }

  Future<void> updateProfile(LocalVoiceProfile profile) async {
    _validateMetadata(profile.name, profile.transcript, profile.tuning);
    await _withId(profile.id, _saveError, (dir) async {
      final wav = await _read(
        dir,
        profile.id,
        (_, file, size) => _readWav(file, size),
      );
      await _write(dir, profile, wav, replacing: true);
    });
  }

  Future<void> deleteProfile(String id) =>
      _withId(id, 'Could not delete the voice profile.', (dir) async {
        final file = _profileFile(dir, id);
        if (await _isFile(file)) {
          await file.delete();
        } else if (await _ids(dir).contains(id)) {
          // A failed type lookup can resemble absence (e.g. no search access).
          throw StateError(_readError);
        }
      });

  Future<T> _withId<T>(
    String id,
    String failure,
    Future<T> Function(Directory dir) operation,
  ) async {
    if (!_validId(id)) throw StateError(failure);
    return _ordered(failure, operation);
  }

  Future<T> _ordered<T>(
    String failure,
    Future<T> Function(Directory dir) operation,
  ) {
    final result = _tail.then((_) async {
      try {
        return await operation(await _openLibrary());
      } on _LibraryLimit {
        throw StateError('The voice profile library is full.');
      } catch (_) {
        // Filesystem, platform, and parser errors can include private data.
        throw StateError(failure);
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<Directory> _openLibrary() async {
    // The provider owns verification of the app-private parent path. Do not
    // resolve links at the root boundary or within the library namespace.
    final provided = await _rootProvider();
    if (!provided.isAbsolute) throw StateError(_readError);
    final path = provided.path.replaceFirst(RegExp(r'/+$'), '');
    if (path.isEmpty || path.split('/').any((s) => s == '.' || s == '..')) {
      throw StateError(_readError);
    }
    final root = Directory(path);
    await _ensureDirectory(root);
    final dir = Directory.fromUri(root.uri.resolve(_library));
    await _ensureDirectory(dir);
    final pending = File.fromUri(dir.uri.resolve(_stage));
    // Only abandoned regular staging files are disposable.
    if (await _isFile(pending)) await pending.delete();
    return dir;
  }

  static Future<void> _ensureDirectory(Directory dir) async {
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await dir.create();
    } else if (type != FileSystemEntityType.directory) {
      throw StateError(_readError);
    }
  }

  static Future<bool> _isFile(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) throw StateError(_readError);
    return true;
  }

  static bool _validId(String id) => id.length == 32 && _idPattern.hasMatch(id);

  static File _profileFile(Directory dir, String id) =>
      File.fromUri(dir.uri.resolve('$id$_suffix'));

  static Stream<String> _ids(Directory dir) async* {
    await for (final entity in dir.list(followLinks: false)) {
      final name = entity.uri.pathSegments.lastWhere(
        (segment) => segment.isNotEmpty,
      );
      if (!name.endsWith(_suffix)) continue;
      final id = name.substring(0, name.length - _suffix.length);
      if (_validId(id)) yield id;
    }
  }

  static void _validateMetadata(
    String name,
    String transcript,
    VoiceProfileTuning tuning,
  ) {
    final trimmed = name.length <= maxNameLength ? name.trim() : '';
    if (trimmed.isEmpty ||
        trimmed == '.' ||
        trimmed == '..' ||
        _unsafeName.hasMatch(name) ||
        utf8.decode(utf8.encode(name)) != name) {
      throw const FormatException('Enter a valid voice profile name.');
    }
    if (transcript.length > maxTranscriptLength ||
        utf8.decode(utf8.encode(transcript)) != transcript) {
      throw const FormatException('Enter a valid voice profile transcript.');
    }
    if (!tuning.isValid) {
      throw const FormatException('The voice profile tuning is out of range.');
    }
  }

  static Future<T> _read<T>(
    Directory dir,
    String id,
    FutureOr<T> Function(LocalVoiceProfile, RandomAccessFile, int) read,
  ) async {
    final source = _profileFile(dir, id);
    if (!await _isFile(source)) throw StateError(_readError);
    final file = await source.open();
    try {
      final fileSize = await file.length();
      if (fileSize > _maxFileBytes ||
          fileSize < _headerBytes + 1 + _minWavBytes) {
        throw StateError(_readError);
      }
      final header = ByteData.sublistView(await _readExact(file, _headerBytes));
      final metadataSize = header.getUint32(4);
      final wavSize = fileSize - _headerBytes - metadataSize;
      if (header.getUint32(0) != _magic ||
          metadataSize == 0 ||
          metadataSize > _maxMetadataBytes ||
          wavSize < _minWavBytes ||
          wavSize > LocalVoiceCloneSample.maxWavBytes) {
        throw StateError(_readError);
      }
      final metadata =
          jsonDecode(utf8.decode(await _readExact(file, metadataSize)))
              as Map<String, dynamic>;
      final name = metadata['name'] as String;
      final transcript = metadata['transcript'] as String;
      final tuning = VoiceProfileTuning(
        pace: (metadata['pace'] as num).toDouble(),
        pitchSemitones: (metadata['pitchSemitones'] as num).toDouble(),
        pauseScale: (metadata['pauseScale'] as num).toDouble(),
        outputDb: (metadata['outputDb'] as num).toDouble(),
        // HVP1 entries predating sound have no field. A present invalid value
        // is malformed tuning, just like an invalid pace or pitch.
        sound: metadata.containsKey('sound')
            ? VoiceProfileSound.values.firstWhere(
                (value) => value.storageKey == metadata['sound'],
              )
            : VoiceProfileSound.neutral,
      );
      _validateMetadata(name, transcript, tuning);
      return await read(
        LocalVoiceProfile(
          id: id,
          name: name,
          transcript: transcript,
          tuning: tuning,
        ),
        file,
        wavSize,
      );
    } finally {
      await file.close();
    }
  }

  static Future<Uint8List> _readExact(RandomAccessFile file, int length) async {
    final bytes = await file.read(length);
    if (bytes.length != length) throw StateError(_readError);
    return bytes;
  }

  static Future<Uint8List> _readWav(RandomAccessFile file, int length) async {
    final wav = await _readExact(file, length);
    LocalVoiceCloneSample.validate(wav);
    return wav;
  }

  static Future<void> _write(
    Directory dir,
    LocalVoiceProfile profile,
    Uint8List wav, {
    required bool replacing,
  }) async {
    final metadata = utf8.encode(
      jsonEncode({
        'name': profile.name,
        'transcript': profile.transcript,
        'pace': profile.tuning.pace,
        'pitchSemitones': profile.tuning.pitchSemitones,
        'pauseScale': profile.tuning.pauseScale,
        'outputDb': profile.tuning.outputDb,
        if (profile.tuning.sound != VoiceProfileSound.neutral)
          'sound': profile.tuning.sound.storageKey,
      }),
    );
    if (metadata.length > _maxMetadataBytes) throw StateError(_saveError);
    final header = ByteData(_headerBytes)
      ..setUint32(0, _magic)
      ..setUint32(4, metadata.length);
    final pending = File.fromUri(dir.uri.resolve(_stage));
    final target = _profileFile(dir, profile.id);
    await pending.create(exclusive: true);
    try {
      final file = await pending.open(mode: FileMode.writeOnly);
      try {
        await file.writeFrom(header.buffer.asUint8List());
        await file.writeFrom(metadata);
        await file.writeFrom(wav);
        await file.flush();
      } finally {
        await file.close();
      }
      if (await _isFile(target) != replacing) throw StateError(_saveError);
      await pending.rename(target.path);
    } catch (_) {
      try {
        if (await _isFile(pending)) await pending.delete();
      } catch (_) {
        // A later access can remove abandoned staging. Never delete a target.
      }
      rethrow;
    }
  }
}

class _LibraryLimit implements Exception {
  const _LibraryLimit();
}
