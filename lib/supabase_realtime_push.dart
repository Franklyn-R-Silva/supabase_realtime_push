/// Push notifications on Android without Firebase.
///
/// A native Android service holds one Supabase Realtime connection on a topic
/// only this device knows. When your database signals a change, the service
/// fetches the snapshot of notifications the device should show and makes the
/// notification shade match it. See `doc/contract.md` for the whole design.
/// On the web a service worker, woken by Web Push instead of a socket, does
/// the same (README "Web"). On iOS your project sends each notification through
/// Apple's push service, APNs (README "iOS").
///
/// ```dart
/// final device = await SupabaseRealtimePush.device();
/// await supabase.rpc('realtime_push_register', params: device.registerParams);
/// await SupabaseRealtimePush.start(
///   supabaseUrl: Uri.parse('https://xyz.supabase.co'),
///   publishableKey: supabasePublishableKey,
/// );
/// ```
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show CallbackHandle, PluginUtilities;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;

import 'src/web_stub.dart' if (dart.library.js_interop) 'src/web.dart';

/// The topic and secret that identify this device to your database.
///
/// Created on the device the first time [SupabaseRealtimePush.device] is
/// called and kept until `stop(forgetDevice: true)`.
@immutable
class PushDevice {
  /// Creates a device from the values the platform returned.
  const PushDevice({required this.topic, required this.secret});

  /// The Realtime topic the service listens on (43 base64url characters).
  final String topic;

  /// The secret that unlocks this device's snapshot. The database keeps only
  /// its sha256.
  final String secret;

  /// The parameters of `realtime_push_register`.
  Map<String, String> get registerParams => {
    'p_topic': topic,
    'p_secret': secret,
    'p_platform': kIsWeb
        ? 'web'
        : defaultTargetPlatform == TargetPlatform.iOS
        ? 'ios'
        : 'android',
  };

  /// The parameters of `realtime_push_unregister`.
  Map<String, String> get unregisterParams => {'p_topic': topic};

  @override
  bool operator ==(Object other) =>
      other is PushDevice && other.topic == topic && other.secret == secret;

  @override
  int get hashCode => Object.hash(topic, secret);

  // Keeps the secret out of logs and error reports.
  @override
  String toString() => 'PushDevice(topic: $topic, secret: ***)';
}

/// A notification the user tapped.
@immutable
class PushTap {
  /// Creates a tap.
  const PushTap({required this.id, this.data = const {}});

  /// The notification's `id` in the snapshot.
  final String id;

  /// The notification's `data` in the snapshot.
  final Map<String, Object?> data;

  static PushTap? _fromPlatform(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    if (id is! String) return null;
    return PushTap(id: id, data: _decodeData(raw['data']));
  }

  @override
  String toString() => 'PushTap(id: $id, data: $data)';
}

// `data` crosses the channel as a JSON string.
Map<String, Object?> _decodeData(Object? data) {
  final decoded = data is String && data.isNotEmpty ? jsonDecode(data) : null;
  return decoded is Map ? decoded.cast<String, Object?>() : const {};
}

/// A snapshot as the service applied it to the shade, from
/// [SupabaseRealtimePush.snapshots] and [SupabaseRealtimePush.lastSnapshot].
@immutable
class PushSnapshot {
  /// Creates a snapshot.
  const PushSnapshot({this.badge, this.notifications = const []});

  /// The snapshot's `badge`, or `null` when it has none. In the ready-made
  /// inbox, the unread count.
  final int? badge;

  /// Its notifications, in the snapshot's order. Only what the snapshot lists
  /// (the inbox's newest 20), not the whole inbox.
  final List<PushNotification> notifications;

  // The service builds the map (contract §6), so its types hold. A number
  // from the web's worker is a double under dart2wasm.
  static PushSnapshot? _fromPlatform(Object? raw) {
    if (raw is! Map) return null;
    return PushSnapshot(
      badge: (raw['badge'] as num?)?.toInt(),
      notifications: [
        for (final n in raw['notifications'] as List<Object?>)
          if (n is Map)
            PushNotification(
              id: n['id'] as String,
              revision: (n['revision'] as num).toInt(),
              title: n['title'] as String,
              body: n['body'] as String?,
              data: _decodeData(n['data']),
              silent: n['silent'] == true,
              silencedOnScreen: n['silencedOnScreen'] == true,
            ),
      ],
    );
  }

  @override
  String toString() =>
      'PushSnapshot(badge: $badge, notifications: ${notifications.length})';
}

/// One notification of a [PushSnapshot].
@immutable
class PushNotification {
  /// Creates a notification.
  const PushNotification({
    required this.id,
    required this.revision,
    required this.title,
    this.body,
    this.data = const {},
    this.silent = false,
    this.silencedOnScreen = false,
  });

  /// Its `id` in the snapshot.
  final String id;

  /// Its `revision` in the snapshot.
  final int revision;

  /// Its `title`.
  final String title;

  /// Its `body`, or `null`.
  final String? body;

  /// Its `data` in the snapshot.
  final Map<String, Object?> data;

  /// Its `silent` in the snapshot: shown without ringing, such as a progress
  /// update. An app that alerts on its own skips it too.
  final bool silent;

  /// `true` when this snapshot would have made it ring, as new or at a higher
  /// `revision`, but [PushOnScreen.silent] kept the shade quiet because the
  /// app was on screen: the app alerts for it on its own. Each revision is
  /// told once, never for the id passed to [SupabaseRealtimePush.setFocus],
  /// nor for a `silent` one. Always `false` without [PushOnScreen.silent], on
  /// the web and iOS, and from [SupabaseRealtimePush.lastSnapshot], which a
  /// relaunch reads again.
  final bool silencedOnScreen;

  // Keeps what it says out of logs and error reports.
  @override
  String toString() => 'PushNotification(id: $id, revision: $revision)';
}

/// How a notification channel interrupts the user.
enum PushImportance {
  /// Sound, vibration and a heads-up banner over the screen (Android's
  /// `IMPORTANCE_HIGH`). What every channel gets unless it says otherwise.
  high,

  /// Sound and vibration, without the heads-up banner (`IMPORTANCE_DEFAULT`).
  medium,

  /// No sound or vibration: the notification only shows in the shade
  /// (`IMPORTANCE_LOW`).
  low,

  /// Like [high], posted as an alarm (`CATEGORY_ALARM`), which Do Not Disturb
  /// lets through while it allows alarms, as it does by default. When the
  /// app's manifest declares `android.permission.USE_FULL_SCREEN_INTENT`, it
  /// also opens the app on a locked phone: see
  /// [SupabaseRealtimePush.canUseFullScreenIntent]. README "Urgent
  /// notifications" says what each Android version allows.
  urgent,
}

/// A channel in [SupabaseRealtimePush.start]'s `channels` with more than a
/// name: `PushChannel('Offers', importance: PushImportance.low)`, or
/// `PushChannel('Tasks', sound: 'new_task', vibration: [0, 400, 200, 400])`.
@immutable
class PushChannel {
  /// Creates a channel.
  const PushChannel(
    this.name, {
    this.importance = PushImportance.high,
    this.sound,
    this.vibration,
    this.playSound = true,
    this.enableVibration = true,
  });

  /// The name users see in settings.
  final String name;

  /// How its notifications interrupt. Android keeps it once the channel
  /// exists: to change it later, use a new channel id.
  final PushImportance importance;

  /// A sound file in the app's `res/raw`, by name without its extension:
  /// `'new_task'` for `res/raw/new_task.ogg`. The phone's default sound when
  /// null, or when the app has no such file. A name that cannot be one (with
  /// an extension, a folder or capitals) makes [SupabaseRealtimePush.start]
  /// throw an [ArgumentError]. Android keeps it once the channel exists, like
  /// [importance].
  final String? sound;

  /// How it vibrates, in milliseconds: off, on, off, on and so on, such as
  /// `[0, 400, 200, 400]`. No value may be negative and an "on" one (the 2nd,
  /// 4th…) must be above 0, or [SupabaseRealtimePush.start] throws an
  /// [ArgumentError]. The phone's default when null. Android keeps it once the
  /// channel exists, like [importance].
  final List<int>? vibration;

  /// `false` for a channel that never makes a sound, such as one that only
  /// vibrates. It names no [sound], or [SupabaseRealtimePush.start] throws an
  /// [ArgumentError]. Android keeps it once the channel exists, like
  /// [importance].
  final bool playSound;

  /// `false` for a channel that never vibrates, such as one that only makes a
  /// sound. It has no [vibration], or [SupabaseRealtimePush.start] throws an
  /// [ArgumentError]. Android keeps it once the channel exists, like
  /// [importance].
  final bool enableVibration;
}

/// What a snapshot does while the app is on screen, in
/// [SupabaseRealtimePush.start]'s `onScreen`.
enum PushOnScreen {
  /// The same as with the app closed: new notifications show and ring.
  alert,

  /// Nothing new shows and nothing rings: notifications already in the shade
  /// are only updated, quietly. For an app that alerts on its own while it is
  /// open, from [SupabaseRealtimePush.snapshots], for each notification with
  /// [PushNotification.silencedOnScreen], in every `AppLifecycleState`
  /// and not only `resumed`: any started activity of the app counts as on
  /// screen, which Flutter reports as `inactive` in split screen and `hidden`
  /// under another activity of the app. Once the app leaves the screen, the
  /// service reads the snapshot and shows what it still lists, quietly.
  silent,
}

/// The service's latest failure, from [SupabaseRealtimePush.lastError].
@immutable
class PushError {
  /// Creates an error from the values the platform returned.
  const PushError({required this.reason, required this.at});

  /// The short reason the service logs, such as
  /// `snapshot failed: HTTP 404 (PGRST202)` or `join refused (error)`. Never a
  /// key, the device secret or what a notification says. README
  /// Troubleshooting lists what each one means.
  final String reason;

  /// When it happened.
  final DateTime at;

  @override
  String toString() => 'PushError(reason: $reason, at: $at)';
}

/// What the service is doing.
enum PushStatus {
  /// Turned off by [SupabaseRealtimePush.stop], with the device pair kept.
  /// The user or the app chose this: do not start it again on your own.
  stopped,

  /// Turned on: the service runs, or comes back on the next app launch,
  /// reboot or app update. Not a promise of a live connection right now.
  running,

  /// The database answered that this device is not registered (signed out
  /// elsewhere, or unregistered). The service stopped itself; register the
  /// device again and call [SupabaseRealtimePush.start].
  rejected,

  /// This install was never started ([SupabaseRealtimePush.device] alone, say
  /// when registering then failed, changes nothing), was restored from a backup
  /// on a reinstall or a new phone, or was stopped with `forgetDevice: true`.
  /// Register the device and call [SupabaseRealtimePush.start].
  unregistered,
}

/// The package's entry point. Android, iOS through APNs, and the web through
/// Web Push: see [isSupported].
abstract final class SupabaseRealtimePush {
  static const MethodChannel _channel = MethodChannel('supabase_realtime_push');

  static final StreamController<PushTap> _taps =
      StreamController<PushTap>.broadcast();

  static final StreamController<PushSnapshot> _snapshots =
      StreamController<PushSnapshot>.broadcast();

  static bool _listening = false;

  // A Postgres function name; it ends up in the request path.
  static final RegExp _functionName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,62}$');

  // What an HTTP header value takes: Android sends the key as `apikey`.
  static final RegExp _headerValue = RegExp(r'^[\x20-\x7E]+$');

  // Where `http` is local development: this device, or the emulator's host.
  static const Set<String> _localHosts = {
    'localhost',
    '127.0.0.1',
    '::1',
    '10.0.2.2',
  };

  /// Whether this platform can run the service: Android, iOS (README "iOS"),
  /// or a browser with the Push API (README "Web"). Everything else is a no-op
  /// where this is false, except [device], which throws.
  static bool get isSupported => kIsWeb
      ? webPushSupported
      : defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS;

  /// This device's topic and secret, created on the first call.
  ///
  /// Register them with your own signed-in Supabase client:
  /// `supabase.rpc('realtime_push_register', params: device.registerParams)`.
  ///
  /// Throws [UnsupportedError] where [isSupported] is false: a device that
  /// never connects must not be registered.
  static Future<PushDevice> device() async {
    if (!isSupported) {
      throw UnsupportedError(
        'supabase_realtime_push runs on Android, on iOS, and on the web with '
        'the Push API.',
      );
    }
    _listen();
    final raw = await _channel.invokeMapMethod<String, Object?>('device');
    final topic = raw?['topic'];
    final secret = raw?['secret'];
    if (topic is! String || secret is! String) {
      throw StateError('The platform returned no device credentials.');
    }
    return PushDevice(topic: topic, secret: secret);
  }

  /// Starts the service, and keeps it running across app restarts and reboots
  /// until [stop].
  ///
  /// Call it after the device is registered, while the app is on screen:
  /// Android 12+ refuses to start a foreground service from the background,
  /// and the call then throws a [PlatformException] with code `start_failed`.
  /// The service stays enabled, so the next start, a reboot or an app update
  /// tries again.
  ///
  /// An `http://` [supabaseUrl] throws an [ArgumentError] unless its host is
  /// local development (`localhost`, `127.0.0.1`, `::1`, or `10.0.2.2`, the
  /// emulator's host) or [allowCleartext] is set. It also needs cleartext
  /// traffic allowed for its host, which apps targeting Android 9+ block.
  /// Allow it in your debug build only: a
  /// network security config naming the host, or
  /// `android:usesCleartextTraffic="true"` on the `<application>` of
  /// `android/app/src/debug/AndroidManifest.xml`. Otherwise the call throws a
  /// [PlatformException] with code `bad_arguments` and starts nothing.
  ///
  /// On iOS it asks Apple for this phone's push token, and throws a
  /// [PlatformException] with code `start_failed` when `AppDelegate.swift`
  /// does not have the line of README "iOS". Of the options below, iOS uses
  /// [supabaseUrl], [publishableKey], [snapshotFunction] and [replyTimeout];
  /// the rest are Android's or the web's.
  ///
  /// - [supabaseUrl]: the project URL, `https://<ref>.supabase.co` or your
  ///   self-hosted gateway. One Android cannot parse, such as a port above
  ///   65535, throws a [PlatformException] with code `bad_arguments`.
  /// - [publishableKey]: the project's publishable key (`sb_publishable_…`),
  ///   or the legacy anon key; spaces and newlines around it are dropped. A
  ///   secret key (`sb_secret_…`) or a `service_role` JWT throws an
  ///   [ArgumentError]: it bypasses RLS. So does a key with any other
  ///   character outside printable ASCII.
  /// - [snapshotFunction]: the SQL function that returns the snapshot.
  /// - [channelName]: the notification channel name users see in settings;
  ///   the plugin's "Notifications", in the phone's language, when null.
  /// - [connectedTitle] and [connectedText]: the "connected" notification
  ///   Android requires while the app is not exempt from battery optimization;
  ///   the plugin's "Connected" and "Waiting for new notifications", in the
  ///   phone's language, when null.
  /// - [smallIcon]: a drawable resource name for the status bar; the app icon
  ///   when null.
  /// - [color]: the accent color of every notification the package posts,
  ///   the "connected" one included: Android tints the small icon and the app
  ///   name with it. Android's default when null. Ignored on the web.
  /// - [channels]: more notification channels, id to the name users see in
  ///   settings, so they can mute one kind (offers, say) and keep another. A
  ///   snapshot entry with `"channel": "<id>"` posts to that channel; any
  ///   other goes to [channelName]. A value is a name, or a [PushChannel] for
  ///   a quieter or urgent one, or one with its own sound or vibration;
  ///   anything else throws an [ArgumentError].
  /// - [foregroundService]: with `false`, Android never shows the "connected"
  ///   notification. Without the battery exemption the connection is then
  ///   held only while the app is open, and with it closed a periodic check
  ///   reads the snapshot every 5 minutes or more: Android stretches it to an
  ///   hour or longer in Doze and for an app seldom opened. With the
  ///   exemption nothing changes: there is no notification either way.
  /// - [keepAliveWhileCharging]: while the phone is plugged in, a wake lock
  ///   keeps the connection open with the screen off, so a notification
  ///   arrives in a second or two instead of at the next periodic check. For
  ///   phones that sit in a cradle or on a charger. Ignored with
  ///   [foregroundService] `false`, and on the web.
  /// - [deliveryReceipts]: with `true`, the phone tells your database each
  ///   notification it shows, into `realtime_push_deliveries` (README
  ///   "Delivery receipts"). Run `realtime_push.sql` again first. Ignored on
  ///   the web.
  /// - [privateChannel]: with `true`, the phone joins its topic as a private
  ///   Realtime channel, for projects that allow only private ones. The
  ///   project must send private too (README "Private channels"): until both
  ///   agree, notifications wait for the next periodic check. Ignored on the
  ///   web.
  /// - [onScreen]: what a snapshot does while the app is on screen (one of
  ///   its activities started). [PushOnScreen.silent] shows nothing new and
  ///   rings for nothing, for an app that alerts on its own from [snapshots]:
  ///   [PushNotification.silencedOnScreen] marks what would have rung.
  ///   Ignored on the web.
  /// - [replyTimeout]: how long a reply typed in a notification waits for
  ///   your database before the notification says "Not sent", from 1 to 7
  ///   seconds; anything else throws an [ArgumentError]. Raise it behind a
  ///   slow gateway: a reply saved after the phone gave up is sent again when
  ///   the user retries. Ignored on the web, which has no Reply.
  /// - [allowCleartext]: accepts an `http://` [supabaseUrl] to any host.
  ///   Insecure: anyone on the same network reads the device secret, every
  ///   notification and the topic. Put TLS in front of your gateway instead.
  /// - [webPushPublicKey]: the project's VAPID public key, base64url, as
  ///   `npx web-push generate-vapid-keys` prints it. Required on the web,
  ///   where `start` asks for the notification permission, subscribes the
  ///   browser to push and sends the subscription to your database; a key
  ///   that is not one throws an [ArgumentError]. Ignored on Android.
  static Future<void> start({
    required Uri supabaseUrl,
    required String publishableKey,
    String snapshotFunction = 'realtime_push_snapshot',
    String? channelName,
    String? connectedTitle,
    String? connectedText,
    String? smallIcon,
    Color? color,
    // String or PushChannel: a second parameter would split one channel in two.
    Map<String, Object> channels = const {},
    bool foregroundService = true,
    bool keepAliveWhileCharging = false,
    bool deliveryReceipts = false,
    bool privateChannel = false,
    PushOnScreen onScreen = PushOnScreen.alert,
    Duration replyTimeout = const Duration(seconds: 5),
    bool allowCleartext = false,
    String? webPushPublicKey,
  }) async {
    if (!supabaseUrl.isScheme('https') && !supabaseUrl.isScheme('http') ||
        supabaseUrl.host.isEmpty) {
      throw ArgumentError.value(
        supabaseUrl,
        'supabaseUrl',
        'must be an http or https URL',
      );
    }
    if (supabaseUrl.isScheme('http') &&
        !allowCleartext &&
        !_localHosts.contains(supabaseUrl.host)) {
      throw ArgumentError.value(
        supabaseUrl,
        'supabaseUrl',
        'must be https outside local development, or set allowCleartext',
      );
    }
    // Trimmed: a key read from a file or remote config often ends in a newline.
    final apiKey = publishableKey.trim();
    if (apiKey.isEmpty) {
      throw ArgumentError.value(
        publishableKey,
        'publishableKey',
        'must not be empty',
      );
    }
    if (!_headerValue.hasMatch(apiKey)) {
      // Not ArgumentError.value: the message would carry the key.
      throw ArgumentError('must be printable ASCII', 'publishableKey');
    }
    if (_isSecretKey(apiKey)) {
      // Not ArgumentError.value: the message would carry the key.
      throw ArgumentError(
        'is a secret or service_role key, which bypasses RLS',
        'publishableKey',
      );
    }
    if (!_functionName.hasMatch(snapshotFunction)) {
      throw ArgumentError.value(
        snapshotFunction,
        'snapshotFunction',
        'must be a plain SQL function name',
      );
    }
    final names = <String, String>{};
    final importance = <String, String>{};
    final sound = <String, String>{};
    final vibration = <String, List<int>>{};
    for (final MapEntry(:key, :value) in channels.entries) {
      final name = switch (value) {
        final String text => text,
        final PushChannel channel => channel.name,
        _ => throw ArgumentError.value(
          channels,
          'channels',
          'values must be a String or a PushChannel',
        ),
      };
      if (key.trim().isEmpty || name.trim().isEmpty) {
        throw ArgumentError.value(
          channels,
          'channels',
          'ids and names must not be empty',
        );
      }
      names[key] = name;
      if (value is! PushChannel) continue;
      importance[key] = value.importance.name;
      if (value.sound case final file?) {
        // Android keeps a channel's sound: one it cannot find would stay the
        // default even after the name is fixed.
        if (!RegExp(r'^[a-z0-9_]+$').hasMatch(file)) {
          throw ArgumentError.value(
            channels,
            'channels',
            'a sound is a file name in res/raw without its extension',
          );
        }
        sound[key] = file;
      }
      if (!value.playSound) {
        if (value.sound != null) {
          throw ArgumentError.value(
            channels,
            'channels',
            'a channel without sound names no sound',
          );
        }
        // An empty name: Android's side reads it as no sound.
        sound[key] = '';
      }
      if (!value.enableVibration) {
        if (value.vibration != null) {
          throw ArgumentError.value(
            channels,
            'channels',
            'a channel without vibration has no vibration pattern',
          );
        }
        // An empty pattern: Android's side reads it as no vibration.
        vibration[key] = [];
      }
      if (value.vibration case final pattern?) {
        // Android waits for the 1st, 3rd… value and vibrates for the 2nd,
        // 4th…: [500] would never vibrate.
        final on = [for (var i = 1; i < pattern.length; i += 2) pattern[i]];
        if (pattern.any((ms) => ms < 0) || !on.any((ms) => ms > 0)) {
          throw ArgumentError.value(
            channels,
            'channels',
            'a vibration needs an "on" value above 0 and no value below',
          );
        }
        // A plain list: the codec sends an Int64List as a long[], which
        // Android's start cannot read as a list, and fails.
        vibration[key] = [...pattern];
      }
    }
    // Android calls the shade's Reply not responding past 10 s, and the
    // "Not sent" repost needs some of them.
    if (replyTimeout < const Duration(seconds: 1) ||
        replyTimeout > const Duration(seconds: 7)) {
      throw ArgumentError.value(
        replyTimeout,
        'replyTimeout',
        'must be from 1 to 7 seconds',
      );
    }
    if ((kIsWeb || webPushPublicKey != null) &&
        !_isVapidKey(webPushPublicKey)) {
      throw ArgumentError.value(
        webPushPublicKey,
        'webPushPublicKey',
        'must be a VAPID public key, base64url',
      );
    }
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('start', {
      'supabaseUrl': supabaseUrl.toString(),
      'publishableKey': apiKey,
      'snapshotFunction': snapshotFunction,
      'channelName': channelName,
      'connectedTitle': connectedTitle,
      'connectedText': connectedText,
      'smallIcon': smallIcon,
      'color': color?.toARGB32(),
      'channels': names,
      'channelImportance': importance,
      'channelSound': sound,
      'channelVibration': vibration,
      'foregroundService': foregroundService,
      'keepAliveWhileCharging': keepAliveWhileCharging,
      'deliveryReceipts': deliveryReceipts,
      'privateChannel': privateChannel,
      'onScreen': onScreen.name,
      'replyTimeout': replyTimeout.inMilliseconds,
      'allowCleartext': allowCleartext,
      if (kIsWeb) 'webPushPublicKey': webPushPublicKey,
    });
  }

  // An uncompressed P-256 point, what the browser's push subscription takes.
  static bool _isVapidKey(String? key) {
    if (key == null) return false;
    try {
      final bytes = base64Url.decode(base64Url.normalize(key));
      return bytes.length == 65 && bytes.first == 4;
    } on FormatException {
      return false;
    }
  }

  // A key that does not parse passes: this only catches the common mistake.
  static bool _isSecretKey(String key) {
    if (key.startsWith('sb_secret_')) return true;
    final parts = key.split('.');
    if (parts.length != 3) return false;
    try {
      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      return payload is Map && payload['role'] == 'service_role';
    } on FormatException {
      return false;
    }
  }

  /// Stops the service and removes its notifications.
  ///
  /// With [forgetDevice], the topic and secret are deleted too and the next
  /// [device] call creates new ones: use it on sign-out, after calling
  /// `realtime_push_unregister`.
  static Future<void> stop({bool forgetDevice = false}) async {
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('stop', {'forgetDevice': forgetDevice});
  }

  /// What the service is doing now.
  static Future<PushStatus> status() async {
    if (!isSupported) return PushStatus.stopped;
    _listen();
    final name = await _channel.invokeMethod<String>('status');
    return PushStatus.values.asNameMap()[name] ?? PushStatus.stopped;
  }

  /// The service's latest failure, or `null` once a snapshot worked.
  ///
  /// [status] says `running` while the service is turned on, working or not.
  /// This says why it is not: a snapshot that failed (wrong key,
  /// `realtime_push.sql` not run), a connection refused before it joined
  /// (the Realtime connection limit, public channels turned off), or Android
  /// refusing the foreground. Show it on a support screen, say. Kept across
  /// [stop] and [start] until the next snapshot that works; on the web,
  /// `stop(forgetDevice: true)` deletes it with the pair.
  static Future<PushError?> lastError() async {
    if (!isSupported) return null;
    _listen();
    final raw = await _channel.invokeMapMethod<String, Object?>('lastError');
    final reason = raw?['reason'];
    final at = raw?['at'];
    // A double from the web's worker under dart2wasm.
    if (reason is! String || at is! num) return null;
    return PushError(
      reason: reason,
      at: DateTime.fromMillisecondsSinceEpoch(at.toInt()),
    );
  }

  /// Tells the service which notification the user is looking at, by its
  /// snapshot `id`: the chat open on screen, for instance.
  ///
  /// While the app is on screen, that notification leaves the shade and does
  /// not ring for new revisions, since the user already sees them. Pass `null`
  /// when that screen closes. When the app goes to the background the focus
  /// stops counting by itself, and a notification the snapshot still lists
  /// comes back, quietly, with the next snapshot. On the web it counts while
  /// the tab that set it is focused. On iOS a notification that arrives for it
  /// meanwhile is dropped, and does not come back later.
  static Future<void> setFocus(String? id) async {
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('setFocus', {'id': id});
  }

  /// Whether the user exempted the app from battery optimization. Exempt
  /// apps run the service without the "connected" notification.
  static Future<bool> isIgnoringBatteryOptimizations() async {
    if (!isSupported) return false;
    _listen();
    return await _channel.invokeMethod<bool>(
          'isIgnoringBatteryOptimizations',
        ) ??
        false;
  }

  /// Asks the user to exempt the app from battery optimization.
  ///
  /// Opens the one-tap system dialog when your app's manifest declares
  /// `android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`, and the
  /// battery-optimization settings list otherwise. The plugin does not declare
  /// that permission for you: Google Play accepts it only from apps that cannot
  /// use FCM.
  static Future<void> requestIgnoreBatteryOptimizations() async {
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('requestIgnoreBatteryOptimizations');
  }

  /// Opens the phone maker's own autostart switch, a step on top of the
  /// battery exemption: Xiaomi, Huawei, Honor, Oppo, Realme, OnePlus and Vivo
  /// kill apps without it, or never restart them (https://dontkillmyapp.com).
  ///
  /// Tries a short list of known screens and returns false when none opens,
  /// so the app can hide its button. It opens nothing else in that case. These
  /// phones offer no way to read the switch, so the app cannot tell whether
  /// the user turned it on.
  static Future<bool> openAutostartSettings() async {
    if (!isSupported) return false;
    _listen();
    return await _channel.invokeMethod<bool>('openAutostartSettings') ?? false;
  }

  /// Opens the system settings of the "connected" notification alone, so the
  /// user can turn it off while the service keeps running. Before Android 8,
  /// which has no notification categories, the app's settings page. On
  /// Android 14+ the user can also just swipe that notification away.
  static Future<void> openConnectedNotificationSettings() async {
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('openConnectedNotificationSettings');
  }

  /// Asks for the notification permission (Android 13+, iOS). True when granted,
  /// and always true below Android 13. A call while the dialog shows, a double
  /// tap say, gets that dialog's answer. To check without prompting, use
  /// [areNotificationsEnabled].
  static Future<bool> requestNotificationPermission() async {
    if (!isSupported) return false;
    _listen();
    return await _channel.invokeMethod<bool>('requestNotificationPermission') ??
        false;
  }

  /// Whether notifications can show. False when the user turned off the
  /// app's notifications (on Android 13+, also when the permission is not
  /// granted) or just the messages channel, the one named `channelName` in
  /// [start]. [status] still says `running` then: check this to tell the user,
  /// and offer [openNotificationSettings]. Never prompts.
  static Future<bool> areNotificationsEnabled() async {
    if (!isSupported) return false;
    _listen();
    return await _channel.invokeMethod<bool>('areNotificationsEnabled') ??
        false;
  }

  /// Opens the app's notification settings, where the user turns its
  /// notifications back on. Before Android 8, the app's settings page.
  static Future<void> openNotificationSettings() async {
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('openNotificationSettings');
  }

  /// Whether a [PushImportance.urgent] notification can open the app on a
  /// locked phone: the app's manifest declares
  /// `android.permission.USE_FULL_SCREEN_INTENT` and, on Android 14+, the
  /// user or Google Play left it allowed. Never prompts. When false, it still
  /// pops up and rings. To ask the user, offer [openFullScreenIntentSettings].
  static Future<bool> canUseFullScreenIntent() async {
    if (!isSupported) return false;
    _listen();
    return await _channel.invokeMethod<bool>('canUseFullScreenIntent') ?? false;
  }

  /// Opens the page where the user lets the app open full screen (Android
  /// 14+). Below Android 14, which has no such page, the app's notification
  /// settings.
  static Future<void> openFullScreenIntentSettings() async {
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('openFullScreenIntentSettings');
  }

  /// The tap that opened the app from a closed state, if any. Read it at
  /// startup; taps while the app runs arrive on [taps]. A tap that arrives
  /// while nothing listens to [taps] waits here instead: read it again when
  /// you start listening later.
  static Future<PushTap?> launchTap() async {
    if (!isSupported) return null;
    _listen();
    return PushTap._fromPlatform(
      await _channel.invokeMethod<Object?>('launchTap'),
    );
  }

  /// Taps on notifications while the app is running. A tap that arrives while
  /// nothing listens is not lost: the next [launchTap] returns it.
  static Stream<PushTap> get taps {
    _listen();
    return _taps.stream;
  }

  /// Each snapshot the service applies to the shade, a second or two after
  /// your database signals a change, while the app's Flutter engine runs. For
  /// an unread badge or a list to refresh, without a Realtime connection of
  /// the app's own. A snapshot that fails to load sends nothing. On iOS, when
  /// the app starts or comes back to the screen, and when a push reaches it.
  static Stream<PushSnapshot> get snapshots {
    _listen();
    return _snapshots.stream;
  }

  /// The last snapshot the service applied, or `null` when none was applied
  /// since the process started, or after [stop] or a rejected device. Read it
  /// at startup; later ones arrive on [snapshots]. Kept in memory only.
  static Future<PushSnapshot?> lastSnapshot() async {
    if (!isSupported) return null;
    _listen();
    return PushSnapshot._fromPlatform(
      await _channel.invokeMethod<Object?>('lastSnapshot'),
    );
  }

  /// Runs [handler] for each snapshot the service applies while the app has no
  /// Flutter screen: swiped away from recents, say, or not opened since a
  /// reboot. While it has one, in the background too, the snapshot goes to
  /// [snapshots] instead: each reaches Dart once.
  ///
  /// [handler] must be a top-level or static function marked
  /// `@pragma('vm:entry-point')`; anything else throws an [ArgumentError]. It
  /// runs in a Flutter engine without UI, which Android starts for the first
  /// such snapshot and keeps while the process lives. The service reads the
  /// next snapshot once it returns, or after 20 seconds, when it also stops
  /// keeping the phone awake for it. Call this in `main()`; Android keeps the
  /// latest handler across restarts, and `null` turns it off. README "With the
  /// app closed" says what it costs. Ignored on iOS, and on the web, where a
  /// service worker cannot run Dart.
  static Future<void> onBackgroundSnapshot(
    Future<void> Function(PushSnapshot snapshot)? handler,
  ) async {
    if (kIsWeb) return;
    final callback = handler == null
        ? null
        : PluginUtilities.getCallbackHandle(handler);
    if (handler != null && callback == null) {
      throw ArgumentError.value(
        handler,
        'handler',
        'must be a top-level or static function',
      );
    }
    if (!isSupported) return;
    _listen();
    await _channel.invokeMethod<void>('onBackgroundSnapshot', {
      if (callback != null)
        'dispatcher': PluginUtilities.getCallbackHandle(
          _backgroundDispatcher,
        )!.toRawHandle(),
      'handler': callback?.toRawHandle(),
    });
  }

  // Called first by every method that talks to Android. Until the handler is
  // set, Flutter holds the latest message from Android and hands it to it
  // later: a previous user's snapshot after stop(forgetDevice: true), say.
  static void _listen() {
    if (_listening || !isSupported) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'snapshot') {
        final snapshot = PushSnapshot._fromPlatform(call.arguments);
        if (snapshot != null) _snapshots.add(snapshot);
        return;
      }
      if (call.method != 'tap') return;
      // An error makes the platform keep the tap for the next [launchTap].
      if (!_taps.hasListener) throw PlatformException(code: 'no_listener');
      final tap = PushTap._fromPlatform(call.arguments);
      if (tap != null) _taps.add(tap);
    });
  }
}

// The headless engine's entry point (doc/contract.md §6): runs the app's
// handler for each snapshot Android hands over.
@pragma('vm:entry-point')
void _backgroundDispatcher() {
  WidgetsFlutterBinding.ensureInitialized();
  const MethodChannel('supabase_realtime_push/background').setMethodCallHandler(
    (call) async {
      final arguments = call.arguments as Map;
      final handler = PluginUtilities.getCallbackFromHandle(
        CallbackHandle.fromRawHandle(arguments['handler'] as int),
      );
      final snapshot = PushSnapshot._fromPlatform(arguments['snapshot']);
      // Not a handler when an app update removed it: main() registers again.
      if (handler is Future<void> Function(PushSnapshot) && snapshot != null) {
        await handler(snapshot);
      }
    },
  );
}
