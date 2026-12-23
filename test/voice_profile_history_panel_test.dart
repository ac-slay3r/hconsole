import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/widgets/voice_profile_history_panel.dart';

void main() {
  testWidgets(
    'a checked selection remains retryable when its write is uncertain',
    (tester) async {
      final picked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VoiceProfileHistoryPanel(
              original: const LocalVoiceProfile(
                id: 'root',
                name: 'Original',
                transcript: '',
                tuning: VoiceProfileTuning(),
              ),
              versions: const [],
              manualProfileId: 'root',
              onUse: picked.add,
              retrySelected: true,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Retry voice selection'));
      expect(picked, ['root']);
    },
  );

  const original = LocalVoiceProfile(
    id: 'voice',
    name: 'My voice',
    transcript: '',
    tuning: VoiceProfileTuning(),
  );
  LocalVoiceProfile version(
    String id,
    String title, {
    VoiceProfileStyle? style,
  }) => LocalVoiceProfile(
    id: id,
    name: title,
    transcript: 'Private transcript',
    tuning: const VoiceProfileTuning(),
    version: VoiceProfileVersionInfo(
      parentId: original.id,
      savedAt: DateTime.utc(2026, 1, 1),
      style: style,
    ),
  );

  testWidgets('history removal is available without the voice model', (
    tester,
  ) async {
    final removable = version('removable', 'Unused version');
    final selected = version('selected', 'Manual choice');
    final protected = version('protected', 'Other route choice');
    final deleted = <String>[];
    Future<void> showPanel(ValueChanged<String>? onRequestDelete) =>
        tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: VoiceProfileHistoryPanel(
                  original: original,
                  versions: [removable, selected, protected],
                  manualProfileId: selected.id,
                  protectedIds: {protected.id},
                  onUse: null,
                  onRequestDelete: onRequestDelete,
                ),
              ),
            ),
          ),
        );

    await showPanel(deleted.add);
    for (final button in tester.widgetList<OutlinedButton>(
      find.byType(OutlinedButton),
    )) {
      expect(button.onPressed, isNull);
    }
    final remove = find.widgetWithText(TextButton, 'Remove');
    // The original and both in-use versions must not expose Remove.
    expect(remove, findsOneWidget);
    await tester.tap(remove.hitTestable());
    expect(deleted, [removable.id]);

    await showPanel(null);
    expect(remove, findsNothing);
  });

  testWidgets(
    'history makes use explicit and supports tapping an older version at large text size',
    (tester) async {
      tester.view.physicalSize = const Size(320, 560);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final newest = version('new', 'New style', style: VoiceProfileStyle.calm);
      final earlier = version('old', 'Earlier reference');
      final requested = <String>[];
      final deletes = <String>[];
      String? selected = newest.id;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.7)),
            child: child!,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (context, setState) => VoiceProfileHistoryPanel(
                  original: original,
                  versions: [newest, earlier],
                  manualProfileId: selected,
                  protectedIds: {newest.id},
                  onUse: (id) => setState(() {
                    requested.add(id);
                    selected = id;
                  }),
                  onRequestDelete: deletes.add,
                ),
              ),
            ),
          ),
        ),
      );
      expect(requested, isEmpty);
      expect(deletes, isEmpty);
      expect(find.text('Using for Manual Read Aloud'), findsOneWidget);
      expect(find.text('Private transcript'), findsNothing);
      final rollback = find.descendant(
        of: find.byKey(const ValueKey('voice-history-old')),
        matching: find.text('Use this version'),
      );
      await tester.ensureVisible(rollback);
      await tester.pumpAndSettle();
      await tester.tap(rollback.hitTestable());
      await tester.pumpAndSettle();
      expect(requested, [earlier.id]);
      expect(deletes, isEmpty);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('voice-history-old')),
          matching: find.text('Using for Manual Read Aloud'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('voice-history-new')),
          matching: find.text('Remove'),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
