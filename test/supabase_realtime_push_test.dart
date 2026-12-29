import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show CallbackHandle, PluginUtilities;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';

final _inBackground = <PushSnapshot>[];

@pragma('vm:entry-point')
Future<void> _onBackgroundSnapshot(PushSnapshot snapshot) async =>
    _inBackground.add(snapshot);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('supabase_realtime_push');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late Object? Function(MethodCall call) reply;

  setUp(() {
    calls.clear();
    reply = (_) => null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply(call);
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  // What the native side sends: a tap, a snapshot. Returns the reply envelope
  // its Result gets.
  Future<ByteData?> fromAndroid(String method, Object? arguments) {
    return messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      null,
    );
  }

  // First in the file: the package sets its handler once, on the app's first
  // call to it, and Flutter holds a message from Android until then.
  test(
    'a snapshot held before stop(forgetDevice: true) reaches no later listener',
    () async {
      ServicesBinding.instance.channelBuffers.push(
        channel.name,
        channel.codec.encodeMethodCall(
          const MethodCall('snapshot', {'badge': 4, 'notifications': []}),
        ),
        (_) {},
      );

      await SupabaseRealtimePush.stop(forgetDevice: true); // sign-out
      final seen = <PushSnapshot>[];
      final subscription = SupabaseRealtimePush.snapshots.listen(seen.add);
      await pumpEventQueue();
      await subscription.cancel();

      expect(seen, isEmpty);
    },
  );

  group('device', () {
    test('returns the credentials the platform created', () async {
      reply = (_) => {'topic': 't' * 43, 'secret': 's' * 43};

      final device = await SupabaseRealtimePush.device();

      expect(device, PushDevice(topic: 't' * 43, secret: 's' * 43));
      expect(device.registerParams, {
        'p_topic': 't' * 43,
        'p_secret': 's' * 43,
        'p_platform': 'android',
      });
      expect(device.unregisterParams, {'p_topic': 't' * 43});
    });

    test('registers an iPhone as ios', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

      expect(SupabaseRealtimePush.isSupported, isTrue);
      expect(
        const PushDevice(topic: 't', secret: 's').registerParams['p_platform'],
        'ios',
      );
    });

    test('never prints the secret', () {
      const device = PushDevice(topic: 'topic', secret: 'do-not-log-me');

      expect(device.toString(), isNot(contains('do-not-log-me')));
    });

    test('fails when the platform returns no credentials', () async {
      reply = (_) => null;

      await expectLater(SupabaseRealtimePush.device(), throwsStateError);
    });

    test('throws where unsupported, with no dead device', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      await expectLater(
        SupabaseRealtimePush.device(),
        throwsA(isA<UnsupportedError>()),
      );
      expect(calls, isEmpty);
    });
  });

  group('start', () {
    test('sends the whole configuration with its defaults', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
      );

      expect(calls.single.method, 'start');
      expect(calls.single.arguments, {
        'supabaseUrl': 'https://xyz.supabase.co',
        'publishableKey': 'anon',
        'snapshotFunction': 'realtime_push_snapshot',
        'channelName': null,
        'connectedTitle': null,
        'connectedText': null,
        'smallIcon': null,
        'color': null,
        'channels': <String, String>{},
        'channelImportance': <String, String>{},
        'channelSound': <String, String>{},
        'channelVibration': <String, List<int>>{},
        'foregroundService': true,
        'keepAliveWhileCharging': false,
        'deliveryReceipts': false,
        'privateChannel': false,
        'onScreen': 'alert',
        'replyTimeout': 5000,
        'allowCleartext': false,
      });
    });

    test('sends color as an ARGB int', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        color: const Color(0xFFFF6D00),
      );
      expect((calls.single.arguments as Map)['color'], 0xFFFF6D00);
    });

    test('sends foregroundService', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        foregroundService: false,
      );
      expect((calls.single.arguments as Map)['foregroundService'], false);
    });

    test('sends keepAliveWhileCharging', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        keepAliveWhileCharging: true,
      );
      expect((calls.single.arguments as Map)['keepAliveWhileCharging'], true);
    });

    test('sends deliveryReceipts', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        deliveryReceipts: true,
      );
      expect((calls.single.arguments as Map)['deliveryReceipts'], true);
    });

    test('sends privateChannel', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        privateChannel: true,
      );
      expect((calls.single.arguments as Map)['privateChannel'], true);
    });

    test('sends onScreen by name', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        onScreen: PushOnScreen.silent,
      );
      expect((calls.single.arguments as Map)['onScreen'], 'silent');
    });

    test('sends replyTimeout in milliseconds, from 1 to 7 seconds', () async {
      for (final timeout in [
        Duration.zero,
        const Duration(milliseconds: 999),
        const Duration(milliseconds: 7001),
      ]) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: 'anon',
            replyTimeout: timeout,
          ),
          throwsArgumentError,
          reason: '$timeout',
        );
      }
      expect(calls, isEmpty);

      for (final seconds in [1, 7]) {
        await SupabaseRealtimePush.start(
          supabaseUrl: Uri.parse('https://xyz.supabase.co'),
          publishableKey: 'anon',
          replyTimeout: Duration(seconds: seconds),
        );
      }
      expect(
        [for (final call in calls) (call.arguments as Map)['replyTimeout']],
        [1000, 7000],
      );
    });

    test('sends the extra channels and rejects empty ids or names', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        channels: {'offers': 'Offers'},
      );
      expect((calls.single.arguments as Map)['channels'], {'offers': 'Offers'});

      for (final channels in <Map<String, Object>>[
        {' ': 'Offers'},
        {'offers': ''},
        {'offers': const PushChannel(' ')},
        {'offers': 1},
      ]) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: 'anon',
            channels: channels,
          ),
          throwsArgumentError,
          reason: '$channels',
        );
      }
      expect(calls, hasLength(1));
    });

    test('sends each PushChannel importance apart from its name', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        channels: {
          'chat': 'Chat',
          'news': const PushChannel('News', importance: PushImportance.medium),
          'offers': const PushChannel('Offers', importance: PushImportance.low),
          'alarms': const PushChannel(
            'Alarms',
            importance: PushImportance.urgent,
          ),
        },
      );

      final arguments = calls.single.arguments as Map;
      expect(arguments['channels'], {
        'chat': 'Chat',
        'news': 'News',
        'offers': 'Offers',
        'alarms': 'Alarms',
      });
      expect(arguments['channelImportance'], {
        'news': 'medium',
        'offers': 'low',
        'alarms': 'urgent',
      });
    });

    test('sends a PushChannel sound and vibration and rejects a vibration that '
        'never vibrates', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        channels: {
          'chat': const PushChannel('Chat'),
          // The codec would send it as a long[], not a list.
          'tasks': PushChannel(
            'Tasks',
            sound: 'new_task',
            vibration: Int64List.fromList([0, 400, 200, 400]),
          ),
        },
      );

      final arguments = calls.single.arguments as Map;
      expect(arguments['channelSound'], {'tasks': 'new_task'});
      expect(arguments['channelVibration'], {
        'tasks': allOf(isNot(isA<TypedData>()), [0, 400, 200, 400]),
      });

      for (final vibration in [
        <int>[],
        [0, 0],
        [0, 400, -200, 400],
        // Only waits: the 1st, 3rd… values are pauses.
        [500],
        [400, 0, 300],
      ]) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: 'anon',
            channels: {'tasks': PushChannel('Tasks', vibration: vibration)},
          ),
          throwsArgumentError,
          reason: '$vibration',
        );
      }
      // Android would keep the default sound for that channel id for good.
      for (final sound in ['new_task.ogg', 'raw/new_task', 'New_Task', '']) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: 'anon',
            channels: {'tasks': PushChannel('Tasks', sound: sound)},
          ),
          throwsArgumentError,
          reason: sound,
        );
      }
      expect(calls, hasLength(1));
    });

    test('sends a channel without sound or vibration as an empty sound and '
        'pattern, and rejects one that also names them', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
        channels: {
          'vibrate_only': const PushChannel(
            'Vibrate only',
            playSound: false,
            vibration: [0, 180],
          ),
          'sound_only': const PushChannel('Sound only', enableVibration: false),
        },
      );

      final arguments = calls.single.arguments as Map;
      expect(arguments['channelSound'], {'vibrate_only': ''});
      expect(arguments['channelVibration'], {
        'vibrate_only': [0, 180],
        'sound_only': isEmpty,
      });

      for (final channel in [
        const PushChannel('Tasks', playSound: false, sound: 'new_task'),
        const PushChannel('Tasks', enableVibration: false, vibration: [0, 400]),
      ]) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: 'anon',
            channels: {'tasks': channel},
          ),
          throwsArgumentError,
        );
      }
      expect(calls, hasLength(1));
    });

    test('rejects a URL that is not http or https', () async {
      for (final url in ['wss://xyz.supabase.co', 'xyz.supabase.co', '']) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse(url),
            publishableKey: 'k',
          ),
          throwsArgumentError,
          reason: url,
        );
      }
      expect(calls, isEmpty);
    });

    test('rejects an empty anon key', () async {
      await expectLater(
        SupabaseRealtimePush.start(
          supabaseUrl: Uri.parse('https://xyz.supabase.co'),
          publishableKey: '  ',
        ),
        throwsArgumentError,
      );
    });

    test('sends the key trimmed, as read from a file', () async {
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: ' sb_publishable_abc\n',
      );

      expect(
        (calls.single.arguments as Map)['publishableKey'],
        'sb_publishable_abc',
      );
    });

    test(
      'refuses a key Android cannot send as a header, never echoing it',
      () async {
        for (final key in ['sb_publishable_a\nb', 'sb_publishable_é']) {
          await expectLater(
            SupabaseRealtimePush.start(
              supabaseUrl: Uri.parse('https://xyz.supabase.co'),
              publishableKey: key,
            ),
            throwsA(
              isA<ArgumentError>().having(
                (e) => e.toString(),
                'message',
                isNot(contains('sb_publishable_')),
              ),
            ),
            reason: key,
          );
        }
        expect(calls, isEmpty);
      },
    );

    // Built here: a JWT literal in the repo trips the secret scanner.
    String part(String json) =>
        base64Url.encode(utf8.encode(json)).replaceAll('=', '');
    String jwt(String role) =>
        '${part('{"alg":"HS256"}')}.${part('{"role":"$role"}')}.signature';

    test('refuses a secret or service_role key, never echoing it', () async {
      for (final key in ['sb_secret_abc', jwt('service_role')]) {
        await expectLater(
          SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: key,
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.toString(),
              'message',
              isNot(contains(key)),
            ),
          ),
          reason: key,
        );
      }
      expect(calls, isEmpty);
    });

    test(
      'accepts a publishable key, an anon JWT and one it cannot parse',
      () async {
        for (final key in ['sb_publishable_abc', jwt('anon'), 'eyJ.not.json']) {
          await SupabaseRealtimePush.start(
            supabaseUrl: Uri.parse('https://xyz.supabase.co'),
            publishableKey: key,
          );
        }
        expect(calls, hasLength(3));
      },
    );

    test('refuses cleartext http outside local development', () async {
      await expectLater(
        SupabaseRealtimePush.start(
          supabaseUrl: Uri.parse('http://192.168.1.10'),
          publishableKey: 'anon',
        ),
        throwsArgumentError,
      );
      expect(calls, isEmpty);

      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('http://10.0.2.2:54321'),
        publishableKey: 'anon',
      );
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('http://192.168.1.10'),
        publishableKey: 'anon',
        allowCleartext: true,
      );
      expect(calls, hasLength(2));
      expect((calls.last.arguments as Map)['allowCleartext'], true);
    });

    test(
      'rejects a function name that would change the request path',
      () async {
        for (final name in ['', 'a/b', '../rpc', 'x?y=1', '1abc', 'a' * 64]) {
          await expectLater(
            SupabaseRealtimePush.start(
              supabaseUrl: Uri.parse('https://xyz.supabase.co'),
              publishableKey: 'anon',
              snapshotFunction: name,
            ),
            throwsArgumentError,
            reason: name,
          );
        }
        expect(calls, isEmpty);
      },
    );

    test(
      'checks a webPushPublicKey, and does not send it to Android',
      () async {
        final point = Uint8List(65)..[0] = 4;
        for (final key in [
          '',
          'not base64!',
          base64Url.encode(point.sublist(1)),
          base64Url.encode(Uint8List(65)),
        ]) {
          await expectLater(
            SupabaseRealtimePush.start(
              supabaseUrl: Uri.parse('https://xyz.supabase.co'),
              publishableKey: 'anon',
              webPushPublicKey: key,
            ),
            throwsArgumentError,
            reason: key,
          );
        }
        expect(calls, isEmpty);

        await SupabaseRealtimePush.start(
          supabaseUrl: Uri.parse('https://xyz.supabase.co'),
          publishableKey: 'anon',
          // As `npx web-push generate-vapid-keys` prints it: no padding.
          webPushPublicKey: base64Url.encode(point).replaceAll('=', ''),
        );
        expect(calls.single.arguments, isNot(contains('webPushPublicKey')));
      },
    );

    test('still validates where unsupported, then does nothing', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      await expectLater(
        SupabaseRealtimePush.start(supabaseUrl: Uri(), publishableKey: 'k'),
        throwsArgumentError,
      );
      await SupabaseRealtimePush.start(
        supabaseUrl: Uri.parse('https://xyz.supabase.co'),
        publishableKey: 'anon',
      );
      expect(calls, isEmpty);
    });
  });

  test('stop passes forgetDevice', () async {
    await SupabaseRealtimePush.stop();
    await SupabaseRealtimePush.stop(forgetDevice: true);

    expect(calls.map((c) => c.arguments), [
      {'forgetDevice': false},
      {'forgetDevice': true},
    ]);
  });

  test('setFocus passes the id, and null to clear it', () async {
    await SupabaseRealtimePush.setFocus('chat:42');
    await SupabaseRealtimePush.setFocus(null);

    expect(calls.map((c) => c.method), ['setFocus', 'setFocus']);
    expect(calls.map((c) => c.arguments), [
      {'id': 'chat:42'},
      {'id': null},
    ]);
  });

  test('status maps the platform names, unknown ones to stopped', () async {
    for (final (name, status) in [
      ('running', PushStatus.running),
      ('rejected', PushStatus.rejected),
      ('stopped', PushStatus.stopped),
      ('unregistered', PushStatus.unregistered),
      ('something-new', PushStatus.stopped),
      (null, PushStatus.stopped),
    ]) {
      reply = (_) => name;
      expect(await SupabaseRealtimePush.status(), status, reason: '$name');
    }
  });

  test('lastError reads the reason and its time, null when none', () async {
    reply = (_) => {
      'reason': 'snapshot failed: HTTP 404 (PGRST202)',
      'at': 1767225600000,
    };

    final error = await SupabaseRealtimePush.lastError();

    expect(calls.single.method, 'lastError');
    expect(error?.reason, 'snapshot failed: HTTP 404 (PGRST202)');
    expect(error?.at, DateTime.fromMillisecondsSinceEpoch(1767225600000));

    reply = (_) => null;
    expect(await SupabaseRealtimePush.lastError(), isNull);
  });

  test(
    'battery and permission answer false when the platform says nothing',
    () async {
      reply = (_) => null;

      expect(
        await SupabaseRealtimePush.isIgnoringBatteryOptimizations(),
        isFalse,
      );
      expect(await SupabaseRealtimePush.openAutostartSettings(), isFalse);
      expect(
        await SupabaseRealtimePush.requestNotificationPermission(),
        isFalse,
      );
      expect(await SupabaseRealtimePush.areNotificationsEnabled(), isFalse);
      expect(await SupabaseRealtimePush.canUseFullScreenIntent(), isFalse);
    },
  );

  test('openAutostartSettings says whether a maker screen opened', () async {
    reply = (_) => true;

    expect(await SupabaseRealtimePush.openAutostartSettings(), isTrue);
    expect(calls.single.method, 'openAutostartSettings');
  });

  test('notification settings: the check and the page', () async {
    reply = (_) => true;

    expect(await SupabaseRealtimePush.areNotificationsEnabled(), isTrue);
    await SupabaseRealtimePush.openNotificationSettings();

    expect(calls.map((c) => c.method), [
      'areNotificationsEnabled',
      'openNotificationSettings',
    ]);
  });

  test('full screen: the check and the page', () async {
    reply = (_) => true;

    expect(await SupabaseRealtimePush.canUseFullScreenIntent(), isTrue);
    await SupabaseRealtimePush.openFullScreenIntentSettings();

    expect(calls.map((c) => c.method), [
      'canUseFullScreenIntent',
      'openFullScreenIntentSettings',
    ]);
  });

  group('taps', () {
    test('launchTap decodes the data JSON', () async {
      reply = (_) => {'id': 'chat:42', 'data': '{"route":"/chat/42","n":1}'};

      final tap = await SupabaseRealtimePush.launchTap();

      expect(tap?.id, 'chat:42');
      expect(tap?.data, {'route': '/chat/42', 'n': 1});
    });

    test('launchTap is null when the app was not opened by a tap', () async {
      reply = (_) => null;

      expect(await SupabaseRealtimePush.launchTap(), isNull);
    });

    test('a tap without data has an empty map', () async {
      reply = (_) => {'id': 'x', 'data': null};

      expect((await SupabaseRealtimePush.launchTap())?.data, isEmpty);
    });

    test(
      'taps while running reach the stream, malformed ones do not',
      () async {
        final received = <PushTap>[];
        final subscription = SupabaseRealtimePush.taps.listen(received.add);

        await fromAndroid('tap', {'id': 'a', 'data': '{"k":"v"}'});
        await fromAndroid('tap', {'data': '{}'}); // no id
        await fromAndroid('tap', 'garbage');
        await fromAndroid('tap', {'id': 'b'});
        await pumpEventQueue();
        await subscription.cancel();

        expect(received.map((t) => t.id), ['a', 'b']);
        expect(received.first.data, {'k': 'v'});
      },
    );

    test('a tap with no listener is refused, so Android keeps it', () async {
      await SupabaseRealtimePush.launchTap(); // sets the tap handler

      final refused = await fromAndroid('tap', {'id': 'a'});
      expect(
        () => channel.codec.decodeEnvelope(refused!),
        throwsA(isA<PlatformException>()),
      );

      final received = <PushTap>[];
      final subscription = SupabaseRealtimePush.taps.listen(received.add);
      final taken = await fromAndroid('tap', {'id': 'b'});
      await pumpEventQueue();
      await subscription.cancel();

      expect(channel.codec.decodeEnvelope(taken!), isNull);
      expect(received.map((t) => t.id), ['b']);
    });
  });

  group('snapshots', () {
    // What the service builds after it applied a snapshot.
    const applied = {
      'badge': 3,
      'notifications': [
        {
          'id': 'chat:42',
          'revision': 1017,
          'title': 'Ana',
          'body': 'See you at 3',
          'data': '{"route":"/chat/42"}',
        },
        {'id': 'x', 'revision': 1, 'title': 'Hi', 'body': null, 'data': null},
      ],
    };

    void expectApplied(PushSnapshot? snapshot) {
      expect(snapshot?.badge, 3);
      final [chat, x] = snapshot!.notifications;
      expect(
        [chat.id, chat.revision, chat.title, chat.body],
        ['chat:42', 1017, 'Ana', 'See you at 3'],
      );
      expect(chat.data, {'route': '/chat/42'});
      expect([x.id, x.body, x.data], ['x', null, isEmpty]);
      // Without onScreen: silent the service never sets it.
      expect([chat.silencedOnScreen, x.silencedOnScreen], [false, false]);
      expect([chat.silent, x.silent], [false, false]);
    }

    test('lastSnapshot decodes the last one, null when none', () async {
      reply = (_) => applied;

      expectApplied(await SupabaseRealtimePush.lastSnapshot());
      expect(calls.single.method, 'lastSnapshot');

      reply = (_) => null;
      expect(await SupabaseRealtimePush.lastSnapshot(), isNull);
    });

    test('each snapshot from the service reaches the stream', () async {
      final received = <PushSnapshot>[];
      final subscription = SupabaseRealtimePush.snapshots.listen(received.add);

      await fromAndroid('snapshot', applied);
      await fromAndroid('snapshot', {'badge': null, 'notifications': []});
      await pumpEventQueue();
      await subscription.cancel();

      expect(received, hasLength(2));
      expectApplied(received.first);
      expect(received.last.badge, isNull);
      expect(received.last.notifications, isEmpty);
    });

    test(
      'marks a silent entry and what onScreen: silent kept from ringing',
      () async {
        final received = <PushSnapshot>[];
        final subscription = SupabaseRealtimePush.snapshots.listen(
          received.add,
        );

        await fromAndroid('snapshot', {
          'badge': null,
          'notifications': [
            {'id': 'a', 'revision': 2, 'title': 'A', 'silencedOnScreen': true},
            {'id': 'b', 'revision': 1, 'title': 'B', 'silent': true},
          ],
        });
        await pumpEventQueue();
        await subscription.cancel();

        final [a, b] = received.single.notifications;
        expect([a.silencedOnScreen, b.silencedOnScreen], [true, false]);
        expect([a.silent, b.silent], [false, true]);
      },
    );
  });

  group('onBackgroundSnapshot', () {
    test(
      'sends the callback handles of the dispatcher and the handler',
      () async {
        await SupabaseRealtimePush.onBackgroundSnapshot(_onBackgroundSnapshot);

        final [call] = calls;
        expect(call.method, 'onBackgroundSnapshot');
        expect(
          (call.arguments as Map)['handler'],
          PluginUtilities.getCallbackHandle(
            _onBackgroundSnapshot,
          )!.toRawHandle(),
        );
        expect((call.arguments as Map)['dispatcher'], isA<int>());
      },
    );

    test('null sends no handle, which turns it off', () async {
      await SupabaseRealtimePush.onBackgroundSnapshot(null);

      final [call] = calls;
      expect(call.method, 'onBackgroundSnapshot');
      expect(call.arguments, {'handler': null});
    });

    test('a closure throws, and nothing is sent', () async {
      await expectLater(
        SupabaseRealtimePush.onBackgroundSnapshot((_) async {}),
        throwsArgumentError,
      );
      expect(calls, isEmpty);
    });

    test('the dispatcher runs the handler with each snapshot', () async {
      await SupabaseRealtimePush.onBackgroundSnapshot(_onBackgroundSnapshot);
      final arguments = calls.single.arguments as Map;
      const background = MethodChannel('supabase_realtime_push/background');
      addTearDown(() => background.setMethodCallHandler(null));
      _inBackground.clear();

      // What the headless engine runs, then what Android sends it.
      final dispatcher = PluginUtilities.getCallbackFromHandle(
        CallbackHandle.fromRawHandle(arguments['dispatcher'] as int),
      );
      (dispatcher! as void Function())();
      await messenger.handlePlatformMessage(
        background.name,
        background.codec.encodeMethodCall(
          MethodCall('snapshot', {
            'handler': arguments['handler'],
            'snapshot': {
              'badge': 2,
              'notifications': [
                {'id': 'a', 'revision': 1, 'title': 'Hi', 'data': '{"k":1}'},
              ],
            },
          }),
        ),
        null,
      );

      final [snapshot] = _inBackground;
      expect(snapshot.badge, 2);
      expect(snapshot.notifications.single.data, {'k': 1});
    });
  });

  test('where unsupported everything but device is a quiet no-op', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

    expect(SupabaseRealtimePush.isSupported, isFalse);
    await SupabaseRealtimePush.stop();
    expect(await SupabaseRealtimePush.status(), PushStatus.stopped);
    expect(await SupabaseRealtimePush.lastError(), isNull);
    expect(
      await SupabaseRealtimePush.isIgnoringBatteryOptimizations(),
      isFalse,
    );
    await SupabaseRealtimePush.requestIgnoreBatteryOptimizations();
    expect(await SupabaseRealtimePush.openAutostartSettings(), isFalse);
    await SupabaseRealtimePush.openConnectedNotificationSettings();
    await SupabaseRealtimePush.openNotificationSettings();
    await SupabaseRealtimePush.setFocus('chat:42');
    expect(await SupabaseRealtimePush.requestNotificationPermission(), isFalse);
    expect(await SupabaseRealtimePush.areNotificationsEnabled(), isFalse);
    expect(await SupabaseRealtimePush.canUseFullScreenIntent(), isFalse);
    await SupabaseRealtimePush.openFullScreenIntentSettings();
    expect(await SupabaseRealtimePush.launchTap(), isNull);
    expect(await SupabaseRealtimePush.lastSnapshot(), isNull);
    await SupabaseRealtimePush.onBackgroundSnapshot(_onBackgroundSnapshot);
    expect(calls, isEmpty);
  });
}
