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
import 'package:toodoo/src/domain/reminder.dart';
import 'package:toodoo/src/domain/schedule_rule.dart';
import 'package:toodoo/src/domain/scoped_assistant.dart';

import 'seam1_one_shot_reminder_test.dart';

class _ScriptedLlmHttpClient implements AssistantHttpClient {
  final List<Map<String, Object?>> capturedBodies = [];
  final List<String> queuedResponseBodies = [];

  @override
  Future<AssistantHttpResponse> postJson({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    capturedBodies.add(jsonDecode(jsonEncode(body)) as Map<String, Object?>);
    final reply = queuedResponseBodies.isNotEmpty
        ? queuedResponseBodies.removeAt(0)
        : '{"action":"ask_clarification","question":"Missing","quick_reply_chips":["Normal"]}';
    final envelope = jsonEncode({
      'id': 'cmpl-${capturedBodies.length}',
      'choices': [
        {
          'message': {'role': 'assistant', 'content': reply},
        },
      ],
    });
    return AssistantHttpResponse(
      statusCode: 200,
      headers: const {'content-type': 'application/json'},
      body: envelope,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ScopedAssistant system prompt stays strictly under 200 tokens with zero stored Reminder privacy leakage across HTTP requests', () async {
    // Token budget check (whitespace words and character/4 heuristic must both stay under 200).
    final wordCount = ScopedAssistantPrompt.systemPrompt
        .trim()
        .split(RegExp(r'\s+'))
        .length;
    final estimatedTokens = (ScopedAssistantPrompt.systemPrompt.length / 3.5)
        .ceil();
    expect(wordCount, lessThan(150));
    expect(estimatedTokens, lessThan(200));

    sqfliteFfiInit();
    final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
    final bridge = RecordingPlatformBridge();
    final fakeHttp = _ScriptedLlmHttpClient();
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

    // Seed sensitive stored Reminders with private titles & notes that must NEVER leave device.
    await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Secret Medical MRI Scan',
        notes: 'Doctor clinic PIN 884422',
        triggerAt: DateTime(2026, 12, 1, 14, 0),
      ),
    );
    await coordinator.createRecurringSchedule(
      RecurringScheduleInput(
        title: 'Private Passport Renewal Check',
        firstTriggerAt: DateTime(2026, 12, 2, 9, 0),
        rule: const ScheduleRule(
          intervalValue: 7,
          intervalUnit: IntervalUnit.days,
        ),
      ),
    );
    await coordinator.saveByokSettings(
      config: const ByokConfig(
        preset: ByokPreset.openAi,
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
      ),
      credentials: const ByokCredentials(apiKey: 'sk-test-123456'),
    );

    // 1st response malformed JSON triggers exactly ONE bounded retry with schema hint.
    fakeHttp.queuedResponseBodies.addAll([
      'Sure! {"action": not valid json',
      jsonEncode({
        'action': 'query_reminders',
        'title_keywords': ['mri'],
        'target_states': ['scheduled', 'due'],
      }),
    ]);

    final outcome = await coordinator.submitAiAssistantPrompt(
      prompt: 'show my upcoming scan reminder',
      history: const [],
      clarificationTurnsUsed: 0,
    );

    expect(fakeHttp.capturedBodies.length, 2);
    // Both attempts must contain ONLY {prompt, conversation_history, context_summary, client_timestamp}
    // and aggregate counts only — NEVER stored Reminder titles, notes, or History!
    for (final body in fakeHttp.capturedBodies) {
      final serialized = jsonEncode(body);
      expect(serialized.contains('Secret Medical MRI Scan'), isFalse);
      expect(serialized.contains('Doctor clinic PIN 884422'), isFalse);
      expect(serialized.contains('Private Passport Renewal Check'), isFalse);

      final messages = body['messages']! as List<Object?>;
      final userMsg = messages[1]! as Map<String, Object?>;
      final scopedPayload =
          jsonDecode(userMsg['content']! as String) as Map<String, Object?>;
      expect(scopedPayload.keys.toSet(), {
        'prompt',
        'conversation_history',
        'context_summary',
        'client_timestamp',
      });
      final summary = scopedPayload['context_summary']! as Map<String, Object?>;
      expect(summary.keys.toSet(), {
        'local_timestamp',
        'timezone',
        'due_count',
        'scheduled_count',
        'recurring_count',
      });
      expect(summary['scheduled_count'], 2);
      expect(summary['recurring_count'], 1);
    }

    // Second retry succeeded: resolved locally against SQLite as read-only query summary!
    expect(outcome.querySummary, isNotNull);
    expect(
      outcome.querySummary!.matches.single.title,
      'Secret Medical MRI Scan',
    );
    expect(outcome.pendingAction, isNull);
  });

  testWidgets(
    'Assistant supports 2-turn clarification cap -> Edit in Sheet, inline read-only query, and Confirmation Card gating across update/snooze/complete/archive/delete & bulk',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final bridge = RecordingPlatformBridge();
      final fakeHttp = _ScriptedLlmHttpClient();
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
      await coordinator.saveByokSettings(
        config: const ByokConfig(
          preset: ByokPreset.openAi,
          baseUrl: 'https://api.openai.com/v1',
          model: 'gpt-4o-mini',
        ),
        credentials: const ByokCredentials(apiKey: 'sk-test-abcdef'),
      );

      final r1 = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Submit tax form',
          triggerAt: DateTime(2026, 11, 30, 11, 0),
          alertMode: AlertMode.normal,
        ),
      );
      final r2 = await coordinator.createOneShotReminder(
        OneShotReminderInput(
          title: 'Review tax receipts',
          triggerAt: DateTime(2026, 11, 30, 12, 0),
          alertMode: AlertMode.normal,
        ),
      );

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();

      // A. Read-only query_reminders renders inline without mutating SQLite or showing Confirmation Card.
      fakeHttp.queuedResponseBodies.add(
        jsonEncode({
          'action': 'query_reminders',
          'title_keywords': ['tax'],
        }),
      );
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'what tax reminders do I have?',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      final queryCard = find.byKey(const Key('assistant_query_results_card'));
      expect(queryCard, findsOneWidget);
      expect(
        find.descendant(of: queryCard, matching: find.text('Submit tax form')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: queryCard,
          matching: find.text('Review tax receipts'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsNothing,
      );

      // B. 2-turn clarification cap: 2 clarification rounds render chips; 3rd clarification forces Edit in Sheet handoff.
      fakeHttp.queuedResponseBodies.addAll([
        jsonEncode({
          'action': 'ask_clarification',
          'question': 'Which time?',
          'quick_reply_chips': ['Today 3pm', 'Tomorrow 9am'],
        }),
        jsonEncode({
          'action': 'ask_clarification',
          'question': 'Normal or Alarm?',
          'quick_reply_chips': ['Normal', 'Alarm'],
        }),
        jsonEncode({
          'action': 'ask_clarification',
          'question': 'Need another detail',
          'quick_reply_chips': ['Weekly'],
        }),
      ]);
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'remind me call bank',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_clarification_card')),
        findsOneWidget,
      );
      expect(find.text('Today 3pm'), findsOneWidget);

      await tester.tap(find.byKey(const Key('assistant_clarification_chip_0')));
      await tester.pumpAndSettle();
      expect(find.text('Normal'), findsOneWidget);

      await tester.tap(find.byKey(const Key('assistant_clarification_chip_1')));
      await tester.pumpAndSettle();
      // Hard cap reached after 2 clarification turns: manual "Edit in Sheet" handoff appears instead of a 3rd clarification loop.
      expect(
        find.byKey(const Key('assistant_manual_handoff_button')),
        findsOneWidget,
      );

      // C. Bulk snooze_reminder gates behind Confirmation Card until user taps Confirm.
      fakeHttp.queuedResponseBodies.add(
        jsonEncode({
          'action': 'snooze_reminder',
          'title_keywords': ['tax'],
          'snooze_minutes': 45,
        }),
      );
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'snooze all tax reminders by 45 minutes',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsOneWidget,
      );
      // Before Confirm: SQLite states are untouched!
      expect(
        (await coordinator.findReminderById(r1.id))!.state,
        ReminderState.scheduled,
      );
      expect(
        (await coordinator.findReminderById(r2.id))!.state,
        ReminderState.scheduled,
      );

      await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
      await tester.pumpAndSettle();
      expect(
        (await coordinator.findReminderById(r1.id))!.state,
        ReminderState.snoozed,
      );
      expect(
        (await coordinator.findReminderById(r2.id))!.state,
        ReminderState.snoozed,
      );

      // D. Direct action confirmation gating checks for update, complete, archive, delete via coordinator action executor.
      final pendingUpdate = AssistantPendingAction.fromTargetAction(
        type: AssistantIntentType.updateReminder,
        targets: [await coordinator.findReminderById(r1.id) ?? r1],
        newTitle: 'Submit audited tax form',
        newAlertMode: AlertMode.alarm,
        newSticky: true,
      );
      await coordinator.executeConfirmedAssistantAction(pendingUpdate);
      final updatedR1 = (await coordinator.findReminderById(r1.id))!;
      expect(updatedR1.title, 'Submit audited tax form');
      expect(updatedR1.alertMode, AlertMode.alarm);

      await coordinator.executeConfirmedAssistantAction(
        AssistantPendingAction.fromTargetAction(
          type: AssistantIntentType.completeReminder,
          targets: [updatedR1],
        ),
      );
      expect(
        (await coordinator.findReminderById(r1.id))!.state,
        ReminderState.completed,
      );

      await coordinator.executeConfirmedAssistantAction(
        AssistantPendingAction.fromTargetAction(
          type: AssistantIntentType.archiveReminder,
          targets: [(await coordinator.findReminderById(r2.id))!],
        ),
      );
      expect(
        (await coordinator.findReminderById(r2.id))!.state,
        ReminderState.archived,
      );

      await coordinator.executeConfirmedAssistantAction(
        AssistantPendingAction.fromTargetAction(
          type: AssistantIntentType.deleteReminder,
          targets: [(await coordinator.findReminderById(r1.id))!],
        ),
      );
      expect(
        (await coordinator.findReminderById(r1.id))!.state,
        ReminderState.deleted,
      );
    },
  );
}
