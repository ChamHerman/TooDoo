import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/assistant_http_client.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/byok_config.dart';
import 'package:toodoo/src/domain/platform_contracts.dart';

import 'seam1_one_shot_reminder_test.dart';

class _RecordedHttpRequest {
  const _RecordedHttpRequest({
    required this.uri,
    required this.headers,
    required this.body,
  });

  final Uri uri;
  final Map<String, String> headers;
  final Map<String, Object?> body;
}

class _FakeAssistantHttpClient implements AssistantHttpClient {
  final List<_RecordedHttpRequest> requests = [];
  AssistantHttpResponse Function(_RecordedHttpRequest request)? responder;

  @override
  Future<AssistantHttpResponse> postJson({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final recorded = _RecordedHttpRequest(
      uri: uri,
      headers: Map<String, String>.from(headers),
      body: Map<String, Object?>.from(body),
    );
    requests.add(recorded);
    final fn = responder;
    if (fn != null) {
      return fn(recorded);
    }
    return const AssistantHttpResponse(
      statusCode: 200,
      headers: {'content-type': 'application/json'},
      body: '{"id":"probe","choices":[{"message":{"content":"ok"}}]}',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('EndpointUrlPolicy enforces HTTPS remotely and allows loopback/RFC1918 LAN HTTP with warning flag', () {
    expect(
      EndpointUrlPolicy.evaluate('https://api.openai.com/v1').allowed,
      isTrue,
    );
    expect(
      EndpointUrlPolicy.evaluate('https://api.openai.com/v1').isCleartextLan,
      isFalse,
    );

    for (final blocked in [
      'http://api.openai.com/v1',
      'http://example.com',
      'http://8.8.8.8:8080',
      'http://172.15.255.1:11434',
      'http://172.32.0.1:11434',
      'http://169.254.169.254/latest',
      'http://user:pass@localhost:11434/v1',
      'ftp://localhost:11434/v1',
      '',
    ]) {
      final result = EndpointUrlPolicy.evaluate(blocked);
      expect(result.allowed, isFalse, reason: 'Should block $blocked');
    }

    for (final lan in [
      'http://localhost:11434/v1',
      'http://127.0.0.1:8080/v1',
      'http://[::1]:11434/v1',
      'http://10.0.0.5:11434/v1',
      'http://172.16.0.10:11434/v1',
      'http://172.31.255.254:11434/v1',
      'http://192.168.1.42:11434/v1',
    ]) {
      final result = EndpointUrlPolicy.evaluate(lan);
      expect(result.allowed, isTrue, reason: 'Should allow $lan');
      expect(
        result.isCleartextLan,
        isTrue,
        reason: 'Should flag LAN cleartext for $lan',
      );
    }
  });

  testWidgets(
    'Settings BYOK handles presets, Keystore secret isolation from SQLite & backup, LAN warning badge, remote HTTP block, and Test Connection',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final bridge = RecordingPlatformBridge();
      final secureStorage = MemorySecureStorage();
      final fakeHttp = _FakeAssistantHttpClient();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: FakeClock(DateTime(2026, 11, 30, 10, 0)),
        platformBridge: bridge,
        secureStorage: secureStorage,
        assistantHttpClient: fakeHttp,
      );
      addTearDown(() async {
        coordinator.dispose();
        await db.close();
      });
      await coordinator.initialize();

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();

      // Scroll to BYOK section and check presets autofill.
      final openaiChip = find.byKey(const Key('byok_preset_openai'));
      await tester.ensureVisible(openaiChip);
      await tester.pumpAndSettle();
      await tester.tap(openaiChip);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('byok_base_url_field')))
            .controller!
            .text,
        'https://api.openai.com/v1',
      );
      expect(find.byKey(const Key('byok_unencrypted_lan_badge')), findsNothing);

      // Local Ollama autofills loopback URL and shows "Unencrypted LAN" badge.
      final ollamaChip = find.byKey(const Key('byok_preset_local_ollama'));
      await tester.ensureVisible(ollamaChip);
      await tester.tap(ollamaChip);
      await tester.pumpAndSettle();
      expect(find.text('Unencrypted LAN'), findsOneWidget);

      // RFC1918 LAN IP also keeps "Unencrypted LAN" badge active.
      final urlField = find.byKey(const Key('byok_base_url_field'));
      await tester.ensureVisible(urlField);
      await tester.enterText(urlField, 'http://192.168.1.42:11434/v1');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('byok_unencrypted_lan_badge')),
        findsOneWidget,
      );

      // Public http:// URL is rejected before dispatching any HTTP call.
      await tester.enterText(urlField, 'http://api.public-host.example/v1');
      final testBtn = find.byKey(const Key('byok_test_connection_button'));
      await tester.ensureVisible(testBtn);
      await tester.tap(testBtn);
      await tester.pumpAndSettle();
      expect(fakeHttp.requests, isEmpty);
      expect(find.byKey(const Key('byok_test_status')), findsOneWidget);

      // Switch to OpenRouter preset, enter secrets, save, and verify Keystore-only secret isolation.
      final openrouterChip = find.byKey(const Key('byok_preset_openrouter'));
      await tester.ensureVisible(openrouterChip);
      await tester.tap(openrouterChip);
      await tester.pumpAndSettle();
      final keyField = find.byKey(const Key('byok_api_key_field'));
      await tester.ensureVisible(keyField);
      await tester.enterText(keyField, 'sk-top-secret-9999');
      final headersField = find.byKey(const Key('byok_custom_headers_field'));
      await tester.ensureVisible(headersField);
      await tester.enterText(headersField, 'X-Org-Secret: org-secret-7777');
      final saveBtn = find.byKey(const Key('byok_save_button'));
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      // Reload from DB + SecureStorage using a second coordinator instance.
      final reloaded = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: FakeClock(DateTime(2026, 11, 30, 10, 0)),
        platformBridge: bridge,
        secureStorage: secureStorage,
        assistantHttpClient: fakeHttp,
      );
      addTearDown(reloaded.dispose);
      await reloaded.initialize();
      expect(reloaded.byokConfig.preset, ByokPreset.openRouter);
      expect(reloaded.byokConfig.baseUrl, 'https://openrouter.ai/api/v1');
      expect(reloaded.byokCredentials.apiKey, 'sk-top-secret-9999');
      expect(
        reloaded.byokCredentials.customHeaders['X-Org-Secret'],
        'org-secret-7777',
      );

      // Secrets MUST NOT appear anywhere in SQLite tables or JSON backup exports.
      final backupJson = await reloaded.exportBackupJson();
      expect(backupJson.contains('sk-top-secret-9999'), isFalse);
      expect(backupJson.contains('org-secret-7777'), isFalse);
      final tables = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      );
      for (final table in tables) {
        final name = table['name']! as String;
        final rows = await db.query(name);
        final serialized = rows.toString();
        expect(serialized.contains('sk-top-secret-9999'), isFalse);
        expect(serialized.contains('org-secret-7777'), isFalse);
      }

      // Single-token Test Connection dispatches minimal /chat/completions and succeeds cleanly.
      await tester.ensureVisible(testBtn);
      await tester.tap(testBtn);
      await tester.pumpAndSettle();
      expect(fakeHttp.requests.length, 1);
      final req = fakeHttp.requests.single;
      expect(
        req.uri.toString(),
        'https://openrouter.ai/api/v1/chat/completions',
      );
      expect(req.headers['Authorization'], 'Bearer sk-top-secret-9999');
      expect(req.headers['X-Org-Secret'], 'org-secret-7777');
      expect(req.body['max_tokens'], 1);

      // Error responses or exceptions that echo credentials MUST be sanitized before UI display.
      fakeHttp.responder = (_) => const AssistantHttpResponse(
        statusCode: 401,
        headers: {},
        body: 'Invalid key sk-top-secret-9999 and header org-secret-7777',
      );
      await tester.ensureVisible(testBtn);
      await tester.tap(testBtn);
      await tester.pumpAndSettle();
      final statusWidget = tester.widget<Text>(
        find.byKey(const Key('byok_test_status')),
      );
      expect(statusWidget.data!.contains('sk-top-secret-9999'), isFalse);
      expect(statusWidget.data!.contains('org-secret-7777'), isFalse);
    },
  );
}
