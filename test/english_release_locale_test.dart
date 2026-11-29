import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/main.dart' show AppLocales, HermesApp;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an existing Spanish app preference resolves to English', () async {
    SharedPreferences.setMockInitialValues({AppLocales.prefKey: 'es'});
    final prefs = await SharedPreferences.getInstance();
    expect(HermesApp.getLocaleId(prefs), 'en');
    expect(AppLocales.byId('es').locale, const Locale('en'));
    expect(AppLocales.all.map((option) => option.id), ['en']);
  });

  test('first-party Android strings use the English default resources', () {
    final alternate = Directory('android/app/src/main/res/values-es');
    expect(!alternate.existsSync() || alternate.listSync().isEmpty, isTrue);
    expect(
      File('android/app/src/main/res/values/strings.xml').readAsStringSync(),
      contains('Listening'),
    );
  });
}
