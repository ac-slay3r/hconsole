import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/session_activity_history.dart';
import 'package:hermes_android/core/widgets/session_activity_history_view.dart';

SessionActivityHistoryPage page(
  List<Map<String, Object>> events, {
  String? next,
  String coverage = 'complete',
  bool truncated = false,
}) => SessionActivityHistoryPage.fromJson({
  'events': events,
  'coverage': coverage,
  'truncated': truncated,
  'has_more': next != null,
  'next_cursor': next,
});

Map<String, Object> event(String id, int seq, String kind) => {
  'id': id,
  'seq': seq,
  'kind': kind,
  'recorded_at': 123.25,
  'metadata': {'reasoning': 'PRIVATE', 'output': 'PRIVATE'},
};

void main() {
  testWidgets(
    'share requires confirmation and exports only scoped loaded records and gaps',
    (tester) async {
      final shares = <String>[];
      final cursors = <String?>[];
      await tester.pumpWidget(
        MaterialApp(
          home: SessionActivityHistoryView(
            readPage: (cursor) async {
              cursors.add(cursor);
              return page(
                [event('opaque-private-id', 1, 'turn.started')],
                next: 'more',
                coverage: 'recorded_only',
              );
            },
            scopeChanges: const Stream<void>.empty(),
            isCurrentScope: () => true,
            shareText: (text) async {
              shares.add(text);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(shares, isEmpty);
      await tester.tap(find.byTooltip('Share loaded records'));
      await tester.pumpAndSettle();
      expect(shares, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Share loaded records?'), findsNothing);
      expect(shares, isEmpty);

      await tester.tap(find.byTooltip('Share loaded records'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      expect(cursors, [null]);
      expect(shares.single, contains('Loaded records only'));
      expect(shares.single, contains('incomplete'));
      expect(shares.single, contains('More records were not loaded'));
      expect(shares.single, contains('Turn started'));
      expect(shares.single, isNot(contains('PRIVATE')));
      expect(shares.single, isNot(contains('opaque-private-id')));
    },
  );

  testWidgets('explicit opening reads scoped pages and marks retention gaps', (
    tester,
  ) async {
    final cursors = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SessionActivityHistoryView(
                    readPage: (cursor) async {
                      cursors.add(cursor);
                      return cursor == null
                          ? page(
                              [event('e1', 1, 'turn.started')],
                              next: 'opaque +/=',
                              coverage: 'recorded_only',
                            )
                          : page([
                              event('e1', 1, 'turn.started'),
                              event('e2', 2, 'private.reasoning'),
                              event('e3', 3, 'turn.settled'),
                            ], truncated: true);
                    },
                    scopeChanges: const Stream<void>.empty(),
                    isCurrentScope: () => true,
                  ),
                ),
              ),
              child: const Text('Activity history'),
            ),
          ),
        ),
      ),
    );
    expect(cursors, isEmpty);
    await tester.tap(find.text('Activity history'));
    await tester.pumpAndSettle();
    expect(find.text('Turn started'), findsOneWidget);
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(find.text('Turn settled'), findsOneWidget);
    expect(find.text('Turn started'), findsOneWidget);
    expect(find.textContaining('incomplete'), findsOneWidget);
    expect(find.textContaining('PRIVATE'), findsNothing);
    expect(find.text('Load more'), findsNothing);
    expect(cursors, [null, 'opaque +/=']);
  });

  testWidgets(
    'scope switch drops in-flight results and blocks subsequent reads',
    (tester) async {
      var current = true;
      final changes = StreamController<void>();
      addTearDown(changes.close);
      final pending = Completer<SessionActivityHistoryPage>();
      var count = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: SessionActivityHistoryView(
            readPage: (cursor) {
              count++;
              return pending.future;
            },
            scopeChanges: changes.stream,
            isCurrentScope: () => current,
          ),
        ),
      );
      await tester.pump();
      expect(count, 1);
      current = false;
      changes.add(null);
      pending.complete(page([event('e1', 1, 'turn.started')], next: 'more'));
      await tester.pumpAndSettle();
      expect(find.text('Turn started'), findsNothing);
      expect(find.text('Load more'), findsNothing);
      expect(
        find.text('This conversation changed. Reopen activity history.'),
        findsOneWidget,
      );
      expect(count, 1);
    },
  );

  testWidgets(
    'unavailable and never-recorded data are distinct from empty history',
    (tester) async {
      for (final (response, message) in [
        (
          SessionActivityHistoryPage.unavailable,
          'Activity history is unavailable for this conversation.',
        ),
        (
          page([], coverage: 'never_recorded'),
          'Activity was not recorded for this conversation.',
        ),
        (page([]), 'No recorded activity.'),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(message),
            home: SessionActivityHistoryView(
              readPage: (cursor) async => response,
              scopeChanges: const Stream<void>.empty(),
              isCurrentScope: () => true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(message), findsOneWidget);
      }
    },
  );

  testWidgets('failed Dashboard read explains authorization and allows retry', (
    tester,
  ) async {
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: SessionActivityHistoryView(
          readPage: (_) async {
            if (++attempts == 1) throw StateError('PRIVATE');
            return page([], coverage: 'never_recorded');
          },
          scopeChanges: const Stream<void>.empty(),
          isCurrentScope: () => true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Could not load activity history.'), findsOneWidget);
    expect(
      find.text('Activity history requires an authorized Dashboard connection.'),
      findsOneWidget,
    );
    expect(find.text('PRIVATE'), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(
      find.text('Activity was not recorded for this conversation.'),
      findsOneWidget,
    );
  });
}
