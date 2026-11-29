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
  Completer<SpeechStatus>? pendingStartCompleter;
  int startCalls = 0;
  int stopCalls = 0;
  int installPackCalls = 0;
  int appSettingsCalls = 0;

  @override
  Stream<SpeechEvent> get events => _controller.stream;

  void emit(SpeechEvent event) {
    _controller.add(event);
  }

  @override
  Future<SpeechStatus> startListening() async {
    startCalls += 1;
    final pending = pendingStartCompleter;
    if (pending != null) {
      return pending.future;
    }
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
  Future<void> openAppSettings() async {
    appSettingsCalls += 1;
  }

  @override
  void dispose() {
    _controller.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MethodChannelSpeechBridge serializes start/stop/settings, absorbs PlatformException on stop/settings, and decodes events', () async {
    final calls = <MethodCall>[];
    const channel = MethodChannel('com.chamherman.toodoo/speech');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'startListening') {
            return 'offline_pack_missing';
          }
          if (call.method == 'openAppSettings') {
            throw PlatformException(code: 'unavailable');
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
    await bridge.openAppSettings();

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
      'openAppSettings',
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
    'Assistant mic streams live STT, guards rapid re-taps & stale transcripts over manual edits, and exposes offline/permission guidance',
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

      // 1. Missing offline pack surfaces explicit install guidance.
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

      // 2. Denied permission offers App Settings recovery.
      fakeSpeech.nextStartStatus = SpeechStatus.permissionDenied;
      await tester.tap(find.byKey(const Key('assistant_mic_button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('assistant_open_app_settings_button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('assistant_open_app_settings_button')),
      );
      await tester.pumpAndSettle();
      expect(fakeSpeech.appSettingsCalls, 1);

      // 3. Rapid double-tap while startListening() is in-flight only invokes startListening once.
      final startBeforeRapidTap = fakeSpeech.startCalls;
      fakeSpeech.pendingStartCompleter = Completer<SpeechStatus>();
      await tester.tap(find.byKey(const Key('assistant_mic_button')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('assistant_mic_button')));
      await tester.pump();
      expect(fakeSpeech.startCalls, startBeforeRapidTap + 1);

      fakeSpeech.pendingStartCompleter!.complete(SpeechStatus.listening);
      fakeSpeech.pendingStartCompleter = null;
      fakeSpeech.emit(const SpeechEvent(status: SpeechStatus.listening));
      await tester.pumpAndSettle();

      // 4. Streaming partial + manual typo fix stops listening and blocks stale late STT results.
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

      await tester.enterText(
        find.byKey(const Key('assistant_prompt_field')),
        'pay TAR UMT fees in 20m',
      );
      await tester.pump();

      // A late final transcript queued before manual edit must NOT overwrite the user's edit.
      fakeSpeech.emit(
        const SpeechEvent(
          status: SpeechStatus.idle,
          transcript: 'pay tar umt fees in 20m',
          isFinal: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('assistant_prompt_field')))
            .controller!
            .text,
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
