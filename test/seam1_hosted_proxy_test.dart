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
    return responder!(call);
  }
}

class _FakePlayIntegrityProvider implements PlayIntegrityAttestationProvider {
  String tokenToReturn = 'integrity-jwt-token-xyz';
  final List<String> seenHashes = [];

  @override
  Future<String?> fetchAttestationToken({required String requestHash}) async {
    seenHashes.add(requestHash);
    return tokenToReturn;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Phase-1 disabled hosted proxy makes zero HTTP calls and preserves offline Quick-Parser & Settings BYOK guidance',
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

      // Non-shortcut prompt triggers fallback guidance with ZERO HTTP requests.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'plan my weekend chores',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(fakeHttp.calls, isEmpty);
      expect(find.byKey(const Key('assistant_status_note')), findsOneWidget);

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
    'Active hosted proxy attaches Play Integrity attestation & install_token, omits local Reminder PII, displays quota metadata, and falls back on 429 exhaustion',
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

      // 1. Response returns valid intent + body & header quota metadata.
      fakeHttp.responder = (_) => AssistantHttpResponse(
        statusCode: 200,
        headers: const {
          'content-type': 'application/json',
          'x-quota-remaining': '7',
          'x-quota-limit': '10',
        },
        body: jsonEncode({
          'quota_remaining': 7,
          'quota_limit': 10,
          'reset_at': '2026-12-01T00:00:00Z',
          'intent': {
            'action': 'create_reminder',
            'title': 'Water succulents',
            'kind': 'countdown',
            'delay_minutes': 30,
          },
        }),
      );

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

      // Verify agreed proxy request contract, Play Integrity header, and strict zero-PII boundary.
      expect(fakeHttp.calls.length, 1);
      final req = fakeHttp.calls.single;
      expect(req.uri.toString(), 'https://proxy.toodoo.app/v1/assistant');
      expect(req.headers['X-Play-Integrity-Token'], 'integrity-jwt-token-xyz');
      expect(integrity.seenHashes.length, 1);
      expect(req.body.keys.toSet(), {
        'prompt',
        'conversation_history',
        'context_summary',
        'client_timestamp',
        'install_token',
      });
      expect(req.body['install_token'], 'install-tok-999');
      final bodyText = jsonEncode(req.body);
      expect(bodyText.contains('Private Visa Interview'), isFalse);
      expect(bodyText.contains('Passport pin 4433'), isFalse);

      // Quota badge & 1-tap Confirmation Card both appear cleanly.
      expect(
        find.byKey(const Key('assistant_proxy_quota_badge')),
        findsOneWidget,
      );
      expect(find.textContaining('7/10'), findsOneWidget);
      expect(find.text('Water succulents'), findsOneWidget);
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('confirmation_cancel_button')));
      await tester.pumpAndSettle();

      // 2. Quota exhausted (HTTP 429) surfaces exhaustion message & guides fallback without crashing.
      fakeHttp.responder = (_) => AssistantHttpResponse(
        statusCode: 429,
        headers: const {
          'content-type': 'application/json',
          'x-quota-remaining': '0',
          'x-quota-limit': '10',
        },
        body: jsonEncode({
          'quota_remaining': 0,
          'quota_limit': 10,
          'reset_at': '2026-12-01T00:00:00Z',
          'error': 'Free daily quota exceeded',
        }),
      );
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'help me plan next week',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('assistant_proxy_quota_badge')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('assistant_status_note')), findsOneWidget);
      expect(find.textContaining('BYOK'), findsWidgets);

      // 3. Configuring BYOK overrides hosted proxy and calls user's own endpoint directly!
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
