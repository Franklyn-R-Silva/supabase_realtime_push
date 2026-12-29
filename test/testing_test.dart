import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';
import 'package:supabase_realtime_push/testing.dart';

@pragma('vm:entry-point')
Future<void> _onBackgroundSnapshot(PushSnapshot snapshot) async {}

void main() {
  late FakeSupabaseRealtimePush push;

  setUp(() => push = FakeSupabaseRealtimePush.install());
  // Runs after the fake's own tear-down: the next test must not reach it.
  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    expect(
      messenger.checkMockMessageHandler('supabase_realtime_push', null),
      isTrue,
    );
  });

  // First in the file: the package sets its handler once, on the app's first
  // call to it, and Flutter holds a message from Android until then.
  test(
    'a tap before the app first calls the package waits for that call',
    () async {
      await push.emitTap(const PushTap(id: 'chat:1'));
      expect(push.launchTap, isNull);

      // As on a phone, the call reaches Android before the package refuses the
      // tap nothing listens to, which then waits for the next launchTap.
      expect(await SupabaseRealtimePush.launchTap(), isNull);
      expect((await SupabaseRealtimePush.launchTap())?.id, 'chat:1');
    },
  );

  // One check for each public member of SupabaseRealtimePush, through the fake.
  final checks = <String, Future<void> Function()>{
    'isSupported': () async {
      expect(SupabaseRealtimePush.isSupported, isTrue);
    },
    'device': () async {
      expect(await SupabaseRealtimePush.device(), push.device);
      expect(push.status, PushStatus.unregistered);
    },
    'start': () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
      );
      expect(push.calls.single.method, 'start');
      expect((push.calls.single.arguments as Map)['publishableKey'], 'anon');
      expect(push.status, PushStatus.running);
    },
    'stop': () async {
      // No device pair to keep yet, as on Android.
      await SupabaseRealtimePush.stop();
      expect(push.status, PushStatus.unregistered);

      push.status = PushStatus.running;
      await push.emitSnapshot(const PushSnapshot(badge: 1));
      await SupabaseRealtimePush.stop();
      expect(push.status, PushStatus.stopped);
      expect(push.lastSnapshot, isNull);

      push.launchTap = const PushTap(id: 'previous user');
      await SupabaseRealtimePush.stop(forgetDevice: true);
      expect(push.status, PushStatus.unregistered);
      expect(push.launchTap, isNull);
      expect(push.calls.map((c) => c.arguments), [
        {'forgetDevice': false},
        {'forgetDevice': false},
        {'forgetDevice': true},
      ]);
    },
    'status': () async {
      expect(await SupabaseRealtimePush.status(), PushStatus.unregistered);
      push.status = PushStatus.rejected;
      expect(await SupabaseRealtimePush.status(), PushStatus.rejected);
    },
    'lastError': () async {
      expect(await SupabaseRealtimePush.lastError(), isNull);
      push.lastError = PushError(reason: 'join refused', at: DateTime(2026));
      final error = await SupabaseRealtimePush.lastError();
      expect([error?.reason, error?.at], ['join refused', DateTime(2026)]);

      // A snapshot that works clears it, as on Android.
      await push.emitSnapshot(const PushSnapshot());
      expect(await SupabaseRealtimePush.lastError(), isNull);
    },
    'setFocus': () async {
      await SupabaseRealtimePush.setFocus('chat:42');
      await SupabaseRealtimePush.setFocus(null);
      expect(push.calls.map((c) => c.arguments), [
        {'id': 'chat:42'},
        {'id': null},
      ]);
    },
    'isIgnoringBatteryOptimizations': () async {
      expect(
        await SupabaseRealtimePush.isIgnoringBatteryOptimizations(),
        false,
      );
      push.ignoringBatteryOptimizations = true;
      expect(await SupabaseRealtimePush.isIgnoringBatteryOptimizations(), true);
    },
    'requestIgnoreBatteryOptimizations': () async {
      await SupabaseRealtimePush.requestIgnoreBatteryOptimizations();
      expect(push.calls.single.method, 'requestIgnoreBatteryOptimizations');
    },
    'openAutostartSettings': () async {
      expect(await SupabaseRealtimePush.openAutostartSettings(), false);
      push.autostartSettings = true;
      expect(await SupabaseRealtimePush.openAutostartSettings(), true);
    },
    'openConnectedNotificationSettings': () async {
      await SupabaseRealtimePush.openConnectedNotificationSettings();
      expect(push.calls.single.method, 'openConnectedNotificationSettings');
    },
    'requestNotificationPermission': () async {
      expect(await SupabaseRealtimePush.requestNotificationPermission(), true);
      push.notificationsEnabled = false;
      expect(await SupabaseRealtimePush.requestNotificationPermission(), false);
    },
    'areNotificationsEnabled': () async {
      expect(await SupabaseRealtimePush.areNotificationsEnabled(), true);
      push.notificationsEnabled = false;
      expect(await SupabaseRealtimePush.areNotificationsEnabled(), false);
    },
    'openNotificationSettings': () async {
      await SupabaseRealtimePush.openNotificationSettings();
      expect(push.calls.single.method, 'openNotificationSettings');
    },
    'canUseFullScreenIntent': () async {
      expect(await SupabaseRealtimePush.canUseFullScreenIntent(), false);
      push.canUseFullScreenIntent = true;
      expect(await SupabaseRealtimePush.canUseFullScreenIntent(), true);
    },
    'openFullScreenIntentSettings': () async {
      await SupabaseRealtimePush.openFullScreenIntentSettings();
      expect(push.calls.single.method, 'openFullScreenIntentSettings');
    },
    'launchTap': () async {
      push.launchTap = const PushTap(id: 'chat:42', data: {'route': '/c/42'});
      final tap = await SupabaseRealtimePush.launchTap();
      expect(
        [tap?.id, tap?.data],
        [
          'chat:42',
          {'route': '/c/42'},
        ],
      );
      expect(await SupabaseRealtimePush.launchTap(), isNull);
    },
    'taps': () async {
      final received = <PushTap>[];
      final subscription = SupabaseRealtimePush.taps.listen(received.add);
      await push.emitTap(const PushTap(id: 'a', data: {'k': 'v'}));
      await subscription.cancel();
      expect(
        [received.single.id, received.single.data],
        [
          'a',
          {'k': 'v'},
        ],
      );
      expect(push.launchTap, isNull);

      // Nothing listens: it waits for launchTap, as on Android.
      await push.emitTap(const PushTap(id: 'b'));
      expect((await SupabaseRealtimePush.launchTap())?.id, 'b');
    },
    'snapshots': () async {
      final received = <PushSnapshot>[];
      final subscription = SupabaseRealtimePush.snapshots.listen(received.add);
      await push.emitSnapshot(
        const PushSnapshot(
          badge: 3,
          notifications: [
            PushNotification(
              id: 'chat:42',
              revision: 7,
              title: 'Ana',
              body: 'Hi',
              data: {'route': '/c/42'},
            ),
            PushNotification(
              id: 'chat:43',
              revision: 1,
              title: 'Bia',
              silent: true,
              silencedOnScreen: true,
            ),
          ],
        ),
      );
      await subscription.cancel();
      final snapshot = received.single;
      final [n, silenced] = snapshot.notifications;
      expect(
        [
          snapshot.badge,
          n.id,
          n.revision,
          n.title,
          n.body,
          n.data,
          n.silencedOnScreen,
        ],
        [
          3,
          'chat:42',
          7,
          'Ana',
          'Hi',
          {'route': '/c/42'},
          false,
        ],
      );
      expect(
        [silenced.id, silenced.silent, silenced.silencedOnScreen],
        ['chat:43', true, true],
      );
    },
    'lastSnapshot': () async {
      expect(await SupabaseRealtimePush.lastSnapshot(), isNull);
      await push.emitSnapshot(const PushSnapshot(badge: 2));
      expect((await SupabaseRealtimePush.lastSnapshot())?.badge, 2);
    },
    'onBackgroundSnapshot': () async {
      await SupabaseRealtimePush.onBackgroundSnapshot(_onBackgroundSnapshot);
      await SupabaseRealtimePush.onBackgroundSnapshot(null);
      expect(push.calls.map((c) => c.method), [
        'onBackgroundSnapshot',
        'onBackgroundSnapshot',
      ]);
      expect(push.calls.last.arguments, {'handler': null});
    },
  };

  test('checks every public member of SupabaseRealtimePush', () {
    final source = File('lib/supabase_realtime_push.dart').readAsStringSync();
    final api = source.substring(source.indexOf('class SupabaseRealtimePush'));
    final members = RegExp(
      r'^  static [^=;(]+? (?:get )?([A-Za-z]\w*)(?:\(| =>| \{)',
      multiLine: true,
    ).allMatches(api).map((m) => m[1]);

    expect(members, unorderedEquals(checks.keys));
  });

  for (final MapEntry(:key, :value) in checks.entries) {
    test(key, value);
  }

  testWidgets('drives a widget', (tester) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: StreamBuilder<PushSnapshot>(
          stream: SupabaseRealtimePush.snapshots,
          builder: (context, s) => Text('unread ${s.data?.badge}'),
        ),
      ),
    );
    await push.emitSnapshot(const PushSnapshot(badge: 3));
    await tester.pump();

    expect(find.text('unread 3'), findsOneWidget);
  });
}
