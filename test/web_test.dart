// flutter test --platform chrome test/web_test.dart
@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:supabase_realtime_push/src/web.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';

@JS('eval')
external void _eval(String script);

/// [method] as the package's channel sends it to the web side. In a test, the
/// framework's messages never reach the registrar on their own.
Future<Object?> _call(String method, [Object? arguments]) {
  const codec = StandardMethodCodec();
  final reply = Completer<Object?>();
  webPluginRegistrar.handleFrameworkMessage(
    'supabase_realtime_push',
    codec.encodeMethodCall(MethodCall(method, arguments)),
    // Future.sync: an error envelope fails the call, as on the framework side.
    (data) => reply.complete(Future.sync(() => codec.decodeEnvelope(data!))),
  );
  return reply.future;
}

void main() {
  // For SupabaseRealtimePush's handler on the channel, which gets the snapshots.
  TestWidgetsFlutterBinding.ensureInitialized();

  test('calls made together while the worker installs all return', () async {
    // A worker still installing, which answers every call "running". Its
    // onstatechange is one slot, as a browser's: when it activates, the
    // handler set last and the listeners hear it.
    _eval('''(() => {
      const worker = new EventTarget();
      worker.state = 'installing';
      worker.onstatechange = null;
      worker.postMessage = (message, [port]) => port.postMessage({ value: 'running' });
      const registration = { installing: worker, waiting: null, active: null };
      Object.defineProperty(navigator, 'serviceWorker', {
        configurable: true,
        value: { register: async () => registration, addEventListener() {}, startMessages() {} },
      });
      globalThis.activateFakeWorker = () => {
        worker.state = 'activated';
        const event = new Event('statechange');
        worker.onstatechange?.(event);
        worker.dispatchEvent(event);
      };
    })()''');
    SupabaseRealtimePushWeb.registerWith(webPluginRegistrar);

    // As the example app's initState does on a first visit.
    final calls = Future.wait([_call('launchTap'), _call('status')]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    _eval('activateFakeWorker()');

    expect(await calls.timeout(const Duration(seconds: 5)), [
      'running',
      'running',
    ]);
  });

  test('snapshots from the worker reach Dart and lastSnapshot, until a stop '
      'or the null it posts', () async {
    // An active worker that answers lastError, and every other call with the
    // message it got.
    _eval('''(() => {
      const workers = new EventTarget();
      const worker = {
        state: 'activated',
        postMessage: (message, [port]) => port.postMessage({
          value: message.method === 'lastError' ? { reason: 'snapshot failed: HTTP 401', at: 1 } : message,
        }),
      };
      workers.register = async () => ({ active: worker, waiting: null, installing: null });
      workers.startMessages = () => {};
      Object.defineProperty(navigator, 'serviceWorker', { configurable: true, value: workers });
      // isSupported, should this Chrome lack them.
      globalThis.PushManager ??= function () {};
      globalThis.Notification ??= function () {};
      globalThis.fromWorker = (snapshot) =>
        workers.dispatchEvent(new MessageEvent('message', { data: { supabaseRealtimePushSnapshot: snapshot } }));
    })()''');
    SupabaseRealtimePushWeb.registerWith(webPluginRegistrar);
    const posted =
        '{ badge: 2, notifications: [{ id: "a", revision: 3, title: "A", '
        'body: null, data: \'{"chat":7}\' }] }';

    // Another tab's stop(forgetDevice: true) before this tab's Dart listens:
    // Flutter holds the channel's last message until then, and hands it over
    // once Dart listens, unless a newer message replaced it meanwhile.
    _eval('fromWorker({ badge: 9, notifications: [] })');
    _eval('fromWorker(null)');
    final next = SupabaseRealtimePush.snapshots.first;
    await Future<void>.delayed(Duration.zero);
    _eval('fromWorker($posted)');
    final snapshot = await next.timeout(const Duration(seconds: 5));
    expect(snapshot.badge, 2);
    expect(snapshot.notifications.single.revision, 3);
    expect(snapshot.notifications.single.data, {'chat': 7});
    expect(await _call('lastSnapshot'), isA<Map<Object?, Object?>>());

    await _call('stop');
    expect(await _call('lastSnapshot'), isNull);
    // What another tab's stop, or a rejected device, posts every tab.
    _eval('fromWorker($posted)');
    _eval('fromWorker(null)');
    expect(await _call('lastSnapshot'), isNull);

    expect(await _call('lastError'), {
      'reason': 'snapshot failed: HTTP 401',
      'at': 1,
    });
    expect(
      await _call('setFocus', {'id': 'chat:7'}),
      allOf(containsPair('method', 'setFocus'), containsPair('id', 'chat:7')),
    );
  });

  test('start asks for the permission and hands the worker its answer with '
      'what it subscribes with', () async {
    // An active worker that refuses start without the permission, as the real
    // one does, and answers every other call with the message it got. The
    // permission is the stand-in prompt's: `answer` is what the user picks.
    _eval('''(() => {
      const workers = new EventTarget();
      const worker = {
        state: 'activated',
        postMessage: (message, [port]) => port.postMessage(
          message.method === 'start' && !message.notifications
            ? { error: 'notification permission not granted' }
            : { value: message },
        ),
      };
      workers.register = async () => ({ active: worker, waiting: null, installing: null });
      workers.startMessages = () => {};
      Object.defineProperty(navigator, 'serviceWorker', { configurable: true, value: workers });
      globalThis.PushManager ??= function () {};
      let permission = 'default';
      Object.defineProperty(globalThis, 'Notification', {
        configurable: true,
        value: {
          get permission() { return permission; },
          requestPermission: async () => (permission = globalThis.answer),
        },
      });
    })()''');
    SupabaseRealtimePushWeb.registerWith(webPluginRegistrar);
    const arguments = {
      'supabaseUrl': 'https://ref.supabase.co',
      'publishableKey': 'sb_publishable_x',
      'snapshotFunction': 'realtime_push_snapshot',
      'webPushPublicKey': 'BPublicKey',
    };

    expect(await _call('areNotificationsEnabled'), isFalse);
    _eval('answer = "denied"');
    await expectLater(
      _call('start', arguments),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'start_failed')
            .having(
              (e) => e.message,
              'message',
              'notification permission not granted',
            ),
      ),
    );
    expect(await _call('areNotificationsEnabled'), isFalse);

    _eval('answer = "granted"');
    expect(await _call('requestNotificationPermission'), isTrue);
    expect(await _call('areNotificationsEnabled'), isTrue);
    expect(await _call('start', arguments), {
      ...arguments,
      'method': 'start',
      'notifications': true,
      'appUrl': isA<String>(),
    });
  });

  test('a tap reaches taps, or waits for launchTap while nothing listens, '
      'but not past a stop that forgets the device', () async {
    // An active worker that answers every call with null, and posts taps.
    _eval('''(() => {
      const workers = new EventTarget();
      const worker = { state: 'activated', postMessage: (message, [port]) => port.postMessage({ value: null }) };
      workers.register = async () => ({ active: worker, waiting: null, installing: null });
      workers.startMessages = () => {};
      Object.defineProperty(navigator, 'serviceWorker', { configurable: true, value: workers });
      globalThis.tap = (id) => workers.dispatchEvent(
        new MessageEvent('message', { data: { supabaseRealtimePushTap: { id, data: '{"chat":7}' } } }),
      );
      globalThis.forget = () => workers.dispatchEvent(
        new MessageEvent('message', { data: { supabaseRealtimePushForget: true } }),
      );
    })()''');
    SupabaseRealtimePushWeb.registerWith(webPluginRegistrar);
    final taps = SupabaseRealtimePush.taps;

    _eval('tap("a")');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await _call('launchTap'), {'id': 'a', 'data': '{"chat":7}'});
    expect(await _call('launchTap'), isNull);

    final next = taps.first;
    _eval('tap("b")');
    final tap = await next.timeout(const Duration(seconds: 5));
    expect(tap.id, 'b');
    expect(tap.data, {'chat': 7});

    // A sign-out drops the previous user's taps: one held, and one Dart
    // refuses only after the stop.
    _eval('tap("c")');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    _eval('tap("d")');
    await _call('stop', {'forgetDevice': true});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await _call('launchTap'), isNull);

    // And a stop(forgetDevice: true) in another tab, which the worker posts
    // every tab.
    _eval('tap("e")');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    _eval('forget()');
    expect(await _call('launchTap'), isNull);
  });

  test('onBackgroundSnapshot is a quiet no-op', () async {
    // The browser has no callback handles: asking for one throws.
    await SupabaseRealtimePush.onBackgroundSnapshot(_onBackgroundSnapshot);
  });
}

Future<void> _onBackgroundSnapshot(PushSnapshot snapshot) async {}
