import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/assistant_http_client.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/byok_config.dart';
import 'package:toodoo/src/domain/hosted_proxy_config.dart';
import 'package:toodoo/src/domain/reminder.dart';

import 'seam1_one_shot_reminder_test.dart';

class _CapturedProxyCall {
  const _CapturedProxyCall({
    required this.uri,
    required this.headers,
    required this.body,
  });

  final Uri uri;
  final Map<String, String> headers;
  final Map<String, Object?> body;
}

class _FakeProxyHttpClient implements AssistantHttpClient {
  final List<_CapturedProxyCall> calls = [];
  final List<AssistantHttpResponse> queuedResponses = [];
  AssistantHttpResponse Function(_CapturedProxyCall call)? responder;

  @override
  Future<AssistantHttpResponse> postJson({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final call = _CapturedProxyCall(
      uri: uri,
      headers: Map<String, String>.from(headers),
      body: jsonDecode(jsonEncode(body)) as Map<String, Object?>,
    );
    calls.add(call);
    if (queuedResponses.isNotEmpty) {
      return queuedResponses.removeAt(0);
    }
    return responder!(call);
  }
}

class _FakePlayIntegrityProvider implements PlayIntegrityAttestationProvider {
  int counter = 0;
  final List<String> seenHashes = [];

  @override
  Future<String?> fetchAttestationToken({required String requestHash}) async {
    seenHashes.add(requestHash);
    counter += 1;
    return 'integrity-jwt-$counter-$requestHash';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ProxyQuotaStatus parses header-only and body-only telemetry independently and computes standard SHA-256 digest', () {
    // Standard SHA-256 test vector for "abc".
    expect(
      computeProxyRequestDigest('abc'),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );

    final headerOnly = ProxyQuotaStatus.fromHttpResponse(
      statusCode: 200,
      headers: const {'X-Quota-Remaining': '4', 'X-Quota-Limit': '12'},
      decodedBody: const {
        'intent': {'action': 'query_reminders'},
      },
    );
    expect(headerOnly.remaining, 4);
    expect(headerOnly.limit, 12);
    expect(headerOnly.isExhausted, isFalse);

    final bodyOnly = ProxyQuotaStatus.fromHttpResponse(
      statusCode: 200,
      headers: const {},
      decodedBody: const {
        'quota_remaining': 0,
        'quota_limit': 10,
        'reset_at': '2026-12-01T08:30:00Z',
      },
    );
    expect(bodyOnly.remaining, 0);
    expect(bodyOnly.limit, 10);
    expect(bodyOnly.isExhausted, isTrue);
    expect(bodyOnly.resetAt, isNotNull);
    expect(bodyOnly.describeLabel(), contains('Resets'));
  });

  testWidgets(
    'Phase-1 disabled hosted proxy makes zero HTTP calls on Preview/Refine and guides to Quick-Parser, +, or BYOK Settings',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final bridge = RecordingPlatformBridge();
      final fakeHttp = _FakeProxyHttpClient();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: FakeClock(DateTime(2026, 11, 30, 10, 0)),
        platformBridge: bridge,
        assistantHttpClient: fakeHttp,
      );
      addTearDown(() async {
        coordinator.dispose();
        await db.close();
      });
      await coordinator.initialize();

      expect(coordinator.hostedProxyConfig.enabled, isFalse);

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();

      // Unmatched Preview AND Refine with AI both make ZERO HTTP requests and guide to + / BYOK Settings.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'plan my weekend chores',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(fakeHttp.calls, isEmpty);
      expect(find.byKey(const Key('assistant_status_note')), findsOneWidget);
      expect(find.textContaining('BYOK'), findsWidgets);

      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(fakeHttp.calls, isEmpty);

      // Deterministic Quick-Parser shortcut still works seamlessly offline.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'pay fees in 20m',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(find.text('Pay fees'), findsOneWidget);
      expect(fakeHttp.calls, isEmpty);
    },
  );

  testWidgets(
    'Active hosted proxy retries with fresh Play Integrity digest, supports 200+quota_remaining:0 top-level action, short-circuits exhausted repeats, and clears on disable',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final bridge = RecordingPlatformBridge();
      final fakeHttp = _FakeProxyHttpClient();
      final integrity = _FakePlayIntegrityProvider();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: FakeClock(DateTime(2026, 11, 30, 10, 0)),
        platformBridge: bridge,
        assistantHttpClient: fakeHttp,
        hostedProxyConfig: const HostedProxyConfig(
          enabled: true,
          endpointUrl: 'https://proxy.toodoo.app/v1/assistant',
          installToken: 'install-tok-999',
        ),
        playIntegrityProvider: integrity,
      );
      addTearDown(() async {
        coordinator.dispose();
        await db.close();
      });
      await coordinator.initialize();

      // Seed private Reminder whose title/notes must never enter proxy payloads.
      await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Private Visa Interview',
          notes: 'Passport pin 4433',
          triggerAt: DateTime(2026, 12, 5, 9, 0),
        ),
      );

      // 1. Malformed 1st response triggers schema retry with distinct fresh SHA-256 Play Integrity hash & quota telemetry.
      fakeHttp.queuedResponses.addAll([
        AssistantHttpResponse(
          statusCode: 200,
          headers: const {'X-Quota-Remaining': '8', 'X-Quota-Limit': '10'},
          body: jsonEncode({'not_intent': 'broken'}),
        ),
        AssistantHttpResponse(
          statusCode: 200,
          headers: const {'X-Quota-Remaining': '7', 'X-Quota-Limit': '10'},
          body: jsonEncode({
            'quota_remaining': 7,
            'quota_limit': 10,
            'reset_at': '2026-12-01T08:00:00Z',
            'intent': {
              'action': 'create_reminder',
              'title': 'Water succulents',
              'kind': 'countdown',
              'delay_minutes': 30,
            },
          }),
        ),
      ]);

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'remind me water succulents after half an hour',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();

      // Retry occurred with 2 distinct Play Integrity hashes bound to attempt #1 & #2 payloads.
      expect(fakeHttp.calls.length, 2);
      expect(integrity.seenHashes.length, 2);
      expect(integrity.seenHashes[0] != integrity.seenHashes[1], isTrue);
      expect(
        fakeHttp.calls[1].headers['X-Play-Integrity-Token'],
        'integrity-jwt-2-${integrity.seenHashes[1]}',
      );
      final req = fakeHttp.calls[0];
      expect(req.uri.toString(), 'https://proxy.toodoo.app/v1/assistant');
      expect(req.body.keys.toSet(), {
        'prompt',
        'conversation_history',
        'context_summary',
        'client_timestamp',
        'install_token',
      });
      final bodyText = jsonEncode(req.body);
      expect(bodyText.contains('Private Visa Interview'), isFalse);
      expect(bodyText.contains('Passport pin 4433'), isFalse);

      // Quota badge surfaces 7/10 + Resets timestamp cleanly.
      expect(
        find.byKey(const Key('assistant_proxy_quota_badge')),
        findsOneWidget,
      );
      expect(find.textContaining('7/10'), findsOneWidget);
      expect(find.textContaining('Resets'), findsOneWidget);
      expect(find.text('Water succulents'), findsOneWidget);

      await tester.tap(find.byKey(const Key('confirmation_cancel_button')));
      await tester.pumpAndSettle();

      // 2. Final quota unit (HTTP 200 + top-level 'action' + quota_remaining: 0) succeeds and shows 0/10 exhausted!
      fakeHttp.queuedResponses.add(
        AssistantHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'quota_remaining': 0,
            'quota_limit': 10,
            'reset_at': '2026-12-01T08:00:00Z',
            'action': 'create_reminder',
            'title': 'Last free AI draft',
            'kind': 'countdown',
            'delay_minutes': 10,
          }),
        ),
      );
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'final free reminder request',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(find.text('Last free AI draft'), findsOneWidget);
      expect(find.textContaining('0/10'), findsOneWidget);

      await tester.tap(find.byKey(const Key('confirmation_cancel_button')));
      await tester.pumpAndSettle();

      // 3. Subsequent prompt while still before reset_at skips HTTP & Play Integrity locally!
      final callsBeforeExhaustedRepeat = fakeHttp.calls.length;
      final hashesBeforeExhaustedRepeat = integrity.seenHashes.length;
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(fakeHttp.calls.length, callsBeforeExhaustedRepeat);
      expect(integrity.seenHashes.length, hashesBeforeExhaustedRepeat);
      expect(find.byKey(const Key('assistant_status_note')), findsOneWidget);
      expect(find.textContaining('BYOK'), findsWidgets);

      // 4. Toggling proxy disabled clears the stale quota badge cleanly via ListenableBuilder!
      coordinator.updateHostedProxyConfig(
        const HostedProxyConfig(enabled: false),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_proxy_quota_badge')),
        findsNothing,
      );

      // 5. Configuring BYOK overrides proxy cleanly!
      await coordinator.saveByokSettings(
        config: const ByokConfig(
          preset: ByokPreset.openAi,
          baseUrl: 'https://api.openai.com/v1',
          model: 'gpt-4o-mini',
        ),
        credentials: const ByokCredentials(apiKey: 'sk-byok-override'),
      );
      fakeHttp.responder = (_) => AssistantHttpResponse(
        statusCode: 200,
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode({
                  'action': 'create_reminder',
                  'title': 'Direct BYOK call',
                  'kind': 'countdown',
                  'delay_minutes': 15,
                }),
              },
            },
          ],
        }),
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(
        fakeHttp.calls.last.uri.toString(),
        'https://api.openai.com/v1/chat/completions',
      );
      expect(find.text('Direct BYOK call'), findsOneWidget);
    },
  );
}
