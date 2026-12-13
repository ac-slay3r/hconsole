import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hermes_android/core/models/desktop_session_snapshot.dart';
import 'package:hermes_android/core/screens/chat_screen.dart';
import 'package:hermes_android/core/screens/local_voice_profiles_screen.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/app_lock.dart';
import 'package:hermes_android/core/services/approval_policy.dart';
import 'package:hermes_android/core/services/bridge_manager.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/font_size_service.dart';
import 'package:hermes_android/core/services/notifications/notification_service.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/sftp_transfer_service.dart';
import 'package:hermes_android/core/services/ssh_manager.dart';
import 'package:hermes_android/core/services/ssh_session_service.dart';
import 'package:hermes_android/core/services/tui_gateway_client.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/hermes_ui.dart'
    show HermesSecondaryButton;
import 'package:hermes_android/core/widgets/markdown_table.dart';
import 'package:hermes_android/main.dart';

import 'voice/local_voice_clone_wav_fixture.dart';

class _ChatReadAloudEngine implements TtsEngine {
  final spoken = <String>[];
  final finish = Completer<void>();
  int stops = 0;

  @override
  Future<void> speak(String text) {
    spoken.add(text);
    return finish.future;
  }

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> dispose() async {}
}

class _IdleGateway
    implements HermesDesktopGateway, HermesDesktopSessionLifecycleGateway {
  final StreamController<TuiGatewayEvent> _events =
      StreamController<TuiGatewayEvent>.broadcast();

  @override
  Stream<TuiGatewayEvent> get events => _events.stream;

  @override
  bool get isConnected => true;

  @override
  Future<void> connect() async {}

  @override
  Future<DesktopSessionBinding> resumeSession(
    String storedSessionId, {
    String profile = '',
    List<Map<String, dynamic>> seedMessages = const [],
    String model = '',
  }) async => DesktopSessionBinding(
    runtimeSessionId: 'runtime-md-baseline',
    storedSessionId: storedSessionId,
    created: false,
  );

  @override
  Future<DesktopSessionSnapshot> resumeExisting(
    String storedSessionId, {
    String profile = '',
    bool omitMessages = false,
    bool deferHistory = false,
  }) async => DesktopSessionSnapshot(
    runtimeSessionId: 'runtime-md-baseline',
    storedSessionId: storedSessionId,
    created: false,
  );

  @override
  Future<DesktopSessionSnapshot> createForFirstSubmit({
    String profile = '',
    List<Map<String, dynamic>> seedMessages = const [],
    String model = '',
  }) async => const DesktopSessionSnapshot(
    runtimeSessionId: 'runtime-md-baseline',
    storedSessionId: 'sess-md-baseline',
    created: true,
  );

  @override
  Future<void> submitPrompt(String runtimeSessionId, String text) async {}

  @override
  Future<void> steer(String runtimeSessionId, String text) async {}

  @override
  Future<void> interrupt(String runtimeSessionId) async {}

  @override
  Future<void> resolveApproval(
    String runtimeSessionId,
    String choice, {
    bool resolveAll = false,
    String? requestId,
  }) async {}

  void emit(String type, [Map<String, dynamic> payload = const {}]) {
    _events.add(
      TuiGatewayEvent(
        type: type,
        sessionId: 'runtime-md-baseline',
        payload: payload,
      ),
    );
  }

  @override
  Future<void> close() async {
    if (!_events.isClosed) await _events.close();
  }
}

SavedConnection _connection() => SavedConnection(
  id: 'conn-md-baseline',
  label: 'Markdown baseline',
  host: '192.168.255.254',
  port: 8642,
  apiKey: 'test-key',
);

Session _session() => Session(
  id: 'sess-md-baseline',
  title: 'Baseline markdown',
  model: 'hermes-agent',
  source: 'mobile',
  messageCount: 0,
  isActive: true,
  preview: '',
  startedAt: 0,
);

ApiClient _safeApi([Future<http.Response> Function(http.Request)? handler]) =>
    ApiClient(
      baseUrl: 'http://192.168.255.254:8642',
      apiKey: 'test-key',
      httpClient: MockClient(
        handler ?? (_) async => http.Response('not found', 404),
      ),
    );

/// T101 (spec 070): línea base del render del chat principal antes y después
/// de extraer las piezas compartidas (ChatMarkdownBody, ChatMessageFrame,
/// ConsoleComposer). Debe pasar idéntica en ambos lados del refactor.
const String _assistantMarkdown = '''
## Resumen del despliegue

El servicio `hermes-gateway` quedó listo. Consulta la [guía oficial](https://example.com/guia).

1. Preparar el entorno
2. Lanzar el agente

- viñeta uno
- viñeta dos

```bash
echo "hola"
```

| Clave | Valor |
| --- | --- |
| modo | local |
''';

const String _userText = 'Pregunta del usuario para la línea base';

List<Map<String, dynamic>> _history() => [
  {
    'role': 'assistant',
    'content': _assistantMarkdown,
    'created_at': 1700000000,
  },
  {'role': 'user', 'content': _userText, 'created_at': 1699999990},
];

TextSpan? _spanContaining(WidgetTester tester, String text) {
  for (final widget in tester.widgetList<RichText>(find.byType(RichText))) {
    final span = widget.text;
    if (span is TextSpan && span.toPlainText().contains(text)) return span;
  }
  return null;
}

bool _selectableContains(WidgetTester tester, String text) => tester
    .widgetList<SelectableText>(find.byType(SelectableText))
    .any(
      (widget) =>
          (widget.data ?? widget.textSpan?.toPlainText() ?? '').contains(text),
    );

TextStyle? _leafStyle(InlineSpan root, String leafText) {
  TextStyle? found;
  void visit(InlineSpan span, TextStyle? inherited) {
    if (span is! TextSpan || found != null) return;
    final effective = inherited == null
        ? span.style
        : inherited.merge(span.style);
    if ((span.text ?? '').contains(leafText)) {
      found = effective ?? const TextStyle();
      return;
    }
    for (final child in span.children ?? const <InlineSpan>[]) {
      visit(child, effective);
    }
  }

  visit(root, null);
  return found;
}

void main() => registerMainChatRenderTests();

void registerMainChatRenderTests({bool manualVoiceOnly = false}) {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secureStore = <String, String>{};
  late Directory support;
  late int voiceRootReads;

  void mockChannel(String name) {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannel(name), (_) async => null);
  }

  setUp(() {
    secureStore.clear();
    TurnOutboxStore.resetSerializationForTesting();
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final args =
                (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
            switch (call.method) {
              case 'write':
                secureStore[args['key'] as String] = args['value'] as String;
                return null;
              case 'read':
                return secureStore[args['key'] as String];
              case 'delete':
                secureStore.remove(args['key'] as String);
                return null;
              case 'readAll':
                return Map<String, String>.from(secureStore);
              case 'containsKey':
                return secureStore.containsKey(args['key'] as String);
            }
            return null;
          },
        );
    mockChannel('dexterous.com/flutter/local_notifications');
    var foregroundRunning = false;
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter_foreground_task/methods'),
          (call) async {
            switch (call.method) {
              case 'startService':
                foregroundRunning = true;
              case 'stopService':
                foregroundRunning = false;
              case 'isRunningService':
                return foregroundRunning;
            }
            return null;
          },
        );
    mockChannel('flutter_foreground_task/background');
    support = Directory.systemTemp.createTempSync('main-chat-baseline-');
    Directory('${support.path}/private-voice').createSync();
    voiceRootReads = 0;
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    const voiceChannel = MethodChannel('hermes/local_voice_clone');
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => support.path);
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(voiceChannel, (call) async {
          expect(call.method, 'getNoBackupRoot');
          voiceRootReads++;
          return '${support.path}/private-voice';
        });
    addTearDown(() {
      TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(voiceChannel, null);
      if (support.existsSync()) support.deleteSync(recursive: true);
    });
  });

  Future<NotificationService> pumpChat(
    WidgetTester tester, {
    ApiClient? api,
    bool withDesktop = true,
    Map<String, Object> voicePrefs = const {},
  }) async {
    tester.platformDispatcher.localesTestValue = [const Locale('es')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await tester.binding.setSurfaceSize(const Size(420, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // The shipped interface stays English after an upgrade from Spanish.
    SharedPreferences.setMockInitialValues({
      'onboarding_done': true,
      'app_locale': 'es',
      ...voicePrefs,
    });
    final prefs = await SharedPreferences.getInstance();
    final connectionManager = await ConnectionManager.create(prefs);
    final secureStorage = SecureStorage();
    final notifications = NotificationService(prefs);
    final activeChats = ActiveChatService(notifications: notifications);
    final connection = _connection();
    final gateway = withDesktop ? _IdleGateway() : null;
    final chat = activeChats.attach(
      connection: connection,
      sessionId: 'sess-md-baseline',
      sessionTitle: 'Baseline markdown',
      api: api ?? _safeApi(),
      desktopGateway: gateway,
      disableForegroundKeepAlive: true,
    );
    chat
      ..internalMessagesForTesting = _history()
      ..messagesLoaded = true;

    await tester.pumpWidget(
      HermesApp(
        connManager: connectionManager,
        appLock: AppLockService(prefs),
        approvalPolicy: ApprovalPolicyService(prefs),
        fontSize: FontSizeService(prefs),
        bridgeManager: BridgeManager(secureStorage, connectionManager),
        sshManager: SshManager(secureStorage, connectionManager),
        sftpTransfers: SftpTransferService(
          SshManager(secureStorage, connectionManager),
          NotificationService(prefs),
        ),
        sshSessions: SshSessionService(
          SshManager(secureStorage, connectionManager),
        ),
        notifications: notifications,
        activeChats: activeChats,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));

    final navigatorContext = tester.element(find.byType(Navigator).first);
    Navigator.of(navigatorContext).push(
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          connection: connection,
          session: withDesktop
              ? _session()
              : _session().copyWith(profile: 'default'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(seconds: 1));
    return notifications;
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> settleRoute(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> pumpUntilVoiceIo(
    WidgetTester tester,
    bool Function() done,
  ) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    expect(
      done(),
      isTrue,
      reason: 'Private library I/O must finish before teardown.',
    );
  }

  Future<LocalVoiceProfile> seedVoice(
    WidgetTester tester, {
    String name = 'Synthetic studio voice',
  }) async {
    return (await tester.runAsync(() async {
      final store = LocalVoiceProfileStore(
        rootProvider: () async => Directory('${support.path}/private-voice'),
      );
      return store.createProfile(
        name: name,
        transcript: 'Private synthetic transcript',
        reference: voiceWav(),
        tuning: const VoiceProfileTuning(),
      );
    }))!;
  }

  Future<void> waitForVoiceText(WidgetTester tester, Finder finder) async {
    await pumpUntilVoiceIo(tester, () => finder.evaluate().isNotEmpty);
    expect(finder, findsOneWidget);
  }

  Future<void> drainVoiceReads(WidgetTester tester) async {
    final app = tester.state<HermesAppState>(find.byType(HermesApp));
    var drained = false;
    unawaited(
      app.voice.localVoiceProfiles
          .listProfiles()
          .whenComplete(() {
            drained = true;
          })
          .catchError((Object _) => const <LocalVoiceProfile>[]),
    );
    await pumpUntilVoiceIo(tester, () => drained);
  }

  if (!manualVoiceOnly) {
    testWidgets('Chat identifies the standard Read Aloud voice beside speed', (
      tester,
    ) async {
      final notifications = await pumpChat(tester);
      final speed = find.byKey(const ValueKey('reply-playback-speed-button'));
      final voice = find.byKey(const ValueKey('chat-read-aloud-voice-button'));
      await tester.ensureVisible(speed);
      await settleRoute(tester);
      expect(speed.hitTestable(), findsOneWidget);
      expect(voice.hitTestable(), findsOneWidget);
      expect(
        find.descendant(of: voice, matching: find.text('Standard voice')),
        findsOneWidget,
      );
      expect(voiceRootReads, 0);
      expect(tester.getTopLeft(speed).dy, tester.getTopLeft(voice).dy);
      expect(notifications.visibleSessionId, 'sess-md-baseline');
      await unmount(tester);
    });
  }
  if (manualVoiceOnly) {
    testWidgets(
      'Chat picker changes the manual default, not the legacy voice',
      (tester) async {
        const manualKey = 'voice_saved_profile_manual_read_aloud_v1';
        final legacy = await seedVoice(tester, name: 'Inherited fixture');
        final prior = await seedVoice(tester, name: 'Manual fixture');
        final next = await seedVoice(tester, name: 'Next manual fixture');
        await pumpChat(
          tester,
          voicePrefs: {
            localVoiceProfileActiveKey: legacy.id,
            manualKey: prior.id,
          },
        );
        final voice = find.byKey(
          const ValueKey('chat-read-aloud-voice-button'),
        );
        Finder label(String name) =>
            find.descendant(of: voice, matching: find.text(name));
        final app = tester.state<HermesAppState>(find.byType(HermesApp));
        final current = _ChatReadAloudEngine();
        final replacement = _ChatReadAloudEngine();
        addTearDown(() {
          for (final engine in [current, replacement]) {
            if (!engine.finish.isCompleted) engine.finish.complete();
          }
        });
        final played = <String>[];
        app.voice.debugVoiceProfileTtsFactory = (id) {
          played.add(id);
          return id == prior.id ? current : replacement;
        };
        app.voice.prepareReadAloudPlayback = () async => true;
        await waitForVoiceText(tester, label(prior.name));
        await tester.ensureVisible(voice);
        await settleRoute(tester);
        await tester.tap(find.byTooltip('Read aloud').hitTestable());
        await settleRoute(tester);
        expect(played, [prior.id]);
        final stops = current.stops;
        final owner = app.voice.readAloud.value.messageKey;

        await tester.tap(voice.hitTestable());
        await settleRoute(tester);
        await waitForVoiceText(tester, find.text(next.name));
        await tester.tap(find.text(next.name).hitTestable());
        await pumpUntilVoiceIo(
          tester,
          () => label(next.name).evaluate().isNotEmpty,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(manualKey), next.id);
        expect(prefs.getString(localVoiceProfileActiveKey), legacy.id);
        expect(app.voice.useLocalProfileForAutoRead, isFalse);
        expect(app.voice.useLocalProfileForLiveVoice, isFalse);
        expect(current.stops, stops);
        expect(app.voice.readAloud.value.messageKey, owner);
        expect(app.voice.readAloud.value.isActive, isTrue);
        expect(played, [prior.id]);

        await tester.tap(find.byTooltip('Pause reading').hitTestable());
        await settleRoute(tester);
        await tester.tap(find.byTooltip('Continue reading').hitTestable());
        await settleRoute(tester);
        expect(played, [prior.id, next.id]);
        await app.voice.stopAndDiscardReadAloud();
        current.finish.complete();
        replacement.finish.complete();

        await tester.tap(voice.hitTestable());
        await settleRoute(tester);
        final inherit = find.text('Use previously configured voice');
        await waitForVoiceText(tester, inherit);
        await tester.tap(inherit.hitTestable());
        await pumpUntilVoiceIo(
          tester,
          () => label(legacy.name).evaluate().isNotEmpty,
        );
        expect(prefs.getString(manualKey), isNull);
        expect(prefs.getString(localVoiceProfileActiveKey), legacy.id);
        await drainVoiceReads(tester);
        await unmount(tester);
        await tester.pump(const Duration(seconds: 1));
      },
    );

    return;
  }

  testWidgets(
    'Chat voice picker rejects a result delivered from under a page',
    (tester) async {
      final profile = await seedVoice(tester);
      final notifications = await pumpChat(
        tester,
        voicePrefs: {
          localVoiceProfileActiveKey: profile.id,
          localVoiceCloneReadAloudKey: true,
        },
      );
      const sessionId = 'sess-md-baseline';
      final voice = find.byKey(const ValueKey('chat-read-aloud-voice-button'));
      final options = find.byKey(
        const ValueKey('chat-read-aloud-voice-options'),
      );
      final active = find.descendant(
        of: voice,
        matching: find.text(profile.name),
      );
      final previous = find.text('Use previous voice');
      await waitForVoiceText(tester, active);
      expect(voiceRootReads, 1);
      expect(find.text(profile.transcript), findsNothing);
      final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
      await tester.ensureVisible(voice);
      await settleRoute(tester);
      await tester.tap(voice.hitTestable());
      await settleRoute(tester);
      await waitForVoiceText(tester, previous);
      expect(options.hitTestable(), findsOneWidget);
      expect(notifications.visibleSessionId, sessionId);
      final picker = ModalRoute.of<({String? profileId, bool manage})>(
        tester.element(options),
      )!;

      Future<void> coverPicker() async {
        unawaited(
          navigator.push<void>(
            MaterialPageRoute<void>(
              builder: (_) =>
                  const Scaffold(body: Text('Covering settings page')),
            ),
          ),
        );
        await settleRoute(tester);
        expect(
          find.text('Covering settings page').hitTestable(),
          findsOneWidget,
        );
        expect(notifications.visibleSessionId, isNull);
      }

      await coverPicker();
      navigator.pop();
      await settleRoute(tester);
      expect(options.hitTestable(), findsOneWidget);
      expect(notifications.visibleSessionId, sessionId);
      await coverPicker();
      navigator.removeRoute(picker, (profileId: null, manage: false));
      // The covering page can be dismissed before the popup's completion
      // continuation runs. A current Chat route alone isn't proof of ownership.
      expect(notifications.visibleSessionId, isNull);
      navigator.pop();
      await settleRoute(tester);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(localVoiceProfileActiveKey), profile.id);
      expect(active.hitTestable(), findsOneWidget);
      expect(notifications.visibleSessionId, sessionId);

      // Manage uses the same Studio; Chat must re-read its selection on return.
      final chat = find.byType(ChatScreen);
      final app = tester.state<HermesAppState>(find.byType(HermesApp));
      final engine = _ChatReadAloudEngine();
      addTearDown(() {
        if (!engine.finish.isCompleted) engine.finish.complete();
      });
      app.voice.debugLocalCloneTtsFactory = () => engine;
      app.voice.prepareReadAloudPlayback = () async => true;
      final speed = find.byKey(const ValueKey('reply-playback-speed-button'));
      final draft = find.descendant(
        of: find.byKey(const ValueKey('composer-input-row')),
        matching: find.byType(TextField),
      );
      await tester.enterText(draft, 'Preserve this draft');
      tester.testTextInput.hide();
      await waitForVoiceText(tester, active);
      await tester.ensureVisible(voice);
      await settleRoute(tester);
      await tester.tap(voice.hitTestable());
      await settleRoute(tester);
      await tester.tap(find.text('Manage voices').hitTestable());
      await settleRoute(tester);
      final page = find.byType(LocalVoiceProfilesScreen);
      expect(
        tester.widget<LocalVoiceProfilesScreen>(page).studio,
        same(app.voice.localVoiceProfiles),
      );
      expect(notifications.visibleSessionId, isNull);

      await tester.binding.setSurfaceSize(const Size(800, 420));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pump();
      final restore = find.descendant(
        of: page,
        matching: find.text('Use previous voice'),
      );
      final libraryScroll = find.descendant(
        of: find.byKey(const ValueKey('voice-profiles-library')),
        matching: find.byType(Scrollable),
      );
      expect(prefs.getString(localVoiceProfileActiveKey), profile.id);
      final automatic = _ChatReadAloudEngine();
      addTearDown(() {
        if (!automatic.finish.isCompleted) automatic.finish.complete();
      });
      app.voice.debugTtsFactory = () => automatic;
      await app.voice.startAutoRead(
        messageKey: 'separate-automatic-reply',
        revision: 'fixture',
        markdown: 'Keep reading this synthetic reply.',
      );
      await settleRoute(tester);
      final read = app.voice.readAloud.value;
      expect(automatic.spoken, ['Keep reading this synthetic reply.']);
      expect(read.isActive, isTrue);
      final stops = automatic.stops;
      final restoreButton = find.ancestor(
        of: restore,
        matching: find.byType(HermesSecondaryButton),
      );
      // The first library read inserts rows above Restore. At compact height
      // this can move a previously visible restore button out of the viewport.
      // Wait for the library-ready New profile row, then scroll to Restore.
      final newProfile = find.descendant(
        of: page,
        matching: find.text('New profile'),
      );
      final scrollState = tester.state<ScrollableState>(libraryScroll);
      await pumpUntilVoiceIo(tester, () {
        if (newProfile.evaluate().isNotEmpty) return true;
        final position = scrollState.position;
        final next = (position.pixels + 120).clamp(
          0.0,
          position.maxScrollExtent,
        );
        position.jumpTo(next > position.pixels ? next : 0);
        return false;
      });
      expect(newProfile, findsOneWidget);
      await tester.scrollUntilVisible(
        restore,
        120,
        scrollable: libraryScroll,
        maxScrolls: 30,
      );
      expect(
        tester.widget<HermesSecondaryButton>(restoreButton).onTap,
        isNotNull,
      );
      await tester.ensureVisible(restore);
      await tester.pump();
      await tester.tap(restore.hitTestable());
      await pumpUntilVoiceIo(
        tester,
        () => prefs.getString(localVoiceProfileActiveKey) == null,
      );
      expect(prefs.getString(localVoiceProfileActiveKey), isNull);
      expect(
        automatic.stops,
        stops,
        reason: 'Selecting a voice must not stop a read in progress.',
      );
      expect(app.voice.readAloud.value.isActive, isTrue);
      expect(app.voice.readAloud.value.messageKey, read.messageKey);
      automatic.finish.complete();
      await settleRoute(tester);
      await tester.binding.handlePopRoute();
      await settleRoute(tester);
      expect(page, findsNothing);
      await tester.binding.setSurfaceSize(null);
      await tester.pump();
      expect(chat, findsOneWidget);
      expect(notifications.visibleSessionId, 'sess-md-baseline');

      final routeLabel = find.text('Previous on-device voice');
      expect(find.descendant(of: voice, matching: routeLabel), findsOneWidget);
      expect(
        find.descendant(of: speed, matching: find.text('1×')),
        findsOneWidget,
      );
      await tester.ensureVisible(voice);
      await settleRoute(tester);
      expect(voice.hitTestable(), findsOneWidget);
      await tester.tap(voice.hitTestable());
      await settleRoute(tester);
      await waitForVoiceText(
        tester,
        find.descendant(of: options, matching: routeLabel),
      );
      expect(find.text('Use previous voice'), findsNothing);
      await tester.binding.handlePopRoute();
      await settleRoute(tester);

      expect(
        tester.widget<TextField>(draft).controller!.text,
        'Preserve this draft',
      );
      expect(engine.spoken, isEmpty);
      await tester.tap(find.byTooltip('Read aloud').hitTestable());
      await settleRoute(tester);
      expect(engine.spoken, isNotEmpty);
      await tester.tap(find.byTooltip('Pause reading').hitTestable());
      await settleRoute(tester);
      expect(engine.stops, greaterThan(0));
      engine.finish.complete();
      await drainVoiceReads(tester);
      await unmount(tester);
    },
  );

  testWidgets('playback speed picker preserves foreground chat ownership', (
    tester,
  ) async {
    final notifications = await pumpChat(tester);
    const sessionId = 'sess-md-baseline';
    expect(notifications.visibleSessionId, sessionId);
    final control = find.byKey(const ValueKey('reply-playback-speed-button'));
    final options = find.byKey(const ValueKey('reply-playback-speed-options'));
    final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
    await tester.ensureVisible(control);
    await settleRoute(tester);
    await tester.tap(control.hitTestable());
    await settleRoute(tester);
    expect(options.hitTestable(), findsOneWidget);
    expect(notifications.visibleSessionId, sessionId);
    await tester.binding.handlePopRoute();
    await settleRoute(tester);
    expect(options, findsNothing);
    expect(notifications.visibleSessionId, sessionId);
    expect(
      find.descendant(of: control, matching: find.text('1×')),
      findsOneWidget,
    );

    await tester.tap(control.hitTestable());
    await settleRoute(tester);
    expect(options.hitTestable(), findsOneWidget);
    expect(notifications.visibleSessionId, sessionId);
    final choice = find.descendant(of: options, matching: find.text('1.5×'));
    await tester.tap(choice.hitTestable());
    await settleRoute(tester);
    expect(options, findsNothing);
    expect(notifications.visibleSessionId, sessionId);
    expect(
      find.descendant(of: control, matching: find.text('1.5×')),
      findsOneWidget,
    );

    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Another page')),
        ),
      ),
    );
    await settleRoute(tester);
    expect(find.text('Another page').hitTestable(), findsOneWidget);
    expect(notifications.visibleSessionId, isNull);
    navigator.pop();
    await settleRoute(tester);
    expect(notifications.visibleSessionId, sessionId);
    await unmount(tester);
  });

  testWidgets('a page pushed over the open speed picker takes ownership', (
    tester,
  ) async {
    final notifications = await pumpChat(tester);
    const sessionId = 'sess-md-baseline';
    final control = find.byKey(const ValueKey('reply-playback-speed-button'));
    final options = find.byKey(const ValueKey('reply-playback-speed-options'));
    final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
    await tester.ensureVisible(control);
    await settleRoute(tester);
    await tester.tap(control.hitTestable());
    await settleRoute(tester);
    expect(options.hitTestable(), findsOneWidget);
    expect(notifications.visibleSessionId, sessionId);
    final picker = ModalRoute.of<ReplyPlaybackSpeed>(tester.element(options))!;

    Future<void> coverPicker() async {
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Another page')),
          ),
        ),
      );
      await settleRoute(tester);
      expect(find.text('Another page').hitTestable(), findsOneWidget);
      expect(notifications.visibleSessionId, isNull);
    }

    await coverPicker();
    navigator.pop();
    await settleRoute(tester);
    expect(options.hitTestable(), findsOneWidget);
    expect(notifications.visibleSessionId, sessionId);

    await coverPicker();
    navigator.removeRoute(picker, ReplyPlaybackSpeed.doubleSpeed);
    await settleRoute(tester);
    expect(notifications.visibleSessionId, isNull);
    navigator.pop();
    await settleRoute(tester);
    expect(options, findsNothing);
    expect(notifications.visibleSessionId, sessionId);
    expect(
      find.descendant(of: control, matching: find.text('1×')),
      findsOneWidget,
    );
    await unmount(tester);
  });

  HermesThemeColors colorsOf(WidgetTester tester) =>
      Theme.of(tester.element(find.byType(ChatScreen))).hermes;

  testWidgets('REST-only chat explains history authorization without a GET', (
    tester,
  ) async {
    final requests = <http.Request>[];
    final api = _safeApi((request) async {
      if (!request.url.path.endsWith('/activity')) {
        return http.Response('', 404);
      }
      requests.add(request);
      return http.Response(
        jsonEncode({
          'events': [
            {
              'id': 'a',
              'seq': 1,
              'kind': 'tool.complete',
              'recorded_at': 123.0,
              'metadata': {'status': 'unknown', 'output': 'PRIVATE'},
            },
          ],
          'coverage': 'recorded_only',
          'truncated': false,
          'has_more': false,
        }),
        200,
      );
    });
    addTearDown(api.close);
    await pumpChat(tester, api: api, withDesktop: false);
    expect(requests, isEmpty);
    expect(find.text('Activity history'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('chat-control-trigger')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(requests, isEmpty);
    await tester.tap(find.text('Activity history'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(requests, isEmpty);
    expect(
      find.text(
        'Activity history requires an authorized Dashboard connection.',
      ),
      findsOneWidget,
    );
    expect(find.text('Tool ended · Outcome unknown'), findsNothing);
    expect(find.text('PRIVATE'), findsNothing);
    await unmount(tester);
  });

  testWidgets('T101 baseline: Markdown del asistente en el chat principal', (
    tester,
  ) async {
    await pumpChat(tester);
    final colors = colorsOf(tester);

    // Encabezado compacto (h2 = 16.5, w700, textPrimary).
    final heading = _spanContaining(tester, 'Resumen del despliegue');
    expect(heading, isNotNull);
    final headingStyle = _leafStyle(heading!, 'Resumen del despliegue')!;
    expect(headingStyle.fontSize, 16.5);
    expect(headingStyle.fontWeight, FontWeight.w700);
    expect(headingStyle.color, colors.textPrimary);

    // Párrafo 15/1.5 con código inline monoespaciado y enlace en secondary.
    final paragraph = _spanContaining(tester, 'quedó listo')!;
    final prose = _leafStyle(paragraph, 'quedó listo')!;
    expect(prose.fontSize, 15);
    expect(prose.height, 1.5);
    final inlineCode = _leafStyle(paragraph, 'hermes-gateway')!;
    expect(inlineCode.fontFamily, 'monospace');
    expect(inlineCode.fontSize, 13);
    final link = _leafStyle(paragraph, 'guía oficial')!;
    expect(link.color, colors.secondary);
    expect(link.decoration, TextDecoration.underline);

    // Listas ordenada y con viñetas.
    expect(find.text('1.'), findsOneWidget);
    expect(find.text('2.'), findsOneWidget);
    expect(find.text('•'), findsNWidgets(2));
    expect(_spanContaining(tester, 'Preparar el entorno'), isNotNull);
    expect(_spanContaining(tester, 'viñeta dos'), isNotNull);

    // Bloque de código con cabecera de lenguaje y botón copiar.
    expect(find.text('bash'), findsOneWidget);
    expect(_spanContaining(tester, 'echo "hola"'), isNotNull);

    // Tabla con el render propio.
    expect(find.byType(MarkdownTable), findsOneWidget);
    // Las celdas de la tabla son el único Markdown seleccionable propio.
    expect(_selectableContains(tester, 'modo'), isTrue);
    expect(_selectableContains(tester, 'local'), isTrue);

    // Marco del mensaje: nombre en acento, acción copiar y selección parcial
    // vía región estable (sin SelectableText).
    final name = tester.widget<Text>(
      find.byKey(const ValueKey('assistant-header-name')),
    );
    expect(name.style?.color, colors.accent);
    expect(find.byType(ChatMessageSelectionArea), findsWidgets);
    expect(_selectableContains(tester, 'quedó listo'), isFalse);
    expect(_selectableContains(tester, 'Resumen del despliegue'), isFalse);

    await unmount(tester);
  });

  testWidgets('T101 baseline: burbuja del usuario en el chat principal', (
    tester,
  ) async {
    await pumpChat(tester);
    final userSpan = _spanContaining(tester, _userText);
    expect(userSpan, isNotNull);
    final userStyle = _leafStyle(userSpan!, _userText)!;
    expect(userStyle.color, colorsOf(tester).textPrimary);

    // La burbuja queda hacia el borde final, a la derecha del asistente.
    final userRect = tester.getRect(find.textContaining(_userText).first);
    final assistantRect = tester.getRect(
      find.byKey(const ValueKey('assistant-header-name')),
    );
    expect(userRect.left, greaterThan(assistantRect.left));

    await unmount(tester);
  });

  testWidgets('T101 baseline: composer del chat principal', (tester) async {
    await pumpChat(tester);
    expect(find.byKey(const ValueKey('chat-composer-host')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-input-row')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-add')), findsOneWidget);
    expect(find.byKey(const ValueKey('mic')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('composer-primary-action-switcher')),
      findsOneWidget,
    );
    final fieldFinder = find.descendant(
      of: find.byKey(const ValueKey('composer-input-row')),
      matching: find.byType(TextField),
    );
    final field = tester.widget<TextField>(fieldFinder);
    expect(field.minLines, 1);
    expect(field.maxLines, 4);
    final before = tester
        .getSize(find.byKey(const ValueKey('composer-input-row')))
        .height;
    await tester.enterText(fieldFinder, 'línea uno\nlínea dos\nlínea tres');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final after = tester
        .getSize(find.byKey(const ValueKey('composer-input-row')))
        .height;
    expect(after, greaterThan(before));
    expect(find.byKey(const ValueKey('send')), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('T101 baseline: golden del chat principal', (tester) async {
    await pumpChat(tester);
    final chat = find.byType(ChatScreen);
    expect(Localizations.localeOf(tester.element(chat)), const Locale('en'));
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration?.hintText,
      'Ask Hermes…',
    );
    // Fixture messages (including the Spanish Markdown) are not UI copy.
    expect(_spanContaining(tester, 'Resumen del despliegue'), isNotNull);
    final speed = find.byKey(const ValueKey('reply-playback-speed-button'));
    expect(speed.hitTestable(), findsOneWidget);
    expect(
      find.descendant(of: speed, matching: find.text('1×')),
      findsOneWidget,
    );
    await expectLater(
      chat,
      matchesGoldenFile('goldens/main_chat_baseline.png'),
    );
    await unmount(tester);
  });
}
