/// An in-memory stand-in for the Android side of `supabase_realtime_push`, for
/// an app's unit and widget tests.
///
/// ```dart
/// testWidgets('shows the unread count', (tester) async {
///   final push = FakeSupabaseRealtimePush.install();
///   await tester.pumpWidget(const MyApp());
///   await push.emitSnapshot(const PushSnapshot(badge: 3));
///   await tester.pump();
///   expect(find.text('3'), findsOneWidget);
///   expect(push.calls.map((c) => c.method), contains('start'));
/// });
/// ```
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'supabase_realtime_push.dart';

/// Answers every [SupabaseRealtimePush] call in memory, records it, and sends
/// snapshots and taps as the service would.
///
/// It answers the package's own platform channel, so the code under test calls
/// [SupabaseRealtimePush] as usual. The calls reach it on Android, which is
/// `flutter test`'s default target platform, and iOS: elsewhere the package
/// does nothing.
class FakeSupabaseRealtimePush {
  /// Installs a fake for the current test and removes it when the test ends.
  /// Call it in a test or in `setUp`.
  FakeSupabaseRealtimePush.install() {
    TestWidgetsFlutterBinding.ensureInitialized();
    _messenger.setMockMethodCallHandler(_channel, _answer);
    addTearDown(() {
      _messenger.setMockMethodCallHandler(_channel, null);
      // A message still held would reach the next test's listeners.
      ServicesBinding.instance.channelBuffers
        ..resize(_channel.name, 0)
        ..resize(_channel.name, ChannelBuffers.kDefaultBufferSize);
    });
  }

  static const MethodChannel _channel = MethodChannel('supabase_realtime_push');

  static TestDefaultBinaryMessenger get _messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Every call the app made, in order: `method` is the [SupabaseRealtimePush]
  /// method's name and `arguments` what the package sends to Android, by name
  /// (doc/contract.md §6: `start`'s `supabaseUrl` is a string, for one), or
  /// `null` for none.
  final List<MethodCall> calls = [];

  /// What [SupabaseRealtimePush.device] returns.
  PushDevice device = const PushDevice(topic: 'topic', secret: 'secret');

  /// What [SupabaseRealtimePush.status] returns. As on Android, it starts
  /// `unregistered`, [SupabaseRealtimePush.device] makes it `stopped`,
  /// [SupabaseRealtimePush.start] `running`, and [SupabaseRealtimePush.stop]
  /// `stopped`, or `unregistered` with `forgetDevice` or before any device.
  PushStatus status = PushStatus.unregistered;

  /// What [SupabaseRealtimePush.lastError] returns, `null` again after
  /// [emitSnapshot], as on Android.
  PushError? lastError;

  /// What [SupabaseRealtimePush.areNotificationsEnabled] and
  /// [SupabaseRealtimePush.requestNotificationPermission] return.
  bool notificationsEnabled = true;

  /// What [SupabaseRealtimePush.isIgnoringBatteryOptimizations] returns.
  bool ignoringBatteryOptimizations = false;

  /// What [SupabaseRealtimePush.openAutostartSettings] returns.
  bool autostartSettings = false;

  /// What [SupabaseRealtimePush.canUseFullScreenIntent] returns.
  bool canUseFullScreenIntent = false;

  /// What the next [SupabaseRealtimePush.launchTap] returns, once. `null`
  /// again after `stop(forgetDevice: true)`, as on Android.
  PushTap? launchTap;

  /// What [SupabaseRealtimePush.lastSnapshot] returns: the last one
  /// [emitSnapshot] sent, `null` after [SupabaseRealtimePush.stop].
  PushSnapshot? lastSnapshot;

  /// Sends [snapshot] to [SupabaseRealtimePush.snapshots], as the service does
  /// after it applies one, keeps it as [lastSnapshot] and clears [lastError].
  /// Before the app first calls the package, Flutter holds it: see [emitTap].
  Future<void> emitSnapshot(PushSnapshot snapshot) async {
    lastSnapshot = snapshot;
    lastError = null;
    await _fromAndroid('snapshot', _snapshotMap(snapshot), (_) {});
  }

  /// Sends [tap] to [SupabaseRealtimePush.taps], as when the user taps a
  /// notification while the app runs. While nothing listens to `taps`, it
  /// becomes the [launchTap] instead, as on Android.
  ///
  /// Before the app first calls the package, Flutter holds the latest message,
  /// tap or snapshot, and hands it over on that call; a newer one drops it,
  /// and a dropped tap becomes the [launchTap].
  Future<void> emitTap(PushTap tap) {
    final forgets = _forgets;
    return _fromAndroid('tap', _tapMap(tap), (reply) {
      // Android keeps the tap when the package refuses it because nothing
      // listens (an error) or Flutter dropped it (no reply), unless
      // stop(forgetDevice: true) came in between: the previous user's tap.
      try {
        if (reply != null) {
          _channel.codec.decodeEnvelope(reply);
          return;
        }
      } on PlatformException {
        // Refused.
      }
      if (_forgets == forgets) launchTap = tap;
    });
  }

  // How many times stop(forgetDevice: true) ran.
  int _forgets = 0;

  Future<void> _fromAndroid(
    String method,
    Object? arguments,
    void Function(ByteData? reply) onReply,
  ) async {
    final message = _channel.codec.encodeMethodCall(
      MethodCall(method, arguments),
    );
    // Null only while the package has set no handler: its handler answers
    // every call.
    final reply = await _messenger.handlePlatformMessage(
      _channel.name,
      message,
      null,
    );
    if (reply != null) return onReply(reply);
    final answered = Completer<void>();
    _held = answered.future;
    // Where the engine puts a message for a channel without a handler.
    ServicesBinding.instance.channelBuffers.push(_channel.name, message, (
      reply,
    ) {
      onReply(reply);
      answered.complete();
    });
  }

  // The package's answer to the message Flutter holds, if any. On a phone it
  // reaches Android after the call that made the package set its handler, and
  // before that call's answer reaches the package.
  Future<void>? _held;

  // The maps of doc/contract.md §6, where `data` is a JSON string.
  static Map<String, Object?> _tapMap(PushTap tap) => {
    'id': tap.id,
    'data': jsonEncode(tap.data),
  };

  static Map<String, Object?> _snapshotMap(PushSnapshot snapshot) => {
    'badge': snapshot.badge,
    'notifications': [
      for (final n in snapshot.notifications)
        {
          'id': n.id,
          'revision': n.revision,
          'title': n.title,
          'body': n.body,
          'data': jsonEncode(n.data),
          'silent': n.silent,
          if (n.silencedOnScreen) 'silencedOnScreen': true,
        },
    ],
  };

  Future<Object?> _answer(MethodCall call) async {
    final answer = _reply(call);
    await _held;
    return answer;
  }

  Object? _reply(MethodCall call) {
    calls.add(call);
    switch (call.method) {
      case 'device':
        if (status == PushStatus.unregistered) status = PushStatus.stopped;
        return {'topic': device.topic, 'secret': device.secret};
      case 'start':
        status = PushStatus.running;
      case 'stop':
        final forget = (call.arguments as Map?)?['forgetDevice'] == true;
        // Android has no device pair to keep before device().
        status = forget || status == PushStatus.unregistered
            ? PushStatus.unregistered
            : PushStatus.stopped;
        lastSnapshot = null;
        if (forget) {
          launchTap = null;
          _forgets++;
        }
      case 'status':
        return status.name;
      case 'lastError':
        final error = lastError;
        if (error == null) return null;
        return {'reason': error.reason, 'at': error.at.millisecondsSinceEpoch};
      case 'isIgnoringBatteryOptimizations':
        return ignoringBatteryOptimizations;
      case 'openAutostartSettings':
        return autostartSettings;
      case 'canUseFullScreenIntent':
        return canUseFullScreenIntent;
      case 'areNotificationsEnabled' || 'requestNotificationPermission':
        return notificationsEnabled;
      case 'launchTap':
        final tap = launchTap;
        launchTap = null;
        return tap == null ? null : _tapMap(tap);
      case 'lastSnapshot':
        final snapshot = lastSnapshot;
        return snapshot == null ? null : _snapshotMap(snapshot);
      case 'setFocus' ||
          'onBackgroundSnapshot' ||
          'requestIgnoreBatteryOptimizations' ||
          'openConnectedNotificationSettings' ||
          'openNotificationSettings' ||
          'openFullScreenIntentSettings':
        break;
      default:
        throw MissingPluginException(
          'FakeSupabaseRealtimePush does not answer ${call.method}',
        );
    }
    return null;
  }
}
