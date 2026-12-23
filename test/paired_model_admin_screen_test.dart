import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/paired_server_admin_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/pairing_save_journal.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _versioned = '/Hermes/api/admin/v1/model/default';
const _catalog = '/Hermes/api/model/options';
const _unavailable =
    'This Hermes endpoint does not provide a safe configured default-model read.';
const _viewOnly =
    'Hermes did not provide a validator for changes. This setting is view-only.';

void main() {
  for (final outcome in [
    'cancel',
    'warning-cancel',
    'confirmed',
    'direct',
    'read-only',
    'read-only-unavailable',
    'read-only-without-validator',
    'old-server',
    'old-server-method',
    'server-error',
    'invalid-json',
    'invalid-pair',
    'missing-revision',
    'weak-validator',
    'multiple-validators',
    'versioned-unauthorized',
    'versioned-forbidden',
    'refresh-forbidden',
    'switch-during-read',
    'profile-replaced',
    'principal-changed',
    'mount-edited',
    'unauthorized-no-replay',
    'conflict-no-replay',
    'downgrade-no-replay',
    'downgrade-before-catalog',
    'weak-before-catalog',
    'downgrade-before-write',
    'downgrade-before-warning-retry',
    'lost-reply-no-replay',
    'mismatched-readback',
    'unchanged-readback-revision',
    'unavailable-readback',
    'weak-readback',
  ]) {
    testWidgets('configured default model: $outcome', (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      addTearDown(manager.dispose);
      final saved = SavedConnection(
        id: 'model-widget-$outcome',
        label: 'Lab',
        host: 'chat.invalid',
        port: 8642,
        apiKey: 'unused-fixture-key',
        dashboardUrl: 'https://fixture.invalid/Hermes',
        dashboardAuthMode: AuthMode.sessionToken,
        readOnly: outcome.startsWith('read-only'),
      );
      await manager.savePairing(
        PairingSave(
          connection: saved,
          dashboardToken: 'fixture-admin',
          activate: false,
        ),
      );
      final posted = <Object?>[];
      final modelCalls = <String>[];
      addTearDown(
        () => expect(
          modelCalls,
          everyElement(
            isIn(['GET $_versioned', 'GET $_catalog', 'POST $_versioned']),
          ),
        ),
      );
      var versionedReads = 0;
      var catalogReads = 0;
      void expectModelCalls(List<String> calls) => expect(modelCalls, calls);
      var model = 'fixture-old';
      var owner = 'owner';
      var profilePath = '/profiles/default';
      var replacedProfile = false;
      final finishReadback = Completer<void>();
      final finishFirstModel = Completer<void>();
      final finishSwitchRoster = Completer<void>();
      final switchCalls = <String>[];
      var holdNextRoster = false;
      var switchRosterHeld = false;
      final profile = outcome == 'direct' ? 'work' : 'default';
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: Strings.localizationsDelegates,
          supportedLocales: Strings.supportedLocales,
          home: PairedServerAdminScreen(
            connectionId: saved.id,
            connManager: manager,
            createClient: (connection) => DashboardClient.pairedAdministration(
              connection,
              httpClientOverride: MockClient((request) async {
                expect(request.url.host, 'fixture.invalid');
                expect(
                  request.headers['x-hermes-session-token'],
                  'fixture-admin',
                );
                final route = request.url.path;
                if (outcome == 'switch-during-read') {
                  switchCalls.add('${request.method} $route');
                }
                if (route.contains('/model/')) {
                  modelCalls.add('${request.method} $route');
                  if (outcome != 'switch-during-read') {
                    expect(request.url.queryParameters['profile'], profile);
                  }
                  expect(request.followRedirects, isFalse);
                }
                Object response;
                switch ((request.method, route)) {
                  case ('GET', '/Hermes/api/auth/me'):
                    response = {'user_id': owner, 'provider': 'basic'};
                  case ('GET', '/Hermes/api/profiles'):
                    if (holdNextRoster) {
                      holdNextRoster = false;
                      switchRosterHeld = true;
                      await finishSwitchRoster.future;
                    }
                    response = {
                      'profiles': [
                        {'name': profile, 'path': profilePath},
                        if (outcome == 'switch-during-read')
                          {'name': 'work', 'path': '/profiles/work'},
                      ],
                    };
                  case ('GET', '/Hermes/api/tools/toolsets'):
                    response = [];
                  case ('GET', '/Hermes/api/model/auxiliary'):
                    response = {
                      'tasks': [],
                      'main': {
                        'model': 'fixture-old',
                        'provider': 'fixture',
                        // A legacy route's claimed validator is not capability.
                        'revision': '"fixture-conditional-fixture-old"',
                      },
                    };
                  case ('GET', _versioned):
                    versionedReads++;
                    if (outcome == 'switch-during-read') {
                      final target = versionedReads == 1 ? profile : 'work';
                      expect(request.url.queryParameters, {'profile': target});
                      if (versionedReads == 1) await finishFirstModel.future;
                      response = {
                        'main': {
                          'model': '$target-model',
                          'provider': 'fixture',
                          'revision': '"$target-revision"',
                        },
                      };
                      break;
                    }
                    expect(request.url.queryParameters, {'profile': profile});
                    final status = switch (outcome) {
                      'old-server' || 'read-only-unavailable' => 404,
                      'old-server-method' => 405,
                      'server-error' => 503,
                      'versioned-unauthorized' => 401,
                      'versioned-forbidden' => 403,
                      'refresh-forbidden' when versionedReads > 1 => 403,
                      'downgrade-before-catalog' when versionedReads > 1 => 404,
                      'downgrade-before-write' when versionedReads > 2 => 503,
                      'downgrade-before-warning-retry' when posted.isNotEmpty =>
                        404,
                      _ => 200,
                    };
                    if (status != 200) {
                      return http.Response('{"detail":"fixture"}', status);
                    }
                    if (outcome == 'invalid-json') {
                      return http.Response(
                        '<html>not an API document</html>',
                        200,
                      );
                    }
                    if (outcome == 'profile-replaced' && posted.length == 1) {
                      profilePath = '/replacement/default';
                      replacedProfile = true;
                    }
                    if (model == 'fixture-new') await finishReadback.future;
                    if (outcome == 'unavailable-readback' &&
                        model == 'fixture-new') {
                      return http.Response('{"detail":"Not Found"}', 404);
                    }
                    final revision = switch (outcome) {
                      'missing-revision' ||
                      'read-only-without-validator' => null,
                      'weak-validator' => 'W/"weak"',
                      'weak-before-catalog' when versionedReads > 1 =>
                        'W/"weak"',
                      'weak-readback' when model == 'fixture-new' => 'W/"weak"',
                      'multiple-validators' => '"one", "two"',
                      'unchanged-readback-revision' =>
                        '"fixture-conditional-fixture-old"',
                      _ => '"fixture-conditional-$model"',
                    };
                    final viewOnly =
                        model == 'fixture-old' &&
                        (revision == null ||
                            revision.startsWith('W/') ||
                            revision.contains(','));
                    response = {
                      'main': {
                        'model': outcome == 'invalid-pair'
                            ? 123
                            : viewOnly
                            ? 'fixture-view-only'
                            : model,
                        'revision': ?revision,
                        'provider':
                            outcome == 'mismatched-readback' &&
                                model == 'fixture-new'
                            ? 'different-provider'
                            : 'fixture',
                      },
                    };
                  case ('GET', _catalog):
                    catalogReads++;
                    expect(request.url.queryParameters, {
                      'profile': profile,
                      'explicit_only': 'true',
                    });
                    response = {
                      'model': model,
                      'provider': 'fixture',
                      'providers': [
                        {
                          'slug': 'fixture',
                          'name': 'Fixture provider',
                          'authenticated': true,
                          'models': ['fixture-old', 'fixture-new'],
                        },
                        {
                          'slug': 'disallowed',
                          'authenticated': false,
                          'models': ['unavailable'],
                        },
                      ],
                    };
                  case ('POST', '/Hermes/api/model/set'):
                    return http.Response('{"ok":true}', 200);
                  case ('POST', _versioned):
                    expect(request.url.queryParameters, {'profile': profile});
                    expect(
                      request.headers['if-match'],
                      '"fixture-conditional-fixture-old"',
                    );
                    final body = jsonDecode(request.body) as Map;
                    posted.add(body);
                    expect(body, {
                      'scope': 'main',
                      'provider': 'fixture',
                      'model': 'fixture-new',
                      'accept_no_pricing': posted.length == 2,
                    });
                    if (outcome == 'unauthorized-no-replay') {
                      return http.Response('{"detail":"unauthorized"}', 401);
                    }
                    if (outcome == 'conflict-no-replay') {
                      return http.Response('{"detail":"stale target"}', 412);
                    }
                    if (outcome == 'downgrade-no-replay') {
                      return http.Response('{"detail":"Not Found"}', 404);
                    }
                    if (outcome == 'lost-reply-no-replay') {
                      throw http.ClientException('response was lost');
                    }
                    if (posted.length == 1 && outcome != 'direct') {
                      response = {
                        'ok': false,
                        'scope': 'main',
                        'provider': 'fixture',
                        'model': 'fixture-new',
                        'confirm_required': true,
                        'confirm_message': 'This model has an additional cost.',
                      };
                    } else {
                      model = 'fixture-new';
                      response = {
                        'ok': true,
                        'scope': 'main',
                        'provider': 'fixture',
                        'model': 'fixture-new',
                      };
                    }
                  default:
                    throw StateError('Unexpected $route');
                }
                return http.Response(jsonEncode(response), 200);
              }),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select a profile'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(profile).last);
      if (outcome == 'switch-during-read') {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expectModelCalls(['GET $_versioned']);
        await tester.tap(find.text(profile).first.hitTestable());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        holdNextRoster = true;
        await tester.tap(find.text('work').hitTestable());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(switchRosterHeld, isTrue);
        final callsBeforeLateReply = [...switchCalls];
        finishFirstModel.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('fixture / default-model'), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        expect(switchCalls, callsBeforeLateReply);
        expectModelCalls(['GET $_versioned']);
        finishSwitchRoster.complete();
        await tester.pumpAndSettle();
        expect(find.text('fixture / default-model'), findsNothing);
        expect(find.text('fixture / work-model'), findsOneWidget);
        expectModelCalls(['GET $_versioned', 'GET $_versioned']);
        expect(posted, isEmpty);
        return;
      }
      await tester.pumpAndSettle();
      expect(find.text('Configured default model'), findsOneWidget);
      expect(versionedReads, 1);
      expectModelCalls(['GET $_versioned']);
      if (saved.readOnly) {
        expect(find.text('Read-only is on for this device.'), findsOneWidget);
      }
      if (outcome.startsWith('versioned-')) {
        expect(
          find.text(
            outcome == 'versioned-unauthorized'
                ? 'Hermes did not accept the saved sign-in.'
                : 'Hermes denied access to this model control.',
          ),
          findsOneWidget,
        );
        expect(catalogReads, 0);
        expect(posted, isEmpty);
        expect(find.text('Choose model'), findsNothing);
        return;
      }
      if (const {
        'old-server',
        'old-server-method',
        'server-error',
        'invalid-json',
        'invalid-pair',
        'read-only-unavailable',
      }.contains(outcome)) {
        expect(find.text(_unavailable), findsOneWidget);
        expect(find.text(_viewOnly), findsNothing);
        expect(find.text('fixture / fixture-old'), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        return;
      }
      if (const {
        'missing-revision',
        'weak-validator',
        'multiple-validators',
        'read-only-without-validator',
      }.contains(outcome)) {
        expect(find.text('fixture / fixture-view-only'), findsOneWidget);
        expect(find.text(_viewOnly), findsOneWidget);
        expect(find.text(_unavailable), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        await tester.tap(find.text('Refresh configured model').hitTestable());
        await tester.pumpAndSettle();
        expectModelCalls(['GET $_versioned', 'GET $_versioned']);
        expect(find.text('fixture / fixture-view-only'), findsOneWidget);
        expect(find.text('Choose model'), findsNothing);
        return;
      }
      expect(find.text('fixture / fixture-old'), findsOneWidget);
      expect(catalogReads, 0);
      if (outcome == 'refresh-forbidden') {
        await tester.tap(find.text('Refresh configured model').hitTestable());
        await tester.pumpAndSettle();
        expect(
          find.text('Hermes denied access to this model control.'),
          findsOneWidget,
        );
        expect(find.text('fixture / fixture-old'), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        expectModelCalls(['GET $_versioned', 'GET $_versioned']);
        expect(catalogReads, 0);
        expect(posted, isEmpty);
        return;
      }
      if (outcome == 'read-only') {
        expect(find.text(_viewOnly), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        expect(posted, isEmpty);
        return;
      }
      await tester.tap(find.text('Choose model').hitTestable());
      await tester.pumpAndSettle();
      if (outcome == 'downgrade-before-catalog' ||
          outcome == 'weak-before-catalog') {
        expectModelCalls(['GET $_versioned', 'GET $_versioned']);
        expect(
          find.text(
            outcome == 'weak-before-catalog' ? _viewOnly : _unavailable,
          ),
          findsOneWidget,
        );
        expect(find.text('fixture / fixture-old'), findsNothing);
        expect(
          find.text('fixture / fixture-view-only'),
          outcome == 'weak-before-catalog' ? findsOneWidget : findsNothing,
        );
        expect(find.text('Choose model'), findsNothing);
        return;
      }
      expectModelCalls(['GET $_versioned', 'GET $_versioned', 'GET $_catalog']);
      expect(find.text('disallowed'), findsNothing);
      await tester.tap(find.text('Fixture provider').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('fixture-new').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Change the default model?'), findsOneWidget);
      expect(posted, isEmpty);
      if (outcome == 'cancel') {
        await tester.tap(find.text('Cancel').hitTestable());
        await tester.pumpAndSettle();
        expect(posted, isEmpty);
        return;
      }
      await tester.tap(find.text('Apply').hitTestable());
      if (outcome == 'direct') {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(posted, hasLength(1));
        expect(find.text('Hermes confirmed the default model.'), findsNothing);
        finishReadback.complete();
        await tester.pumpAndSettle();
        expect(
          find.text('Hermes confirmed the default model.'),
          findsOneWidget,
        );
        expect(find.text('fixture / fixture-new'), findsOneWidget);
        expectModelCalls([
          'GET $_versioned',
          'GET $_versioned',
          'GET $_catalog',
          'GET $_versioned',
          'POST $_versioned',
          'GET $_versioned',
        ]);
        return;
      }
      await tester.pumpAndSettle();
      if (outcome == 'downgrade-before-write') {
        expectModelCalls([
          'GET $_versioned',
          'GET $_versioned',
          'GET $_catalog',
          'GET $_versioned',
        ]);
        expect(find.text(_unavailable), findsOneWidget);
        expect(find.text('fixture / fixture-old'), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        return;
      }
      if (outcome.endsWith('-no-replay')) {
        expect(posted, hasLength(1));
        if (outcome == 'conflict-no-replay') {
          expect(
            find.text(
              'The server profile or model changed. Refresh before trying again.',
            ),
            findsOneWidget,
          );
        }
        expect(find.text('Hermes confirmed the default model.'), findsNothing);
        expect(find.text('Choose model'), findsNothing);
        expect(
          find.text('Refresh configured model').hitTestable(),
          findsOneWidget,
        );
        return;
      }
      expect(
        find.textContaining('This model has an additional cost.'),
        findsOneWidget,
      );
      expect(posted, hasLength(1));
      if (outcome == 'warning-cancel') {
        await tester.tap(find.text('Cancel').hitTestable());
        await tester.pumpAndSettle();
        expect(posted, hasLength(1));
        expect(find.text('fixture / fixture-old'), findsOneWidget);
        return;
      }
      if (outcome == 'principal-changed') owner = 'replacement';
      if (outcome == 'mount-edited') {
        await manager.savePairing(
          PairingSave(
            connection: saved.copyWith(
              dashboardUrl: 'https://fixture.invalid/Other',
              apiKey: '',
            ),
            activate: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            'This pairing changed. Reopen Server controls from Instances.',
          ),
          findsOneWidget,
        );
      }
      await tester.tap(find.text('Confirm model change').hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      if (const {
        'profile-replaced',
        'principal-changed',
        'mount-edited',
        'downgrade-before-warning-retry',
      }.contains(outcome)) {
        if (outcome == 'profile-replaced') expect(replacedProfile, isTrue);
        if (outcome == 'downgrade-before-warning-retry') {
          expectModelCalls([
            'GET $_versioned',
            'GET $_versioned',
            'GET $_catalog',
            'GET $_versioned',
            'POST $_versioned',
            'GET $_versioned',
          ]);
          expect(find.text(_unavailable), findsOneWidget);
          expect(find.text('fixture / fixture-old'), findsNothing);
          expect(find.text('Choose model'), findsNothing);
        }
        expect(posted, hasLength(1));
        expect(find.text('Hermes confirmed the default model.'), findsNothing);
        return;
      }
      expect(posted, hasLength(2));
      expect(find.text('Hermes confirmed the default model.'), findsNothing);
      finishReadback.complete();
      await tester.pumpAndSettle();
      expectModelCalls([
        'GET $_versioned',
        'GET $_versioned',
        'GET $_catalog',
        'GET $_versioned',
        'POST $_versioned',
        'GET $_versioned',
        'POST $_versioned',
        'GET $_versioned',
      ]);
      if (const {
        'mismatched-readback',
        'unchanged-readback-revision',
        'unavailable-readback',
        'weak-readback',
      }.contains(outcome)) {
        expect(find.text('Hermes confirmed the default model.'), findsNothing);
        expect(
          find.textContaining('Could not confirm the model change.'),
          findsOneWidget,
        );
        expect(find.text('Choose model'), findsNothing);
        return;
      }
      expect(find.text('Hermes confirmed the default model.'), findsOneWidget);
      expect(find.text('fixture / fixture-new'), findsOneWidget);
    });
  }
}
