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

  test('ScopedAssistant enforces <200-token budget, zero-PII boundary, 1-retry & 2x-malformed fallback, History immutability, atomic batch, and Countdown/Snoozed/Recurring updates', () async {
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
    final clock = FakeClock(DateTime(2026, 11, 30, 10, 0));
    final coordinator = ReminderCoordinator(
      repository: SqliteReminderRepository(db),
      clock: clock,
      platformBridge: bridge,
      assistantHttpClient: fakeHttp,
    );
    addTearDown(() async {
      coordinator.dispose();
      await db.close();
    });
    await coordinator.initialize();

    // Seed active scheduled, countdown, recurring (due + snoozed), and History/Trash items.
    final secretOneShot = await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Secret Medical MRI Scan',
        notes: 'Doctor clinic PIN 884422',
        triggerAt: DateTime(2026, 12, 1, 14, 0),
      ),
    );
    final countdownItem = await coordinator.createCountdownReminder(
      const CountdownReminderInput(
        title: 'Steep green tea',
        offset: Duration(minutes: 10),
      ),
    );
    final dueRecurring = await coordinator.createRecurringSchedule(
      RecurringScheduleInput(
        title: 'Private Passport Renewal Check',
        firstTriggerAt: DateTime(2026, 11, 30, 10, 5),
        rule: const ScheduleRule(
          intervalValue: 7,
          intervalUnit: IntervalUnit.days,
        ),
      ),
    );
    // Fire dueRecurring so it becomes Due with an open occurrence / nextOccurrence.
    clock.advance(const Duration(minutes: 6));
    await coordinator.fireDueReminders();
    final snoozedRecurring = await coordinator.createRecurringSchedule(
      RecurringScheduleInput(
        title: 'Snoozed stretch break',
        firstTriggerAt: DateTime(2026, 11, 30, 10, 8),
        rule: const ScheduleRule(
          intervalValue: 2,
          intervalUnit: IntervalUnit.hours,
        ),
      ),
    );
    await coordinator.snoozeReminder(
      snoozedRecurring.id,
      const Duration(minutes: 30),
    );
    final completedHistory = await coordinator.createOneShotReminder(
      OneShotReminderInput(
        title: 'Completed Tax Filing',
        triggerAt: DateTime(2026, 12, 2, 9, 0),
      ),
    );
    await coordinator.completeReminder(completedHistory.id);

    await coordinator.saveByokSettings(
      config: const ByokConfig(
        preset: ByokPreset.openAi,
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
      ),
      credentials: const ByokCredentials(apiKey: 'sk-test-123456'),
    );

    // 1. Empty assistant content on 1st attempt still consumes the 1 bounded retry & succeeds cleanly on retry #2!
    fakeHttp.queuedResponseBodies.addAll([
      '   ',
      jsonEncode({
        'action': 'query_reminders',
        'title_keywords': ['mri'],
        'target_states': ['scheduled', 'due', 'deleted'],
      }),
    ]);

    final queryOutcome = await coordinator.submitAiAssistantPrompt(
      prompt: 'show my scan reminder',
      history: const [],
      clarificationTurnsUsed: 0,
    );
    expect(fakeHttp.capturedBodies.length, 2);
    for (final body in fakeHttp.capturedBodies) {
      final serialized = jsonEncode(body);
      expect(serialized.contains('Secret Medical MRI Scan'), isFalse);
      expect(serialized.contains('Doctor clinic PIN 884422'), isFalse);
      expect(serialized.contains('Private Passport Renewal Check'), isFalse);
      expect(serialized.contains('Completed Tax Filing'), isFalse);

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
      expect(summary['due_count'], 1);
    }
    expect(queryOutcome.querySummary!.matches.single.id, secretOneShot.id);

    // 2. Twice-malformed JSON falls back cleanly to manualHandoffRequired.
    fakeHttp.queuedResponseBodies.addAll(['not json', '{still broken']);
    final malformedOutcome = await coordinator.submitAiAssistantPrompt(
      prompt: 'book dentist next friday',
      history: const [],
      clarificationTurnsUsed: 0,
    );
    expect(malformedOutcome.manualHandoffRequired, isTrue);
    expect(malformedOutcome.usedSchemaRetry, isTrue);

    // 3. Completed History items CANNOT be targeted by mutating intents even if target_states specifies "completed".
    fakeHttp.queuedResponseBodies.add(
      jsonEncode({
        'action': 'snooze_reminder',
        'title_keywords': ['Completed Tax Filing'],
        'target_states': ['completed'],
        'snooze_minutes': 15,
      }),
    );
    final protectedHistoryOutcome = await coordinator.submitAiAssistantPrompt(
      prompt: 'snooze my completed tax filing',
      history: const [],
      clarificationTurnsUsed: 0,
    );
    expect(protectedHistoryOutcome.pendingAction, isNull);
    expect(protectedHistoryOutcome.errorMessage, isNotNull);

    // 4. Metadata-only update preserves Countdown kind & Snoozed Recurring state cleanly!
    fakeHttp.queuedResponseBodies.add(
      jsonEncode({
        'action': 'update_reminder',
        'title_keywords': ['tea'],
        'alert_mode': 'alarm',
      }),
    );
    final countdownUpdate = await coordinator.submitAiAssistantPrompt(
      prompt: 'make tea reminder an alarm',
      history: const [],
      clarificationTurnsUsed: 0,
    );
    await coordinator.executeConfirmedAssistantAction(
      countdownUpdate.pendingAction!,
    );
    final reloadedCountdown = (await coordinator.findReminderById(
      countdownItem.id,
    ))!;
    expect(reloadedCountdown.kind, ReminderKind.countdown);
    expect(reloadedCountdown.alertMode, AlertMode.alarm);

    fakeHttp.queuedResponseBodies.add(
      jsonEncode({
        'action': 'update_reminder',
        'title_keywords': ['stretch'],
        'new_title': 'Posture stretch break',
      }),
    );
    final snoozedRecurringUpdate = await coordinator.submitAiAssistantPrompt(
      prompt: 'rename stretch reminder',
      history: const [],
      clarificationTurnsUsed: 0,
    );
    await coordinator.executeConfirmedAssistantAction(
      snoozedRecurringUpdate.pendingAction!,
    );
    final reloadedSnoozedRecurring = (await coordinator.findReminderById(
      snoozedRecurring.id,
    ))!;
    expect(reloadedSnoozedRecurring.title, 'Posture stretch break');
    expect(reloadedSnoozedRecurring.kind, ReminderKind.recurring);
    expect(reloadedSnoozedRecurring.state, ReminderState.snoozed);

    // Also verify metadata-only update on Due recurring reminder keeps nextOccurrenceAt intact!
    fakeHttp.queuedResponseBodies.add(
      jsonEncode({
        'action': 'update_reminder',
        'title_keywords': ['Passport'],
        'new_title': 'Passport Renewal Check Urgent',
      }),
    );
    final dueRecurringUpdate = await coordinator.submitAiAssistantPrompt(
      prompt: 'rename passport reminder',
      history: const [],
      clarificationTurnsUsed: 0,
    );
    await coordinator.executeConfirmedAssistantAction(
      dueRecurringUpdate.pendingAction!,
    );
    final reloadedDueRecurring = (await coordinator.findReminderById(
      dueRecurring.id,
    ))!;
    expect(reloadedDueRecurring.title, 'Passport Renewal Check Urgent');
    expect(reloadedDueRecurring.state, ReminderState.due);
    expect(reloadedDueRecurring.nextOccurrenceAt, isNotNull);

    // 5. Atomic multi-target execution rolls back completely if target #2 fails validation.
    final missingFakeTarget = Reminder(
      id: 'nonexistent-id',
      title: 'Missing',
      kind: ReminderKind.oneShotDatetime,
      state: ReminderState.scheduled,
      alertMode: AlertMode.normal,
      sticky: false,
      scheduledAt: secretOneShot.scheduledAt,
      createdAt: secretOneShot.createdAt,
      updatedAt: secretOneShot.updatedAt,
    );
    await expectLater(
      coordinator.executeConfirmedAssistantAction(
        AssistantPendingAction.fromTargetAction(
          type: AssistantIntentType.archiveReminder,
          targets: [secretOneShot, missingFakeTarget],
        ),
      ),
      throwsStateError,
    );
    expect(
      (await coordinator.findReminderById(secretOneShot.id))!.state,
      ReminderState.scheduled,
    );
  });

  testWidgets(
    'Assistant Confirmation Card gates AI create/update/snooze/complete/archive/delete & bulk, enforces 2-turn clarification cap, and routes single vs bulk Edit in Sheet',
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

      // A. AI create_reminder gates behind Confirmation Card; Cancel leaves zero writes & zero triggers.
      final scheduleCountBeforeCreate = bridge.scheduledTriggers.length;
      fakeHttp.queuedResponseBodies.add(
        jsonEncode({
          'action': 'create_reminder',
          'title': 'Renew driving license',
          'kind': 'one_shot',
          'trigger_iso': '2026-12-01T09:30:00',
          'alert_mode': 'alarm',
          'sticky': true,
        }),
      );
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'remind me renew driving license Dec 1 morning alarm sticky',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_confirmation_card')),
        findsOneWidget,
      );
      expect(bridge.scheduledTriggers.length, scheduleCountBeforeCreate);
      await tester.tap(find.byKey(const Key('confirmation_cancel_button')));
      await tester.pumpAndSettle();
      expect(coordinator.scheduledReminders.length, 2);

      // Re-submit AI create_reminder and Confirm -> persisted and scheduled!
      fakeHttp.queuedResponseBodies.add(
        jsonEncode({
          'action': 'create_reminder',
          'title': 'Renew driving license',
          'kind': 'one_shot',
          'trigger_iso': '2026-12-01T09:30:00',
        }),
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
      await tester.pumpAndSettle();
      expect(
        coordinator.scheduledReminders.any(
          (r) => r.title == 'Renew driving license',
        ),
        isTrue,
      );

      // Re-open Assistant for remaining intent checks.
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();

      // B. Read-only query_reminders renders inline without SQLite mutation.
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

      // C. 2-turn clarification cap: 2 chip turns, 3rd forces Edit in Sheet manual handoff.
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
        'Call bank manager',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_clarification_card')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('assistant_clarification_chip_0')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('assistant_clarification_chip_1')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_manual_handoff_button')),
        findsOneWidget,
      );

      // D. Bulk snooze_reminder gates behind Confirmation Card and hides Edit in Sheet on multi-target batches.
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
      expect(
        find.byKey(const Key('confirmation_edit_sheet_button')),
        findsNothing,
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

      // E. Single update_reminder shows proposed change & keeps Edit in Sheet -> opens existing item with proposed edits!
      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();
      fakeHttp.queuedResponseBodies.add(
        jsonEncode({
          'action': 'update_reminder',
          'title_keywords': ['Submit tax'],
          'new_title': 'Submit audited tax form',
          'alert_mode': 'alarm',
        }),
      );
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'rename submit tax to audited alarm',
      );
      await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('confirmation_edit_sheet_button')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
      await tester.pumpAndSettle();
      final updatedR1 = (await coordinator.findReminderById(r1.id))!;
      expect(updatedR1.title, 'Submit audited tax form');
      expect(updatedR1.alertMode, AlertMode.alarm);

      // F. Complete, Archive, and Delete each work cleanly via AI prompt -> Confirmation Card -> Confirm.
      for (final step in [
        (
          prompt: 'complete audited tax form',
          response: jsonEncode({
            'action': 'complete_reminder',
            'title_keywords': ['audited tax'],
          }),
          targetId: r1.id,
          expectedState: ReminderState.completed,
        ),
        (
          prompt: 'archive review tax receipts',
          response: jsonEncode({
            'action': 'archive_reminder',
            'title_keywords': ['receipts'],
          }),
          targetId: r2.id,
          expectedState: ReminderState.archived,
        ),
        (
          prompt: 'delete renew driving license',
          response: jsonEncode({
            'action': 'delete_reminder',
            'title_keywords': ['driving license'],
          }),
          targetId: coordinator.scheduledReminders
              .firstWhere((r) => r.title == 'Renew driving license')
              .id,
          expectedState: ReminderState.deleted,
        ),
      ]) {
        await tester.tap(find.text('Mic / AI'));
        await tester.pumpAndSettle();
        fakeHttp.queuedResponseBodies.add(step.response);
        await tester.enterText(
          find.byKey(const Key('assistant_prompt_field')),
          step.prompt,
        );
        await tester.tap(find.byKey(const Key('assistant_refine_ai_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
        await tester.pumpAndSettle();
        expect(
          (await coordinator.findReminderById(step.targetId))!.state,
          step.expectedState,
        );
      }
    },
  );
}
