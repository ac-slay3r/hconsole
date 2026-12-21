import 'dart:convert';
import 'dart:io';

import 'voice_pronunciation.dart';

/// Stores only pronunciation metadata. Supply the verified app-private Android
/// no-backup voice root (for example, `LocalVoiceCloneStore.root`). There is no
/// preferences, shared-storage, or network fallback.
class VoicePronunciationStore {
  VoicePronunciationStore({required this.rootProvider, this.requireProfile});

  final Future<Directory> Function() rootProvider;
  final Future<void> Function(String id)? requireProfile;

  static const _folder = 'pronunciation';
  static const _committed = 'rules.json';
  static const _pending = '.rules.pending';
  static const _version = 1;
  // Covers 13 scopes of 24 rules, including worst-case UTF-8 and JSON overhead.
  static const _maxEncodedBytes = 160 * 1024;
  static Future<void> _tail = Future<void>.value();

  /// Returns a fresh, validated snapshot of the committed file. An absent file
  /// means no rules; an inaccessible or corrupt file is not mistaken for empty.
  Future<VoicePronunciationDictionary> load() =>
      _ordered('Could not read pronunciation rules.', (dir) async {
        final bytes = await _read(_file(dir, _committed));
        return bytes == null
            ? VoicePronunciationDictionary.empty
            : _decode(bytes);
      });

  /// Replaces one scope, retaining every other committed scope. On success the
  /// returned snapshot is decoded from the exact bytes re-read after commit.
  /// Pass an empty list to clear a scope without deleting its voice profile.
  Future<VoicePronunciationDictionary> replaceRules(
    List<VoicePronunciationRule> rules, {
    String? profileId,
  }) async {
    final validated = VoicePronunciationDictionary.empty
        .withRules(rules, profileId: profileId)
        .rulesFor(profileId: profileId);
    return _ordered('Could not save pronunciation rules.', (dir) async {
      // Check ownership inside the same queue that removes profiles. A save
      // from an editor left open during deletion must not recreate its scope.
      if (profileId != null) await requireProfile?.call(profileId);
      return _replaceRules(dir, validated, profileId);
    });
  }

  /// Holds the pronunciation queue while the library preflights and deletes.
  /// The library must call and await `clearRules` under its own queue, after
  /// checking that the deletion is allowed and before unlinking the audio.
  Future<void> removeProfile(
    String profileId,
    Future<void> Function(Future<void> Function() clearRules) delete,
  ) => _ordered('Could not delete the voice profile.', (dir) async {
    await delete(() async {
      await _replaceRules(dir, const [], profileId);
    });
  });

  Future<VoicePronunciationDictionary> _replaceRules(
    Directory dir,
    List<VoicePronunciationRule> validated,
    String? profileId,
  ) async {
    final target = _file(dir, _committed);
    final previous = await _read(target);
    final current = previous == null
        ? VoicePronunciationDictionary.empty
        : _decode(previous);
    final next = current.withRules(validated, profileId: profileId);
    final bytes = _encode(next, previous: previous, profileId: profileId);
    if (bytes.length > _maxEncodedBytes) throw const FormatException();
    final stage = _file(dir, _pending);
    try {
      // Flush the bytes before publishing via a same-directory atomic rename.
      await stage.writeAsBytes(bytes, flush: true);
      await stage.rename(target.path);
    } finally {
      if (await _isFile(stage)) await stage.delete();
    }
    final actual = await _read(target);
    if (actual == null || actual.length != bytes.length) {
      throw const FormatException();
    }
    for (var i = 0; i < bytes.length; i++) {
      if (actual[i] != bytes[i]) throw const FormatException();
    }
    return _decode(actual);
  }

  Future<T> _ordered<T>(
    String failure,
    Future<T> Function(Directory dir) operation,
  ) {
    // The fixed staging name belongs to one operation at a time, including
    // readers that clean up after a process was interrupted before rename.
    final result = _tail.then((_) async {
      try {
        return await operation(await _open());
      } on VoicePronunciationException catch (error) {
        if (error.problem == VoicePronunciationProblem.profileLimit) rethrow;
        throw StateError(failure);
      } catch (_) {
        // Do not expose filenames or parser diagnostics containing speech text.
        throw StateError(failure);
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<Directory> _open() async {
    final provided = await rootProvider();
    final path = provided.path.replaceFirst(RegExp(r'/+$'), '');
    if (!provided.isAbsolute ||
        path.isEmpty ||
        path.split('/').any((segment) => segment == '.' || segment == '..')) {
      throw const FormatException();
    }
    final root = Directory(path);
    await _ensureDirectory(root);
    final dir = Directory.fromUri(root.uri.resolve(_folder));
    await _ensureDirectory(dir);
    final stage = _file(dir, _pending);
    if (await _isFile(stage)) await stage.delete();
    return dir;
  }

  static Future<void> _ensureDirectory(Directory dir) async {
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await dir.create();
    } else if (type != FileSystemEntityType.directory) {
      throw const FormatException();
    }
  }

  static File _file(Directory dir, String name) =>
      File.fromUri(dir.uri.resolve(name));

  static Future<bool> _isFile(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) throw const FormatException();
    return true;
  }

  static Future<List<int>?> _read(File file) async {
    if (!await _isFile(file)) return null;
    final handle = await file.open();
    try {
      final length = await handle.length();
      if (length == 0 || length > _maxEncodedBytes) {
        throw const FormatException();
      }
      final bytes = await handle.read(length + 1);
      if (bytes.length != length) throw const FormatException();
      return bytes;
    } finally {
      await handle.close();
    }
  }

  static VoicePronunciationDictionary _decode(List<int> bytes) {
    final data = jsonDecode(utf8.decode(bytes));
    if (data is! Map<String, dynamic> ||
        data.length != 3 ||
        data['version'] is! int ||
        data['version'] != _version ||
        data['profiles'] is! Map<String, dynamic>) {
      throw const FormatException();
    }
    final profiles = data['profiles'] as Map<String, dynamic>;
    if (profiles.length > VoicePronunciationDictionary.maxProfileScopes) {
      throw const FormatException();
    }
    var dictionary = VoicePronunciationDictionary.empty.withRules(
      _decodeRules(data['global']),
    );
    for (final entry in profiles.entries) {
      final rules = _decodeRules(entry.value);
      if (rules.isEmpty) throw const FormatException();
      dictionary = dictionary.withRules(rules, profileId: entry.key);
    }
    return dictionary;
  }

  static List<VoicePronunciationRule> _decodeRules(Object? value) {
    if (value is! List ||
        value.length > VoicePronunciationDictionary.maxRulesPerScope) {
      throw const FormatException();
    }
    return [
      for (final item in value)
        switch (item) {
          [final String source, final String spoken] => VoicePronunciationRule(
            source,
            spoken,
          ),
          _ => throw const FormatException(),
        },
    ];
  }

  static List<int> _encode(
    VoicePronunciationDictionary dictionary, {
    required List<int>? previous,
    required String? profileId,
  }) {
    // Keep scope enumeration private; this data was already strictly decoded.
    final profiles = <String>{
      if (previous != null)
        ...(jsonDecode(utf8.decode(previous))['profiles']
                as Map<String, dynamic>)
            .keys,
      ?profileId,
    };
    List<List<String>> rows(String? id) => [
      for (final rule in dictionary.rulesFor(profileId: id))
        [rule.source, rule.spoken],
    ];
    return utf8.encode(
      jsonEncode({
        'version': _version,
        'global': rows(null),
        'profiles': {
          for (final id in profiles)
            if (dictionary.rulesFor(profileId: id).isNotEmpty) id: rows(id),
        },
      }),
    );
  }
}
