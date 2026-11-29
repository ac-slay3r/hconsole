import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  const copy = <String, List<(String, String)>>{
    'chat_screen.dart': [
      ('Tarea del Kanban', "'Kanban task'"),
      ('Contexto previo', "'Previous context'"),
      ('Tarea programada', "'Scheduled task'"),
    ],
    'skills_screen.dart': [
      ('comando', '.sklCopyCommand'),
      ('instalando…', '.sklInstalling'),
      ('instalar', '.sklInstallButton'),
    ],
    'ollama_models_screen.dart': [
      ('Comprobando OlliteRT…', "'Checking OlliteRT…'"),
      ('Ver log del servidor', "'View server log'"),
    ],
    'local_instance_control_screen.dart': [
      ('(sin URL)', "'(no URL)'"),
      ('Causa', "'Cause'"),
      ('Último', "'Latest'"),
    ],
  };

  for (final entry in copy.entries) {
    test('${entry.key} uses English for hardcoded UI labels', () {
      final source = File('lib/core/screens/${entry.key}').readAsStringSync();
      for (final (spanish, english) in entry.value) {
        expect(source.contains(english), isTrue, reason: english);
        expect(source.contains("'$spanish'"), isFalse, reason: spanish);
      }
    });
  }
}
