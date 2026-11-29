import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:toodoo/src/app.dart';
import 'package:toodoo/src/application/reminder_coordinator.dart';
import 'package:toodoo/src/data/app_database.dart';
import 'package:toodoo/src/data/reminder_repository.dart';
import 'package:toodoo/src/domain/speech_contracts.dart';
import 'package:toodoo/src/platform/method_channel_speech_bridge.dart';

import 'seam1_one_shot_reminder_test.dart';

class _FakeSpeechBridge implements SpeechBridge {
  final StreamController<SpeechEvent> _controller =
      StreamController<SpeechEvent>.broadcast();

  SpeechStatus nextStartStatus = SpeechStatus.listening;
  int startCalls = 0;
  int stopCalls = 0;
  int installPackCalls = 0;

  @override
  Stream<SpeechEvent> get events => _controller.stream;

  void emit(SpeechEvent event) {
    _controller.add(event);
  }

  @override
  Future<SpeechStatus> startListening() async {
    startCalls += 1;
    _controller.add(SpeechEvent(status: nextStartStatus));
    return nextStartStatus;
  }

  @override
  Future<void> stopListening() async {
    stopCalls += 1;
    _controller.add(const SpeechEvent(status: SpeechStatus.idle));
  }

  @override
  Future<void> openOfflineSpeechPackSettings() async {
    installPackCalls += 1;
  }

  @override
  void dispose() {
    _controller.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MethodChannelSpeechBridge serializes start/stop/settings and decodes incoming speech events', () async {
    final calls = <MethodCall>[];
    const channel = MethodChannel('com.chamherman.toodoo/speech');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'startListening') {
            return 'offline_pack_missing';
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final bridge = MethodChannelSpeechBridge(channel: channel);
    addTearDown(bridge.dispose);

    final events = <SpeechEvent>[];
    final sub = bridge.events.listen(events.add);
    addTearDown(sub.cancel);

    final status = await bridge.startListening();
    expect(status, SpeechStatus.offlinePackMissing);
    await bridge.stopListening();
    await bridge.openOfflineSpeechPackSettings();

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onSpeechResult', {
              'transcript': 'pay tar umt fees in 20m',
              'isFinal': false,
            }),
          ),
          (_) {},
        );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onSpeechStatus', {
              'status': 'offline_pack_missing',
              'message': 'Download offline speech pack',
            }),
          ),
          (_) {},
        );

    expect(calls.map((c) => c.method), [
      'startListening',
      'stopListening',
      'openOfflineSpeechPackSettings',
    ]);
    expect(
      events.any(
        (e) => e.transcript == 'pay tar umt fees in 20m' && !e.isFinal,
      ),
      isTrue,
    );
    expect(
      events.any((e) => e.status == SpeechStatus.offlinePackMissing),
      isTrue,
    );
  });

  testWidgets(
    'Assistant mic streams live STT into editable text box, preserves user typo fix ("tar umt" -> "TAR UMT"), and guides missing offline pack',
    (tester) async {
      sqfliteFfiInit();
      final db = await AppDatabase.openForTesting(databaseFactoryFfiNoIsolate);
      final bridge = RecordingPlatformBridge();
      final fakeSpeech = _FakeSpeechBridge();
      final coordinator = ReminderCoordinator(
        repository: SqliteReminderRepository(db),
        clock: FakeClock(DateTime(2026, 11, 30, 10, 0)),
        platformBridge: bridge,
        speechBridge: fakeSpeech,
      );
      addTearDown(() async {
        coordinator.dispose();
        fakeSpeech.dispose();
        await db.close();
      });
      await coordinator.initialize();

      await tester.pumpWidget(TooDooApp(coordinator: coordinator));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Mic / AI'));
      await tester.pumpAndSettle();

      // 1. Missing offline pack surfaces explicit install guidance without crashing or leaving manual typing.
      fakeSpeech.nextStartStatus = SpeechStatus.offlinePackMissing;
      await tester.tap(find.byKey(const Key('assistant_mic_button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('assistant_offline_pack_notice')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('assistant_install_speech_pack_button')),
      );
      await tester.pumpAndSettle();
      expect(fakeSpeech.installPackCalls, 1);

      // 2. When on-device STT is available, partial and final transcripts stream into editable field.
      fakeSpeech.nextStartStatus = SpeechStatus.listening;
      await tester.tap(find.byKey(const Key('assistant_mic_button')));
      await tester.pumpAndSettle();

      fakeSpeech.emit(
        const SpeechEvent(
          status: SpeechStatus.listening,
          transcript: 'pay tar umt',
          isFinal: false,
        ),
      );
      await tester.pump();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('assistant_prompt_field')))
            .controller!
            .text,
        'pay tar umt',
      );

      fakeSpeech.emit(
        const SpeechEvent(
          status: SpeechStatus.idle,
          transcript: 'pay tar umt fees in 20m',
          isFinal: true,
        ),
      );
      await tester.pumpAndSettle();

      // User edits recognized typo inline before Preview & Confirm.
      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'pay TAR UMT fees in 20m',
      );
      await tester.tap(find.byKey(const Key('assistant_parse_button')));
      await tester.pumpAndSettle();
      expect(find.text('Pay TAR UMT fees'), findsOneWidget);

      await tester.tap(find.byKey(const Key('confirmation_confirm_button')));
      await tester.pumpAndSettle();

      expect(coordinator.scheduledReminders.single.title, 'Pay TAR UMT fees');
    },
  );
}
