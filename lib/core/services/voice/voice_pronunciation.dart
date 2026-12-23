import 'dart:convert';

/// Validation errors contain no user-entered text.
enum VoicePronunciationProblem {
  invalidField,
  duplicateSource,
  scopeLimit,
  profileLimit,
  outputLimit,
}

class VoicePronunciationException implements Exception {
  const VoicePronunciationException(this.problem);

  final VoicePronunciationProblem problem;

  @override
  String toString() => 'Invalid pronunciation dictionary (${problem.name}).';
}

/// One literal word or phrase and what the local voice should say instead.
class VoicePronunciationRule {
  factory VoicePronunciationRule(String source, String spoken) {
    final phrase = _validateField(source, maxSourceLength);
    final sound = _validateField(spoken, maxSpokenLength);
    if (!_word.hasMatch(phrase) || !_word.hasMatch(sound)) {
      throw const VoicePronunciationException(
        VoicePronunciationProblem.invalidField,
      );
    }
    return VoicePronunciationRule._(phrase, sound);
  }

  const VoicePronunciationRule._(this.source, this.spoken);

  static const maxSourceLength = 64;
  static const maxSpokenLength = 96;
  static final _word = RegExp(r'[\p{L}\p{N}]', unicode: true);
  // Reject control and line separator characters, and invisible format
  // controls (including bidi overrides), while keeping ordinary Unicode text.
  static final _unsafe = RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', unicode: true);

  final String source;
  final String spoken;

  static String _validateField(String value, int limit) {
    if (value.length > limit ||
        _unsafe.hasMatch(value) ||
        utf8.decode(utf8.encode(value)) != value) {
      throw const VoicePronunciationException(
        VoicePronunciationProblem.invalidField,
      );
    }
    return value.trim();
  }
}

/// Immutable snapshot of saved or draft metadata. `null` scope means global.
class VoicePronunciationDictionary {
  VoicePronunciationDictionary._(this._scopes);

  static final empty = VoicePronunciationDictionary._(const {});
  static const maxRulesPerScope = 24;
  // Matches the device voice library's profile limit, independent of global.
  static const maxProfileScopes = 12;
  static final _profileId = RegExp(r'^[0-9a-f]{32}$');
  static const _wordPart = r'[\p{L}\p{M}\p{N}\p{Pc}]';

  final Map<String?, List<VoicePronunciationRule>> _scopes;
  // Scope is normalized to one of the bounded saved keys before caching.
  final _matchers = <String?, (RegExp, List<VoicePronunciationRule>)?>{};

  List<VoicePronunciationRule> rulesFor({String? profileId}) =>
      _scopes[profileId] ?? const [];

  /// Returns a validated copy without saving or affecting any voice selection.
  /// An empty list removes this scope. Duplicate phrases within it are invalid.
  VoicePronunciationDictionary withRules(
    List<VoicePronunciationRule> rules, {
    String? profileId,
  }) {
    _checkProfileId(profileId);
    final validated = _checkRules(rules);
    final scopes = Map<String?, List<VoicePronunciationRule>>.of(_scopes);
    if (validated.isEmpty) {
      scopes.remove(profileId);
    } else {
      scopes[profileId] = validated;
    }
    if (scopes.length - (scopes.containsKey(null) ? 1 : 0) > maxProfileScopes) {
      throw const VoicePronunciationException(
        VoicePronunciationProblem.profileLimit,
      );
    }
    return VoicePronunciationDictionary._(Map.unmodifiable(scopes));
  }

  static void _checkProfileId(String? id) {
    if (id != null && (id.length != 32 || !_profileId.hasMatch(id))) {
      throw const VoicePronunciationException(
        VoicePronunciationProblem.invalidField,
      );
    }
  }

  static List<VoicePronunciationRule> _checkRules(
    List<VoicePronunciationRule> rules,
  ) {
    if (rules.length > maxRulesPerScope) {
      throw const VoicePronunciationException(
        VoicePronunciationProblem.scopeLimit,
      );
    }
    final checked = <VoicePronunciationRule>[];
    for (final rule in rules) {
      final source = RegExp(
        RegExp.escape(rule.source),
        caseSensitive: false,
        unicode: true,
      );
      if (checked.any(
        (entry) =>
            source.matchAsPrefix(entry.source)?.end == entry.source.length,
      )) {
        throw const VoicePronunciationException(
          VoicePronunciationProblem.duplicateSource,
        );
      }
      checked.add(rule);
    }
    return List.unmodifiable(checked);
  }

  /// Rewrites only an already-rendered local clone speech copy, never Markdown,
  /// chat history, or provider input. Pass null for a clone with no profile.
  ///
  /// At each position the longest literal phrase wins, with the profile taking
  /// precedence over an equivalent global phrase. Matching is Unicode-aware,
  /// case-insensitive, and bounded by words (letters, marks, digits, and
  /// connector punctuation). Inner spacing is literal. Inserted speech is never
  /// scanned or interpreted as a regular expression, markup, or a template.
  /// [maxLength], if supplied, rejects rather than truncating a long result.
  String rewriteSpeech(String speech, {String? profileId, int? maxLength}) {
    final scope = _scopes.containsKey(profileId) ? profileId : null;
    final matcher = _matchers.putIfAbsent(scope, () => _matcherFor(scope));
    if (matcher == null) {
      _checkOutputLength(speech.length, maxLength);
      return speech;
    }
    final (pattern, rules) = matcher;
    final buffer = StringBuffer();
    var through = 0;
    for (final match in pattern.allMatches(speech)) {
      for (var index = 0; index < rules.length; index++) {
        if (match.group(index + 1) == null) continue;
        final spoken = rules[index].spoken;
        _checkOutputLength(
          buffer.length + match.start - through + spoken.length,
          maxLength,
        );
        buffer.write(speech.substring(through, match.start));
        buffer.write(spoken);
        through = match.end;
        break;
      }
    }
    _checkOutputLength(buffer.length + speech.length - through, maxLength);
    if (through == 0) return speech;
    buffer.write(speech.substring(through));
    return buffer.toString();
  }

  static void _checkOutputLength(int length, int? limit) {
    if (limit != null && length > limit) {
      throw const VoicePronunciationException(
        VoicePronunciationProblem.outputLimit,
      );
    }
  }

  (RegExp, List<VoicePronunciationRule>)? _matcherFor(String? profileId) {
    final candidates = [
      if (profileId != null)
        for (final rule in rulesFor(profileId: profileId)) (rule, true),
      for (final rule in rulesFor()) (rule, false),
    ];
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) {
      final longest = b.$1.source.length.compareTo(a.$1.source.length);
      if (longest != 0) return longest;
      return (b.$2 ? 1 : 0).compareTo(a.$2 ? 1 : 0);
    });
    final rules = candidates.map((entry) => entry.$1).toList(growable: false);
    final alternatives = rules
        .map((rule) => '(${RegExp.escape(rule.source)})')
        .join('|');
    return (
      RegExp(
        '(?<!$_wordPart)(?:$alternatives)(?!$_wordPart)',
        caseSensitive: false,
        unicode: true,
      ),
      rules,
    );
  }
}
