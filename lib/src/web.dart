import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';

@JS('navigator.serviceWorker')
external _Workers? get _workers;

@JS('PushManager')
external JSAny? get _pushManager;

@JS('Notification')
external JSAny? get _notification;

@JS('Notification.permission')
external String get _permission;

@JS('Notification.requestPermission')
external JSPromise<JSString> _requestPermission();

@JS('document.baseURI')
external String get _baseUri;

extension type _Workers._(JSObject _) implements JSObject {
  external JSPromise<_Registration> register(String url);
  external void addEventListener(String type, JSFunction listener);
  external void startMessages();
}

extension type _Registration._(JSObject _) implements JSObject {
  external _Worker? get installing;
  external _Worker? get waiting;
  external _Worker? get active;
}

extension type _Worker._(JSObject _) implements JSObject {
  external String get state;
  external void addEventListener(String type, JSFunction listener);
  external void postMessage(JSAny? message, JSArray<JSObject> transfer);
}

@JS('MessageChannel')
extension type _Channel._(JSObject _) implements JSObject {
  external _Channel();
  external _Port get port1;
  external _Port get port2;
}

extension type _Port._(JSObject _) implements JSObject {
  external set onmessage(JSFunction? handler);
}

extension type _Event._(JSObject _) implements JSObject {
  external JSAny? get data;
}

/// Whether this browser has what web push needs: service workers, the Push
/// API and notifications. Safari on an iPhone has them only in a web app added
/// to the home screen, and no browser has them on an `http` page other than
/// `localhost`.
bool get webPushSupported =>
    _workers != null && _pushManager != null && _notification != null;

/// The web side of the package, which Flutter registers. It hands each call to
/// the service worker the package ships, `web/realtime_push_sw.js`, which
/// keeps the device pair and shows the notifications (doc/contract.md §6).
abstract final class SupabaseRealtimePushWeb {
  static const String _worker =
      'packages/supabase_realtime_push/web/realtime_push_sw.js';

  // A tap that came while Dart had no listener, for the next launchTap.
  static Object? _tap;

  // Counts stop(forgetDevice: true): a tap refused after one was the previous user's.
  static int _forgets = 0;

  // The last snapshot the worker applied, for lastSnapshot: in memory only, as on Android.
  static Object? _snapshot;

  /// Answers the package's platform channel on the web.
  static void registerWith(Registrar registrar) {
    final channel = MethodChannel(
      'supabase_realtime_push',
      const StandardMethodCodec(),
      registrar,
    );
    channel.setMethodCallHandler(_handle);
    final workers = _workers;
    if (workers == null) return;
    workers.addEventListener(
      'message',
      (_Event event) {
        final data = event.data.dartify();
        if (data is! Map) return;
        if (data.containsKey('supabaseRealtimePushSnapshot')) {
          // null after a stop in any tab or a rejected device. Dart ignores it,
          // but until Dart listens Flutter holds the channel's last message,
          // and it must not stay the previous user's snapshot.
          channel
              .invokeMethod<void>(
                'snapshot',
                _snapshot = data['supabaseRealtimePushSnapshot'],
              )
              .ignore();
          return;
        }
        if (data.containsKey('supabaseRealtimePushForget')) {
          // stop(forgetDevice: true) in any tab, this one included: the tap
          // kept here, and one Dart refuses after it, are the previous user's.
          _forgets++;
          _tap = null;
          return;
        }
        final tap = data['supabaseRealtimePushTap'];
        if (tap is! Map) return;
        // Dart refuses it while nothing listens to taps: keep it, as Android does.
        final forgets = _forgets;
        channel
            .invokeMethod<void>('tap', tap)
            .then(
              (_) {},
              onError: (Object _) {
                if (forgets == _forgets) _tap = tap;
              },
            );
      }.toJS,
    );
    workers.startMessages();
  }

  static Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case 'start':
        // Refused, the worker reports it for device health, then fails the call.
        return _ask(
          MethodCall('start', {
            ...call.arguments as Map,
            'notifications': await _granted(),
          }),
        );
      case 'stop':
        _snapshot = null;
        final arguments = call.arguments;
        if (arguments is Map && arguments['forgetDevice'] == true) {
          _forgets++;
          _tap = null;
        }
        return _ask(call);
      case 'device' || 'status' || 'lastError' || 'setFocus':
        return _ask(call);
      case 'lastSnapshot':
        return _snapshot;
      case 'launchTap':
        final tap = _tap;
        _tap = null;
        return tap ?? await _ask(call);
      case 'requestNotificationPermission':
        return _granted();
      case 'areNotificationsEnabled':
        return _permission == 'granted';
    }
    // The Android-only calls get the answers they have off Android.
    return null;
  }

  static Future<bool> _granted() async =>
      (await _requestPermission().toDart).toDart == 'granted';

  // Sends the call to the service worker and waits for its reply.
  static Future<Object?> _ask(MethodCall call) async {
    final registration = await _workers!
        .register(ui_web.assetManager.getAssetUrl(_worker))
        .toDart;
    final worker =
        registration.active ?? registration.waiting ?? registration.installing!;
    // Only an active worker may subscribe to push.
    if (worker.state != 'activated') {
      final activated = Completer<void>();
      // A listener, not onstatechange: every call gets the same worker, and
      // that one slot would keep only the last call's handler.
      worker.addEventListener(
        'statechange',
        (JSObject _) {
          if (activated.isCompleted) return;
          if (worker.state == 'activated') activated.complete();
          if (worker.state == 'redundant') {
            activated.completeError(
              PlatformException(
                code: '${call.method}_failed',
                message: 'the service worker failed to install',
              ),
            );
          }
        }.toJS,
      );
      await activated.future;
    }

    final channel = _Channel();
    final reply = Completer<Object?>();
    channel.port1.onmessage = (_Event event) {
      reply.complete(event.data.dartify());
    }.toJS;
    final arguments = call.arguments;
    worker.postMessage(
      <Object?, Object?>{
        if (arguments is Map) ...arguments,
        'method': call.method,
        'appUrl': _baseUri,
      }.jsify(),
      <JSObject>[channel.port2].toJS,
    );
    final answer = await reply.future;
    if (answer is! Map) return null;
    if (answer['error'] case final String error) {
      throw PlatformException(code: '${call.method}_failed', message: error);
    }
    return answer['value'];
  }
}
