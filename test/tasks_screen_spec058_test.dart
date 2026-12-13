import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/kanban.dart';
import 'package:hermes_android/core/screens/tasks_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/dock_preferences_store.dart';
import 'package:hermes_android/core/services/kanban_client.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final connection = SavedConnection(
    id: 'kanban-widget-spec058',
    label: 'QA',
    host: '127.0.0.1',
    port: 8642,
    apiKey: 'gateway-key',
    useHttps: true,
  );

  Future<void> pumpScreen(
    WidgetTester tester, {
    required MockClient httpClient,
    required Stream<KanbanEvent> events,
    String? initialAssignee,
  }) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    final dashboard = DashboardClient(
      host: '127.0.0.1',
      manualToken: 'session-token',
      httpClientOverride: httpClient,
    );
    final client = KanbanClient(connection, dashboardClient: dashboard);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        theme: AppTheme.fromId('dark'),
        home: TasksScreen(
          connection: connection,
          clientOverride: client,
          eventStreamOverride: events,
          initialAssignee: initialAssignee,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<List<String>> pumpDockedTasks(
    WidgetTester tester, {
    bool hasTask = true,
  }) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    final dock = DockPreferencesController.instance;
    await dock.ensureLoaded();
    await dock.setUseDock(true);
    addTearDown(() => dock.setUseDock(true));
    final creates = <String>[];
    final dashboard = DashboardClient(
      host: '127.0.0.1',
      manualToken: 'test-only',
      httpClientOverride: MockClient((request) async {
        switch (request.url.path) {
          case '/api/plugins/kanban/board':
            return http.Response(
              jsonEncode({
                'columns': [
                  if (hasTask)
                    {
                      'name': 'todo',
                      'tasks': [
                        {'id': 'task-1', 'title': 'Seed', 'status': 'todo'},
                      ],
                    },
                ],
              }),
              200,
            );
          case '/api/plugins/kanban/profiles':
            return http.Response('{"profiles":[]}', 200);
          case '/api/plugins/kanban/tasks':
            if (request.method == 'POST') {
              creates.add(jsonDecode(request.body)['title'] as String);
            }
            return http.Response('{}', 200);
          default:
            return http.Response('{}', 404);
        }
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: TasksScreen(
          connection: connection,
          connManager: manager,
          clientOverride: KanbanClient(connection, dashboardClient: dashboard),
          eventStreamOverride: const Stream.empty(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return creates;
  }

  testWidgets('Tasks only leaves extra list padding for a visible FAB', (
    tester,
  ) async {
    await pumpDockedTasks(tester);
    final list = find.ancestor(
      of: find.text('Seed'),
      matching: find.byType(ListView),
    );
    double padding() => tester
        .widget<ListView>(list)
        .padding!
        .resolve(TextDirection.ltr)
        .bottom;
    final fab = find.byType(FloatingActionButton);
    expect(fab, findsNothing);
    expect(padding(), 16);

    final dock = DockPreferencesController.instance;
    await dock.setUseDock(false);
    await tester.pumpAndSettle();
    expect(fab.hitTestable(), findsOneWidget);
    expect(padding(), greaterThan(100));
  });

  testWidgets(
    'empty Tasks body scrolls its actions above the dock at large type',
    (tester) async {
      await pumpDockedTasks(tester, hasTask: false);
      expect(tester.takeException(), isNull);
      final help = find.text('How it works');
      expect(help, findsOneWidget);
      final scroll = find.ancestor(
        of: help,
        matching: find.byType(SingleChildScrollView),
      );
      await tester.drag(scroll, const Offset(0, -900));
      await tester.pumpAndSettle();
      expect(help.hitTestable(), findsOneWidget);
      expect(
        tester.getRect(help).bottom,
        lessThanOrEqualTo(
          tester
              .getRect(find.byKey(const ValueKey('general-mode-floating-dock')))
              .top,
        ),
      );
    },
  );

  testWidgets('dock quick-create scrolls to Create with large type and IME', (
    tester,
  ) async {
    final creates = await pumpDockedTasks(tester);
    await tester.tap(find.byKey(const ValueKey('general-mode-dock-create')));
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    await tester.enterText(field, 'Keep this title');
    tester.view.viewInsets = const FakeViewPadding(bottom: 410);
    tester.view.padding = const FakeViewPadding(top: 24);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final create = find.widgetWithText(FilledButton, 'Create');
    expect(create, findsOneWidget);
    expect(
      create.hitTestable(),
      findsNothing,
      reason: 'fixture must require scrolling',
    );
    final menu = find.ancestor(
      of: create,
      matching: find.byType(SingleChildScrollView),
    );
    await tester.drag(menu, const Offset(0, -320));
    await tester.pumpAndSettle();
    expect(create.hitTestable(), findsOneWidget);
    expect(tester.getRect(create).bottom, lessThanOrEqualTo(230));
    await tester.tap(create);
    tester.view.viewInsets = const FakeViewPadding();
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    await tester.pumpAndSettle();
    expect(creates, ['Keep this title']);
    expect(field, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'detalle hidrata, mantiene error abierto y reintenta en la hoja',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final events = StreamController<KanbanEvent>.broadcast();
      addTearDown(events.close);
      final firstDetail = Completer<http.Response>();
      var detailCalls = 0;
      final client = MockClient((request) async {
        if (request.url.path == '/api/plugins/kanban/board') {
          return http.Response(
            jsonEncode({
              'columns': [
                {
                  'name': 'todo',
                  'tasks': [
                    {
                      'id': 'task-1',
                      'title': 'Hydrate me',
                      'body': 'Card preview',
                      'status': 'todo',
                    },
                  ],
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/api/plugins/kanban/boards') {
          return http.Response('{}', 404);
        }
        if (request.url.path == '/api/plugins/kanban/profiles') {
          return http.Response(jsonEncode({'profiles': []}), 200);
        }
        if (request.url.path == '/api/plugins/kanban/tasks/task-1') {
          detailCalls++;
          if (detailCalls == 1) return firstDetail.future;
          return http.Response(
            jsonEncode({
              'task': {
                'id': 'task-1',
                'title': 'Hydrate me',
                'body': 'Full body from task detail',
                'status': 'todo',
                'latest_summary': 'Complete worker summary',
              },
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      await pumpScreen(tester, httpClient: client, events: events.stream);
      await tester.tap(find.text('Hydrate me'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(detailCalls, 1);
      expect(
        find.byKey(const ValueKey('kanban-task-detail-surface')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('kanban-task-detail-loading')),
        findsOneWidget,
      );

      firstDetail.complete(http.Response('{}', 500));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('kanban-task-detail-surface')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('kanban-task-detail-error')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('kanban-task-detail-retry')));
      await tester.pumpAndSettle();

      expect(find.text('Full body from task detail'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('kanban-task-detail-surface')),
          matching: find.text('Card preview'),
        ),
        findsNothing,
      );
      expect(find.text('Complete worker summary'), findsOneWidget);
      expect(find.byKey(const ValueKey('kanban-task-archive')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('kanban-task-delete-permanent')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('búsqueda es local y archivo se solicita solo al elegirlo', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final events = StreamController<KanbanEvent>.broadcast();
    addTearDown(events.close);
    var boardReads = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/api/plugins/kanban/board') {
        boardReads++;
        final includeArchived =
            request.url.queryParameters['include_archived'] == 'true';
        return http.Response(
          jsonEncode({
            'columns': [
              {
                'name': 'todo',
                'tasks': [
                  {'id': 'needle', 'title': 'Needle task', 'status': 'todo'},
                  {'id': 'other', 'title': 'Other task', 'status': 'todo'},
                ],
              },
              if (includeArchived)
                {
                  'name': 'archived',
                  'tasks': [
                    {
                      'id': 'old',
                      'title': 'Archived task',
                      'status': 'archived',
                    },
                  ],
                },
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/api/plugins/kanban/boards') {
        return http.Response('{}', 404);
      }
      if (request.url.path == '/api/plugins/kanban/profiles') {
        return http.Response(jsonEncode({'profiles': []}), 200);
      }
      return http.Response('{}', 404);
    });

    await pumpScreen(tester, httpClient: client, events: events.stream);
    expect(boardReads, 1);

    await tester.tap(find.byKey(const ValueKey('kanban-filter-button')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('kanban-search-field')),
      'needle',
    );
    await tester.tap(find.byKey(const ValueKey('kanban-filter-all')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('kanban-task-needle')), findsOneWidget);
    expect(find.byKey(const ValueKey('kanban-task-other')), findsNothing);
    expect(boardReads, 1, reason: 'search must remain local');

    await tester.tap(find.byKey(const ValueKey('kanban-clear-filters')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('kanban-filter-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('kanban-filter-archived')));
    await tester.pumpAndSettle();

    expect(boardReads, 2);
    expect(find.byKey(const ValueKey('kanban-task-old')), findsOneWidget);
    expect(find.byKey(const ValueKey('kanban-task-needle')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('kanban-clear-filters')));
    await tester.pump();
    expect(find.byKey(const ValueKey('kanban-task-old')), findsNothing);
    expect(find.byKey(const ValueKey('kanban-task-needle')), findsOneWidget);
    expect(boardReads, 2, reason: 'clearing archived remains a local filter');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('perfil contextual filtra por assignee y puede quitarse', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final events = StreamController<KanbanEvent>.broadcast();
    addTearDown(events.close);
    final client = MockClient((request) async {
      if (request.url.path == '/api/plugins/kanban/board') {
        return http.Response(
          jsonEncode({
            'columns': [
              {
                'name': 'running',
                'tasks': [
                  {
                    'id': 'infra-task',
                    'title': 'Infra visible',
                    'status': 'running',
                    'assignee': 'infra',
                  },
                  {
                    'id': 'other-task',
                    'title': 'Other hidden',
                    'status': 'running',
                    'assignee': 'other',
                  },
                ],
              },
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/api/plugins/kanban/boards') {
        return http.Response('{}', 404);
      }
      if (request.url.path == '/api/plugins/kanban/profiles') {
        return http.Response(jsonEncode({'profiles': []}), 200);
      }
      return http.Response('{}', 404);
    });

    await pumpScreen(
      tester,
      httpClient: client,
      events: events.stream,
      initialAssignee: 'infra',
    );

    expect(
      find.byKey(const ValueKey('kanban-task-infra-task')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('kanban-task-other-task')), findsNothing);
    // "@infra" ahora aparece dos veces a propósito: en el chip del filtro
    // activo y junto al avatar de la propia tarjeta (rediseño de lista que
    // muestra el asignado como "@usuario", como en el resto del mockup).
    expect(find.text('@infra'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('kanban-clear-filters')));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('kanban-task-other-task')),
      findsOneWidget,
    );
  });
}
