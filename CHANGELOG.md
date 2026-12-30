# Changelog

## 0.6.1 - 2026-12-30

### Fixes

- Android: a slow snapshot read by the watch while the app opens no longer
  replaces the newer one the service showed meanwhile, which removed a
  notification that had just appeared or brought back one already read.
- Android: turning the screen on starts a connection that was still opening
  over. One that died while the phone slept could hold up everything for about
  a minute.
- Android, with a Flutter engine that outlives the activity (a cached one, in
  add-to-app say): a tap that opens the activity again reaches `taps`, or the
  next `launchTap()`. Until now it was lost.
- iOS 13 to 15: a `badge` of 0, and `stop`, no longer clear the app's other
  notifications along with the badge. Not checked on a device.

## 0.6.0 - 2026-12-29

### Breaking changes

- iOS: `isSupported` is now `true` there, so an app that checks
  it registers and starts on iPhones too. Without the setup in README "iOS",
  `realtime_push_register` fails (an older script) or `start` throws
  `start_failed`. To keep iOS out, also check
  `defaultTargetPlatform != TargetPlatform.iOS`. After a `start` there, `stop`
  turns off remote pushes for the whole app, another provider's too.

### New features

- iOS, through Apple's push service (APNs): `device()` and `start` register an
  iPhone, and the `realtime_push_send` that reaches Android and the web reaches
  it too. The new `realtime-push-apns` Edge Function builds each alert from
  the snapshot, so on iOS **what a notification says goes through Apple**; an
  entry with `lockScreen` sends its `id` and `publicTitle` only. Reply, "Mark
  as read", taps, `badge`, `group`, `silent`, `snapshots`, `lastError()` and
  `setFocus` work; buttons, pictures and channels do not, and removing a
  notification read elsewhere is best effort. Needs a paid Apple Developer
  account and the setup in README "iOS". Not yet checked on an iPhone. Run the
  script again to get it.

### Fixes

- Android: after a connection to Supabase died without closing (a mobile
  network that forgot it while the phone slept, a Wi-Fi without internet), every
  snapshot read could reuse it and time out for minutes, with nothing shown
  although the signals arrived. A failed read, reply or button now drops it, so
  the retry a few seconds later opens a new one.
- `status()` is `unregistered`, no longer `stopped`, from `device()` until the
  first `start`, on every platform. When registering failed in between, offline
  say, an app that follows the README took `stopped` for the user's choice and
  never registered that phone again. After a restored backup, `device()` alone
  no longer makes it `running` either.
- Android, `start(foregroundService: false)`: coming back to an app still in
  memory starts the service again at once. Until now nothing arrived on screen
  until the next check, about 5 minutes later.
- Android: a notification that timed out at its `expiresAt` no longer counts as
  swiped away, so a later `expiresAt` at the same revision brings it back.
- Android: a snapshot on its way to Dart when `stop` runs is dropped, and a
  reply or button answered after a sign-out no longer dismisses the next user's
  notification with the same id.
- `realtime_push_check` no longer reports a `publicTitle` with `lockScreen`
  `"hidden"`, which iOS shows.

## 0.5.0 - 2026-12-10

### New features

- `PushChannel(playSound: false)`: a channel that never makes a sound, such
  as one that only vibrates. Without it, a channel with no `sound` keeps the
  phone's default sound, as before. Android keeps a channel's settings once it
  exists: give the channel a new id to change them.
- `PushChannel(enableVibration: false)`: a channel that never vibrates, such
  as one that only makes a sound. Without it, every channel vibrates, as
  before.
- `PushNotification.silencedOnScreen`: with `start(onScreen:
  PushOnScreen.silent)`, `true` on each notification that would have rung but
  for the app being on screen, once per revision, so the app knows what to
  alert for without comparing revisions itself. `false` for everything
  without `PushOnScreen.silent`, and on the web.
- `PushNotification.silent`: the entry's `silent` from the snapshot, such as
  a progress update, so an app that alerts on its own can skip it too.
- A reply or button refused by your `realtime_push_reply_for` or
  `realtime_push_action_for` with `raise exception '<reason>' using errcode =
  'RP001'` says "Not sent: <reason>" on the phone, so the user knows whether
  to wait or give up. Any other error still says "Not sent" alone, and the
  script needs no change. The header is the Android string
  `supabase_realtime_push_reply_refused`, overridable like "Not sent".

### Fixes

- An activity that was already started when the plugin attached, such as a
  native splash screen that opens the Flutter activity, no longer makes the
  app count as off screen when it stops. Until now the shade then showed the
  `setFocus` id, and with `onScreen: PushOnScreen.silent` rang over the app.
- The boot receiver also takes the quick boot actions
  (`android.intent.action.QUICKBOOT_POWERON` and
  `com.htc.intent.action.QUICKBOOT_POWERON`) that some phones send in place of
  `BOOT_COMPLETED`, where Android delivers them: Android 8+ may not deliver
  them to the package's receiver, and on Android 12+ they allow no foreground
  service, so a non-exempt app gets the periodic check until it opens. Until
  now these phones waited for the app to open.

### Documentation

- README "Channels and pictures" shows a complete `res/raw/keep.xml` for the
  icons and sounds `start` names, which a release build that shrinks
  resources removes. The device already logged each one it could not find
  (`small icon '<name>' not found`, `sound '<name>' not found in res/raw`).

## 0.4.1 - 2026-12-10

### Fixes

- The Android code compiles again with Kotlin 2.2: 0.4.0 used a `return`
  inside an expression body, which only Kotlin 2.3 accepts, and an app on
  Kotlin 2.2 failed to build.

## 0.4.0 - 2026-12-10

### New features

- `start(onScreen: PushOnScreen.silent)`: while the app is on screen, Android
  posts nothing new and rings for nothing; a notification already in the
  shade is only updated, quietly. When the app leaves the screen, the service
  reads the snapshot at once and shows the rest without ringing. For an app
  that alerts on its own from `snapshots`, in every `AppLifecycleState`. The
  default, `PushOnScreen.alert`, keeps today's behavior. Ignored on the web.
- `start(replyTimeout: ...)`: how long a reply from the notification waits
  for `realtime_push_reply` before it says "Not sent", from 1 to 7 seconds,
  5 by default. Raise it behind a slow gateway, so fewer saved replies say
  "Not sent". A reply slower than the timeout can still be saved, then sent
  again by the user. Ignored on the web.

## 0.3.0 - 2026-12-07

### Breaking changes

- `PushImportance` has a new value, `urgent`: a `switch` over it with no
  `default` needs a case for it, or the app no longer compiles.
- Run the script again when you upgrade the package: the 0.2.0 script refuses
  a report with `timeZone` (error `22023`), so `realtime_push_device_health`
  gets no report from an upgraded app until you do. The app reports
  again at its next `start`.

### Security

- Web: a notification closed or clicked while `stop(forgetDevice: true)`
  runs no longer leaves its dismissal or its tap for the next user of that
  browser. Before, the next user's entry with the same id stayed hidden, and
  their `launchTap()` returned the previous user's tap.
- Android no longer saves what its notifications say. The shade remembered
  each shown notification's full content (title, body, `data`, picture URLs)
  in `SharedPreferences`, which Auto Backup copies; it now keeps a SHA-256 of
  it. A rejected device also forgets that memory now, as `stop` does. After
  the update, the first snapshot reposts each shown notification once,
  quietly.
- Web: `stop` changes the state first and no longer fails when the browser's
  push service errs while unsubscribing. Before, `stop(forgetDevice: true)`
  threw and kept the device pair, so the README's sign-out never reached
  `signOut()` and the next user of that browser got the same pair.
- Android: a reply or button whose call fails after a sign-out
  (`stop(forgetDevice: true)`) and another user's `start` on the same phone
  no longer posts the previous user's notification, with the typed text and
  "Not sent", in the new user's shade.
- Android: a snapshot read for the previous user, still downloading its
  pictures when the app signed them out (`stop(forgetDevice: true)`) and
  started the next user, no longer posts its notifications in the new user's
  shade or hands them to `snapshots` and `lastSnapshot()`. Nor does its
  device report make the new user's device skip its own.
- Android: `stop(forgetDevice: true)` also replaces the key that each
  notification's tap, Reply, button, "Mark as read" and swipe intents carry.
  Before, one that outlived its notification (a copy on a watch, say) still
  worked for the next user: a tap reached their app, and a reply or "Mark as
  read" went out with their pair.
- Android: `largeIcon` and `image` downloads no longer follow redirects. Only
  the snapshot's URL is checked against private, loopback and link-local
  addresses, so a redirect could lead the phone to one inside its network.
- Web: a rejected device forgets which notifications it alerted and which
  the user dismissed, as on Android. Before, the next user registered again
  in that browser with the same pair got them: an entry whose id the
  previous user also had stayed hidden, or came without ringing.
- Web: `stop(forgetDevice: true)` in one tab also forgets the tap another
  tab of the app kept for `launchTap()`. Before, the next user to sign in in
  that tab could get the previous user's tap.

### New features

- Private Realtime channels, for projects that turned off public ones: with
  `start(privateChannel: true)` an Android phone joins its topic as a private
  channel, and with
  `update public.realtime_push_config set private_channels = true` the
  database signals private. The new `realtime_push_listen` policy on
  `realtime.messages` lets the publishable key receive on device topics and
  nobody send into them, while no insert policy of yours covers them. Off by
  default; release the app first, then switch the project (README "Private
  channels"). Run the script again to get it.
- Android: `SupabaseRealtimePush.onBackgroundSnapshot(handler)` runs a
  top-level Dart function for each snapshot the service applies while the app
  has no Flutter screen, so an offline-first app can refresh its local data
  with the app closed (README "With the app closed"). It runs in a Flutter
  engine without UI that starts with the first such snapshot and stays while
  the process lives, and each run keeps the phone awake for 20 seconds at
  most. Without a handler nothing changes; pass `null` to turn it off.
  Ignored on the web.
- Android: `PushImportance.urgent`, for an urgent dispatch or an on-call
  alert. Its channel pops up and rings like a `high` one, and its
  notifications are posted as alarms, which Do Not Disturb lets through by
  default. When the app declares `USE_FULL_SCREEN_INTENT`, they also open the
  app on a locked phone; `canUseFullScreenIntent()` and
  `openFullScreenIntentSettings()` check and ask for it on Android 14+.
  README "Urgent notifications" says what each Android version allows.
- Android: `openAutostartSettings()` opens the phone maker's own autostart
  switch, which Xiaomi, Huawei, Honor on EMUI, Oppo, Realme, OnePlus and Vivo
  add on top of the battery exemption, from a short list of known screens. It
  returns `false` when none opens, so the app can hide its button (README
  "Battery"). The switch's state cannot be read.
- Web: `actions` buttons and "Mark as read" work from the notification, as
  on Android, in browsers that show buttons (Chrome, Edge, Firefox 152+; not
  Safari), as many as `Notification.maxActions` allows. A button whose call
  fails shows the notification again with "Not sent". Before, the web showed
  neither. No Reply on the web.
- Delivery receipts: with `start(deliveryReceipts: true)`, each time an
  Android phone posts a notification at a revision new to it, it calls the new
  `realtime_push_delivered`, which adds a row (device, user, id, revision,
  time) to the new `realtime_push_deliveries` table, once, if the device's
  snapshot still lists that revision, so you can tell which phone showed
  what, and when (README "Delivery receipts"). Off by default.
  Rows go with their device; trim the rest on a schedule. Run the script again
  to get it, before turning it on.
- Android: `start(keepAliveWhileCharging: true)` keeps the connection open
  with the screen off while the phone is plugged in, under a wake lock, so a
  notification arrives in a second or two instead of at the next periodic
  check. For phones that sit in a cradle between shifts. Needs
  `foregroundService` (the default); off by default.
- Web: `snapshots`, `lastSnapshot()`, `lastError()` and `setFocus()` work as
  on Android. Every open tab gets each snapshot the service worker applies,
  `lastError()` says why the last read or subscription failed until a read
  works, and `setFocus` keeps that notification out while the tab that set
  it is focused. Before, they answered as off Android.
- A live status (`ongoing` with `progress`) asks to be an Android Live Update,
  at the top of the lock screen and as a status bar chip, on Android 16 QPR2
  (API 36.1) and later, when the app declares
  `android.permission.POST_PROMOTED_NOTIFICATIONS` (README "Live status") and
  the user allows it. Without that, nothing changes.
- Web: the browser reports `notifications`, `locale` and `timeZone` to
  device health, at `start` (also when the permission is refused there, so
  `notifications off` shows) and after a push, when one of them changed.
  Run the script again to get it: the 0.2.0 script refuses `timeZone`.
- `start(color:)`: an accent color for every notification the package posts,
  its summaries and the "connected" one included, as FCM's
  `default_notification_color`. Android's default grey without it.
- The phone's time zone: the device health report carries `timeZone`
  (`TimeZone.getDefault().id`, such as `America/Recife`; left out when the
  database does not know the name), sent again after the first snapshot that
  follows a change, so your `realtime_push_snapshot_for` can write times on
  the phone's clock or keep quiet hours (README, "Your own data instead of
  the inbox"). Run the script again to get it.
- Web: the snapshot's `badge` sets the app icon's badge through the Badging
  API, in an installed web app (Chrome and Edge on Windows, macOS and
  ChromeOS, Safari for a web app added to the home screen or the Dock). 0,
  `stop` and a rejected device clear it.

### Fixes

- Android: a `stop()` made while a snapshot read was in flight stays
  `stopped` when that read finds the device gone. Before, the status became
  `rejected`, and an app that registers and starts again on `rejected`
  turned the service back on.
- `realtime_push_report` keeps the keys it knows and leaves out the others,
  instead of refusing the whole report. A newer version of the package that
  sends a new key then still updates device health against this script.
  Scripts before this one still refuse it: run the script again to get it.
- `realtime_push_signal_due()` starts where its last run stopped, kept in a
  new one-row table, `realtime_push_due`, instead of looking back a fixed
  minute. A scheduled row that fell due between two runs more than a minute
  apart (a late or skipped run, or a few ms of jitter) was never signalled,
  and a browser, which has no periodic check, did not show it until its next
  push. Run the script again to get it.
- Web: a push tries a snapshot read that failed with a network error, HTTP
  5xx, 408 or 429 up to 3 more times, 1 to 3 s apart, within about 10 s,
  instead of leaving the browser out of date until the next push. `start`
  no longer fails when its own read hits a network error, as it already did
  not on an HTTP error, and as on Android.
- On the web, calls made together before the service worker is active (the
  first visit, or after the site's data was cleared) all return. Before, only
  the last one did and the others waited forever, so an app that awaited one
  at startup, as the example's `initState` does, stopped there.
- Web: the `realtime-push-web` Edge Function gives up on a push service that
  has not answered in 10 s. Before, one stalled connection held the whole
  call until Supabase killed the function, and the subscriptions the other
  push services reported gone in that call were never cleared. Deploy the
  function again to get it.
- On the web, a notification the user closes or clicks while a push is still
  showing others stays away. Before, the push's memory write could undo the
  dismissal, and it came back on the next push; or the dismissal undid what
  the push had alerted, and the next push rang again.
- A reply or button that fails after a snapshot quietly updated its
  notification at the same revision, as a live status does, no longer leaves
  the older content in the shade until the revision changes: the next
  snapshot puts the update back.
- Android: a `setFocus` id no longer outlives the Flutter engine that set it
  (the app swiped away from recents while the service kept the process
  alive), nor `stop(forgetDevice: true)`. Before, that notification stayed
  out of the shade, and did not ring, whenever the app was open again, until
  the process died.
- Android: a notification keeps the `largeIcon` it shows when the icon is no
  longer in memory (a new process, or more than about 24 icons), as it
  already kept its `image`. Before, each read downloaded the icons again, and
  one that failed or ran out of time reposted its notification without it.
- Web: a push no longer fails on a snapshot read that answers 200 with
  something that is not JSON (`lastError()` says
  `snapshot failed: SyntaxError`, and `start` does not fail), on a push
  service that errs while a rejected device unsubscribes, or on
  notifications the user blocked after subscribing. Then nothing shows, the
  rest of the snapshot applies, and device health gets `notifications off`.
  Before, the push stopped at the first notification.

## 0.2.0 - 2026-12-02

### Breaking changes

- If you scheduled 0.1.0's trim (`delete ... where read_at < now() -
  interval '30 days'`, from its README and script header), replace it with
  the trim in README §5. The old one deletes a read row that hides an older
  scheduled row of its key, and that reminder comes back a month late, with a
  signal, so the phone rings. With `pg_cron`:
  ```sql
  select cron.unschedule('your-trim-job');  -- its jobname, or its jobid, from cron.job
  select cron.schedule('realtime-push-trim', '0 4 * * *', $$
    delete from public.realtime_push_notifications n
     where (n.read_at < now() - interval '30 days' or n.expires_at < now() - interval '30 days')
       and not exists (select 1 from public.realtime_push_notifications o
                        where o.user_id = n.user_id and o.key = n.key
                          and o.id < n.id and o.read_at is null
                          and (o.expires_at is null or o.expires_at > now()))
  $$);
  ```
- `isSupported` is now true in browsers with the Push API: an app that checks
  it to skip the web now calls `device()`, `realtime_push_register` and
  `start` there, and `start` throws an `ArgumentError` without
  `webPushPublicKey`; pass it, or check `kIsWeb` too.
- If you scheduled 0.1.0's `realtime-push-stale-devices` job, schedule it
  again from README §5, which replaces it: a browser reads only when pushed,
  and the old job deletes one that got nothing for 90 days.

### Security

- A tap made before the app's first call to the package waited in Flutter for
  whoever listened to `taps` next, even after `stop(forgetDevice: true)`, and
  a `launchTap()` after other calls returned null. Every call now takes it, so
  it waits for the next `launchTap()` like any tap nothing listens to. And
  `stop(forgetDevice: true)` forgets a tap waiting there: the next user's
  `launchTap()` no longer returns the previous user's.

### New features

- Web, through Web Push: in a browser with the Push API, `device()` registers
  a `web` device and `start(webPushPublicKey: ...)` subscribes it; a service
  worker the package ships reads the snapshot on each empty push and shows the
  notifications, and taps reach `taps` and `launchTap()`. The signal reaches
  browsers through the new `realtime-push-web` Edge Function and `pg_net`,
  only to the push services of Chrome, Firefox, Safari and Edge; the Android
  path is unchanged. No Reply, buttons, "Mark as read", groups, progress or
  channels on the web yet. Run the script again, deploy the function and
  insert its URL into `realtime_push_web_config` to get it (README "Web").
- One device instead of every device of a user: `realtime_push_send` and
  `realtime_push_send_many` take a `p_device`, the device's topic, which
  `realtime_push_device_health` shows as `topic`. Only that device is
  signalled, and the inbox lists and counts the row only in its snapshot;
  "Mark as read" there reads only what that device lists. The row is deleted
  with its device. A `p_device` that is not one of the user's devices is
  error `22023`. `realtime_push_signal` takes an optional `p_devices`, the
  topics of single devices to wake. Calls without them work as before. If
  you never replaced them, `drop function public.realtime_push_snapshot_for(uuid);`
  and `drop function public.realtime_push_read_for(uuid, text);` first, since
  the script keeps existing ones: the old default lists a row sent with
  `p_device` on every device. Run the script again to get it.
- The phone's language: the device health report carries `locale`
  (`Locale.getDefault().toLanguageTag()`, such as `pt-BR`), sent again after
  the first snapshot that follows a change. Every function a device calls
  with its pair sets `realtime_push.device` to its topic for the transaction,
  so your `realtime_push_snapshot_for` can read that device's language from
  `realtime_push_devices` and write the title in it (README, "Your own data
  instead of the inbox"); one that does not read it works as before. The
  inbox translates nothing, and the web sends no report. Run the script again
  to get it.
- A snapshot entry with a `sender` is a conversation, as chat apps post
  theirs: that person's name, `body` as their latest message and `largeIcon`
  as their picture, with an optional `conversationTitle` for a group chat. On
  Android 11+ it goes in the shade's Conversations section, through a
  shortcut to the app the phone adds for each conversation. Entries without
  a `sender` look the same as before. Run the script again so that
  `realtime_push_check` knows the two fields.
- Action buttons: a snapshot entry's optional `"actions"`, a list of
  `{"id", "title"}`, shows one button for each, such as Approve and Decline.
  A tap asks to unlock the phone and sends the action to the new
  `realtime_push_action`, which hands it to your `realtime_push_action_for`
  only when the user's snapshot still lists that button on that notification.
  The notification leaves once your function returns, or comes back with
  "Not sent" and its buttons. Android shows 3 actions: Reply first, then the
  buttons, then "Mark as read", which is left out first. The inbox offers
  none. Run the script again to get it.
- Live status: a snapshot entry's optional `"progress"`,
  `{"value": 3, "max": 5}` or `{"indeterminate": true}`, shows a progress
  bar, and `"ongoing": true` keeps it in the shade (before Android 14 it
  cannot be swiped away). A change of either at the same `revision` is a
  quiet update, so the bar can follow an order's status and ring only on the
  steps that bump the revision (README, "Live status"). A `progress` that is
  not whole numbers with 0 <= value <= max and max > 0 is ignored, and
  `realtime_push_check` reports it. A redacted notification's lock screen
  version shows no bar. The inbox sets neither. Run the script again to get
  the check.
- Scheduled notifications: `realtime_push_send` and `realtime_push_send_many`
  take a `p_send_at`. Until then the inbox leaves the row out of the snapshot,
  the badge and the app's own `select` on the table, an older one of the same
  key stays, and marking read leaves it alone. A newer row of the same key
  replaces it for good, even once read. `realtime_push_signal_due()`, run
  every minute by a `pg_cron` job (README §5), wakes the phones when it is
  due; without it they show it at their next periodic check. It wakes every
  user due in that minute at once, so give a fleet's chunks a `p_send_at` a
  minute apart. Calls without it work as before. If you never replaced them,
  `drop function public.realtime_push_snapshot_for(uuid);` and
  `drop function public.realtime_push_read_for(uuid, text);` first, since the
  script keeps existing ones. Run the script again to get it.
- Notifications that expire on the phone: a snapshot entry's optional
  `"expiresAt"` (milliseconds since the epoch) is posted with a timeout, so
  Android removes it then without waiting for a snapshot, even offline
  (Android 8+; older ones at the next snapshot), and one already past it is
  not shown. The time is the server's, from the snapshot response's `Date`
  header, since phones' clocks are often wrong. `realtime_push_send` takes a
  `p_expires_at`, and the inbox leaves an expired notification out of the
  snapshot and the badge, without bringing back an older one of the same
  key. Calls without it work as before. Run the script again to get it,
  after `drop function public.realtime_push_snapshot_for(uuid);` if you never
  replaced the default: the script keeps an existing one, as for `"time"`.
- Group notifications: a snapshot entry's optional `"group"` bundles the
  entries that share it in the shade, apart from other groups, such as chats
  and orders. Each group with two or more entries shown gets one quiet summary,
  without the badge number, whose tap opens the app. Swiping it swipes the
  whole group, and each entry counts as swiped. The inbox does not set it.
- A big picture under the text: a snapshot entry's `"image"` (`https://` only,
  like `largeIcon`) shows when the notification is expanded, with the body as
  its caption. It is downloaded in the same 5 seconds, scaled to 1024 px, and
  until it arrives the notification shows its full text. Once shown, a repost
  keeps the picture without downloading it again. The inbox does not set it.
- A channel's own sound and vibration:
  `PushChannel('Tasks', sound: 'new_task', vibration: [0, 400, 200, 400])`
  plays `res/raw/new_task` and vibrates in that pattern, in milliseconds,
  also before Android 8. A sound with no such file gets the default one, and
  the device logs it; a sound that cannot be a file name in `res/raw`, or a
  vibration with a negative value or no "on" value above 0, throws an
  `ArgumentError`. Android keeps both once the channel
  exists, so changing them needs a new channel id. If your release build
  shrinks resources, keep the file (README, "Channels and pictures").
- Device health: the service reports whether the phone is exempt from
  battery optimization, whether its notifications or a channel are off,
  `foregroundService`, the Android SDK level and the app's version to the new
  `realtime_push_report`, after the first snapshot that follows `start` and
  whenever one of them changes. The `realtime_push_device_health` view, for
  `service_role` only, lists each device with a `problem` such as
  `not exempt` or `unseen for 2 days`, so an admin finds the phones that
  will miss notifications before someone misses a dispatch. Run the script
  again to get it.
- `realtime_push_check(user_id)` lists what the phone would skip or ignore in
  a user's snapshot (a missing title, a duplicate id, a typo such as
  `largeicon`), to check your own `realtime_push_snapshot_for` in the SQL
  editor. Run the script again to get it.
- `realtime_push_send_many(p_users, ...)` sends one notification to many
  users in one statement, so each of their devices gets one signal. README
  "Limits" covers Realtime's messages per second and how to send a big fleet
  in chunks. Run the script again to get it.
- `snapshots` and `lastSnapshot()`: each snapshot the service applies to the
  shade (its `badge` and notifications) reaches Dart while the app runs, for an
  unread badge without a Realtime connection of the app's own. Kept in memory
  only, never on disk; `stop()` and a rejected device clear it.
- `package:supabase_realtime_push/testing.dart`: `FakeSupabaseRealtimePush`,
  installed with one call in a test, answers the package in memory, records
  `start`, `stop`, `setFocus` and the other calls, and lets the test emit
  snapshots, taps and a `launchTap` (README, "In your tests"). The package now
  depends on `flutter_test`, from the Flutter SDK, for it.

### Fixes

- A `publishableKey` with spaces or a newline around it, as read from a file
  or remote config, is sent trimmed; it failed every snapshot read, and with
  the service not running it crashed the app at each watch. A key with any
  other character outside printable ASCII throws an `ArgumentError`. A key
  an older version saved with spaces or a newline around it is read trimmed,
  so those devices work again without a new `start`; one that still has a
  character OkHttp refuses (a BOM before it, say) makes the device report
  `rejected`, so the app starts it again with the right one.
- A `supabaseUrl` Android cannot parse, such as `https://x.supabase.co:70000`,
  makes `start` throw a `PlatformException` with code `bad_arguments`; it was
  saved and crashed the app on every launch and boot. A device where an older
  version saved one no longer crashes: it stops and reports `rejected`, so
  the app registers it and calls `start` again.
- A reply from the shade no longer runs into Android's 10 s limit, past
  which the app is "not responding" and, without the foreground service,
  killed with the "Not sent" repost and the typed text. A reply's call times
  out after 5 s instead of 10 s.
- A reply that fails while a snapshot posts a newer revision of its
  notification no longer leaves the older one in the shade for good: the next
  snapshot puts the newer one back. The "Not sent" repost also keeps its large
  icon when the reply runs in a new process.
- A Realtime socket that connects but never opens, such as behind a captive
  portal that takes the connection and never answers, is dropped after 60 s
  and reconnected. Before, nothing reconnected it until TCP gave up, and
  signals were missed meanwhile.
- A snapshot with more than 47 entries, or fewer with groups, no longer goes
  over Android's limit of 50 notifications per app, which silently refused
  the last entries, "+N more" and the group summaries. The device shows the
  first entries that fit with those and with the "connected" notification.
- An inbox row with `expires_at` `'infinity'` no longer fails every snapshot
  of its user: it never expires, and its `expiresAt` is null. Deleting a row
  that is expired or not due yet no longer signals the phones, unless it hid
  an older unread row of its key, which comes back; so does deleting a read
  row that hid one. The trim in README §5, which now deletes expired rows
  too, keeps those and wakes none. Run the script again to get it.
- A snapshot read that fails with a network error, a timeout, HTTP 5xx (the
  `57014` statement timeout too), 408 or 429 is retried while the screen is
  on: up to 3 times, after about 2, 4 and 8 s, randomly spread like
  reconnects. Before, it waited for the next signal or the 5-minute watchdog.
  A 401, 404, 406 or other 4xx is not retried.
- A `realtime_push_snapshot_for` that returns a JSON `null` (a jsonb column
  holding `null`) now gives an empty snapshot, like a SQL `null`. It reached
  the phone as `null`, which stopped the service as `rejected` for a device
  that was still registered. Run the script again to get it.
- A reply that fails no longer drops "Mark as read" from the "Not sent"
  repost. The action stayed missing until the notification's revision
  changed.
- A second `requestNotificationPermission()` while the dialog shows gets that
  dialog's answer; it threw a `PlatformException` with code `busy`.
- A `smallIcon` that a release build's resource shrinking left out now falls
  back to the app icon, as the README says, also with precise shrinking turned
  off (`android.enableNewResourceShrinker.preciseShrinking=false`, AGP 8).
  The shrinker kept its name with a placeholder file: the status bar showed a
  dot, or could not load the icon and dropped the notification; it crashed the
  app for the "connected" one on Android 11+, and for any before Android 9.
- An index on `realtime_push_notifications (user_id, id desc)` serves the
  queries by user alone: `realtime_push_send_test`, which scanned the whole
  table on every call, deleting a user, and an app listing its history. Run
  the script again to get it.

### Documentation

- `doc/comparison.md` compares the package with FCM, UnifiedPush
  (ntfy, NextPush), Pushy and OneSignal, from each one's own docs, and says
  when this package is the wrong choice. Linked from README "Who it is for".
- README "6. Handle taps" opens the tap that launched the app, and listens to
  `taps` before it reads `launchTap()`.

## 0.1.0 - 2026-12-01

### Breaking changes

- The default channel name and "connected" notification follow the phone's
  language, in the same languages as Reply: `start`'s `channelName`,
  `connectedTitle` and `connectedText` now default to null, which means the
  plugin's string resources. A string passed to `start` still wins. A config
  saved by an older version keeps its English names until the app calls
  `start` again.
- New `PushStatus.unregistered`: this install has no device pair (never
  started, restored from a backup, or `stop(forgetDevice: true)`).
  `stopped` now means only "turned off by `stop()`", so an app that restarts
  the service on launch no longer undoes a user's off switch. A `switch` over
  `PushStatus` needs the new case. Register and start on `unregistered` and
  `rejected`, not on `stopped`.
- Security: a device ends with the session it was registered in.
  `realtime_push_register` stores the JWT's `session_id`, and when Supabase
  Auth deletes that session (a sign-out with scope `global` or `others`, a
  password change, a revoked session) the device is deleted and signalled,
  so a lost phone stops even if its app never runs again. A session that
  already ended cannot register a device. Devices registered before have no
  session and are left alone. Run the script again to get it. Register again
  when `status()` is `rejected`, as README step 3 says.
- Security: `start` refuses a secret key (`sb_secret_…`) or a `service_role`
  JWT as `publishableKey`, with an `ArgumentError` (`bad_arguments` on the
  Android side). Such a key bypasses RLS, and it was shipped in the APK,
  backed up with the app's settings and sent in the WebSocket URL. Pass the
  publishable key (`sb_publishable_…`) or the legacy anon key.
- Security: `start` takes an `http://` URL only for local development
  (`localhost`, `127.0.0.1`, `::1`, `10.0.2.2`). Over cleartext anyone on the
  network read the device secret, every notification and the topic. Use
  `https://`, or the new, insecure `allowCleartext: true`. A self-hosted
  server on the LAN reached over `http` now fails until one of the two.

### Security

- Security: any app with notification access could rewrite the extras of the
  Reply action's intent, which must be mutable, and make this app post a
  notification with any title and body under its name and icon, or send the
  reply to another conversation. The intent's extras are now sealed with an
  HMAC keyed by a per-install secret, and a reply whose extras were changed is
  ignored. Anyone using the Reply action on 0.0.1 is affected and should
  update.
- Security: a user keeps at most 10 devices. `realtime_push_register`
  deletes the caller's device seen least recently beyond that, and signals
  it, so a script can no longer register thousands of pairs that every
  notification to that user fans out to. Run the script again to get it.
- Security: a `largeIcon` whose host is a private, loopback or link-local IP
  address is ignored, like a non-https one, so a snapshot cannot make the
  phone send requests inside the network it is on. The README now says to
  build `largeIcon` only from storage you control, never from a URL a user
  typed, which lets its owner see when and from where each recipient got
  the notification.

### New features

- Lock screen privacy: a snapshot notification with `"lockScreen": "hidden"`
  stays off a secure lock screen; `"redacted"` shows only its `publicTitle`
  there ("New message") when the user hides sensitive content, and during
  screen sharing on Android 15+. Any other value counts as `"hidden"`. A
  failed reply reposts it just as private. The inbox sets neither.
- `lastError()`: the service's latest failure (a snapshot that failed, a
  connection refused before it joined, the foreground refused) and when it
  happened, or `null` once a snapshot works. It tells an app why nothing
  arrives while `status()` says `running`, without `adb logcat`.
- The service reconnects as soon as the network comes back or changes (Wi-Fi
  to mobile data), instead of waiting up to 30 s for the next retry. The
  plugin now declares `ACCESS_NETWORK_STATE`.
- `setFocus(id)`: while the app is on screen, the notification the user is
  looking at (the open chat, for instance) leaves the shade and does not ring;
  it comes back quietly if still unread once they leave.
- `realtime_push.sql`: deleting a device row (unregister, the user deleted)
  signals that device, so the phone clears its notifications and stops at
  once instead of at its next snapshot read. Run the script again to get it.
- A channel removed from `start(channels: ...)` is deleted from the app's
  notification settings; listing it again brings back the user's settings.
- The Reply action and the "Not sent" header come in Portuguese, Spanish,
  French, German and Italian too. An app still overrides them, or adds another
  language, with the same string names in its own resources.
- After three refusals in a row (`socket failed HTTP 429`, the Realtime
  connection limit, or `join refused`, public channels turned off) the
  service waits 5 minutes before reconnecting instead of up to 30 s, and the
  periodic check reads the snapshot meanwhile. A fleet above the limit no
  longer keeps the server full with retries in waves. The screen turning on
  or a network change still reconnects at once.
- A snapshot entry's optional `"time"` (milliseconds since the epoch) shows
  when the notification arrived, next to its title. The default
  `realtime_push_snapshot_for` sends each row's `created_at`; running the
  script again keeps an existing one, so an install that never replaced it
  gets the time by dropping it first:
  `drop function public.realtime_push_snapshot_for(uuid);`, then the script.
- `start` with an `http://` URL whose host Android blocks cleartext traffic to
  (the default for apps targeting Android 9+) throws `bad_arguments` with how
  to allow it, instead of starting a service that never connects.
- `areNotificationsEnabled()` tells whether the user turned off the app's
  notifications or its messages channel, without prompting, and
  `openNotificationSettings()` opens the app's notification settings.
- "Mark as read" on the notification: a snapshot entry with
  `"markRead": true` gets the action, which removes it at once, like a swipe,
  and calls the new `realtime_push_read`, which hands the id to your
  `realtime_push_read_for`. The default reads the inbox rows of that key, so
  it leaves every device, and the inbox snapshot offers the action. Run the
  script again for the new functions; the inbox snapshot offers it once
  `realtime_push_snapshot_for` is dropped and recreated, as for `"time"`.
- A failed snapshot, reply or mark as read logs PostgREST's error code next
  to the HTTP status (`snapshot failed: HTTP 404 (42P01)`), never its
  message; the README's Troubleshooting table says what each code means. The
  device's calls send `Content-Profile: public`, so they work when `public`
  is not the first schema the Data API exposes.
- `realtime_push_mark_all_read()` reads every unread inbox row of the
  signed-in user in one call, for a "Mark all as read" button; one signal
  clears every device. Run the script again to get it.
- `realtime_push_send_test(p_title, p_body)` lets a signed-in user send
  themselves a test notification, under the key `realtime_push:test`; a new
  one replaces the last, and one within 10 s of the last does nothing and
  returns null. Run the script again to get it.
- A snapshot's optional `more` is the number of notifications it left out:
  the device shows one quiet "+15 more" (translated like Reply) that opens the
  app, and removes it at 0. The default inbox sets it to the unread keys past
  the 20 it lists. Run the script again to get it, after
  `drop function public.realtime_push_snapshot_for(uuid);` if you never
  replaced the default: the script keeps an existing one, as for `"time"`.
- A channel in `start(channels: ...)` can be quieter than the default:
  `PushChannel('Offers', importance: PushImportance.low)` shows without a
  sound, `PushImportance.medium` rings without popping up. A plain name still
  works and stays high. Android keeps a channel's importance once created, so
  changing it later needs a new channel id.

### Fixes

- The periodic check reads the snapshot with the screen on too, so a broadcast
  Realtime dropped while the socket stayed up no longer leaves the shade stale.
- The large icon cache holds a full default snapshot (20 icons at the largest
  screen density). With more icons than it held, every snapshot downloaded
  them all again, and some were posted without their picture.
- A notification posted without its large icon (the download failed or ran
  out of time) gets it with a later snapshot, quietly. A URL that failed is
  tried again after 10 minutes instead of on every snapshot.
- A failed reply keeps the launcher badge number on the "Not sent" repost.
- After Android killed the app in the background, opening it again from the
  launcher no longer returns the old tap from `launchTap()`, so the app does
  not navigate to that notification a second time.
- The reconnect backoff grows even when each attempt joins: a server that
  accepted the join and dropped the socket soon after got a reconnect, a
  join and a snapshot about every second while the screen was on.
- A snapshot cut short when Android stops the service no longer rings again
  for what it had already posted.
- A notification pushed out of the snapshot by newer ones that comes back at
  the same revision no longer rings again, nor returns after the user swiped
  it away.
- A late dismissal of an older revision (the old tap intent after Android
  killed the app, or a swipe that lands after a newer revision was posted) no
  longer removes the newer notification from the shade.
- A tap that arrives while nothing listens to `taps` (the app subscribes after
  a sign-in screen, or the listening widget was disposed) is no longer lost:
  the next `launchTap()` returns it.
- A snapshot still in flight when the user signed out, and in as someone
  else, is ignored: it could mark the new pair `rejected` or show the
  previous account's notifications.
- `realtime_push_send` takes a null body, data or silent as its default
  instead of raising, so a trigger passing a null column no longer rolls
  back the write it runs in. Run the script again to get it.
- Limits on the snapshot (contract §3): the device reads at most 1 MB of it,
  keeps the first 50 notifications, and drops one whose `data` is over 4 KB.
  A snapshot of hundreds of entries held the shade for minutes, so a swipe
  meanwhile made Android kill the app; a large `data` made every later
  snapshot ring again for everything. One notification that fails to post no
  longer stops the others from being remembered. The README's "Your own data"
  example now has `limit 20`.
- Without the battery exemption, when Android refuses the foreground (the
  periodic check or a restart after the app was killed), the service now
  stays started until its snapshot read ends. It stopped at once, and
  Android 14+ could freeze the read halfway until the next check, minutes
  later.

### Documentation

- README: a trigger on a messages table that calls `realtime_push_send`,
  checked by the SQL tests.
- The example app registers and starts again on launch when the status is
  `unregistered` or `rejected`, as the README asks, marks a tapped
  notification read, and has a "Send test notification" button.
- README: a `pg_cron` job that deletes devices unseen for 90 days, which
  nothing else cleans up for users who never register again.

## 0.0.1 - 2026-11-28

### Security

- CI scans every PR for leaked secrets (gitleaks) and grades the repository
  with OpenSSF Scorecard.

### New features

- Project scaffold and the Dart ↔ Android ↔ database contract.
- Dart API: `device`, `start`, `stop`, `status`, battery exemption,
  notification permission, `launchTap` and the `taps` stream.
- `supabase/realtime_push.sql`: device registration, the snapshot, the
  "changed" signal and a ready-made inbox, tested on Postgres 17.
- Android service that keeps the Realtime connection and shows the snapshot as notifications.
- `openConnectedNotificationSettings()` opens the settings of the "connected"
  notification alone, so the user can hide it while the service keeps running.
- Reply from the notification: a snapshot entry with `"reply": true` gets a
  Reply action, the text goes to the new `realtime_push_reply`, which hands it
  to your `realtime_push_reply_for`, and a reply that fails says "Not sent" on
  the notification and keeps the text.
- Notification channels and pictures: `start(channels: {...})` declares more
  channels, a snapshot entry picks one with `"channel"`, and `"largeIcon"`
  shows an https picture, such as the sender's avatar, beside the text.
- `start(foregroundService: false)` never shows the "connected" notification:
  without the battery exemption the connection is held while the app is open,
  and with it closed a periodic check reads the snapshot. That check now also
  runs after Android kills the service, so notifications keep arriving, late,
  until the app opens again. The README and the example ask for the
  exemption when notifications are turned on.

### Fixes

- Needs Flutter 3.44 or later: the Android build relies on Flutter applying
  the Kotlin plugin to apps without AGP 9's built-in Kotlin.

### Documentation

- README from setup to the first notification, and an example app that signs
  in, registers the device and starts the service.
