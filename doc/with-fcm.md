# FCM where Google is, this package elsewhere

An app on the Play Store often has some users whose phones have no Google Play
services: Huawei phones, de-Googled ROMs, company devices. It can keep Firebase
Cloud Messaging (FCM) where it works and use this package on the rest. Each
phone takes one path, and both send from the same inbox, so no phone gets a
notification twice. Nothing in the package changes.

## 1. One path per phone

[`google_api_availability`](https://pub.dev/packages/google_api_availability)
tells whether Google Play services work on the phone:

```dart
Future<bool> useFcm() async =>
    await GoogleApiAvailability.instance.checkGooglePlayServicesAvailability() ==
    GooglePlayServicesAvailability.success;
```

Any other answer (missing, disabled, updating, out of date) takes this package,
which needs none of it. The check is for Android; in browsers and on iOS keep
what you use there today, or this package.

Run it on every app start with a session, where
[step 3](../README.md#3-register-and-start-after-sign-in) runs: Play services
can be installed, turned off or updated after the app.

- **FCM:** store the phone's FCM token as your app does today. If this package
  ran on the phone before (`status()` is not `unregistered`), turn it off as at
  [sign-out](../README.md#4-sign-out): `realtime_push_unregister`, then
  `stop(forgetDevice: true)`.
- **This package:** [step 3](../README.md#3-register-and-start-after-sign-in).
  If the phone stored an FCM token before, delete it from your table (keep it
  in the app's preferences to know which). Play services that were only
  updating can work again before the next app start moves the phone back to
  FCM; with its token still there, the phone meanwhile gets each notification
  from both paths.

## 2. Two device lists, one inbox

`realtime_push_register` takes `android`, `web` or `ios` only, so an FCM phone never
registers with this package: its token stays in a table of yours. That keeps
the paths apart. `realtime_push_signal` reaches only the rows of
`realtime_push_devices`, so never an FCM phone, and your FCM sender reads only
your table, so never a phone of this package.

Send as the [README](../README.md#5-send-a-notification) does, with
`realtime_push_send`, and let FCM read the same inbox: a
[Database Webhook](https://supabase.com/docs/guides/database/webhooks) on
insert into `realtime_push_notifications` calls your FCM Edge Function, as in
Supabase's
[FCM guide](https://supabase.com/docs/guides/functions/examples/push-notifications),
with the new row as `record`. For each row, the function:

- skips it when `device` is set: that is a device of this package;
- skips it when `send_at` is still ahead (see below);
- otherwise sends it to each of the user's tokens, with `notification.title`
  and `notification.body` from the row's `title` and `body`,
  `android.notification.tag` set to its `key`, so a newer notification of the
  same key replaces the older one as it does here, and `data` from its `data`.
  FCM takes only string values in `data`: keep yours strings, or stringify the
  others.

The webhook runs once per row: `realtime_push_send_many` to 1,000 users is
1,000 calls.

## 3. What works on this package's side only

Removing a notification read elsewhere works on this package's side only.
`realtime_push_mark_read` and `realtime_push_mark_all_read` clear it from this
package's phones and browsers; one that FCM showed stays until the user taps
or dismisses it. So does one past its `expires_at`. A reminder sent with
`p_send_at` reaches FCM phones only if a job of yours sends it to FCM when it
is due: the webhook fires at the insert, and `realtime_push_signal_due` signals
this package's devices only. Reply, "Mark as read" and the buttons from the
notification are this package's too. So is `silent`: FCM alerts for every
row, unless your function sends the silent ones to a channel of your app
without sound (`android.notification.channel_id`).

## 4. Taps

Both paths hand the app the row's `data`, so one handler serves both:

```dart
void open(Map<String, Object?> data) {
  if (data['route'] case final String route) router.go(route);
}

if (await useFcm()) {
  FirebaseMessaging.onMessageOpenedApp.listen((m) => open(m.data));
  if (await FirebaseMessaging.instance.getInitialMessage() case final m?) open(m.data);
} else {
  SupabaseRealtimePush.taps.listen((t) => open(t.data));
  if (await SupabaseRealtimePush.launchTap() case final t?) open(t.data);
}
```

A value of `data` you stringified for FCM arrives as that text from FCM, and as
itself from this package.
