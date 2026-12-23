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
  static const maxVersionsPerVoice = 8;
  static const maxVersions = 24;
  static const maxNameLength = 64;
  static const maxTranscriptLength = 4000;

  static const _library = 'voice-profiles';
  static const _suffix = '.profile';
  static const _versionSuffix = '.version';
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
      _ordered(_readError, (dir) async => _sorted(await _voices(dir)));

  /// The existing reply pickers use this flat, bounded list. History entries
  /// retain their playback IDs and are labeled with the parent voice name.
  Future<List<LocalVoiceProfile>> listPlaybackProfiles() =>
      _ordered(_readError, (dir) async {
        final profiles = await _voices(dir);
        final voicesById = {for (final voice in profiles) voice.id: voice};
        await for (final version in _snapshots(dir)) {
          final parent = voicesById[version.version!.parentId];
          if (parent == null) throw StateError(_readError);
          profiles.add(
            LocalVoiceProfile(
              id: version.id,
              name: '${parent.name} · ${version.name}',
              transcript: version.transcript,
              tuning: version.tuning,
              version: version.version,
            ),
          );
        }
        return _sorted(profiles);
      });

  static Future<List<LocalVoiceProfile>> _voices(Directory dir) async {
    final profiles = <LocalVoiceProfile>[];
    await for (final id in _ids(dir)) {
      if (profiles.length == maxProfiles) throw StateError(_readError);
      profiles.add(await _read(dir, id, (profile, _, _) => profile));
    }
    return profiles;
  }

  static List<LocalVoiceProfile> _sorted(List<LocalVoiceProfile> profiles) {
    profiles.sort((a, b) {
      final byName = a.name.compareTo(b.name);
      return byName == 0 ? a.id.compareTo(b.id) : byName;
    });
    return List.unmodifiable(profiles);
  }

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

  /// Holds the library queue from validation through an acknowledged playback
  /// choice, so deletion cannot pass between the two. The callback must not
  /// reenter the library or await pronunciation operations.
  Future<T> withValidatedPlaybackProfile<T>(
    String id,
    Future<T> Function(LocalVoiceProfile profile) choose,
  ) => _withId(id, _referenceError, (dir) async {
    final profile = await _read(dir, id, (profile, file, size) async {
      await _readWav(file, size);
      return profile;
    });
    return choose(profile);
  });

  /// Lists immutable snapshots newest first, without loading any audio.
  Future<List<LocalVoiceProfile>> listVersions(String parentId) =>
      _withId(parentId, _readError, (dir) async {
        await _requireVoice(dir, parentId);
        final versions = await _versionsFor(dir, parentId);
        versions.sort((a, b) {
          final byTime = b.version!.savedAt.compareTo(a.version!.savedAt);
          return byTime == 0 ? a.id.compareTo(b.id) : byTime;
        });
        return List.unmodifiable(versions);
      });

  Future<LocalVoiceProfile> saveReferenceVersion({
    required String parentId,
    required String title,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  }) async {
    _validateTitle(title);
    _validateMetadata(title, transcript, tuning);
    final wav = LocalVoiceCloneSample.canonicalWav(reference);
    return _withId(parentId, _saveError, (dir) async {
      await _requireVoice(dir, parentId);
      return _saveVersion(dir, parentId, title, transcript, tuning, wav);
    });
  }

  /// Copies the exact saved source reference and transcript together with the
  /// supplied tuning. The source must be this voice or one of its snapshots.
  Future<LocalVoiceProfile> saveStyle({
    required String parentId,
    String? sourceId,
    required VoiceProfileStyle style,
    String? customTitle,
    required VoiceProfileTuning tuning,
  }) async {
    if ((style == VoiceProfileStyle.custom) != (customTitle != null)) {
      throw const FormatException('Enter a title for the custom style.');
    }
    final title = customTitle?.trim() ?? style.label;
    _validateTitle(title);
    _validateMetadata(title, '', tuning);
    if (sourceId != null && !_validId(sourceId)) throw StateError(_saveError);
    return _withId(parentId, _saveError, (dir) async {
      await _requireVoice(dir, parentId);
      final source = await _read(dir, sourceId ?? parentId, (
        profile,
        file,
        size,
      ) async {
        if (profile.id != parentId && profile.version?.parentId != parentId) {
          throw StateError(_saveError);
        }
        return (
          transcript: profile.transcript,
          wav: await _readWav(file, size),
        );
      });
      return _saveVersion(
        dir,
        parentId,
        title,
        source.transcript,
        tuning,
        source.wav,
        style: style,
      );
    });
  }

  static Future<void> _requireVoice(Directory dir, String id) =>
      _read(dir, id, (profile, _, _) {
        if (profile.version != null) throw StateError(_readError);
      });

  static Future<List<LocalVoiceProfile>> _versionsFor(
    Directory dir,
    String parentId, {
    bool requireRoom = false,
  }) async {
    final versions = <LocalVoiceProfile>[];
    var count = 0;
    await for (final profile in _snapshots(dir)) {
      count++;
      if (profile.version!.parentId == parentId) versions.add(profile);
    }
    if (requireRoom &&
        (count == maxVersions || versions.length >= maxVersionsPerVoice)) {
      throw const _HistoryLimit();
    }
    return versions;
  }

  static Stream<LocalVoiceProfile> _snapshots(Directory dir) async* {
    var count = 0;
    await for (final id in _ids(dir, suffix: _versionSuffix)) {
      if (++count > maxVersions) throw StateError(_readError);
      yield await _read(dir, id, (profile, _, _) => profile);
    }
  }

  static Future<LocalVoiceProfile> _saveVersion(
    Directory dir,
    String parentId,
    String title,
    String transcript,
    VoiceProfileTuning tuning,
    Uint8List wav, {
    VoiceProfileStyle? style,
  }) async {
    await _versionsFor(dir, parentId, requireRoom: true);
    final profile = LocalVoiceProfile(
      id: await _newId(dir),
      name: title,
      transcript: transcript,
      tuning: tuning,
      version: VoiceProfileVersionInfo(
        parentId: parentId,
        savedAt: DateTime.fromMillisecondsSinceEpoch(
          DateTime.now().millisecondsSinceEpoch,
          isUtc: true,
        ),
        style: style,
      ),
    );
    await _write(dir, profile, wav, replacing: false);
    return profile;
  }

  static Future<String> _newId(Directory dir) async {
    final random = Random.secure();
    while (true) {
      final id = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      if (await _recordFile(dir, id) == null) return id;
    }
  }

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
      final profile = LocalVoiceProfile(
        id: await _newId(dir),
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
      final wav = await _read(dir, profile.id, (saved, file, size) {
        if (saved.version != null || profile.version != null) {
          throw StateError(_saveError);
        }
        return _readWav(file, size);
      });
      await _write(dir, profile, wav, replacing: true);
    });
  }

  /// The optional cleanup runs after preflight, with the library queue held.
  /// It must not call back into this store.
  Future<void> deleteProfile(
    String id, {
    Future<void> Function()? beforeDelete,
  }) => _withId(id, 'Could not delete the voice profile.', (dir) async {
    final record = await _recordFile(dir, id);
    if (record == null) {
      // A failed type lookup can resemble absence (e.g. no search access).
      if (await _ids(dir).contains(id) ||
          await _ids(dir, suffix: _versionSuffix).contains(id)) {
        throw StateError(_readError);
      }
    } else if (!record.isVersion && (await _versionsFor(dir, id)).isNotEmpty) {
      throw const _VoiceHasVersions();
    }
    await beforeDelete?.call();
    await record?.file.delete();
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
      } on _VoiceHasVersions {
        throw StateError('Remove saved versions before deleting this voice.');
      } on _HistoryLimit {
        throw StateError(
          'Voice history is full. Remove an unused version first.',
        );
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

  static File _versionFile(Directory dir, String id) =>
      File.fromUri(dir.uri.resolve('$id$_versionSuffix'));

  static Future<({File file, bool isVersion})?> _recordFile(
    Directory dir,
    String id,
  ) async {
    final profile = _profileFile(dir, id);
    final version = _versionFile(dir, id);
    final hasProfile = await _isFile(profile);
    final hasVersion = await _isFile(version);
    if (hasProfile && hasVersion) throw StateError(_readError);
    if (hasProfile) return (file: profile, isVersion: false);
    if (hasVersion) return (file: version, isVersion: true);
    return null;
  }

  static Stream<String> _ids(Directory dir, {String suffix = _suffix}) async* {
    await for (final entity in dir.list(followLinks: false)) {
      final name = entity.uri.pathSegments.lastWhere(
        (segment) => segment.isNotEmpty,
      );
      if (!name.endsWith(suffix)) continue;
      final id = name.substring(0, name.length - suffix.length);
      if (_validId(id)) yield id;
    }
  }

  static final _unsafeTitle = RegExp(
    r'[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]',
  );

  static void _validateTitle(String title) {
    // Titles are display text, never paths. Reject directionality overrides
    // that could change how neighboring history controls are read.
    if (_unsafeTitle.hasMatch(title)) {
      throw const FormatException('Enter a valid voice version title.');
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
    final record = await _recordFile(dir, id);
    if (record == null) throw StateError(_readError);
    final file = await record.file.open();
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
      VoiceProfileVersionInfo? version;
      if (record.isVersion) {
        _validateTitle(name);
        final parentId = metadata['parentId'] as String;
        final savedAt = metadata['savedAt'] as int;
        if (!_validId(parentId) ||
            parentId == id ||
            savedAt <= 0 ||
            savedAt > 8640000000000000) {
          throw StateError(_readError);
        }
        version = VoiceProfileVersionInfo(
          parentId: parentId,
          savedAt: DateTime.fromMillisecondsSinceEpoch(savedAt, isUtc: true),
          style: metadata.containsKey('style')
              ? VoiceProfileStyle.values.firstWhere(
                  (style) => style.storageKey == metadata['style'],
                )
              : null,
        );
      }
      return await read(
        LocalVoiceProfile(
          id: id,
          name: name,
          transcript: transcript,
          tuning: tuning,
          version: version,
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
        if (profile.version case final version?) ...{
          'parentId': version.parentId,
          'savedAt': version.savedAt.millisecondsSinceEpoch,
          if (version.style case final style?) 'style': style.storageKey,
        },
      }),
    );
    if (metadata.length > _maxMetadataBytes) throw StateError(_saveError);
    final header = ByteData(_headerBytes)
      ..setUint32(0, _magic)
      ..setUint32(4, metadata.length);
    final pending = File.fromUri(dir.uri.resolve(_stage));
    final target = profile.version == null
        ? _profileFile(dir, profile.id)
        : _versionFile(dir, profile.id);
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

class _VoiceHasVersions implements Exception {
  const _VoiceHasVersions();
}

class _HistoryLimit implements Exception {
  const _HistoryLimit();
}

class _LibraryLimit implements Exception {
  const _LibraryLimit();
}
