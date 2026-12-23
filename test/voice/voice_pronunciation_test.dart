import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';

const _profile = '11111111111111111111111111111111';

void main() {
  test('takes the longest literal match without cascading replacements', () {
    final dictionary = VoicePronunciationDictionary.empty.withRules([
      VoicePronunciationRule('New York', 'NYC'),
      VoicePronunciationRule('NYC', 'never cascade'),
      VoicePronunciationRule('C++', r'cee plus plus $1'),
      VoicePronunciationRule('a.b', 'dot'),
      VoicePronunciationRule('New', 'shorter'),
    ]);
    const rendered = 'New York, NYC; C++ and a.b (not axb).';
    expect(
      dictionary.rewriteSpeech(rendered),
      'NYC, never cascade; cee plus plus \$1 and dot (not axb).',
    );
    expect(rendered, 'New York, NYC; C++ and a.b (not axb).');
  });

  test('uses case-insensitive Unicode word boundaries', () {
    final dictionary = VoicePronunciationDictionary.empty.withRules([
      VoicePronunciationRule('cat', 'kitten'),
      VoicePronunciationRule('CAFÉ', 'coffee'),
    ]);
    expect(
      dictionary.rewriteSpeech('CAT catnip écat cat猫 cat_1 cat\u0301; café.'),
      'kitten catnip écat cat猫 cat_1 cat\u0301; coffee.',
    );
  });

  test('one profile shadows only corresponding global matches', () {
    final dictionary = VoicePronunciationDictionary.empty
        .withRules([
          VoicePronunciationRule('Acme', 'global'),
          VoicePronunciationRule('Acme Tools', 'longer phrase'),
        ])
        .withRules([
          VoicePronunciationRule('ACME', 'profile'),
        ], profileId: _profile);
    expect(
      dictionary.rewriteSpeech('Acme, Acme Tools'),
      'global, longer phrase',
    );
    expect(
      dictionary.rewriteSpeech('Acme, Acme Tools', profileId: _profile),
      'profile, longer phrase',
    );
  });
}
