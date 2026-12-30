<h1 align="center">
  <img
    src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/main/screenshots/hero.png"
    alt="supabase_realtime_push: your database rings an empty doorbell, and the phone fetches the snapshot of its notifications"
    width="860"
  />
</h1>

<p align="center">
  <a href="https://pub.dev/packages/supabase_realtime_push"><img src="https://img.shields.io/pub/v/supabase_realtime_push.svg" alt="pub package" /></a>
  <a href="https://github.com/Franklyn-R-Silva/supabase_realtime_push/actions/workflows/ci.yaml"><img src="https://github.com/Franklyn-R-Silva/supabase_realtime_push/actions/workflows/ci.yaml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/Franklyn-R-Silva/supabase_realtime_push/actions/workflows/codeql.yml"><img src="https://github.com/Franklyn-R-Silva/supabase_realtime_push/actions/workflows/codeql.yml/badge.svg" alt="CodeQL" /></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_realtime_push"><img src="https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_realtime_push/badge" alt="OpenSSF Scorecard" /></a>
  <a href="https://www.bestpractices.dev/projects/17222"><img src="https://www.bestpractices.dev/projects/17222/badge" alt="OpenSSF Best Practices" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
  <img src="https://img.shields.io/badge/platform-Android%207.0%2B%20%7C%20iOS%20%7C%20Web-3DDC84?logo=android&amp;logoColor=white" alt="Platform: Android 7.0+, iOS and web" />
  <a href="https://supabase.com/docs/guides/realtime"><img src="https://img.shields.io/badge/Supabase-Realtime-3FCF8E?logo=supabase&amp;logoColor=white" alt="Supabase Realtime" /></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-%E2%89%A5%203.44-02569B?logo=flutter&amp;logoColor=white" alt="Flutter 3.44 or later" /></a>
</p>

<p align="center">
  <strong>Push notifications for Flutter + Supabase apps on Android, iOS and the web, without Firebase Cloud Messaging (FCM).</strong><br />
  One Supabase Realtime connection, an empty signal, and a notification shade
  that always matches your database.
</p>

<p align="center">
  <img
    src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/main/screenshots/demo.gif"
    alt="Animated illustration: a realtime_push_send call in the SQL editor sends an empty changed signal over Supabase Realtime, the phone fetches its snapshot, and the notification lands with the app closed"
    width="720"
  />
</p>

<p align="center">
  <a href="#setup"><img
    src="https://img.shields.io/badge/Get_started-10B981?style=for-the-badge&amp;logo=supabase&amp;logoColor=white"
    alt="Get started"
  /></a>
  <br />
  Works with Supabase Cloud and with self-hosted Supabase.<br />
  No FCM project and no <code>google-services.json</code>.
</p>

> **Status: early releases; the API may still change before 1.0.** The design
> is in [doc/contract.md](doc/contract.md).

---

## What it does

A push notification is the message that pops up on a phone, like "Your order
has shipped", even when the app is closed. On Android, apps almost always get
them through Firebase, a Google service that needs Google's apps on the phone.

This library does the same job without Google. It is for Android apps made
with Flutter (a toolkit for building apps) that use Supabase (a ready-made
database and server). A small helper on the phone keeps one connection open
to the server, without starting the whole app. It works like a doorbell: when
something changes, the server only rings the bell. The phone then asks "what
should I show now?" and makes its notification list match the answer. With the
screen on that takes a second or two; with the screen off the phone mostly
sleeps, so a notification can take up to about five minutes, or about fifteen
when the phone has been still for a long time. If the
connection drops, in an elevator or on weak Wi-Fi, the phone asks again once
it is back, so nothing is lost. A message read on another phone disappears
from this one. On the web, browsers get the same notifications through Web
Push ([Web](#web)), and iPhones through Apple's push service ([iOS](#ios)).

## Who it is for

It is for company phones without Google, fleets that install the app from a
file instead of the Play Store, and teams that run their own Supabase server.
iPhones do not let an app keep a connection open in the background, so there
it goes through Apple and needs a paid Apple Developer account. If your app is on the Play Store and every user has Google, use
Firebase: it shares one connection among all the apps on a phone. The cost is
real: each phone holds a connection to your server while its screen is on.
Android also shows a small "connected" notification unless the app is exempt
from battery optimization. Ask for the exemption once when the user turns
notifications on (one tap) and it goes away. On a managed fleet, some device
management tools grant it with no tap ([doc/fleets.md](doc/fleets.md)). If
you cannot ask, `start(foregroundService: false)` never shows it, and
notifications then arrive more slowly with the app closed (see
[Battery](#battery-and-the-connected-notification)).

How it compares with FCM, UnifiedPush, Pushy and OneSignal, and when it is the
wrong choice: [doc/comparison.md](doc/comparison.md).

Some users with Google and some without: FCM where it works and this package
on the rest, without sending twice, in [doc/with-fcm.md](doc/with-fcm.md).

## Contents

- [How it works](#how-it-works)
- [Platform support](#platform-support)
- [Setup](#setup): [database](#1-database) ·
  [Flutter](#2-flutter) ·
  [register and start](#3-register-and-start-after-sign-in) ·
  [sign out](#4-sign-out) · [send](#5-send-a-notification) ·
  [taps](#6-handle-taps)
- [Web](#web)
- [iOS](#ios)
- [Your own data instead of the inbox](#your-own-data-instead-of-the-inbox)
- [Reply from the notification](#reply-from-the-notification)
- [Mark as read from the notification](#mark-as-read-from-the-notification)
- [Buttons from the notification](#buttons-from-the-notification)
- [Channels and pictures](#channels-and-pictures)
- [Urgent notifications](#urgent-notifications)
- [Live status](#live-status)
- [The screen the user is looking at](#the-screen-the-user-is-looking-at)
- [In the app](#in-the-app)
- [With the app closed](#with-the-app-closed)
- [In your tests](#in-your-tests)
- [Battery and the "connected" notification](#battery-and-the-connected-notification)
- [Device health](#device-health)
- [Private channels](#private-channels)
- [Security](#security)
- [Limits](#limits)
- [Feedback and contributing](#feedback-and-contributing)

---

## How it works

<p align="center">
  <img
    src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/main/screenshots/how-it-works.png"
    alt="Sequence diagram. 1: the phone registers a topic and secret with Postgres. 2: it keeps one WebSocket to Realtime. 3: Postgres sends an empty changed signal through Realtime to the phone. 4: the phone fetches the snapshot from Postgres, and its notification shade then matches it: new ones alert, changed ones update quietly, gone ones disappear."
    width="860"
  />
</p>

1. The app registers the device with your project: a random topic and secret,
   one pair per device. The database keeps only the secret's hash.
2. A native Android service keeps one WebSocket to Realtime, listening on that
   device's topic. It runs without the Flutter engine, so it uses a few MB of
   memory, unless you [run Dart with the app closed](#with-the-app-closed).
3. When something changes, the database sends an empty `changed` signal to the
   topic. No content ever travels over the socket.
4. The service asks a SQL function for the **snapshot** (every notification
   the device should show right now) and makes the shade match it: new ones
   alert, changed ones update quietly, gone ones disappear.

## Platform support

| Android | iOS | Web | Desktop |
|---|---|---|---|
| ✅ 7.0+ | ✅ 13+ from 0.6.0, through APNs, with a paid Apple Developer account ([iOS](#ios)); not yet checked on an iPhone | ✅ from 0.2.0, through Web Push, in browsers with the Push API ([Web](#web)) | ❌ |

On other platforms every call is a no-op once `start` has checked its
arguments, except `device()`, which throws, so
you can keep one code path and check `SupabaseRealtimePush.isSupported`.

---

## Setup

### 1. Database

Add `supabase/realtime_push.sql`, at the tag of the package version you
depend on, as a migration with the
[Supabase CLI](https://supabase.com/docs/guides/local-development), then push it:

```sh
curl -o "supabase/migrations/$(date +%Y%m%d%H%M%S)_realtime_push.sql" \
  https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/v0.6.1/supabase/realtime_push.sql
supabase db push
```

Without the CLI, run that file in the SQL editor.

To upgrade, when the CHANGELOG says the SQL changed, add a new migration with
the new version's file the same way; do not edit the old one. The script is
re-runnable and keeps your own `realtime_push_snapshot_for`,
`realtime_push_reply_for`, `realtime_push_read_for` and
`realtime_push_action_for`.

It creates, in `public`:

| Object | Called by | Does |
|---|---|---|
| `realtime_push_register(p_topic, p_secret, p_platform)` | the app, signed in | Links this device to `auth.uid()` |
| `realtime_push_unregister(p_topic)` | the app, signed in | Unlinks it (on sign-out) |
| `realtime_push_snapshot(p_topic, p_secret)` | the service (`anon`) | Returns the snapshot, or `null` for an unknown device |
| `realtime_push_send(p_user, p_key, p_title, p_body, p_data, p_silent, p_expires_at, p_send_at, p_device)` | your backend (`service_role`) | Puts a notification in the user's inbox, signals their devices (or only `p_device`), returns the row id |
| `realtime_push_send_many(p_users, p_key, p_title, p_body, p_data, p_silent, p_expires_at, p_send_at, p_device)` | your backend (`service_role`) | The same, to many users in one statement; returns the row ids |
| `realtime_push_mark_read(p_key)` | the app, signed in | Clears that notification on every device |
| `realtime_push_mark_all_read()` | the app, signed in | Clears all of the user's notifications on every device |
| `realtime_push_send_test(p_title, p_body)` | the app, signed in | Sends the user a test notification |
| `realtime_push_snapshot_for(p_user)` | the snapshot | **Yours to replace** (see below) |
| `realtime_push_signal(p_users, p_devices)` | your triggers | Wakes those users' devices, and the devices of `p_devices` (topics) |
| `realtime_push_signal_due()` | `pg_cron`, every minute | Wakes the users whose scheduled notifications just became due |
| `realtime_push_reply(p_topic, p_secret, p_id, p_text)` | the service (`anon`) | Takes a reply typed in the notification |
| `realtime_push_reply_for(p_user, p_id, p_text)` | the reply | **Yours to replace** ([reply](#reply-from-the-notification)) |
| `realtime_push_read(p_topic, p_secret, p_id)` | the service (`anon`) | Takes "Mark as read" tapped on the notification |
| `realtime_push_read_for(p_user, p_id)` | the read | **Yours to replace** ([mark as read](#mark-as-read-from-the-notification)) |
| `realtime_push_action(p_topic, p_secret, p_id, p_action)` | the service (`anon`) | Takes a button tapped on the notification |
| `realtime_push_action_for(p_user, p_id, p_action)` | the action | **Yours to replace** ([buttons](#buttons-from-the-notification)) |
| `realtime_push_report(p_topic, p_secret, p_info)` | the service (`anon`) | Stores the phone's health report ([Device health](#device-health)) |
| `realtime_push_device_health` | you (`service_role`) | A view of each device and what is wrong with it ([Device health](#device-health)) |
| `realtime_push_check(p_user)` | you, in the SQL editor | Lists what the phone would skip in that user's snapshot ([your own data](#your-own-data-instead-of-the-inbox)) |
| `realtime_push_subscribe(p_topic, p_secret, p_subscription)` | the browser (`anon`) | Stores a web device's push subscription ([Web](#web)) |
| `realtime_push_web_config` | you, once | The Edge Function that wakes browsers, and its secret ([Web](#web)) |
| `realtime_push_config` | you | Project-wide settings: `private_channels` ([Private channels](#private-channels)) |
| `realtime_push_due` | `realtime_push_signal_due()` | Where its last run stopped, so the next one starts there |
| `realtime_push_web_gone(p_endpoints)` | the Edge Function (`service_role`) | Clears subscriptions the push service says are gone |

The phone calls its functions through the Data API with
`Content-Profile: public`, so `public` must be among the exposed schemas
(Settings → Data API); it need not be the first.

#### Self-hosted Supabase: raise the Realtime connection limit first

Every device keeps one Realtime connection open while its screen is on (with
the screen off the processor sleeps and the connection drops within a minute;
the service reconnects when the screen turns on), and an open app's own
Supabase client holds another. So the peak is the phones whose screen is on,
or whose processor another app keeps awake (music, navigation), or that are
plugged in with [`keepAliveWhileCharging`](#plugged-in), at the same
time, not every phone: size the limit for your busiest hour, with room to
spare. Self-hosted Realtime accepts **200** concurrent
connections per tenant by default and refuses the rest with `429 Too many
connected users`. Refused phones get their notifications late: after three
refusals in a row the service waits 5 minutes between tries and reads the
snapshot meanwhile, and `lastError()` reports the refusal.

```yaml
# docker-compose, realtime service
environment:
  TENANT_MAX_CONCURRENT_USERS: "2000"
```

With `SEED_SELF_HOST=true` the tenant is recreated from that variable on every
boot, so set it in the environment, not in the database. On Supabase Cloud the
limit is your plan's Realtime quota.

`TENANT_MAX_JOINS_PER_SECOND` (100 by default) matters after a Realtime
restart, when every device rejoins. The service spreads its retries randomly,
so a fleet of a few thousand catches up within a minute; raise it if yours is
bigger. `TENANT_MAX_EVENTS_PER_SECOND` (also 100) counts every signal: an
announcement to the whole fleet at once goes past it and Realtime drops
broadcasts for a while, so raise it or spread such sends out.

#### Self-hosted Supabase: serve it over https

Over `http`, anyone on the phone's network reads the device secret (and with
it that user's notifications, until the device is unregistered), every
notification and the topic. So `start` takes `http://` only for local
development. Put TLS in front of the gateway: a reverse proxy with a
certificate (Caddy, nginx, Traefik) that also passes the WebSocket upgrade of
`/realtime/v1/`. If the certificate comes from your company's internal CA,
which Android does not trust, add that CA to the app's network security
config:

```xml
<!-- android/app/src/main/res/xml/network_security_config.xml, with
     android:networkSecurityConfig="@xml/network_security_config" on
     <application>, and the CA's certificate in res/raw/internal_ca.pem -->
<network-security-config>
  <domain-config>
    <domain includeSubdomains="true">supabase.example.internal</domain>
    <trust-anchors>
      <certificates src="@raw/internal_ca" />
    </trust-anchors>
  </domain-config>
</network-security-config>
```

### 2. Flutter

```yaml
dependencies:
  supabase_realtime_push: ^0.6.1
```

The plugin's manifest brings its permissions, service and receivers. One
permission it leaves to you on purpose: add
`<uses-permission android:name="android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS" />`
to your manifest only if you want the one-tap battery-exemption dialog and
Google Play's policy allows it for your app (see
[Battery](#battery-and-the-connected-notification)). Without it,
`requestIgnoreBatteryOptimizations()` opens the system list instead.

`start` takes an `http://` `supabaseUrl` only for local development:
`localhost`, `127.0.0.1`, `::1`, or `10.0.2.2` (the emulator reaching
`supabase start` on your computer). Any other host needs `https://` (see
[Self-hosted Supabase](#self-hosted-supabase-serve-it-over-https)) or the
insecure `allowCleartext: true`. Cleartext must also be allowed for the host,
which apps targeting Android 9+ block: in your debug build only, set
`android:usesCleartextTraffic="true"` on `<application>` in
`android/app/src/debug/AndroidManifest.xml`, or add a network security config
there that names the host. Otherwise `start` throws `bad_arguments`.

The notification channel and the "connected" notification get the plugin's
names in the phone's language unless you pass `channelName`, `connectedTitle`
or `connectedText` to `start`. They are Android strings, overridden like
[Reply's](#reply-from-the-notification).

### 3. Register and start (after sign-in)

```dart
// The same two values main() gives
// Supabase.initialize(url: supabaseUrl, publishableKey: publishableKey),
// so the service never gets a key from another project.
const supabaseUrl = 'https://<ref>.supabase.co';
const publishableKey = '<publishable or anon key>';

final supabase = Supabase.instance.client;

await SupabaseRealtimePush.requestNotificationPermission();
// No "connected" notification once granted; see Battery below.
if (!await SupabaseRealtimePush.isIgnoringBatteryOptimizations()) {
  await SupabaseRealtimePush.requestIgnoreBatteryOptimizations();
}
final device = await SupabaseRealtimePush.device();
await supabase.rpc('realtime_push_register', params: device.registerParams);
await SupabaseRealtimePush.start(
  supabaseUrl: Uri.parse(supabaseUrl),
  publishableKey: publishableKey,
  channelName: 'Messages',
);
```

Call `start` while the app is on screen: Android 12+ refuses to start a
foreground service from the background. The service then survives the app
being closed, the phone rebooting and the app updating.

Run `device`, `realtime_push_register` and `start` again on every app start
while a session exists and `status()` is `unregistered` or `rejected`. A
reinstall or a new phone restores the app's settings from a backup but never
the device pair, so that install reports `unregistered` until it registers its
own. Never restart a `stopped` service on your own: `stop()` was the app's or
the user's choice, such as a "Notifications" switch in your settings.

A user keeps at most 10 devices. Registering an 11th deletes the one that read
a snapshot least recently: that phone clears its notifications and stops with
`rejected`, and registers again on its next launch if it is still in use. The
limit is the 10 in `realtime_push_register`.

`status()` stays `running` when the user turns the app's notifications off.
`areNotificationsEnabled()` tells you without prompting, and
`openNotificationSettings()` opens the page where they turn them back on.

### 4. Sign out

```dart
final device = await SupabaseRealtimePush.device();
try {
  await supabase.rpc('realtime_push_unregister', params: device.unregisterParams);
} catch (_) {
  // Offline: sign out anyway. The forgotten pair can no longer read anything.
}
await SupabaseRealtimePush.stop(forgetDevice: true);
await supabase.auth.signOut();
```

`forgetDevice` deletes the pair, so the next person to sign in on this phone
gets a new one. Unregistering is best effort: without a network the row stays
on the server, but no phone holds its secret any more. An iPhone also stops
taking pushes, which the server still sends to that row, and the next user's
`start` takes the phone's token from it.

Sessions also end without your sign-out button: a password change, a revoked
session, a refresh that fails. Stop the service on every sign-out, or the next
person on a shared phone keeps seeing the previous user's notifications:

```dart
supabase.auth.onAuthStateChange.listen((state) {
  if (state.event == AuthChangeEvent.signedOut) {
    SupabaseRealtimePush.stop(forgetDevice: true);
  }
});
```

The listener runs only while the app runs; the database stops a lost phone
without it. `realtime_push_register` stores the session the app was signed in
with, and when Supabase Auth deletes that session (the app's own
`signOut()`, a sign-out with scope `global` or `others` from another device, a
password change, a revoked session), the device is deleted and signalled: the
phone clears its notifications and stops with `rejected`. So a sign-out made
online removes the device even when `realtime_push_unregister` failed or ran
too late; that call is for a device registered before this version of
`realtime_push.sql`, which has no session until it registers again. A session
that only times out (time-box or inactivity) is deleted by Supabase Auth about
a day later.

### 5. Send a notification

From SQL, any backend, an Edge Function, or a trigger:

```sql
select realtime_push_send(
  '9f3c…'::uuid,               -- the user
  'order:42',                   -- id: same id replaces the notification
  'Order shipped',
  'It leaves the warehouse today',
  '{"route": "/orders/42"}'     -- handed back to the app on tap
);
```

A notification that stops being true at a known time (a sign-in code, an
offer that ends tonight) takes `p_expires_at`. The phone removes it then by
itself, without waiting for a snapshot, even offline (Android 8+; older ones
at their next snapshot), and from then on the inbox leaves it out of the
snapshot and the badge, without bringing back an older one of the same key:

```sql
select realtime_push_send('9f3c…'::uuid, 'login-code', 'Your code is 482913', '',
                          p_expires_at => now() + interval '5 minutes');
```

A reminder for later (an appointment tomorrow at 9:00, a payment due today)
takes `p_send_at`. Until then it is in neither the snapshot nor the badge, an
older notification of the same key stays as it is, and marking read leaves it
alone; then it shows with that time. A notification sent with the same key
in the meantime replaces it for good: it never shows, and the badge does not
count it. To wake the phones at that time, run
`realtime_push_signal_due()` every minute with `pg_cron`. A late or skipped
run is made up by the next one, but a row whose transaction commits after its
`send_at` can be missed: schedule it at least a few seconds ahead. Without the
job, or for such a row, the reminder shows at the phone's next periodic check
(about every 5 minutes, longer in Doze); a browser has none and shows it at
its next push:

```sql
select realtime_push_send('9f3c…'::uuid, 'appointment:7', 'Dentist at 9:00', 'In one hour',
                          p_send_at => '2026-12-02 08:00-03');
select cron.schedule('realtime-push-due', '* * * * *', 'select public.realtime_push_signal_due()');
```

The app's own `select` on `realtime_push_notifications` does not see it
before then either, so an inbox screen cannot show it early.

A notification about the device itself, whoever is signed in on it (update
the app, a scanner that is not exempt), takes `p_device`: the device's
`topic`, from [Device health](#device-health). Only that device is signalled,
and only its snapshot lists and counts it, so it replaces an older one of the
same key on that device alone. It is deleted with the device. A `p_device`
that is not one of the user's devices is refused (error `22023`):

```sql
select realtime_push_send(user_id, 'update', 'Update the app', 'Version 1.4 fixes the scanner',
                          p_device => topic)
  from realtime_push_device_health
 where info ->> 'appVersion' = '1.3.0';
```

"Mark as read" on that device reads it; on another device it does not, since
that device never lists it. `realtime_push_mark_read` from the app reads its
key on every device, as for any notification. `realtime_push_send_many`
takes `p_device` too, with only its user in `p_users`. The app's own `select`
on `realtime_push_notifications` sees it on every device of the user: an
inbox screen that should list it on its device only filters on
`device is null or device = <topic>`, the topic of
`SupabaseRealtimePush.device()`.

From any backend, over HTTP, with a secret key (`sb_secret_…`):

```sh
curl -X POST 'https://<ref>.supabase.co/rest/v1/rpc/realtime_push_send' \
  -H "apikey: $SUPABASE_SECRET_KEY" \
  -H 'Content-Profile: public' \
  -H 'Content-Type: application/json' \
  -d '{"p_user": "9f3c…", "p_key": "order:42", "p_title": "Order shipped",
       "p_body": "It leaves the warehouse today", "p_data": {"route": "/orders/42"}}'
```

It answers with the row id. A secret key goes in `apikey` only, not in
`Authorization: Bearer`. The legacy `service_role` key is a JWT and goes in
both: `apikey: <key>` and `Authorization: Bearer <key>`.

From an Edge Function, with
[`@supabase/server`](https://www.npmjs.com/package/@supabase/server): it takes
the secret key from the function's environment and lets in only callers that
send it in `apikey`.

```ts
// supabase/functions/notify/index.ts, with verify_jwt = false for it in supabase/config.toml
import { withSupabase } from 'npm:@supabase/server@1'

export default {
  fetch: withSupabase({ auth: 'secret' }, async (req, ctx) => {
    const { user, key, title, body, data } = await req.json()
    const { data: id, error } = await ctx.supabaseAdmin.rpc('realtime_push_send', {
      p_user: user, p_key: key, p_title: title, p_body: body, p_data: data,
    })
    return error ? Response.json(error, { status: 500 }) : Response.json({ id })
  }),
}
```

The secret key never ships in the app: sending is server-side only, except a
test notification to yourself (below).

From a trigger, for example on every new chat message (`messages` and its
columns stand for yours):

```sql
create or replace function public.notify_new_message()
returns trigger language plpgsql security definer
set search_path = '' as $$
begin
  perform public.realtime_push_send(
    new.recipient_id,                                    -- the user
    'chat:' || new.chat_id,                              -- one notification per chat
    'New message',
    new.body,
    jsonb_build_object('route', '/chat/' || new.chat_id)
  );
  return new;
end $$;

create trigger notify_new_message after insert on public.messages
  for each row execute function public.notify_new_message();
```

`security definer` is needed because `realtime_push_send` is granted to
`service_role` only, so a trigger running as the signed-in user would be
refused and fail their insert; with `search_path = ''`, qualify every name with
its schema.

To many users at once, such as a new route for every driver of a region
(`drivers` stands for your table):

```sql
select realtime_push_send_many(
  array(select user_id from public.drivers where region = 'north'),
  'route:2026-12-02',
  'New route for tomorrow',
  'Open the app to see your stops',
  '{"route": "/routes/tomorrow"}'
);
```

One call and one statement instead of one per user: the trigger runs once and
signals each device of those users once, and a user listed twice gets one
row. It answers with the row ids. Each device still gets one Realtime
message, and they all leave together when the transaction commits: Realtime
reads `realtime.send` from the database's write-ahead log, which shows a
transaction only once it has committed. Past your plan's messages per second,
Realtime can disconnect the phones ([Limits](#limits)). For a big fleet,
commit in chunks with a pause between them, from outside the database, such
as an Edge Function:

```ts
// supabase/functions/notify-many/index.ts, with verify_jwt = false for it in supabase/config.toml
import { withSupabase } from 'npm:@supabase/server@1'

const LIMIT = 100 // your plan's Realtime messages per second (see Limits)
// One signal per phone, which Realtime may count twice (when it reads it and
// when it delivers it), and half the limit left for the rest of the project.
const CHUNK = Math.floor(LIMIT / 4) // users per commit, one commit a second

export default {
  fetch: withSupabase({ auth: 'secret' }, async (req, ctx) => {
    const { users, key, title, body, data } = await req.json()
    for (let sent = 0; sent < users.length; sent += CHUNK) {
      if (sent > 0) await new Promise((resolve) => setTimeout(resolve, 1000))
      const { error } = await ctx.supabaseAdmin.rpc('realtime_push_send_many', {
        p_users: users.slice(sent, sent + CHUNK), p_key: key, p_title: title, p_body: body, p_data: data,
      })
      // The failed chunk was rolled back and the ones before it went out: retry from `sent`.
      if (error) return Response.json({ error, sent }, { status: 500 })
    }
    return Response.json({ sent: users.length })
  }),
}
```

Each `rpc` call is its own transaction, so each chunk goes out as its call
returns. A loop with `pg_sleep` inside one function, `do` block or
transaction spreads nothing: it keeps the transaction, its locks and its
connection open longer, and every signal still leaves at the one commit.
Users with more than one phone (up to 10) take more of the limit.

Chunks with a `p_send_at` are signalled when they become due, not as each
call returns: `realtime_push_signal_due()` signals every user due since its
last run at one commit. So give each chunk a later `p_send_at`, at least
a minute apart.

When the user opens it in the app, clear it everywhere:

```dart
await supabase.rpc('realtime_push_mark_read', params: {'p_key': 'order:42'});
// A "Mark all as read" button:
await supabase.rpc('realtime_push_mark_all_read');
```

To check the whole chain from the app, a signed-in user can send themselves a
test notification through the inbox (key `realtime_push:test`; a new one
replaces the last, and one within 10 s of the last does nothing and returns
`null`):

```dart
await supabase.rpc('realtime_push_send_test');
```

With the app open it shows in a second or two. With the screen off it can take
minutes (see [Battery](#battery-and-the-connected-notification)).

Read rows stay so the app can show a history, and so do expired ones, which
nobody reads. Trim them on a schedule, for example with `pg_cron`. It
deletes no row that a snapshot depends on, so it wakes no phone:

```sql
delete from public.realtime_push_notifications n
 where (n.read_at < now() - interval '30 days' or n.expires_at < now() - interval '30 days')
   -- Not while it hides an older unread row of its key that has not expired,
   -- which would come back. An expired one never shows, hidden or not.
   and not exists (select 1 from public.realtime_push_notifications o
                    where o.user_id = n.user_id and o.key = n.key
                      and o.id < n.id and o.read_at is null
                      and (o.expires_at is null or o.expires_at > now()));
```

Devices go stale too: an app that was uninstalled, or a phone that was reset
or lost, never unregisters. `realtime_push_register` deletes a user's devices
unseen for 60 days whenever that user registers one, so only the devices of
users who never register again (they uninstalled or left) stay for good.
Delete them on a schedule:

```sql
select cron.schedule('realtime-push-stale-devices', '0 3 * * *', $$
  delete from public.realtime_push_devices
   where seen_at < now() - interval '90 days'
     -- A browser reads only when woken: it is gone once its subscription is.
     and (platform <> 'web' or subscription is null)
$$);
```

`seen_at` is stamped by each snapshot read, at most once a minute; a phone
that is off or offline does not stamp it. A phone that comes back after the
cleanup reads a `null` snapshot, the service stops with status `rejected`, and
the app registers it again on its next launch, as
[step 3](#3-register-and-start-after-sign-in) asks.

### 6. Handle taps

```dart
void open(PushTap tap) {
  if (tap.data['route'] case final String route) router.go(route);
}

// Listen first: a tap while nothing listens waits for launchTap.
SupabaseRealtimePush.taps.listen(open); // app was running
if (await SupabaseRealtimePush.launchTap() case final tap?) open(tap); // opened the app
```

## Web

> Web support needs 0.2.0 or later; 0.1.0 runs on Android only.

A browser tab cannot hold the socket, and a closed one runs nothing, so on the
web there is no Realtime connection at all. Every change arrives through Web
Push: `realtime_push_signal` hands the endpoints of the user's browsers to an
Edge Function, which sends each one an **empty** push signed with your
project's VAPID key. The push wakes a service worker the package ships, which
reads the snapshot with the device's pair, as the Android service does, and
makes the browser's notifications match it. No content passes through the
browser's push service (Google's, Mozilla's or Apple's), and none of them
needs an account.

The plugin registers that service worker from the package's assets
(`assets/packages/supabase_realtime_push/web/realtime_push_sw.js`): there is
nothing to copy into `web/`. Its scope is that folder, and push needs no
more: the push service wakes the worker of the registration that subscribed,
whatever pages it controls.

1. Make a VAPID key pair once:

   ```sh
   npx web-push generate-vapid-keys
   ```

2. Deploy the function, from your Supabase project's folder:

   ```sh
   mkdir -p supabase/functions/realtime-push-web
   curl -o supabase/functions/realtime-push-web/index.ts \
     https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/v0.6.1/supabase/functions/realtime-push-web/index.ts
   secret=$(openssl rand -hex 32); echo "$secret"
   supabase secrets set REALTIME_PUSH_SECRET="$secret" VAPID_SUBJECT=mailto:you@example.com \
     VAPID_PUBLIC_KEY=<public key> VAPID_PRIVATE_KEY=<private key>
   supabase functions deploy realtime-push-web --no-verify-jwt
   ```

   `--no-verify-jwt` because the database calls it with that secret, not a
   JWT. The push services use `VAPID_SUBJECT` to reach you about your pushes.

3. Turn on `pg_net` (Database → Extensions) and tell the database where the
   function is:

   ```sql
   insert into public.realtime_push_web_config (url, secret)
   values ('https://<ref>.supabase.co/functions/v1/realtime-push-web', '<the secret from step 2>')
   on conflict (id) do update set url = excluded.url, secret = excluded.secret;
   ```

   Without that row, or without `pg_net`, web devices are skipped with a
   warning; Android devices are signalled either way.

4. In the app, the code of [step 3](#3-register-and-start-after-sign-in) with
   the public key:

   ```dart
   await SupabaseRealtimePush.start(
     supabaseUrl: Uri.parse(supabaseUrl),
     publishableKey: publishableKey,
     webPushPublicKey: '<public key>',
   );
   ```

   On the web `device()` registers the device as `web`, and `start` asks for
   the notification permission, subscribes the browser and sends the
   subscription to the database with `realtime_push_subscribe`, using the
   device's pair. Call it from a tap: Safari asks for the permission only
   from a user gesture. Run it on every app start too, unless `status()` is
   `stopped`: it is cheap, and it sends a subscription the browser replaced.

The service worker shows `title`, `body`, `time`, `largeIcon`, `image`,
`silent` and `data`, skips an entry past `expiresAt`, and keeps the Android
rules: a notification alerts once per `revision`, and one the user closed or
tapped stays away until its revision grows. A tap focuses an open window of
the app, or opens one, and reaches `taps` or `launchTap()` with the same `id`
and `data` as on Android. The snapshot's `badge` sets the app icon's badge
through the Badging API, and 0, a `stop` or a rejected device clears it. Only
an installed web app shows one: Chrome and Edge on Windows, macOS and
ChromeOS (not Linux), and Safari for a web app added to the home screen (iOS
16.4+) or the Dock (macOS 14+).
[Buttons](#buttons-from-the-notification) and
[Mark as read](#mark-as-read-from-the-notification) work as on Android where
the browser shows buttons (Chrome, Edge, Firefox 152+; not Safari), as many
as its `Notification.maxActions`: past it, "Mark as read" is left out first,
then your last buttons. A button whose call fails brings the notification
back with "Not sent" as the first line of its body. "Mark as read" and "Not
sent" follow the browser's language when it is one of the six the plugin
ships for Android, English otherwise. The web has no Reply, nor
`group`, `lockScreen`, `progress`, `ongoing`, channels or the "+N more"
summary. The battery and
settings calls answer as off Android (`false`, nothing).

`snapshots` and `lastSnapshot()` get each snapshot the worker applies while a
tab of the app is open ([In the app](#in-the-app)). `lastError()` says why the
last read or `start`'s subscription failed, until a read works:
`snapshot failed: HTTP 404 (PGRST202)`, `snapshot failed: TypeError`
(offline) or `subscribe failed: HTTP 400`, say. `stop(forgetDevice: true)`
deletes it. `setFocus` keeps that notification out while the tab that set it
is focused ([The screen the user is looking at](#the-screen-the-user-is-looking-at)).

Limits on the web:

- Chrome wants a visible notification for every push. A push that only
  removes one, read on another device, can leave the shade empty, and Chrome
  may then show its own "This site has been updated in the background".
  Safari goes further: after a few pushes that show nothing it revokes the
  subscription, and that browser gets nothing until the app's next `start`.
- Safari on iPhone and iPad supports Web Push only for a web app added to the
  home screen, on iOS 16.4 or later; `isSupported` is false in the browser tab.
- The device's topic and secret live in IndexedDB, readable by any script on
  that origin, like a session token in `localStorage`.
- A notification already shown when it expires stays until the next push:
  there is no timer to remove it.
- The browser reads the snapshot only on a push or at `start`. A push tries
  a read that failed with a network error, HTTP 5xx, 408 or 429 up to 3 more
  times, 1 to 3 s apart, for about 10 s; after that, or after any other
  failure, the shade stays as it was until the next push.
- Only the push services of Chrome, Firefox, Safari and Edge are taken
  (`fcm.googleapis.com`, `updates.push.services.mozilla.com`,
  `web.push.apple.com`, `*.notify.windows.com`): the function posts to the
  endpoint the browser sends, so any other host would let a signed-in user
  aim your project's requests at it. A browser on another push service gets
  `start_failed` (`subscribe failed: HTTP 400`).
- When the push service answers 404 or 410 (the user blocked notifications,
  cleared the site's data or the subscription expired), the function clears
  that subscription. The device stays without one, and `realtime_push_device_health`
  says `no push subscription`, until the app's next `start`.
- One signal posts all its users' browser endpoints in one request: an
  announcement to thousands of browsers at once is one call to the function,
  which sends them all in parallel.

## iOS

> iOS support needs 0.6.0 or later, and `realtime_push.sql` run again. It is
> built from Apple's documentation and **not yet checked on an iPhone**.

iOS lets no app keep a connection open in the background, so an iPhone gets
its notifications through Apple's push service, APNs. `realtime_push_signal`
hands the user's iPhones to an Edge Function, which reads what is new for each
one, builds the alert and sends it signed with your team's key. One
`realtime_push_send` reaches Android, the web and iOS.

**What a notification says goes through Apple**, unlike on Android and the
web, where the signal is empty: iOS shows a push without running the app, so
its text has to be in it. For an entry with `lockScreen`, `'hidden'` or
`'redacted'`, only its `id` and `publicTitle` go; without a `publicTitle`, the
alert says "New notification", in English.

You need a paid Apple Developer account: a free one cannot turn on push.

1. In your [Apple Developer account](https://developer.apple.com/account/resources/authkeys/list),
   create a key with Apple Push Notifications service (APNs), for both the
   sandbox and production. Download its `.p8` file (Apple gives it once) and
   note the key id and your team id.

2. Deploy the function, from your Supabase project's folder:

   ```sh
   mkdir -p supabase/functions/realtime-push-apns
   curl -o supabase/functions/realtime-push-apns/index.ts \
     https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/v0.6.1/supabase/functions/realtime-push-apns/index.ts
   secret=$(openssl rand -hex 32); echo "$secret"
   supabase secrets set REALTIME_PUSH_SECRET="$secret" \
     APNS_KEY_ID=<key id> APNS_TEAM_ID=<team id> \
     APNS_PRIVATE_KEY="$(cat AuthKey_<key id>.p8)"
   supabase functions deploy realtime-push-apns --no-verify-jwt
   ```

   With the [web](#web) function deployed too, keep its `REALTIME_PUSH_SECRET`:
   the two share it.

3. Turn on `pg_net` (Database → Extensions) and tell the database where the
   function is:

   ```sql
   insert into public.realtime_push_apns_config (url, secret)
   values ('https://<ref>.supabase.co/functions/v1/realtime-push-apns', '<the secret from step 2>')
   on conflict (id) do update set url = excluded.url, secret = excluded.secret;
   ```

   Without that row, or without `pg_net`, iOS devices are skipped with a
   warning; the others are signalled either way.

4. In Xcode, open `ios/Runner.xcworkspace` and, under Runner → Signing &
   Capabilities, add **Push Notifications**, and **Background Modes** with
   Remote notifications checked. Then hand the app's pushes to the package in
   `ios/Runner/AppDelegate.swift`:

   ```swift
   import supabase_realtime_push

   // in application(_:didFinishLaunchingWithOptions:), before the return
   SupabaseRealtimePushPlugin.attach(to: self)
   ```

   It is there, and not in the plugin's own registration, because iOS can
   start the app in the background, for a reply say, with no screen and no
   Flutter engine. It makes `AppDelegate` the notification center's delegate,
   which Flutter shares among the plugins, and adds the package's button
   categories to yours: an app that sets its own does it before this line.

5. In the app, the code of [step 3](#3-register-and-start-after-sign-in), as
   on Android. `device()` registers the phone as `ios`, `start` gets its token
   from Apple and sends it to the database, and the battery calls do nothing.

The alert has the entry's `title`, `body`, `badge` and `group`, a sound unless
it is `silent`, and Reply and "Mark as read" where the entry has `reply` and
`markRead`, both answered without opening the app, as on Android. A tap
reaches `taps` or `launchTap()` with the same `id` and `data`. Each `revision`
alerts once, and one the user swiped away stays away until it grows.
`snapshots`, `lastSnapshot()`, `lastError()` and `setFocus()` work; the
snapshot is read when the app starts or comes back to the screen, and when a
push reaches it.

Not on iOS: `actions` buttons (iOS wants them declared when the app starts),
pictures, channels and their sounds, `progress`, `ongoing`, `time`, the "+N
more" summary, `onScreen`, `onBackgroundSnapshot` and delivery receipts.

Limits on iOS:

- **Removing a notification read on another device is best effort.** Only the
  app can remove one, and iOS decides when to wake it: a few times an hour
  according to Apple, and never after the user swiped the app away from the app
  switcher. What is left goes when the app opens. The same holds for one that
  expired, and for the badge, until the next alert brings it.
- `stop`, and a device the database rejects, turn off remote pushes for the
  whole app, another provider's too, until that one registers again. Where
  `start` never ran, `stop` touches neither them nor the badge.
- What arrives while the user has the app's notifications turned off counts as
  sent: turned on again, it does not show until its `revision` grows. The app
  lists it.
- A changed entry with the same `revision` (a quiet update) does not reach the
  phone.
- While the phone is offline, Apple keeps only the newest notification of the
  app. The app lists the rest when it opens.
- A notification Apple did not take (its service down, a wrong key) goes with
  that phone's next signal, not before.
- A push holds 4 KB: past it, `data` is left out first, then the end of the
  text is cut. A tap then has the `id` and no `data`, as it has on an entry
  with `lockScreen`.
- Apple says when a token is gone (the app was uninstalled): the device stays
  without one, `no push subscription` in [device health](#device-health),
  until the app's next `start`.
- A build from Xcode gets a sandbox token, TestFlight and the App Store a
  production one. The app says which, so one key and one function serve both.

## Your own data instead of the inbox

The inbox table is a ready-made default. If your notifications already live in
your tables (unread chat messages, pending approvals), replace one function and
signal from your own triggers:

```sql
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable
set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'badge', (select count(*) from my_unread_chats(p_user)),
    'more', greatest((select count(*) from my_unread_chats(p_user)) - 20, 0),
    'notifications', coalesce(jsonb_agg(jsonb_build_object(
      'id', 'chat:' || c.id,
      'revision', c.last_message_id,
      'title', c.title,
      'body', c.last_message_text,
      'time', (extract(epoch from c.last_message_at) * 1000)::bigint,
      'lockScreen', 'redacted',
      'publicTitle', 'New message',
      'group', 'chats',
      'data', jsonb_build_object('route', '/chat/' || c.id)
    ) order by c.last_message_at desc), '[]'::jsonb))
  from (
    select * from my_unread_chats(p_user)
    order by last_message_at desc
    limit 20
  ) c;
$$;

-- your trigger: security definer, because realtime_push_signal is granted to
-- service_role only and a trigger running as the user would fail the write
create or replace function public.chat_message_signal()
returns trigger language plpgsql security definer
set search_path = '' as $$
begin
  perform public.realtime_push_signal(array[new.recipient_id]);
  return null;
end $$;

create trigger chat_message_signal after insert on public.chat_messages
  for each row execute function public.chat_message_signal();
```

- Use `p_user`, not `auth.uid()`: the device calls the snapshot without a
  session.
- `revision` must grow whenever the notification should alert again.
- `time` (milliseconds since the epoch, optional) is shown next to the title.
  Android sorts the shade by it, so notifications with a time follow it.
- `expiresAt` (milliseconds since the epoch, optional): the phone removes the
  notification then, without a snapshot and even offline, and does not show
  one already past it ([contract](doc/contract.md#3-snapshot)).
- `lockScreen` (optional) keeps sensitive content off the lock screen:
  `'redacted'` shows only `publicTitle` there, `'hidden'` nothing at all. See
  [Security](#security) for when Android applies each. The inbox sets
  neither.
- Return at most about 20 notifications (the `limit 20` above): Android keeps
  at most 50 per app, summaries and the "connected" notification included, and
  drops the rest without an error. The device shows at most 47, fewer with
  groups, reads at most 1 MB and drops an entry whose `data` is over 4 KB.
- `more` (optional) is how many you left out. The device shows it as one
  quiet "+15 more" at the bottom of the shade, without the badge number,
  which opens the app; 0 or missing removes it. The inbox sets it to the
  unread keys past its 20. "+15 more" is the Android string
  `supabase_realtime_push_more`, translated and overridden like Reply's.
- `group` (optional) bundles the notifications that share it in the shade,
  apart from the others: chats in one bundle, orders in another. Two or more
  of a group get one quiet summary without the badge number, which opens the
  app; swiping it swipes the whole group. The inbox sets none.
- `sender` (optional) makes it a conversation, as chat apps post theirs: the
  person's name, with `body` as their latest message and `largeIcon` as their
  picture; `conversationTitle` (optional) names a group chat. On Android 11+
  it goes in the shade's Conversations section, where the user can make it a
  priority or give it its own sound. For that the phone adds a shortcut to
  the app for each conversation, which the launcher also shows on a long
  press and which stays after sign-out: on a phone people share, the next
  user sees those names there and in Settings › Conversations, though no
  message text. Where names are sensitive, leave `sender` out or give a
  neutral `conversationTitle`. A conversation shows no `image` or
  progress bar. The inbox sets neither: add them in your function, such as
  `'sender', c.last_sender_name, 'conversationTitle', c.group_name`.
- It runs as `anon`, whose `statement_timeout` is 3 s on Supabase: past that
  the snapshot fails every time for that user. Check it with `explain analyze`
  for your busiest user and index what it filters by.
- Running `realtime_push.sql` again keeps your version; drop the function
  first to get the default back.
- Replace it with `create or replace`, which keeps the script's revokes, and
  leave it `security invoker` (the default): it already runs with the
  snapshot function's rights. A `drop` and `create` gets Supabase's default
  grants, so anyone with the publishable key could call it with any user's id
  and read their notifications: run `realtime_push.sql` again afterwards, it
  revokes them. The same goes for `realtime_push_reply_for`,
  `realtime_push_read_for` and `realtime_push_action_for`.
- After replacing it, run `select * from realtime_push_check('<user id>');`
  in the SQL editor. It lists what the phone would skip or ignore in that
  user's snapshot, one row each: a missing `title`, a duplicate id, a typo
  such as `largeicon`, more than 20 notifications. No rows means the phone
  shows all of it.
- The shape is in [doc/contract.md §3](doc/contract.md#3-snapshot).

To write in the phone's language, ask which device is reading: every
function a device calls sets `realtime_push.device` to its topic for the
transaction, and its row in `realtime_push_devices` has the language it
reported, `info ->> 'locale'` (such as `pt-BR`; null until the device
reports it):

```sql
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable
set search_path = public, pg_temp as $$
  select jsonb_build_object('notifications', coalesce(jsonb_agg(jsonb_build_object(
    'id', 'order:' || o.id,
    'revision', o.revision,
    'title', case split_part(d.info ->> 'locale', '-', 1)
               when 'pt' then 'Pedido enviado'
               else 'Order shipped'
             end
  )), '[]'::jsonb))
  from my_shipped_orders(p_user) o
  -- The device asking, and the language it reported ('pt-BR'), if any.
  left join realtime_push_devices d on d.topic = current_setting('realtime_push.device', true);
$$;
```

A version of yours that does not read it works as before. The phone reports
a new language after the first snapshot that follows the change, so its
notifications change language at the snapshot after that, quietly, at the
same `revision`. The inbox translates nothing.

The phone reports its time zone too, `info ->> 'timeZone'` (such as
`America/Recife`; null until it reports, and for a name this database does
not know, which the report leaves out), for times written on its
clock and for quiet hours. This one keeps a user's notifications `silent`
between the hours they picked, kept in your own tables:

```sql
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable
set search_path = public, pg_temp as $$
  select jsonb_build_object('notifications', coalesce(jsonb_agg(jsonb_build_object(
    'id', 'order:' || o.id,
    'revision', o.revision,
    'title', 'Order shipped',
    'silent', coalesce(case when q.quiet_from <= q.quiet_until
                            then t.clock >= q.quiet_from and t.clock < q.quiet_until
                            else t.clock >= q.quiet_from or t.clock < q.quiet_until
                       end, false)
  )), '[]'::jsonb))
  from my_shipped_orders(p_user) o
  -- The user's quiet hours, such as 22:00 to 07:00: your own data.
  left join my_quiet_hours(p_user) q on true
  left join realtime_push_devices d on d.topic = current_setting('realtime_push.device', true)
  -- The time on the phone's clock; null without a zone, which is never quiet.
  cross join lateral (select (now() at time zone (d.info ->> 'timeZone'))::time as clock) t;
$$;
```

`at time zone (d.info ->> 'timeZone')` writes a time the same way, such as
`to_char(o.eta at time zone (d.info ->> 'timeZone'), 'HH24:MI')` for "arrives
at 14:30". A
notification shown silently does not alert later at the same `revision`.

## Reply from the notification

Like a chat app: the user answers from the notification shade without opening
the app. Add `'reply', true` to the notifications that take a reply in your
`realtime_push_snapshot_for` (the one above), then replace the function that
receives the text:

```sql
create or replace function public.realtime_push_reply_for(p_user uuid, p_id text, p_text text)
returns void language plpgsql
set search_path = public, pg_temp as $$
declare
  v_chat bigint := substring(p_id from '^chat:(\d+)$')::bigint;
begin
  -- p_id comes from the phone: check that this user is in that chat
  if not exists (select 1 from chat_members where chat_id = v_chat and user_id = p_user) then
    raise exception 'not a member' using errcode = '42501';
  end if;
  insert into chat_messages (chat_id, sender_id, text) values (v_chat, p_user, p_text);
  -- the user has read the chat by replying: clear it, or it comes back
  update chat_members set last_read_at = now() where chat_id = v_chat and user_id = p_user;
end $$;
```

- The phone removes the notification once the reply is saved. If it is not
  (offline, an error in your function), the notification says "Not sent",
  keeps the text under it and offers Reply again.
- The phone waits 5 seconds for your function. A reply saved after that still
  says "Not sent", and is saved twice if the user tries again. Behind a slow
  gateway, give it up to 7:
  `start(replyTimeout: const Duration(seconds: 7))`.
- Raise to refuse a reply; it reaches the phone as "Not sent". To tell the
  user why, so they know whether to wait or give up, raise with error
  `RP001`: its message follows "Not sent" in the notification's header, so
  keep it to a few words.

  ```sql
  if (select count(*) from chat_messages
       where sender_id = p_user and created_at > now() - interval '1 minute') >= 20 then
    raise exception 'Wait a minute' using errcode = 'RP001';
  end if;
  ```

  Any other error shows "Not sent" alone: its message may name your tables.
  For the same reason, never pass `sqlerrm` or another error's text on as the
  `RP001` message: the notification would show "duplicate key value violates
  unique constraint …_pkey". Keep it short too: the phone reads the first
  1 KB of the error, and past that it shows "Not sent" alone.
- The ready-made inbox is one-way: it never offers Reply, and the default
  `realtime_push_reply_for` refuses every reply until you replace it.
- "Reply", "Not sent" and "Not sent: %1$s" are Android strings, shipped in English, Portuguese,
  Spanish, French, German and Italian; they follow the phone's language. So
  are the names `start` uses when it gets none:
  `supabase_realtime_push_channel`, `supabase_realtime_push_connected_title`
  and `supabase_realtime_push_connected_text`, and "You" on the user's own
  message in a conversation, `supabase_realtime_push_you`. To change them or
  add another language, define the same names in your app, for example
  `android/app/src/main/res/values-nl/strings.xml`:

  ```xml
  <resources>
      <string name="supabase_realtime_push_reply">Beantwoorden</string>
      <string name="supabase_realtime_push_reply_failed">Niet verzonden</string>
      <string name="supabase_realtime_push_reply_refused">Niet verzonden: %1$s</string>
  </resources>
  ```

## Mark as read from the notification

The ready-made inbox offers a "Mark as read" action. The notification leaves
the shade at once, and `realtime_push_read` marks that key read, which clears
it on the user's other devices too. With your own data, add
`'markRead', true` in your `realtime_push_snapshot_for` and replace the
function that does the reading:

```sql
create or replace function public.realtime_push_read_for(p_user uuid, p_id text)
returns void language sql
set search_path = public, pg_temp as $$
  -- p_id comes from the phone: only ever touch p_user's rows
  update chat_members set last_read_at = now()
   where chat_id = substring(p_id from '^chat:(\d+)$')::bigint and user_id = p_user;
$$;
```

- No unlock is needed, unlike Reply: it only takes something away.
- If the call fails (offline, an error in your function), nothing is shown:
  the notification stays dismissed on this phone, like a swipe, and the other
  devices keep it.
- "Mark as read" is the Android string `supabase_realtime_push_mark_read`,
  shipped in the same languages as Reply and overridden the same way.

## Buttons from the notification

One tap answers without opening the app: approve or decline a request,
confirm a pickup. Add `'actions'` to those notifications in your
`realtime_push_snapshot_for`, then replace the function that does the work:

```sql
-- in your realtime_push_snapshot_for, on each pending request:
'actions', jsonb_build_array(
  jsonb_build_object('id', 'approve', 'title', 'Approve'),
  jsonb_build_object('id', 'decline', 'title', 'Decline')
),
```

```sql
create or replace function public.realtime_push_action_for(p_user uuid, p_id text, p_action text)
returns void language plpgsql
set search_path = public, pg_temp as $$
begin
  -- only an action your snapshot lists on p_id gets here; still check that
  -- the request is this user's to decide, and still pending
  update leave_requests
     set status = case p_action when 'approve' then 'approved' else 'declined' end,
         decided_at = now()
   where id = substring(p_id from '^leave:(\d+)$')::bigint
     and approver_id = p_user
     and status = 'pending';
  if not found then
    raise exception 'not pending' using errcode = '42501';
  end if;
end $$;
```

- The titles are the labels, so the server picks their language.
- Android shows at most 3 buttons, Reply and "Mark as read" included: Reply
  first, then yours in order, then "Mark as read". Past 3, "Mark as read" is
  left out first, then your last ones. A browser may show fewer
  ([Web](#web)).
- The phone asks to unlock first, like Reply: whoever picks it up must not
  approve anything.
- `p_id` and `p_action` come from the phone, so the database first checks
  that the user's snapshot lists that button on that notification right now,
  and refuses anything else. A button on a request decided elsewhere fails.
- The phone removes the notification once your function returns. If it does
  not (offline, an error, a refusal), the notification says "Not sent" and
  keeps its buttons to try again. Raise to refuse, with error `RP001` to show
  why, as for [Reply](#reply-from-the-notification).
- The ready-made inbox offers no buttons (it has "Mark as read"), and the
  default `realtime_push_action_for` refuses every action until you replace it.

## Channels and pictures

Android lets users mute one kind of notification and keep another, by
channel. Declare yours in `start`, then pick one per notification in your
`realtime_push_snapshot_for`:

```dart
await SupabaseRealtimePush.start(
  supabaseUrl: Uri.parse(supabaseUrl),
  publishableKey: publishableKey,
  channelName: 'Messages',
  color: const Color(0xFF00897B),
  channels: {
    'chat': 'Chat',
    'offers': PushChannel('Offers', importance: PushImportance.low),
    'tasks': PushChannel('Tasks', sound: 'new_task', vibration: [0, 400, 200, 400]),
    'quiet_chat': PushChannel('Chat (vibrate only)', playSound: false),
  },
);
```

```sql
'channel', 'offers',
'largeIcon', 'https://<ref>.supabase.co/storage/v1/object/public/avatars/' || c.sender_id || '.png',
'image', 'https://<ref>.supabase.co/storage/v1/object/public/chat-photos/' || c.photo_path
```

- A notification without `channel`, or with one `start` did not declare, goes
  to the `channelName` channel.
- A channel rings, vibrates and pops up over the screen, like the
  `channelName` one. A `PushChannel` makes it quieter:
  `PushImportance.medium` rings without popping up, `PushImportance.low`
  shows in the shade without a sound. `PushImportance.urgent` makes it
  louder: [Urgent notifications](#urgent-notifications).
- A `PushChannel` can also sound and vibrate its own way, so a new task stands
  out from chat in a loud warehouse. `sound` names a file in your app's
  `android/app/src/main/res/raw`, without its extension: `'new_task'` for
  `new_task.ogg`. A name with no such file gets the phone's default sound,
  and the device logs it; one that cannot be a file name there (with an
  extension, a folder or capitals) makes `start` throw an `ArgumentError`.
  `vibration` is in milliseconds: off, on, off, on and
  so on; one with a negative value, or no "on" value (2nd, 4th…) above 0,
  makes `start` throw an `ArgumentError`. If your release build shrinks
  resources, keep that file ([below](#keep-what-start-names-by-name)), or the
  channel gets the default sound.
- `playSound: false` makes a channel that never makes a sound, such as one
  that only vibrates; `enableVibration: false`, one that never vibrates, such
  as one that only makes a sound. Without them a channel rings and vibrates,
  in its own way or the phone's. Naming a `sound` with `playSound: false`, or
  a `vibration` with `enableVibration: false`, makes `start` throw an
  `ArgumentError`.
- `largeIcon` is a picture beside the text, such as the sender's avatar:
  `https://` only, at most 1 MB. It is downloaded before the notification
  shows, 5 seconds at most for all of them; if it fails, the notification
  shows without it.
- `image` is a bigger picture under the text, shown when the notification is
  expanded, such as a product photo or a delivery map, with the body as its
  caption: `https://` only, at most 1 MB, within the same 5 seconds, and
  scaled to 1024 px on its longest side. Until it arrives the notification
  shows its full body text instead, then gets the picture quietly. A
  `"redacted"` notification's lock screen version never shows it.
- Build `largeIcon` and `image` only from storage you control, such as your
  project's Supabase Storage, never from a URL a user typed (a profile's
  `avatar_url`). The phone downloads them with the app closed, so the owner
  of that server learns each recipient's IP address and when the notification
  arrived, and a URL to a private address makes the phone send requests
  inside its own network. The device skips a host that is a private, loopback
  or link-local IP address, and follows no redirect.
- Android keeps a channel's sound and importance as the user set them, and
  the importance, sound (or `playSound: false`) and vibration (or
  `enableVibration: false`) it was created with: raising the
  importance later does nothing, lowering it works only until the user changes
  that channel's settings, and a new sound or vibration is ignored. To change
  them, give the channel a new id. A channel you stop declaring is deleted
  at the next `start`; declaring it again brings back the user's settings.
- `color` tints every notification the package posts, its summaries and the
  "connected" one included: Android draws the small icon and the app name in
  it, as FCM apps set `default_notification_color`. Without it, Android's
  default grey. It is one color for the app, not per notification.
- The ready-made inbox sets none of them.

### Keep what start names by name

`smallIcon` and each channel's `sound` name a resource only from Dart, so a
release build that shrinks resources (`isShrinkResources = true`) removes
them: the status bar then falls back to the app icon and the channel to the
default sound, and the device logs `small icon '<name>' not found` or
`sound '<name>' not found in res/raw`. Keep them in
`android/app/src/main/res/raw/keep.xml`, one comma-separated list:

```xml
<?xml version="1.0" encoding="utf-8"?>
<resources xmlns:tools="http://schemas.android.com/tools"
    tools:keep="@drawable/ic_stat_push,@raw/new_task" />
```

Each new name you pass to `start` goes in that list too.

## Urgent notifications

For what must not wait in the shade or stay silent in Do Not Disturb: an
urgent dispatch, an on-call alert, a cold-room alarm. How far Android lets an
app go depends on its version:

| | Android 7–8 | 9 | 10–13 | 14+ |
|---|---|---|---|---|
| An alarm (`CATEGORY_ALARM`) in "Priority only" Do Not Disturb | Gets through, always | Gets through while Do Not Disturb allows alarms, as it does by default | As 9 | As 9 |
| A channel the app asks to bypass Do Not Disturb (`setBypassDnd`) | Ignored: only the user can set it (7 has no channels) | Kept only if the app has Do Not Disturb access; on an existing channel, only if the user never changed it | As 9 | As 9 |
| Full screen over the lock screen (`setFullScreenIntent`) | Any app | Any app | Apps that declare `USE_FULL_SCREEN_INTENT` | Apps that declare it, while allowed: Google Play allows calling and alarm apps, the user any other. Otherwise a heads-up that stays on screen longer |

"Total silence" holds back every notification, alarms included.

```dart
channels: {
  'alarms': PushChannel('Alarms', importance: PushImportance.urgent),
},
```

- An `urgent` channel pops up and rings like a `high` one, and each of its
  notifications is posted as an alarm: that is what gets it through Do Not
  Disturb, with no permission. The channel also asks to bypass Do Not
  Disturb, which Android keeps only for an app the user gave Do Not Disturb
  access (`ACCESS_NOTIFICATION_POLICY`); the package neither declares nor
  asks for it. The user can also let the app through in Do Not Disturb's
  settings.
- Made `urgent` later, a channel that exists posts alarms from then on but
  keeps its importance: a `medium` or `low` one still does not pop up. Give
  it a new id, as for any [channel](#channels-and-pictures) change.
- It rings on the notification volume: with the phone on silent or vibrate,
  it does not ring like an alarm clock.
- For full screen, declare
  `<uses-permission android:name="android.permission.USE_FULL_SCREEN_INTENT" />`
  in your app's manifest; the package does not, as Google Play reviews it.
  Then an urgent notification that alerts also opens your launch activity on
  a locked phone, as an alarm clock does; on one in use it stays a heads-up.
  It opens the app without a tap: the notification stays, ringing, until the
  user taps or swipes it, and the tap reaches `taps` as usual. To show over
  the lock screen rather than behind it, the activity needs
  `android:showWhenLocked="true"`; it then shows there whenever it is on top,
  to anyone holding the phone.
- `canUseFullScreenIntent()` says whether it can, and
  `openFullScreenIntentSettings()` opens the page where the user allows it
  (Android 14+). When it cannot, the notification still pops up and rings.
- The web has no channels: there it is an ordinary notification.

## Live status

An order on its way, a file being processed: one notification whose state
changes several times, shown as a progress bar that moves quietly and rings
only on the steps that matter. Same `id`, same `revision`: a quiet update.
In your `realtime_push_snapshot_for`:

```sql
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable
set search_path = public, pg_temp as $$
  select jsonb_build_object('notifications', coalesce(jsonb_agg(jsonb_build_object(
      'id', 'order:' || o.id,
      -- grows only on the steps that ring: placed, shipped, delivered
      'revision', case o.status when 'shipped' then 2 when 'delivered' then 3 else 1 end,
      'title', 'Order #' || o.id,
      'body', initcap(o.status),
      'progress', jsonb_build_object(
        'value', array_position(array['placed', 'packed', 'shipped', 'delivered'], o.status),
        'max', 4),
      'ongoing', o.status <> 'delivered',
      'data', jsonb_build_object('route', '/orders/' || o.id)
    ) order by o.updated_at desc), '[]'::jsonb))
  from orders o
  where o.user_id = p_user
    and (o.status <> 'delivered' or o.updated_at > now() - interval '1 day');
$$;

create or replace function public.order_signal()
returns trigger language plpgsql security definer
set search_path = '' as $$
begin
  perform public.realtime_push_signal(array[new.user_id]);
  return null;
end $$;

create trigger order_signal after insert or update of status on public.orders
  for each row execute function public.order_signal();
```

- `progress` is `{"value": n, "max": m}` in whole numbers, 0 <= n <= m and
  m > 0, or `{"indeterminate": true}` for a bar with no end known. Anything
  else is ignored, and `realtime_push_check` says so.
- A new `progress`, `ongoing`, title or body at the same `revision` updates
  the notification without a sound. Here packing moves the bar quietly;
  placing, shipping and delivering ring.
- `ongoing` keeps it in the shade: before Android 14 the user cannot swipe it
  away. From 14 they can, and it then stays away until its `revision` grows,
  like any swiped notification. It still leaves when the snapshot stops
  listing it, on a tap and on "Mark as read". Here a delivered order stays a
  day, and can be swiped.
- A `'redacted'` notification's lock screen version shows no bar.
- The function returns all of a user's notifications: with chats too, list
  both.

### As an Android 16 Live Update

Android 16 QPR2 (API 36.1) and later can show a live status as a Live Update:
at the top of the lock screen and the shade, and as a chip in the status bar.
An entry with `ongoing` and `progress`, not a conversation, asks for it when
your app declares the permission in `android/app/src/main/AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.POST_PROMOTED_NOTIFICATIONS" />
```

The package does not declare it for you. The user can turn Live Updates off
for your app, and then the device does not ask; Android decides the rest, and
some phone makers show them differently or not at all. An entry with an `image`
asks but stays a plain notification: Android promotes no picture style. Earlier
versions show the notification as before. The bar stays the classic one, without the
segments, points or icons of Android 16's `ProgressStyle`.

## The screen the user is looking at

A notification for the chat that is already open on screen only gets in the
way. Tell the service which snapshot `id` the user is looking at:

```dart
// When the chat screen opens, and again with null when it closes.
await SupabaseRealtimePush.setFocus('chat:$chatId');
await SupabaseRealtimePush.setFocus(null);
```

- While the app is on screen, that notification leaves the shade and does not
  ring for new revisions.
- When the app goes to the background the focus stops counting by itself. If
  the snapshot still lists that notification (the user left without reading),
  it comes back with the next snapshot, without ringing for what they saw.
- The focus lives in memory: it is gone when the process dies.
- On the web it counts while the tab that set it is focused, and the last
  call from any tab wins. The worker keeps it in IndexedDB, since the browser
  stops it between pushes; `stop(forgetDevice: true)` deletes it.

### Quiet while the app is open

An app that alerts on its own while it is open, with an in-app sound or a
banner, does not want the shade to ring too:

```dart
await SupabaseRealtimePush.start(
  supabaseUrl: Uri.parse(supabaseUrl),
  publishableKey: publishableKey,
  onScreen: PushOnScreen.silent,
);
```

- While any screen of the app shows, nothing new reaches the shade and
  nothing rings. A notification already there is only updated, quietly.
- [`snapshots`](#in-the-app) still brings each snapshot, and
  `silencedOnScreen` marks each notification the shade would have rung for:

  ```dart
  SupabaseRealtimePush.snapshots.listen((s) {
    if (s.notifications.any((n) => n.silencedOnScreen)) playYourSound();
  });
  ```

  The service decides it as it would have rung: once per revision, never for
  a `silent` one nor for the id given to [`setFocus`](#the-screen-the-user-is-looking-at),
  and not again after a relaunch: `lastSnapshot()` never has it.
- Alert in every `AppLifecycleState`, not only `resumed`. Any started
  activity of the app counts as on screen, which Flutter reports as
  `inactive` in split screen and `hidden` under another activity of the app
  (an image cropper, say): the shade stays quiet then too, and an app that
  alerts only when `resumed` never alerts.
- When the app leaves the screen, the service reads the snapshot at once and
  shows what it still lists, without ringing: the app already alerted for it.
- The default, `PushOnScreen.alert`, posts and rings as with the app closed.
  Ignored on the web.

## In the app

The service reads every snapshot a second or two after a change, and hands it
to the app too. An unread badge needs no Realtime subscription of its own:

```dart
// Listen first, then read the current one: nothing slips in between.
SupabaseRealtimePush.snapshots.listen((s) => setState(() => unread = s.badge));
final last = await SupabaseRealtimePush.lastSnapshot();
if (last != null) setState(() => unread = last.badge);
```

- An app that subscribed to Realtime only for this can drop that subscription,
  and the second connection every open app held with it (see the
  [connection limit](#self-hosted-supabase-raise-the-realtime-connection-limit-first)).
- A `PushSnapshot` is the snapshot as the service applied it: its `badge` and
  its `notifications` (`id`, `revision`, `title`, `body`, `data`, `silent`,
  and `silencedOnScreen` with [`onScreen`](#quiet-while-the-app-is-open)), only what
  the snapshot lists (the inbox's newest 20). It says "something changed, here
  is the count"; an inbox screen still reads its own table.
- Snapshots arrive while the app's Flutter engine runs; on the web, to every
  open tab of the app, on each push and at `start`. One that fails to load
  sends nothing.
- The last one lives in memory, never on disk. `lastSnapshot()` is `null`
  after `stop()`, after the database rejects the device, and in a new process
  until the first snapshot. On the web, a `stop()` in any tab clears it in
  all of them, and a new tab has none until the next push.

## With the app closed

`snapshots` needs the app's Flutter engine. To run Dart for a snapshot that
arrives with the app closed, to refresh a local copy of your data say,
register a handler in `main()`:

```dart
@pragma('vm:entry-point')
Future<void> onBackgroundSnapshot(PushSnapshot snapshot) async {
  // No UI here, and nothing main() set up.
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SupabaseRealtimePush.onBackgroundSnapshot(onBackgroundSnapshot);
  runApp(const MyApp());
}
```

- It runs for each snapshot the service applies while the app has no Flutter
  screen: swiped away from recents, or not opened since a reboot. While it
  has one, even in the background, the snapshot goes to `snapshots` instead,
  so listen there too: each snapshot reaches Dart once.
- Each snapshot the service applies, changed or not: every signal, every
  reconnect, and the periodic check, about every 5 minutes with the screen
  off. Compare with what you kept and return early when nothing is new.
- A top-level or static function marked `@pragma('vm:entry-point')`, or a
  release build drops it; anything else throws an `ArgumentError`. Android
  keeps the latest one across restarts, until
  `SupabaseRealtimePush.onBackgroundSnapshot(null)` turns it off.
- Memory: the first such snapshot starts a second Flutter engine, without
  UI, in the app's process, which takes a second or so and tens of MB on top
  of the service's few. It stays while the process lives, so the next run
  starts at once. Without a handler, no engine ever starts.
- Battery: each run keeps the phone awake until the handler returns, 20
  seconds at most, and the service reads the next snapshot only after that.
  With the screen off the periodic check runs it about every 5 minutes,
  something new or not, so its run time adds to each check. Keep it to a
  query or two.
- It has no UI and no `BuildContext`, and cannot count on a signed-in Supabase
  client: nothing `main()` set up runs there, and the user may have signed
  out. Starting one there that restores the app's session makes two engines
  refresh the same token, which can sign the user out: Supabase Auth revokes
  the session when a used refresh token comes back.
- A handler that throws is logged under `SupabaseRealtimePush`, without its
  message, and the next snapshot runs it again.
- Ignored on the web: a service worker cannot run Dart.

## In your tests

`FakeSupabaseRealtimePush` stands in for the Android side in your unit and
widget tests, so they need no mock of the package's platform channel. It is
removed when the test ends:

```dart
import 'package:supabase_realtime_push/supabase_realtime_push.dart';
import 'package:supabase_realtime_push/testing.dart';

testWidgets('shows the unread count', (tester) async {
  final push = FakeSupabaseRealtimePush.install();
  await tester.pumpWidget(const MyApp());
  await push.emitSnapshot(const PushSnapshot(badge: 3));
  await tester.pump();
  expect(find.text('3'), findsOneWidget);
  expect(push.calls.map((c) => c.method), contains('start'));
});
```

- `calls` lists every call the app made, in order: `start`, `stop`,
  `setFocus` and the rest, each with the arguments the package sends to
  Android, by name ([doc/contract.md](doc/contract.md) §6).
- Set what the calls return: `device`, `status`, `lastError`,
  `notificationsEnabled`, `ignoringBatteryOptimizations`,
  `autostartSettings`, `canUseFullScreenIntent`, `launchTap`, `lastSnapshot`.
  `start` and `stop` change `status` as on a phone.
- `emitSnapshot` and `emitTap` send to `snapshots` and `taps` as the service
  does: a snapshot also clears `lastError`, and a tap while nothing listens to
  `taps` becomes the next `launchTap`. Sent before the app's first call to the
  package, Flutter holds the latest one until that call has reached Android,
  as on a phone: a held tap is never that call's `launchTap`.
- The package calls it on Android, the platform `flutter test` runs as unless
  a test sets `debugDefaultTargetPlatformOverride`, and on iOS only.

## Battery and the "connected" notification

Android stops a background service about a minute after the app leaves the
screen, unless the app is exempt from battery optimization. Without the
exemption the service has to run in the foreground, and Android requires a
notification while it does: the low-priority "connected" one
(`connectedTitle`, `connectedText`). So a phone runs in one of three ways:

| | "Connected" notification | App closed, screen on | Screen off |
|---|---|---|---|
| **Exempt** (recommended) | none | a second or two | up to about 5 minutes (15 in deep Doze) |
| **Not exempt** (the default) | shown, low priority; the user can hide it | a second or two | up to about 5 minutes, or Doze's next maintenance window |
| **Not exempt, `foregroundService: false`** | never | every 5 minutes or more | the same, stretched to an hour or more for an app seldom opened |

With the app open, notifications arrive in a second or two in every mode.

### Plugged in

`start(keepAliveWhileCharging: true)` keeps the connection open with the
screen off while the phone is plugged in, so notifications arrive in a second
or two then too: for phones that sit in a cradle or on a charger between
shifts. The service holds a wake lock from the moment the phone is plugged in
until it is unplugged or the service stops. Doze never starts while the phone
charges. It needs `foregroundService` (the default) and is ignored without
it. Off by default. Every phone plugged in then holds a Realtime connection:
count them in the [connection limit](#self-hosted-supabase-raise-the-realtime-connection-limit-first).

### Ask for the exemption when notifications are turned on

This is the fix for the notification, and it gives the best delivery: exempt
apps also keep the network in Doze, Android's idle mode for a phone left
still.

```dart
if (!await SupabaseRealtimePush.isIgnoringBatteryOptimizations()) {
  await SupabaseRealtimePush.requestIgnoreBatteryOptimizations();
}
```

- Declare `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` in your app's
  `AndroidManifest.xml` to get the direct one-tap dialog. Without it, the call
  opens the battery-optimization list, where the user has to find the app.
  The package never declares it for you (see Google Play below).
- A user who grants it later loses the notification at the service's next
  check, within a few minutes, or at once when the app is next opened.
- **Company fleets:** Android Enterprise has no setting for it, but Samsung
  (Knox) and Zebra policies in your device management (MDM) tool can put the
  app on the allowlist of every phone, so nobody has to tap anything. See
  [doc/fleets.md](doc/fleets.md), which also covers granting the notification
  permission and sending the Supabase URL and key from the MDM.

**Google Play:** asking for the exemption directly is
[acceptable](https://developer.android.com/training/monitoring-device-state/doze-standby#exemption-cases)
for a messaging app only when it *cannot* use FCM (no Google Play services on
the devices, or a technical dependency on another messaging service). Choosing
not to use FCM is not enough. Apps distributed outside Play, such as company
fleets installing an APK, are not bound by that policy. Apps targeting Android
14+ on Play also declare the `remoteMessaging` foreground service type in the
Play Console.

### Then the phone maker's autostart switch

Xiaomi, Huawei, Honor on EMUI, Oppo, Realme, OnePlus and Vivo add their own
switch, usually "Autostart" or "App launch", and kill apps without it, or never
restart them, exempt or not ([dontkillmyapp.com](https://dontkillmyapp.com)).
After the exemption, offer a button that opens it:

```dart
if (!await SupabaseRealtimePush.openAutostartSettings()) {
  // Not one of the phones the package knows: hide the button.
}
```

- It tries a short list of the makers' screens and returns `false` when none
  opens, without opening anything else. Open the app's info page yourself if
  you want a fallback.
- These phones offer no way to read the switch: the app cannot tell whether
  the user turned it on.
- The screens are undocumented, and any system update can break the list:
  `AUTOSTART_SETTINGS` in the plugin's
  [Kotlin](android/src/main/kotlin/dev/devfrs/supabase_realtime_push/SupabaseRealtimePushPlugin.kt),
  each entry with its source. If it opens nothing on a phone that has the
  switch, an [issue](https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues)
  naming the phone and its system version helps.

### Without the exemption

- **The default** keeps the connection with the "connected" notification. The
  user can turn off just that notification's category and the service keeps
  running: `SupabaseRealtimePush.openConnectedNotificationSettings()` opens it,
  so your app can offer a "hide" button. On Android 14 and later the user can
  also swipe the notification away; it comes back only when the service starts
  again, after a reboot for instance. Android cuts the network in Doze, so a
  notification can wait for the next maintenance window.
- **`start(foregroundService: false)`** never shows the notification. The
  connection is held while the app is open, and Android stops the service
  about a minute after it closes. From then on an alarm reads the snapshot
  every 5 minutes or more. Android decides how much more: the check is put off
  in Doze, and an app the user seldom opens gets about one an hour, or one a
  day once Android restricts it. Use it when a delay is acceptable and asking
  for the exemption is not, for example digests or reminders. Chat needs the
  exemption.

`smallIcon` is looked up by name: if your release build shrinks resources,
[keep it](#keep-what-start-names-by-name), or the status bar falls back to the
app icon.

## Device health

Which phones will miss notifications, and why? Each phone reports its
settings to the database after the first snapshot that follows `start`, and
again whenever one of them changes. The `realtime_push_device_health` view
lists every device with a `problem`. It reads every user's devices, so only
`service_role` (your backend) and the SQL editor can query it:

```sql
select user_id, seen_at, problem, info ->> 'appVersion' as app_version
  from realtime_push_device_health
 where problem is not null
 order by seen_at;
```

`problem` is `null` when nothing is wrong, or lists what is, such as
`not exempt, notifications off`:

- `unseen for 2 days`: no snapshot read in two days. The phone is off or
  offline, the app was uninstalled, or Android has restricted the app.
- `not exempt`: not exempt from battery optimization (see
  [Battery](#battery-and-the-connected-notification)).
- `notifications off`: the user turned off the app's notifications, or did
  not grant the permission on Android 13+.
- `channel off`: the user turned off one of the package's message channels.
- `no push subscription`: a browser whose push service dropped its
  subscription ([Web](#web)), or an iPhone without a token ([iOS](#ios)),
  until the app's next `start`.

A browser reports `notifications` (the permission is granted), `locale` and
`timeZone` only: at `start`, also when the user refused the permission there,
and after a push whose snapshot it applies, when one of them changed. A
browser that blocked notifications later gets no push to report it with:
it shows `no push subscription` once its push service drops the
subscription, and `notifications off` at the app's next `start`. An iPhone
reports the same three and `appVersion`, after each snapshot it reads, when one
of them changed. Neither is ever `unseen for 2 days`.

`info` is the phone's latest report (`exempt`, `notifications`,
`mutedChannels`, `foregroundService`, `sdk`, `appVersion`, `locale`, its
language, such as `pt-BR`, and `timeZone`, such as `America/Recife`) and
`reported_at` its time. Both stay `null` until the phone reports, for example
while it runs a version of your app from before this feature. `topic` is what
`realtime_push_send` takes as `p_device`, to reach only that device; the view
never shows its secret. Keys `realtime_push.sql` does not know yet, sent by a
newer version of the package, are left out and the rest is stored: run the
script again to get them. The 0.2.0 script refuses the whole report instead
(error `22023`).

### Delivery receipts

Did the driver's phone show it? Run `realtime_push.sql` again, then turn
receipts on in `start`:

```dart
await SupabaseRealtimePush.start(
  supabaseUrl: Uri.parse(supabaseUrl),
  publishableKey: publishableKey,
  deliveryReceipts: true,
);
```

From then on, each time an Android phone posts a notification at a revision
new to it, alerting or silent, it tells the database, and
`realtime_push_deliveries` gets a row: `topic` (the device),
`user_id`, the snapshot entry's `id` and `revision` (for the inbox, the key and
the row's id) and `delivered_at`, the database's time. Like the view, only
`service_role` and the SQL editor can read it:

```sql
select topic, revision, delivered_at
  from realtime_push_deliveries
 where user_id = '<user id>' and id = 'route:7'
 order by delivered_at;
```

A quiet update, a repost after a reboot and an entry kept out of the shade
while the app is on screen add no row. A receipt is never retried: no row means "not known", not
"not shown". The database keeps one row per device, `id` and `revision`, and
only for a revision the device's snapshot still lists: a receipt that arrives
after a newer revision replaced it is dropped. It says the phone
posted the notification, whatever the user's settings: `problem` above says
whether its notifications are off.
Off, the default, the phone sends nothing. Browsers send none. Turned on
before the script runs again, each receipt fails and is only logged.

Rows go with their device; nothing else trims them. Keep what you need on a
schedule:

```sql
select cron.schedule('realtime-push-deliveries', '0 4 * * *', $$
  delete from public.realtime_push_deliveries where delivered_at < now() - interval '30 days'
$$);
```

## Private channels

Supabase lets a project turn off public Realtime channels. Such a project
needs private ones on both sides: the phone joins its topic as a private
channel, and the database sends on private channels.

```dart
await SupabaseRealtimePush.start(
  supabaseUrl: Uri.parse('https://<ref>.supabase.co'),
  publishableKey: '<publishable key>',
  privateChannel: true,
);
```

```sql
update public.realtime_push_config set private_channels = true;
```

The credential stays the same: the publishable key and the topic.
`realtime_push.sql` adds a policy on `realtime.messages`,
`realtime_push_listen`, that lets the `anon` role receive on any device topic
(`push:` and 43 characters) and gives no one the right to send into one, so
only your database can signal a phone. The setting is one for the whole
project, off by default, and running the script again keeps it. Android only:
a browser is woken by Web Push, not Realtime.

That holds while no other insert policy on `realtime.messages` covers device
topics: policies add up, and one such as `for insert to authenticated with
check (true)` lets any signed-in user who knows a topic send into it. Keep
`push:` topics out of yours:

```sql
alter policy "<your insert policy>" on realtime.messages
  with check ((select realtime.topic()) !~ '^push:' and <its condition>);
```

The two must agree: a phone that joins private gets no signal sent public,
and the reverse. It still shows notifications, but only when it reads the
snapshot on its own: when it reconnects, and at the periodic check, every 5
minutes or more. So, for an app already in use:

1. Run `realtime_push.sql` again.
2. Release the app version that starts with `privateChannel: true`.
3. Switch the setting once most phones run that version
   (`info ->> 'appVersion'` in [Device health](#device-health)). Until then
   the phones already updated wait for their periodic check, and after it
   those not updated yet. Switching first would make every phone wait until
   it updates.
4. Only then turn off public channels, if that is why you switched: a phone
   still on an old version is then refused and relies on its periodic check
   alone.

## Security

- Knowing a topic lets you listen on it, on a public or a private channel,
  and the signal carries nothing: it tells you only that *something* changed
  for that device. On a private channel, no client can send into the topic
  either, unless an insert policy of yours lets it
  ([Private channels](#private-channels)).
- Content needs the secret, which is 256 random bits; the database stores only
  its sha256.
- On iOS what a notification says passes through Apple, except on an entry
  with `lockScreen`, which sends its `id` and `publicTitle` only ([iOS](#ios)).
- The service never uses the user's session. Sharing the app's refresh token
  with a second owner would trip GoTrue's refresh-token reuse detection and
  sign the user out.
- Unregistering a device (or deleting the user) signals it at once: its next
  snapshot is `null`, and the service clears its notifications and stops.
- The lock screen shows a notification's text unless the user chose to hide
  sensitive content. For content that must not show to whoever picks up the
  phone (a test result, an overdue invoice), set `lockScreen` on it in your
  `realtime_push_snapshot_for`. `'hidden'` keeps it off a secure lock screen
  whatever the user's setting. `'redacted'` shows only its `publicTitle`
  ("New message") instead, but only where Android hides private content: when
  the user's setting hides sensitive content, and while the screen is shared
  on Android 15+; with the lock screen set to show all content, it shows in
  full. Any other value counts as `'hidden'`, and a redacted notification
  with no `publicTitle` shows no text there. Without a PIN, pattern or
  password, everything shows. This follows Android's documentation and is not
  yet checked on a device; details in
  [doc/contract.md §3](doc/contract.md#3-snapshot).
- A device ends with the session it was registered in: signing out everywhere,
  changing the password or revoking that session deletes and signals it, so a
  lost phone stops without its app running. A session that ended cannot
  register a device again, though its access token works until it expires.
- Each phone reports to its own device row whether it is exempt from battery
  optimization, whether its notifications are on, the ids of the app's
  notification channels the user turned off, `foregroundService`, the Android
  SDK level, the app's version name, the phone's language (`locale`, such as
  `pt-BR`) and its time zone (`timeZone`, such as `America/Recife`) ([Device
  health](#device-health)). That is all: no notification content, and nothing
  that identifies the phone or its user beyond the row it already has. Only
  `service_role` can read it. A browser reports only whether its notifications
  are on, its language and its time zone, and an iPhone those and the app's
  version. The database keeps only the keys it
  knows, refuses a report over 4 KB, and a report signals nothing.

Report vulnerabilities privately: see [SECURITY.md](SECURITY.md).

## Limits

- **Delivery is instant only with the screen on.** With the screen off the
  phone's processor sleeps, the connection's heartbeat stops and Realtime
  closes it within a minute. Reconnecting all night would drain the battery,
  so the service wakes every five minutes instead (up to about fifteen in
  deep Doze, Android's idle mode for a phone left still) and
  fetches the snapshot; turning the screen on reconnects at once. FCM does not
  have this limit, because Google holds that connection for every app. A
  phone that is plugged in can keep the connection with
  [`keepAliveWhileCharging`](#plugged-in).
- Android, the web through Web Push ([Web](#web)) and iOS through APNs, where
  removing a notification read elsewhere is best effort ([iOS](#ios)); no
  desktop.
- One Realtime connection per Android device while its screen is on, or
  while it is plugged in with `keepAliveWhileCharging` (see the self-hosted
  limit above).
- Supabase Cloud closes public Realtime connections after 24 hours; the service
  reconnects at once.
- **Realtime messages per second.** A notification is one Realtime message to
  each device of its user, and Supabase limits them per project: 100 on Free,
  500 on Pro, 2,500 on Pro without the spend cap and on Team
  ([Realtime limits](https://supabase.com/docs/guides/realtime/limits)). Past
  it, that page says, Realtime disconnects the project's connections
  (`tenant_events`): the phones, and the app's own subscriptions too. Nothing
  is lost, since each phone reads the snapshot once it is back, but the
  rejoins can then hit the joins per second limit (`too_many_joins`). So send
  to a whole fleet in chunks, as in
  [Send a notification](#5-send-a-notification), and a scheduled one with its
  chunks' `p_send_at` a minute apart. The page does not say
  whether a broadcast from the database counts. Realtime's source does:
  - Up to [v2.180.4](https://github.com/supabase/realtime/tree/v2.180.4), each
    `realtime.send` counted once when Realtime read it from the database
    ([replication_connection.ex](https://github.com/supabase/realtime/blob/v2.180.4/lib/realtime/tenants/replication_connection.ex#L440-L442))
    and once more for each socket it reached
    ([message_dispatcher.ex](https://github.com/supabase/realtime/blob/v2.180.4/lib/realtime_web/channels/realtime_channel/message_dispatcher.ex#L26-L33)).
    The count is averaged over the last minute in 5-second steps
    ([tenants.ex](https://github.com/supabase/realtime/blob/v2.180.4/lib/realtime/tenants.ex#L217-L237)).
    Once that average reached the limit, every channel that got a message
    was closed with "Too many messages per second"
    ([realtime_channel.ex](https://github.com/supabase/realtime/blob/v2.180.4/lib/realtime_web/channels/realtime_channel.ex#L325-L331)),
    which the service handles as any other drop.
  - [v2.180.5](https://github.com/supabase/realtime/pull/2686), released on
    December 1, 2026, still counts them but only logs
    `MessagePerSecondRateLimitReached`: no channel is closed.

  Not verified: which version Supabase Cloud runs (the limits page still says
  connections are disconnected), and how many signals in one commit set the
  limit off: nobody has measured it yet.
- Projects that disabled public Realtime channels need
  [private channels](#private-channels) on in the app and in the database.

---

## Troubleshooting

Call `SupabaseRealtimePush.lastError()` first. `status()` says `running` while
the service is turned on, working or not; `lastError()` returns its latest
failure and when it happened, the same reason as the log below, or `null` once
a snapshot works. Show it on a support screen, say.

For more, the service logs under one tag, never the secret or what a
notification says:

```bash
adb logcat -s SupabaseRealtimePush
```

A failed call shows the HTTP status and, in brackets, PostgREST's
[error code](https://docs.postgrest.org/en/v14/references/errors.html) when
there is one; never the error's message.

| You see | Cause |
|---|---|
| `snapshot failed: HTTP 404 (PGRST202)` | `snapshotFunction` names a function that does not exist in `public`, or `realtime_push.sql` was not run |
| `snapshot failed: HTTP 404 (42P01)` or `(42883)` | Your `realtime_push_snapshot_for` cannot find a table (`42P01`) or a function (`42883`): it runs with an empty `search_path`, so give it `set search_path = public, pg_temp` or qualify every name |
| `snapshot failed: HTTP 406 (PGRST106)` | `public` is not among the Data API's exposed schemas |
| `snapshot failed: HTTP 500 (57014)` | Your `realtime_push_snapshot_for` took longer than `anon`'s statement timeout (3 s on Supabase) for this user: make it faster, usually with an index on what it filters by |
| `socket failed HTTP 401`, or `snapshot failed: HTTP 401` with no code (web: `subscribe failed: HTTP 401`) | Wrong `publishableKey`, such as one from another project than `supabaseUrl`: pass `start` the [same constants](#3-register-and-start-after-sign-in) as `Supabase.initialize`. The socket fails first; the snapshot only when the watchdog reads it, with the screen off |
| `reply not sent: HTTP 400 (0A000)` | The default `realtime_push_reply_for` is still in place: replace it to accept replies |
| `reply not sent: HTTP 401 (42501)` | Your `realtime_push_reply_for` refused the reply, as the [example](#reply-from-the-notification) does for a non-member |
| `reply not sent: HTTP 400 (P0001)` | Your `realtime_push_reply_for` raised an exception without an `errcode` |
| `action not sent: HTTP 400 (0A000)` | The default `realtime_push_action_for` is still in place: replace it to accept [buttons](#buttons-from-the-notification) |
| `action not sent: HTTP 400 (22023)` | Your `realtime_push_snapshot_for` no longer lists that button on that notification: it left the snapshot, or its `id` changed |
| `socket failed HTTP 429` | The Realtime connection limit; see [Self-hosted Supabase](#self-hosted-supabase-raise-the-realtime-connection-limit-first) |
| `join refused (error)` | Public Realtime channels are turned off in the project |
| `the server does not know this device` | The device is not registered (status `rejected`): register it and `start` again |
| `foreground not allowed from the background` | Android 12+ killed the service and the app is not exempt; it comes back when the app opens, and until then the watchdog reads the snapshot every few minutes |
| `UnknownServiceException` | Android blocks cleartext `http` to the Supabase URL; use `https`, or allow that host (see [Flutter](#2-flutter)) |
| `snapshot failed: TypeError` or `TimeoutError` | Web: the browser could not reach Supabase, or the read took over 10 s |
| `start_failed` naming `AppDelegate.swift`, on an iPhone | The line of [iOS](#ios) step 4 is missing |
| `APNs registration failed: NSCocoaErrorDomain 3000` | The app is signed without the Push Notifications capability ([iOS](#ios) step 4) |
| `realtime_push_register: unsupported platform`, on an iPhone | The database runs a `realtime_push.sql` from before iOS: run it again |
| `push failed: HTTP 403 InvalidProviderToken`, in the Edge Function's log | `APNS_KEY_ID`, `APNS_TEAM_ID` and `APNS_PRIVATE_KEY` are not of the same key ([iOS](#ios) step 2) |
| `notification not posted: no permission`, or nothing arrives while `status()` is `running` | The user turned off the app's notifications or its messages channel: `areNotificationsEnabled()` is false; offer `openNotificationSettings()` |
| `small icon '<name>' not found, using the app icon` or `sound '<name>' not found in res/raw, using the default sound` | No such resource, or a release build that shrinks resources removed it: [keep it](#keep-what-start-names-by-name) |
| Nothing at all | `start` was never called on this install (`status()` is `unregistered`), or `stop` turned it off (`stopped`) |

## Feedback and contributing

- Bugs and ideas: [open an issue](https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues).
- Code: see [CONTRIBUTING.md](CONTRIBUTING.md).
- Security problems: do not open an issue, see [SECURITY.md](SECURITY.md).

## License

MIT. See [LICENSE](LICENSE).
