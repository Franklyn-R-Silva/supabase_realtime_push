# Contract

How the Dart API, the Android service and your Supabase project talk to each
other. Code in `lib/`, `android/`, `ios/` and `supabase/` follows this file; a
change to the contract changes this file in the same PR. The web's differences
are in section 6, iOS's in section 12.

## The idea in one paragraph

Firebase is what normally wakes a closed Android app. Without it, the app has
to keep its own connection open. A native Android service (no Flutter engine,
so a few MB of RAM) holds **one** WebSocket to Supabase Realtime and listens
on a topic that only this device knows. The database never sends
content over that socket: it sends an empty `changed` signal. The service then
asks a SQL function for the **snapshot**, the full list of notifications the
device should show right now, and makes the notification shade match it.

Why a snapshot and not events: sockets drop (Doze, elevators, Wi-Fi to mobile).
If notifications rode on events, the one that fell in the gap would never be
shown. With a snapshot, every signal and every reconnect just says "go look",
nothing is lost, a notification read on another device disappears on this
one, and the database needs no queue.

## 1. Device credentials

| Name | Format | Where it lives |
|---|---|---|
| `topic` | 32 random bytes, base64url without padding (43 chars, `^[A-Za-z0-9_-]{43}$`) | device (plain) and database (plain, primary key) |
| `secret` | 32 random bytes, base64url without padding (43 chars) | device (plain) and database (**sha256 only**) |

- Generated on the device with `SecureRandom`, once, and kept in a private
  file under `noBackupFilesDir` until `stop(forgetDevice: true)`. Auto Backup
  and device-to-device transfer copy `SharedPreferences`; a new phone restored
  from a backup must register its own pair, not read the old phone's
  notifications.
- The topic is the Realtime channel name, so anyone who learns it can only
  learn *that something changed*. Content needs the secret.
- Why not the user's session: the service runs with the app closed. Sharing
  the app's refresh token would make two owners of one token, and GoTrue's
  refresh-token rotation revokes the whole family when a used token comes back:
  the user would be logged out for no visible reason.

## 2. Realtime

- URL: `<supabaseUrl with http→ws, https→wss>/realtime/v1/websocket?apikey=<publishableKey>&vsn=1.0.0`
- Join: topic `realtime:push:<topic>`, event `phx_join`, payload
  `{"config":{"broadcast":{"self":false},"presence":{"key":""},"private":<privateChannel>},"access_token":"<key>"}`,
  `privateChannel` from `start` (section 6), `false` by default.
  `access_token` goes only when the key is a JWT (the legacy anon key,
  `eyJ…`); a new opaque key (`sb_publishable_…`) is not a JWT and the join
  leaves the field out. Servers up to v2.102.3 accept a join without it.
- Heartbeat: topic `phoenix`, event `heartbeat`, payload `{}`, every 25 s. No
  reply within the next interval means the socket is dead: reconnect.
- Any `broadcast` on the joined topic means "changed". Its payload is ignored.
- After every successful join (first or reconnect) the service fetches the
  snapshot.
- At most one snapshot fetch runs and at most one waits. A signal or join that
  arrives during a fetch only marks the waiting one, so 500 signals from one
  bulk insert cost two fetches, not 500.
- A refused join, or a `phx_close` or `phx_error` on the topic while the
  socket is up, counts as a drop: close the socket and reconnect. So does a
  socket still not open 60 s after connecting, such as a TLS handshake or
  upgrade that never answers.
- Reconnect backoff: 1, 2, 5, 10, 30 s, then every 30 s, each wait multiplied
  by a random factor between 0.5 and 1.5. A successful join does not reset it,
  so a server that accepts the join and drops the socket soon after still
  backs off. It starts over after a session of 60 s or more, and when the
  screen turns on, the network changes, `start` runs or the periodic check
  finds no socket.
- A refusal a quick retry will not fix (`HTTP 429` on the socket, the
  connection limit, or a refused join: public channels turned off, or a
  private join without the `realtime_push_listen` policy): after
  three in a row the next reconnect waits 5 min, the watchdog interval, and
  the watchdog reads the snapshot meanwhile. A successful join starts the
  count over; the screen turning on, a network change or `start` still
  reconnect at once.
- Supabase Cloud closes a public Realtime connection after at most 24 hours.
  A server close after a long healthy session reconnects after a random 0 to
  5 s, without growing the backoff.
- Why random: a Realtime restart drops every device at once. Self-hosted
  Realtime accepts 100 joins per second by default
  (`TENANT_MAX_JOINS_PER_SECOND`), so a fleet that retries in lockstep gets
  most joins refused, wave after wave.
- A snapshot read that fails with a network error, a timeout, HTTP 5xx
  (`57014`, the statement timeout, included), 408 or 429 is retried while the
  screen is on: up to 3 times, after about 2, 4 and 8 s, each multiplied by a
  random factor between 0.5 and 1.5, since a send to the whole fleet makes
  every screen-on device read in the same second. A signal, a join, the
  watchdog's read or a read that works cancels a pending retry, and no wake
  lock is held while it waits. Not retried, left to the next signal or the
  watchdog: 401, 404, 406 and other 4xx, a body that is not a snapshot, and
  any failure with the screen off or during the 5 min wait after refusals.

Public or private, the credential is the same: the publishable key (the
`anon` role) and the topic. A private join is allowed by the
`realtime_push_listen` policy (section 7). The database sends on a private
channel only when `realtime_push_config.private_channels` is on, and a public
and a private channel of the same name are different channels: a device that
joins one while the database sends on the other joins fine, gets no signal,
and shows notifications only when it reads the snapshot on its own (a join or
the watchdog, section 5). Projects that turned off public Realtime access
need both on.

## 3. Snapshot

`POST <supabaseUrl>/rest/v1/rpc/realtime_push_snapshot`
(function name configurable in `start`), headers `apikey: <publishableKey>`
and `Content-Profile: public` (the functions are in `public`, which need not be
the first exposed schema), body `{"p_topic": "...", "p_secret": "..."}`. It
runs as `anon`, so it must finish within that role's `statement_timeout` (3 s
on Supabase).

The key goes in `apikey` only, never in `Authorization: Bearer`: the new keys
are not JWTs and fail anything that parses one, and the API gateway puts the
anon role in place when `Authorization` is missing.

Response:

```json
{
  "badge": 2,
  "notifications": [
    {
      "id": "chat:42",
      "revision": 1017,
      "title": "Ana",
      "body": "See you at 3",
      "silent": false,
      "reply": true,
      "channel": "chat",
      "largeIcon": "https://example.com/avatars/ana.png",
      "time": 1796050800000,
      "lockScreen": "redacted",
      "publicTitle": "New message",
      "expiresAt": 1796137200000,
      "group": "chats",
      "data": {"route": "/chat/42"}
    }
  ]
}
```

| Field | Type | Meaning |
|---|---|---|
| `badge` | int, optional | Launcher badge count (`setNumber`) |
| `more` | int, optional (0) | How many notifications the snapshot left out. Above 0 the device shows one quiet "+N more" (the string resource `supabase_realtime_push_more`, shipped and overridden like Reply's, section 9) on its own channel, `supabase_realtime_push_more` (low importance, no launcher badge, named by `supabase_realtime_push_more_channel`). It is apart from section 4: never an entry, cancelled or reposted by reconciling, and it carries no `badge`. Its tap opens the app without a `{id, data}` for Dart; a swipe hides it until the next snapshot. 0 or missing removes it |
| `notifications[].id` | string, required | Stable key. Same id = same notification, replaced in place |
| `notifications[].revision` | int64, required | Grows when the notification has something new to alert about |
| `notifications[].title` | string, required | |
| `notifications[].body` | string, optional | |
| `notifications[].silent` | bool, optional (false) | Show without sound or vibration |
| `notifications[].reply` | bool, optional (false) | Offer a Reply action in the shade (section 9) |
| `notifications[].markRead` | bool, optional (false) | Offer a "Mark as read" action in the shade (section 10) |
| `notifications[].actions` | array, optional | Buttons that call your SQL function, such as Approve and Decline: a list of `{"id": "approve", "title": "Approve"}`, the `title` being the label (section 11). An item without a non-empty string `id` and `title` is skipped, a repeated `id` keeps the first, and at most 3 are kept |
| `notifications[].channel` | string, optional | One of the channel ids given to `start`; a missing or unknown one posts to the default channel |
| `notifications[].largeIcon` | string, optional | An `https://` picture shown beside the text, such as the sender's avatar. Anything else is ignored, and so is a host that is a private, loopback or link-local IP address; a redirect is not followed. Downloaded before the shade is updated (at most 1 MB each, 5 s for all of a snapshot's icons and images together, icons first, kept in memory); one that fails or does not fit in time shows the notification without it, which a later snapshot that has the picture posts again, quietly. A URL that failed is tried again after 10 minutes, not on every snapshot. Once shown, the notification keeps its icon, as an `image` keeps its picture |
| `notifications[].image` | string, optional | An `https://` picture shown under the text when the notification is expanded (`BigPictureStyle`, with `body` as its summary instead of the long text), such as a product photo. The same rules as `largeIcon`: anything else, or a private, loopback or link-local IP host, is ignored; at most 1 MB, within the same 5 s, and a URL that failed waits 10 minutes. Decoded to at most 1024 px on its longest side. Until it is downloaded the notification shows its long text, and a later snapshot that has the picture posts it again, quietly. Once shown, the notification keeps its picture: a repost (a new title, a failed reply) takes it from the shade, never downloading it again. Never in a `"redacted"` notification's public version |
| `notifications[].time` | int64, optional | When it happened, in milliseconds since the epoch, shown next to the title. Without it no time is shown. Android sorts the shade by this time, so notifications with one follow it rather than the snapshot's order |
| `notifications[].lockScreen` | string, optional | `"hidden"`: no part of it on a secure lock screen, the icon included (`VISIBILITY_SECRET`). `"redacted"`: its public version stands in for it there (`VISIBILITY_PRIVATE` with `setPublicVersion`). Missing or `null`: Android's default, `VISIBILITY_PRIVATE` without a public version. Any other value, a typo or one from a newer contract, counts as `"hidden"`: kept off the lock screen, still in the shade. Unlocked, the shade shows it in full either way. See below for when Android uses each |
| `notifications[].publicTitle` | string, optional | With `"redacted"`, the public version's only text, such as "New message": no body, picture, time, progress bar or action. Missing, the public version has no text, so the lock screen shows only what Android adds itself (the app's icon and name), never Android's own stand-in, which may show the title. Ignored without `"redacted"`, except on iOS, where it is the whole alert of an entry with any `lockScreen` (section 12) |
| `notifications[].expiresAt` | int64, optional | When it stops being true (a sign-in code, an offer that ends), in milliseconds since the epoch. The device posts it with a timeout and Android removes it then, without a snapshot and even offline (Android 8+; below, the next snapshot does); an entry already past it is not shown. Measured against the server's clock, the response's `Date` header, since fleet phones' clocks are often wrong; the phone's own when the header is missing. Keep it absolute: a changed value reposts the notification quietly |
| `notifications[].group` | string, optional | Entries with the same `group` are bundled in the shade (`setGroup`), apart from other groups and from entries without one. Each group with two or more entries shown gets one summary, which Android 7+ needs to show a bundle. Like "+N more", it is apart from section 4: its own notification id with the group as its tag, never an entry. It has no text and no `badge`, never alerts (`GROUP_ALERT_CHILDREN`), and is on the "+N more" channel, which shows no launcher badge. Its tap opens the app without a `{id, data}` for Dart. Swiping it swipes the whole group, and Android sends each entry's delete intent, so each counts as swiped (from Android's source, not yet checked on a device). Cancelling a summary cancels its entries too, so it stays while one entry is left, which Android then shows on its own |
| `notifications[].progress` | object, optional | A progress bar (`setProgress`): `{"value": 3, "max": 5}`, whole numbers with 0 <= `value` <= `max` and 0 < `max` <= 2147483647, or `{"indeterminate": true}` for one with no end known, whatever else it holds. Anything else (`3.0`, a string, `value` past `max`) is ignored: no bar. A changed one is a quiet update unless `revision` grows, so the bar can follow a status without ringing at each step. Never in a `"redacted"` notification's public version: how far along something is says something about it |
| `notifications[].ongoing` | bool, optional (false) | Posted with `setOngoing(true)`, for something still happening (an order on its way). Before Android 14 the user cannot swipe it away; from Android 14 they can swipe most, and that counts as a swipe (section 4). Otherwise it is an entry like any other: it leaves when the snapshot stops listing it, on a tap, "Mark as read", `setFocus` or `expiresAt`, and groups treat it the same. With a `progress` and no `sender`, on Android 16+ (`SDK_INT` 36), when the app declares `android.permission.POST_PROMOTED_NOTIFICATIONS` and `NotificationManager.canPostPromotedNotifications()` is true, the extra `android.requestPromotedOngoing` is `true`: a Live Update request, honoured from API 36.1 and ignored before, and never for an entry with an `image` (`BigPictureStyle` cannot be promoted); the bar stays `setProgress`. |
| `notifications[].sender` | string, optional | A person's name, such as "Ana": the entry is a conversation, posted as chat apps post theirs (`MessagingStyle`), with `body` as that person's latest message and `largeIcon` as their picture. Only the latest message shows: a snapshot is a state, not a log. On Android 11+ it goes in the shade's Conversations section (see below). Android draws one style per notification, so a conversation shows no `image` and no `progress` bar; everything else (Reply, "Mark as read", `actions`, `group`, `lockScreen`, `expiresAt`, `channel`, `badge`) works as on any entry. An empty one is ignored. Without it, nothing changes |
| `notifications[].conversationTitle` | string, optional | With `sender`, the name of a group conversation, such as "Team" (`setConversationTitle` and `setGroupConversation(true)`). Ignored without `sender`, and when empty |
| `notifications[].data` | object, optional | Handed back to Dart when the user taps |

Unknown fields are ignored, so the server can add fields without breaking old
clients.

When Android uses `lockScreen`, from its documentation (`Notification.visibility`,
`setPublicVersion`, the Android 15 behavior changes), not yet checked on a
device:

- Only a secure lock screen (PIN, pattern, password) counts. Without one,
  every notification shows in full.
- `"hidden"`: nothing of it on a secure lock screen, whatever the user's
  lock screen setting, nor, from Android 15, while the screen is shared.
- `"redacted"`: the public version shows where Android hides private
  content: on a secure lock screen when the user chose to hide sensitive
  content (for the whole phone, or for the app or its channel), and, from
  Android 15, during screen sharing. When the user lets the lock screen show
  all content, the notification shows there in full: for content that must
  never show, use `"hidden"`.
- The user always has the last word: a lock screen set to show no
  notifications at all shows none, whatever the snapshot says.
- Android 15 also hides notifications in which it detects a one-time code
  from untrusted notification listeners. That happens on its own, with or
  without these fields.
- The "+N more" summary (`more`) shows only its count, never an entry's
  content, and keeps Android's default. A group's summary shows no text at
  all, so it has nothing to redact: each entry under it follows its own
  `lockScreen`.

How a conversation (`sender`) reaches the Conversations section, from
Android's documentation ("People and conversations") and its source
(`NotificationRecord.isConversation`, `ShortcutHelper.isConversationShortcut`),
not yet checked on a device:

- Android 11+ wants `MessagingStyle` and a long-lived dynamic or cached
  shortcut that has the person, named by the notification (`setShortcutId`).
  On Android 11+ (before, there is no such section) the device pushes one
  per `id` before posting it
  (`ShortcutManagerCompat.pushDynamicShortcut`, `setIsConversation`): its id
  is `supabase_realtime_push.conversation.` and the SHA-256 of `id` (Android
  cuts a shortcut id past 1000 characters), its label `conversationTitle` or
  `sender`, and it opens the app's launch activity. The notification takes it
  with `setShortcutInfo`, which gives both a `LocusId` of the shortcut's id,
  as Android recommends for ranking conversations. No sharing categories:
  Android does not check them.
- Past the app's limit of dynamic shortcuts (15 by default), pushing one
  drops the lowest-ranked, the app's own included: they share the launcher's
  long-press menu. The device never removes one: Android caches a shortcut a
  conversation used, and removing it would undo what the user set for that
  conversation. They stay after `stop`, sign-out included.
- In a conversation Android shows `sender` (or `conversationTitle`) where
  other notifications show `title`, which stays required.
- A failed reply's "Not sent" repost shows the text as the user's own
  message, under the string resource `supabase_realtime_push_you` ("You"),
  translated and overridden like Reply's (section 9).
- When the user changes one conversation's settings, Android makes it a
  channel of its own under the entry's channel. It is deleted with that
  channel, when `start` no longer lists it.

Limits, so that one oversized snapshot cannot hold the shade for minutes or
fill the app's memory:

- The device reads at most 1 MB of the response; a longer one fails the read
  (`snapshot too large`) and the shade is left as it was.
- Only the first 50 notifications are kept, and fewer are shown: Android
  refuses an app's notifications past 50, without an error, and the
  "connected" notification, "+N more", Android's own bundle of ungrouped
  notifications and each group's summary count too. The device shows the
  first entries that fit with those: 47 without groups, fewer with them.
  Return about 20.
- A notification whose `data`, serialized, is over 4 KB is dropped (FCM has
  the same limit): every intent of the notification carries it, and past the
  binder's limit posting fails. The log says only that an entry was dropped.
  On iOS it is sent without its `data` (section 12).

**`null` response** means the topic/secret pair is not registered (the user
signed out on another device, or the row was deleted). The service removes its
notifications, forgets what section 4 remembers (as `stop` does), stops itself
and reports status `rejected`; after a `stop` made while that read was in
flight, the status stays `stopped`. A known pair never
gets `null`: when `realtime_push_snapshot_for` returns `null`, the snapshot is
`{"notifications": []}`.

HTTP errors and timeouts (10 s) leave the shade as it was. Some are retried
within seconds (§2); the rest wait for the next signal, reconnect or watchdog.

## 4. Reconciling the shade

For each fetched snapshot, in order:

1. Every notification this package posted whose `id` is not in the snapshot is
   cancelled.
2. For each listed notification:
   - if the user swiped it away at revision `r` and `revision <= r`, or its
     `expiresAt` has passed on the server's clock: skip it (and cancel it if
     it is still shown);
   - past the first that fit Android's limit (section 3): skip it (and cancel
     it if it is still shown);
   - else post it (Android tag = `id`), alerting only if `revision` is greater
     than the last revision alerted for that `id` and `silent` is false;
     otherwise update it silently (`setOnlyAlertOnce`). Every listed `id`
     remembers its revision as alerted, silent or not, so a repost after a
     reboot or a later `silent: false` does not ring for the same revision.
3. Alerted and dismissed revisions outlive the snapshot: an `id` pushed out
   (the default inbox lists the newest 20) may come back at the same
   revision, and must neither ring again nor undo the swipe. A dismissed
   revision ends once its `id` is listed with a higher one. Besides the listed
   ids, at most 200 others are remembered, the lowest revisions forgotten
   first.

While the app is on screen (an activity of it started) and has set a focus
(`setFocus`, section 6), the notification with that `id` is kept out: cancelled
if shown, not posted, and its revision remembered as alerted. Once the focus is
cleared or the app leaves the screen, a snapshot that still lists it posts it
quietly. `setFocus` also cancels it at once, without waiting for a snapshot.

With `onScreen: "silent"` (section 6), while the app is on screen nothing new
is posted and nothing alerts: an `id` the shade does not show is skipped, one
it shows is updated quietly if it changed, and every listed revision is
remembered as alerted, as above. A "+N more" not shown is not posted either.
When the last started activity stops (not for a configuration change), the
plugin sends `WatchReceiver` the watch's broadcast (section 5), so the snapshot
is read at once and posts the rest quietly, instead of at the next signal or
watch. The app learns what arrived from `snapshot` (section 6), which goes out
either way.

Only what is new, changed (revision, title, body, silent, reply, markRead, channel, largeIcon, image, time, lockScreen, publicTitle, expiresAt, group, progress, ongoing, actions, sender, conversationTitle, data or badge) or
missing from the shade is posted; the rest is left alone. Android drops
notification updates past 5 per second per app, so reposting everything on
every snapshot loses changes; for the same reason posts go out at least 250 ms
apart. What is posted together keeps the snapshot's
order, first on top; Android sorts those with a `time` by it instead. Only the first shown notification carries `badge`:
launchers that show a number add them up.

What was posted is remembered as a SHA-256 of those fields, never the fields
themselves: the memory lives in `SharedPreferences`, which Auto Backup copies
(section 1). After the update from 0.2.x, which kept the fields as text, the
first snapshot reposts each shown entry once, quietly.

After the entries, each `group` with two or more entries the snapshot leaves
shown gets its summary (section 3) if it has none, and a summary whose group
has no entry left is cancelled. A swipe, tap, timeout or focus that removes
the last entry of a group between snapshots cancels its summary too, so it
never shows on its own, empty.

Tapping a notification opens the app's launch activity and hands
`{id, data}` to Dart. A tap counts as a dismissal at the shown revision:
Android removes a tapped notification without telling the app, and the next
snapshot would otherwise put it back. Reopening the app from recents, or from
the launcher after Android killed the process, is not a tap, even when Android
hands back the intent of the tap that first opened it. A swipe or tap that
reaches the plugin after a newer revision was posted leaves that newer
notification shown.

## 5. The Android service

- Runs in the app process, without the Flutter engine. A headless engine
  runs beside it only for `onBackgroundSnapshot` (section 6).
- **Battery-optimization exempt** (the app asked and the user allowed it): a
  plain background service, no notification of its own. Android lets an exempt
  app start and keep a background service.
- **Not exempt**: a foreground service of type `remoteMessaging` (Android 14+),
  with a low-importance "connected" notification. Without it, Android stops a
  background service about a minute after the app leaves the screen.
  `remoteMessaging` has no daily time limit and may be started from
  `BOOT_COMPLETED`.
- **Not exempt, `foregroundService: false`**: never the foreground and never
  the "connected" notification. A plain background service while the app is
  open, which Android stops about a minute after it closes; from then on the
  watchdog reads the snapshot without the service (below).
- The choice is re-made on every start command, so granting the exemption later
  removes the "connected" notification.
- The user may hide the "connected" notification: turning off its channel
  (`supabase_realtime_push_connection`) hides it, and on Android 14+ a swipe
  dismisses it. The service keeps running either way, and the notification is
  not posted again until the service enters the foreground again.
- `START_STICKY`, restarted after reboot (`BOOT_COMPLETED`) and app update,
  and checked by a
  periodic watchdog: an inexact alarm allowed while idle, about every 5 min,
  that Android defers in Doze and by app standby bucket. The alarm is a
  broadcast to `WatchReceiver`, which hands it to the service when Android lets
  it start (in the foreground, exempt, or the app on screen); otherwise it
  reads the snapshot itself, under a wake lock, and sets the next alarm first.
  The service reads the snapshot on every watch too, also while the socket is
  up (it then checks the socket with a heartbeat as well): Realtime can drop a
  broadcast without closing the socket, and nothing else would bring it back.
  A `rejected` answer ends the watchdog. So does a saved `supabaseUrl` or
  `publishableKey` OkHttp cannot send (saved by 0.1.0, before `start` checked
  them): the service stops with status `rejected`, so the app starts it again
  with the right ones.
- Some phones with a fast power-on send `android.intent.action.QUICKBOOT_POWERON`
  or `com.htc.intent.action.QUICKBOOT_POWERON` in place of `BOOT_COMPLETED`.
  The boot receiver takes them too, but nothing promises they arrive: Android
  8+ may not deliver such an implicit broadcast to a manifest receiver, and
  Android 12+ lets an app start a foreground service from `BOOT_COMPLETED`, not
  from these. A non-exempt app then sets the watchdog instead, which reads the
  snapshot until the app opens.
- Not exempt, on Android 12+: when the system kills the process, neither the
  `START_STICKY` restart nor the watchdog may start a foreground service from
  the background, so the service stays down until the app is opened, and the
  watchdog keeps reading the snapshot meanwhile. A boot or an update that may
  not start the service sets the watchdog instead (a reboot clears alarms).
  Every app launch starts the service again while the status is `running`,
  which means "turned on", not "connected right now".
- With the screen off a dropped socket is not reconnected: the CPU sleeps, the
  heartbeat stalls and the server closes the socket within a minute, so
  reconnecting would cost a handshake, a join and a snapshot every minute all
  night. The watchdog reads the snapshot instead, and turning the screen on
  reconnects, also when a socket is still opening or joining: it may have died
  in sleep, which stops its timeouts too.
- Plugged in, with `keepAliveWhileCharging` and `foregroundService`: a partial
  wake lock keeps the CPU awake, so the service behaves as with the screen on
  (reconnects, follows network changes, the watch checks the socket). Plugged
  means `EXTRA_PLUGGED` of the sticky `ACTION_BATTERY_CHANGED` at each start
  command, then `ACTION_POWER_CONNECTED` and `ACTION_POWER_DISCONNECTED`,
  received in code. The lock is released on unplug and when the service is
  destroyed.
- With the screen on, a new default network (Wi-Fi coming back, a switch to
  mobile data) reconnects at once instead of waiting for the backoff, or, if
  the socket still looks open, checks it with a heartbeat: it may be left on
  the old network. Needs `ACCESS_NETWORK_STATE`, which the plugin declares.

## 6. Dart ↔ Android

MethodChannel `supabase_realtime_push`.

| Method | Arguments | Returns |
|---|---|---|
| `device` | — | `{topic, secret}` (creates them on first call) |
| `start` | `{supabaseUrl, publishableKey, snapshotFunction, channelName?, connectedTitle?, connectedText?, smallIcon?, color?, channels, channelImportance, channelSound, channelVibration, foregroundService, keepAliveWhileCharging, deliveryReceipts, privateChannel, onScreen, replyTimeout, allowCleartext}` (`channelName`, `connectedTitle`, `connectedText`: `null` for the string resources of section 9; `color`: an ARGB int, `setColor` on every notification the service posts (entries and their lock screen versions, group summaries, "+N more" and "connected"), Android's default (`COLOR_DEFAULT`) when null; `channels`: id → name, Android channel id `supabase_realtime_push_messages.<id>`; `channelImportance`: id → `"high"`, `"medium"`, `"low"` or `"urgent"` (`IMPORTANCE_HIGH`, `IMPORTANCE_DEFAULT`, `IMPORTANCE_LOW`, and the matching priority before Android 8; `"urgent"` is an `IMPORTANCE_HIGH` channel with `setBypassDnd(true)`, which Android keeps only for an app with Do Not Disturb access, whose notifications are `CATEGORY_ALARM` and `PRIORITY_MAX`, and, while alerting and when the **app's** manifest declares `USE_FULL_SCREEN_INTENT`, have the launch activity, without a tap, as their full-screen intent), set when the channel is created, a missing id high; `channelSound`: id → the name of a file in the app's `res/raw`, without its extension, the channel's sound (`android.resource://<package>/raw/<name>`, notification audio attributes); a name that is not a bare resource name, or whose file is missing or empty (what shrinking resources leaves of one not kept), is logged and gets the default sound (Dart throws before sending a name that is not a bare resource name); `""` is no sound (`setSound(null, null)`, Dart's `playSound: false`); `channelVibration`: id → a list of milliseconds, the channel's vibration pattern; one with a negative value, or no "on" value (2nd, 4th…) above 0, is logged and gets the default vibration (Dart throws before sending it); `[]` is no vibration (`enableVibration(false)`, Dart's `enableVibration: false`); both set when the channel is created, a missing id the defaults, and before Android 8 put on each alerting notification of the channel in place of the default sound and vibration, or, for `""` and `[]`, take the default sound or vibration off it; `foregroundService`: `false` never enters the foreground, section 5; `keepAliveWhileCharging`: `true` keeps the socket while plugged in, section 5; `deliveryReceipts`: `true` sends `realtime_push_delivered`, section 7; `privateChannel`: `true` joins as a private channel, section 2; `onScreen`: `"alert"`, or `"silent"` for section 4's quiet shade while the app is on screen, anything else `"alert"`; `replyTimeout`: milliseconds a reply waits, section 9, from 1000 to 7000 (Dart throws outside them, Android clamps a value it gets outside them), 5000 when missing; `allowCleartext`: `true` accepts `http` to any host) | `null`. Errors: `bad_arguments`, also for a `supabaseUrl` OkHttp cannot parse (a port above 65535, say), for a secret key (`sb_secret_…`) or a JWT whose payload has `"role":"service_role"`, for an `http` URL whose host is not `localhost`, `127.0.0.1`, `::1` or `10.0.2.2` without `allowCleartext`, and for an `http` URL whose host Android's network security policy refuses cleartext to (Android 9+ blocks it unless the app allows that host; OkHttp would fail every request with `UnknownServiceException`); `start_failed` when Android refuses to start the service (from the background on Android 12+). The status stays `running`, so the next `start`, a reboot or an app update tries again |
| `stop` | `{forgetDevice: bool}` | `null` |
| `lastError` | — | `{reason, at}` or `null`. The latest failure as the service logs it, `at` in milliseconds since the epoch: a snapshot that failed (`snapshot failed: HTTP 404 (PGRST202)`), a socket dropped before it joined (`socket failed HTTP 429: …`, `join refused (error)`, `join unanswered`), or the foreground refused (`foreground not allowed from the background: …`). A drop after a join is not one. `null` again after the next snapshot that works, the watch's included. Only these short reasons: never a key, the secret or notification content |
| `setFocus` | `{id: String?}` | `null`. The snapshot `id` the user is looking at in the app, `null` for none (section 4). Kept in memory only, until the Flutter engine that set it goes or `stop(forgetDevice: true)` |
| `status` | — | `"stopped"` (turned off by `stop`, pair kept), `"running"`, `"rejected"` (also for a saved `supabaseUrl` or `publishableKey` OkHttp cannot send, section 5) or `"unregistered"`. `"unregistered"` when this install has no device pair, or has one from `device` that no `start` followed (registering it may have failed, and apps never start a `"stopped"` one again on their own): Auto Backup restores the settings on a reinstall or a new phone, never the pair |
| `isIgnoringBatteryOptimizations` | — | `bool` |
| `requestIgnoreBatteryOptimizations` | — | `null`. Opens the direct dialog when the **app's** manifest declares `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`, the battery-optimization settings list otherwise. The plugin never declares that permission itself: Google Play allows it only for apps that cannot use FCM, and a merged manifest would put it in every app |
| `openAutostartSettings` | — | `bool`. Starts the first of a list of makers' autostart screens (Xiaomi, Huawei/Honor, Oppo/Realme, OnePlus, Vivo; `AUTOSTART_SETTINGS` in the plugin) that opens, without resolving it first, so no `<queries>`: `ActivityNotFoundException` and `SecurityException` move on to the next. `false` when none opens, and nothing else is opened. The switch's state cannot be read |
| `openConnectedNotificationSettings` | — | `null`. Opens the system settings of the `supabase_realtime_push_connection` channel (created first, so the page is never empty); before Android 8, which has no channels, the app's details page |
| `requestNotificationPermission` | — | `bool` (Android 13+ runtime permission; `true` below 13). A call while the dialog shows gets that dialog's answer |
| `areNotificationsEnabled` | — | `bool`, never prompts. `false` when the app's notifications are off (on Android 13+ also while the permission is not granted) or, on Android 8+, the `supabase_realtime_push_messages` channel is blocked (`IMPORTANCE_NONE`). The status does not change: the service keeps running |
| `openNotificationSettings` | — | `null`. Opens the app's notification settings (`ACTION_APP_NOTIFICATION_SETTINGS`); before Android 8, the app's details page |
| `canUseFullScreenIntent` | — | `bool`, never prompts. `true` when the **app's** manifest declares `USE_FULL_SCREEN_INTENT` and `NotificationManagerCompat.canUseFullScreenIntent()` (always below Android 10; the permission on 10–13; on 14+ what the user or Google Play allows). The plugin never declares that permission itself |
| `openFullScreenIntentSettings` | — | `null`. Opens `ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT` for the app on Android 14+; below, what `openNotificationSettings` opens |
| `launchTap` | — | `{id, data}` or `null`: the tap that opened the app |
| `lastSnapshot` | — | `{badge, notifications: [{id, revision, title, body, data, silent, silencedOnScreen?}]}` or `null`: the last snapshot (section 3) the service applied to the shade, held in memory only, never on disk. `silencedOnScreen` is never here, only in the `snapshot` call below: it is `true`, and present only then, on an entry that section 4 would have alerted for with `onScreen` `"alert"` but did not because `onScreen` is `"silent"` and the app was on screen: once per revision (it is then remembered as alerted), never for the focus nor a `silent` entry. `null` until one is applied in this process, and again after `stop` or a `null` snapshot (status `rejected`) |
| `onBackgroundSnapshot` | `{dispatcher, handler}`: `PluginUtilities.getCallbackHandle` of the package's dispatcher and of the app's top-level handler, as ints; `{handler: null}` turns it off | `null`. Kept in `SharedPreferences` until the next call; `{handler: null}` removes both, so no engine starts. Dart sends nothing on the web, and throws `ArgumentError` for a handler with no callback handle (a closure, an instance method) |

Dart sets its handler on the app's first call to the package, or first use of
`taps` or `snapshots`. Until then Flutter holds the latest message from Android
on the channel and hands it over when the handler is set; an older one is
dropped, which Android sees as `notImplemented`.

Android → Dart on the same channel: `tap` with `{id, data}` when the user taps
a notification while the app is running. Dart answers with an error while
nothing listens to `taps`. A tap that opens an activity on an engine whose
Dart already called the package (a cached engine) is sent this way too, not
kept for `launchTap`. For that error or `notImplemented`, Android keeps
the tap, and the next `launchTap` returns it. `stop` with `forgetDevice`
forgets that tap, and one Dart refuses after it: the previous user's.

Android → Dart: `snapshot` with the map `lastSnapshot` returns, plus
`silencedOnScreen` where it applies (`lastSnapshot` itself never has it: read
again after a relaunch, it would alert twice), after each
snapshot the service applies to the shade, on the main thread, to every
attached Flutter engine. None while no engine is attached, for a snapshot that
failed, or once `stop` set the status or a sign-out replaced the pair. One that reaches Dart while nothing
listens to `snapshots` is dropped. The service runs in the app's process: no
second Realtime connection. When two reads overlap, the service's and the
watchdog's without it, a snapshot whose read began before that of one already
applied is dropped, for the shade, Dart and the background handler below.

Android → the app's background handler, on MethodChannel
`supabase_realtime_push/background`: `snapshot` with `{handler, snapshot}`
(the app's callback handle, and the map of the `snapshot` call above) after each
snapshot the service applies, while a handler is registered and no plugin
instance is attached to an activity (one detached for a configuration change still is, until its engine goes): the app has no Flutter screen, so
`snapshots` cannot get it. The first one starts
a headless `FlutterEngine`, which runs the dispatcher with
`executeDartCallback` and stays for the life of the process; plugins attach to
it as to any engine. Flutter holds a message that arrives before the
dispatcher sets its handler. The thread that read the snapshot waits, under a
wake lock, until Dart answers or 20 s pass, so a handler that hangs delays the
next read by 20 s at most. An error answer is logged without its message. No
engine starts while no handler is registered.

`data` crosses the channel as a JSON string and is decoded in Dart.

### On the web

The same channel, answered by `SupabaseRealtimePushWeb` (`lib/src/web.dart`).
There is no socket: a browser's push service wakes a service worker,
`web/realtime_push_sw.js`, shipped as a web-only package asset and registered
from `assets/packages/supabase_realtime_push/web/realtime_push_sw.js` (its
scope is that folder; push needs none wider). The plugin hands `device`,
`status`, `start`, `stop`, `launchTap`, `lastError` and `setFocus` to the
worker with `postMessage` and
a `MessageChannel`, and the worker answers `{value}` or `{error}` (a
`PlatformException` with code `<method>_failed`). The worker keeps everything
in IndexedDB (`supabase_realtime_push`, store `kv`): `state` (topic, secret,
status, `supabaseUrl`, `publishableKey`, `snapshotFunction`, `appUrl`, the
page's `document.baseURI`), `memory` (alerted and dismissed revisions),
`launchTap`, `reported` (the last report sent, section 7), `lastError`
(`{reason, at}`) and `focus` (`{client, id}`).

- `device`: the pair, created as in section 1 with `crypto.getRandomValues`.
  `registerParams` says `p_platform: "web"`.
- `start`: also carries `webPushPublicKey`, the VAPID public key (base64url, 65
  bytes starting with `0x04`; Dart throws `ArgumentError` for anything else,
  and when it is missing on the web; Android never receives it). The plugin
  asks for the notification permission first and adds `notifications`, true
  when granted. The worker forgets the last report sent (section 7); when
  refused, it sends the report with `notifications: false` and fails with
  `notification permission not granted` (`start_failed`), changing nothing
  else. Otherwise it stores the configuration with status `running`,
  subscribes with `userVisibleOnly: true` (a subscription made with another
  key is dropped and made again), sends `PushSubscription.toJSON()` to
  `realtime_push_subscribe` (section 7) with the snapshot's headers, and reads
  the snapshot, as a join does.
- The worker handles pushes and the page's calls one at a time, in order, so
  no snapshot lands after a `stop` sent later, nor after a newer one; each
  request to the database gives up after 10 s.
- On `push`, and after `start`: `POST` the snapshot as in section 3. A
  failed read leaves the notifications as they are. On `push` one that failed
  with a network error, the timeout, HTTP 5xx, 408 or 429 is read again, up
  to 3 times, each after 1 to 3 s at random and only while it starts within
  10 s of the push, all inside the push's `waitUntil`; each read queues on
  its own, so a page's call can run between them. `null` closes them all,
  deletes `memory` (as Android forgets it, section 3), unsubscribes (a push
  service that errs there changes nothing), clears the app badge and sets
  `rejected`. Otherwise section 4
  with these differences: notifications are the worker registration's own
  (`getNotifications()`), tag = `id`; an entry without a non-empty string
  `id`, a number `revision` or a string `title`, or with a repeated `id`, is
  skipped, and the first 50 kept; one past `expiresAt` on the browser's clock
  is closed and skipped; an unchanged entry (the same JSON) is left alone;
  `alert` is `revision` above the last alerted and not `silent`, shown with
  `renotify` and without `silent`, otherwise `silent: true`. Fields used:
  `title`, `body`, `time` (`timestamp`), `largeIcon` (`icon`) and `image`,
  both only `https://`, `data`, `actions` and `markRead` (buttons, below);
  the rest of section 3 is ignored. While `Notification.permission` is not
  `granted` (blocked since the subscription, which the browser kept), it
  shows nothing and does the rest as if it had: `memory`, the badge, the
  post below and the report (section 7). Then a
  number `badge` above 0 is `navigator.setAppBadge(badge)`, and anything else
  `navigator.clearAppBadge()`, skipped where the browser has no Badging API;
  a rejection (`NotAllowedError` without the notification permission)
  changes nothing. A close by the user
  (`notificationclose`) or a tap dismisses at the shown revision.
- After each snapshot applied, the worker deletes `lastError` and posts
  `{supabaseRealtimePushSnapshot: {badge, notifications}}` to every window of
  the origin (`clients.matchAll` with `includeUncontrolled`): the map
  `lastSnapshot` returns, of the entries kept above, `badge` a number cut to
  an integer of at least 0 or `null`, `body` a string or `null`, `data` a JSON
  string. The plugin keeps the last one in memory for `lastSnapshot` and sends
  it to Dart as `snapshot`. Closing them all (`stop`, a `null` snapshot) posts
  `null` instead, which clears `lastSnapshot` in every tab and goes to Dart
  as `snapshot` too, which ignores it: until Dart listens, Flutter holds the
  channel's last message, and it must not stay the previous user's snapshot.
  The plugin's own `stop` clears it too. A new tab has none until the next
  snapshot.
- A failed read stores `lastError`: `snapshot failed: HTTP <status>`, with
  PostgREST's `code` in brackets as on Android, or `snapshot failed: <name>`
  of the error (`TypeError` for a network error, `TimeoutError`,
  `SyntaxError` for a 200 that is not JSON, which is not read again). A
  subscription `realtime_push_subscribe` refuses at `start` stores
  `subscribe failed: HTTP <status>`, the call's error too. `lastError` answers
  it, or `null`.
- `setFocus`: `{id}` stores `focus` with the calling window's `Client.id`, and
  closes that notification at once if the window is focused; the last call
  from any window wins. `null`, or a call with no `state`, deletes it. While
  the window with that `client` is focused (`WindowClient.focused`), the
  entry with that `id` is closed and skipped, and its revision remembered as
  alerted (section 4). Unlike Android it is in IndexedDB, since the browser
  stops the worker between pushes; a closed window never matches again.
- On `notificationclick`: `{id, data}`, `data` as a JSON string, is posted to
  the most recently focused window of the origin, which is focused; the plugin
  sends it to Dart as `tap`, and keeps it for `launchTap` when Dart answers
  with an error. With no window, it is stored as `launchTap` and `appUrl` is
  opened.
- Buttons (sections 10 and 11, no Reply): the `actions` items section 11
  keeps, in order, as `{action: "action:<id>", title}`, then
  `{action: "read", title: "Mark as read"}` when `markRead` is `true`, cut to
  `min(3, Notification.maxActions)`, 0 where the browser has no
  `maxActions`: past it "Mark as read" goes first, then the last buttons.
  "Mark as read" and "Not sent" are the plugin's Android strings, picked by
  `navigator.language` (English otherwise). A `notificationclick` with an
  `action` opens and posts to no window: the notification is closed and
  dismissed at its shown revision, then, with `state`'s pair,
  `realtime_push_read` (`p_id`) or `realtime_push_action` (`p_id`,
  `p_action`) as in sections 10 and 11, 10 s. A read's answer changes
  nothing. A button answered anything but `true` (an HTTP error, a network
  error, the timeout, `null`) undoes that dismissal and shows the entry
  again, alerting, with its buttons and "Not sent" as the first line of its
  body, until a snapshot changes or removes it; not once the status is no
  longer `running` or `state` has another topic (a sign-out and the next
  user's `start` while the call was in flight), nor past `expiresAt`.
- `stop`: `forgetDevice` deletes `state`, `memory`, `launchTap`, `reported`,
  `lastError` and `focus`, and posts `{supabaseRealtimePushForget: true}` to
  every window, whose plugin forgets the tap it keeps and one Dart refuses
  after it, as on Android; otherwise the status becomes
  `stopped`. Then it closes every
  notification, clears the app badge and unsubscribes. A push service that
  errs while unsubscribing does not fail the stop: a worker without a running
  `state` shows nothing when woken. A close or tap the browser hands over
  after `forgetDevice` stores nothing, neither a dismissal nor `launchTap`:
  they would be the next user's.
- `requestNotificationPermission` is `Notification.requestPermission()`, and
  `areNotificationsEnabled` is the permission being `granted`. Every other
  call answers `null`, so Dart returns what it does off Android.

## 7. Database

`supabase/realtime_push.sql` creates, in `public`:

| Object | Who calls it | What it does |
|---|---|---|
| `realtime_push_devices` | nobody directly (RLS on, no policies) | `topic`, `user_id`, `secret_hash`, `platform` (`android`, `web` or `ios`), `created_at`, `seen_at`, `session_id` (references `auth.sessions` on delete cascade; null on rows registered before it), `info` and `reported_at` (the latest `realtime_push_report` and its time; null until the phone reports), `subscription` (a web device's push subscription, or an iOS device's `{"token", "env", "bundle"}`; null otherwise, until it subscribes, and once its push service says it is gone), `pushed` (iOS only: notification id to the last revision pushed, section 12). Deleting rows (unregister, the session ended, the user deleted, your own cleanup) sends each deleted Android topic seen in the last 60 days the `changed` signal, and each deleted web or iOS device with a subscription a push (`realtime_push_wake_web`, `realtime_push_wake_apns`), once per statement and never failing the delete: the device reads `null` at once, clears its notifications and stops |
| `realtime_push_register(p_topic, p_secret, p_platform default 'android')` | the app, signed in | Upserts the device for `auth.uid()`, with `session_id` from `auth.jwt()`, set again on every call. `p_platform` is `android`, `web` or `ios` (error `22023` otherwise). A topic owned by another user is refused, and so is a session that already ended (error `23503`). Also deletes the caller's other devices not seen for 60 days (a web or iOS device only once it has no `subscription`: a browser reads only when woken, an iPhone when its app opens), and keeps at most 10 per user: this one and the 9 others seen most recently |
| `realtime_push_subscribe(p_topic, p_secret, p_subscription jsonb)` | the web or iOS device's `start`, `anon` (also `authenticated`) | Checks the pair and that the device is `web`, stores `p_subscription` as the browser gives it and returns `true`, or `null` otherwise. One with a `token` is an iOS device's: section 12. Anything but an object with a string `endpoint` on a browser's push service (`https://` then `fcm.googleapis.com`, `updates.push.services.mozilla.com`, `web.push.apple.com` or `<name>.notify.windows.com`, then `/`: the Edge Function posts to it) and string `keys.p256dh` and `keys.auth`, at most 4 KB, is error `22023`, whatever the pair |
| `realtime_push_web_config` | you, once (RLS on, no policies, revoked from `anon` and `authenticated`) | One row: `url`, the `realtime-push-web` Edge Function's, and `secret`, which it checks |
| `realtime_push_apns_config` | you, once (RLS on, no policies, revoked from `anon` and `authenticated`) | One row: `url`, the `realtime-push-apns` Edge Function's, and `secret`, which it checks |
| `realtime_push_config` | you (RLS on, no policies, revoked from `anon` and `authenticated`) | One row, which the script inserts and running it again keeps: `private_channels` (default `false`), whether the signal and the deleted devices' signal go out on private channels (section 2) |
| `realtime_push_listen`, a policy on `realtime.messages` (not in `public`) | Realtime, at a private join | `for select to anon using (extension = 'broadcast' and (select realtime.topic()) ~ '^push:[A-Za-z0-9_-]{43}$')`: the publishable key may receive on any device topic. No insert policy, so no client may send into one while no other insert policy on `realtime.messages` covers `push:` topics (policies add up: add `(select realtime.topic()) !~ '^push:'` to such a policy); `realtime.send` needs none |
| `realtime_push_wake_web(p_endpoints text[])` | the signal and the device trigger only | `net.http_post(url, {"endpoints": [...]}, headers {"Content-Type": "application/json", "X-Realtime-Push-Secret": secret})`, which `pg_net` sends after commit. No endpoints: nothing. No config row, no `pg_net`, or any error: a warning, never an error |
| `realtime_push_web_gone(p_endpoints text[])` | the Edge Function, `service_role` | Sets `subscription` to null on the web devices with those endpoints. The device stays |
| `realtime_push_wake_apns(p_topics text[], p_deleted jsonb default '[]')` | the signal, the device trigger and `realtime_push_subscribe` only | Like `realtime_push_wake_web`, posting `{"topics": [...], "deleted": [...]}`: the topics of iOS devices, and the subscriptions of deleted ones |
| `realtime_push_apns_take(p_topics text[])` | the Edge Function, `service_role` | For each of those iOS devices with a token, `{"topic", "subscription", "badge", "notifications"}`: the snapshot's `badge`, and its entries to alert for, which it remembers in `pushed` (section 12). A device whose `realtime_push_snapshot_for` fails is left out, with a warning |
| `realtime_push_apns_result(p_gone text[], p_failed jsonb)` | the Edge Function, `service_role` | Sets `subscription` to null on the iOS devices with those tokens, and takes `p_failed`, `[{"topic", "id", "revision"}]`, out of `pushed` where that revision is still the last one |
| `realtime_push_unregister(p_topic)` | the app, signed in | Deletes the caller's own device |
| `realtime_push_snapshot(p_topic, p_secret)` | the service, `anon` (also `authenticated`) | Checks the pair, stamps `seen_at` (at most once a minute), sets `realtime_push.device` to `p_topic` (below), returns `realtime_push_snapshot_for(user)` (an empty snapshot when that is `null`), or `null` for an unknown pair |
| `realtime_push_snapshot_for(p_user)` | the snapshot function only | **Yours to replace** with `create or replace`, which keeps the revokes (a `drop` and `create` gets the default grants, letting `anon` call it with any user id, until this file runs again), and as `security invoker`; running the script again keeps your version. It runs inside `realtime_push_snapshot`, whose `search_path` is empty: give yours its own `set search_path`, or schema-qualify every name. The default reads `realtime_push_notifications`; a row with a `device` only when `realtime_push.device` is that device |
| `realtime_push_check(p_user)` | you, in the SQL editor (`service_role`) | Returns `(id, problem)`, one row for each thing in `realtime_push_snapshot_for(p_user)` that the device would skip or ignore under section 3: the result null or not an object; per entry, a required field missing or of the wrong type, an optional one of the wrong type, an empty or duplicate id, an unknown key, a `largeIcon` or `image` not `https://`, a `lockScreen` other than `"hidden"` or `"redacted"`, a `publicTitle` without a `lockScreen`, a `progress` the device draws no bar for, `data` over about 4 KB, an `actions` item without a non-empty string `id` and `title`, more than 3 buttons counting `reply` and `markRead`; more than 20 entries; `badge` or `more` negative or not a number. `id` is the entry's id, `notifications[n]` without one, null for the snapshot as a whole. No rows: the device shows all of it. It mirrors `parseSnapshot` in `Snapshot.kt`, except a `largeIcon` or `image` host that is a private IP address |
| `realtime_push_reply(p_topic, p_secret, p_id, p_text)` | the service, `anon` (also `authenticated`) | Checks the pair, sets `realtime_push.device`, hands the reply to `realtime_push_reply_for(user, p_id, p_text)` and returns `true`, or `null` for a wrong pair. With the right pair, an empty `p_id` or a blank or null `p_text` is error `22023` |
| `realtime_push_reply_for(p_user, p_id, p_text)` | the reply function only | **Yours to replace**, under the same rules as `realtime_push_snapshot_for`. The default refuses every reply (error `0A000`): the inbox is one-way and never offers the Reply action, and a snapshot of yours that offers it before you replace this shows "Not sent" instead of losing the text. Raise error `RP001` to refuse with a reason the phone shows (section 9) |
| `realtime_push_read(p_topic, p_secret, p_id)` | the service, `anon` (also `authenticated`) | Checks the pair, sets `realtime_push.device`, hands the id to `realtime_push_read_for(user, p_id)` and returns `true`, or `null` for a wrong pair. With the right pair, an empty or null `p_id` is error `22023` |
| `realtime_push_read_for(p_user, p_id)` | the read function only | **Yours to replace**, under the same rules as `realtime_push_snapshot_for`. The default sets `read_at` on the user's unread inbox rows of that key that are due and that the device lists (`device` null or `realtime_push.device`), and another device's rows older than the newest of those with a null `device`, which replaced them there, which signals the devices that list them |
| `realtime_push_action(p_topic, p_secret, p_id, p_action)` | the service, `anon` (also `authenticated`) | Checks the pair, sets `realtime_push.device`, then checks that `realtime_push_snapshot_for(user)` has an entry `p_id` whose `actions` lists `p_action` (error `22023` otherwise), hands them to `realtime_push_action_for(user, p_id, p_action)` and returns `true`, or `null` for a wrong pair |
| `realtime_push_action_for(p_user, p_id, p_action)` | the action function only | **Yours to replace**, under the same rules as `realtime_push_snapshot_for`. The default refuses every action (error `0A000`): the inbox offers no buttons, and a snapshot of yours that offers them before you replace this shows "Not sent". Raise error `RP001` to refuse with a reason the phone shows (section 11) |
| `realtime_push_report(p_topic, p_secret, p_info jsonb)` | the service, `anon` (also `authenticated`) | Checks the pair, stores `p_info` in `info`, without a `timeZone` that is not a string `at time zone` accepts, and the time in `reported_at`, and returns `true`, or `null` for a wrong pair. `p_info` that is not an object, or is over 4 KB, is error `22023`, whatever the pair; a key not below is left out, and the rest stored. Signals nothing |
| `realtime_push_device_health` | admins, `service_role` only (a view; `anon` and `authenticated` are revoked) | Every device: `user_id`, `seen_at`, `info`, `reported_at`, `problem` and `topic` (what `p_device` takes; never the secret). `problem` is `null` when nothing is wrong, or a comma-separated list of `unseen for 2 days` (no snapshot read in 2 days; Android only), `no push subscription` (a web or iOS device without one), `not exempt` (`exempt` false), `notifications off` (`notifications` false) and `channel off` (a `supabase_realtime_push_messages` channel in `mutedChannels`). Values of the wrong type flag nothing and never make it fail |
| `realtime_push_deliveries` | admins, `service_role` (RLS on, no policies, revoked from `anon` and `authenticated`) | One row per device, `id` and `revision` received: `topic` (references `realtime_push_devices.topic` on delete cascade), `user_id`, `id`, `revision` and `delivered_at` (the database's `now()` at the first receipt); primary key `(topic, id, revision)`. Nothing trims it but the cascade |
| `realtime_push_delivered(p_topic, p_secret, p_items jsonb)` | the service, `anon` (also `authenticated`) | Checks the pair, sets `realtime_push.device`, inserts a `realtime_push_deliveries` row for each item of `p_items`, `[{"id": "...", "revision": 1017}]`, that `realtime_push_snapshot_for(user)` lists now at that `id` and `revision`, unless the row is there already, and returns `true`, or `null` for a wrong pair. Any other item, one without an `id` or a whole-number `revision` included, is skipped. `p_items` that is not an array, has more than 50 items or is over 64 KB is error `22023`, whatever the pair. Signals nothing |
| `realtime_push_signal(p_users uuid[], p_devices text[] default null)` | your triggers, `service_role` | `realtime.send('{}', 'changed', 'push:' \|\| topic, private_channels)` (from `realtime_push_config`, `false` without its row) to every Android device of those users, and to those of the `p_devices` topics, seen in the last 60 days (a device that comes back reads the snapshot when it joins), and `realtime_push_wake_web` with the endpoints of all those web devices with a subscription, seen or not: a browser reads the snapshot only when woken; and `realtime_push_wake_apns` with the topics of the iOS devices with a token, seen or not. Each part fails apart from the others, and errors become warnings: a push must never fail the write that caused it |
| `realtime_push_signal_due()` | a `pg_cron` job every minute (`select cron.schedule('realtime-push-due', '* * * * *', 'select public.realtime_push_signal_due()')`), `service_role` | `realtime_push_signal` to the users with unread inbox rows whose `send_at` fell since its last run (in the last minute on its first run), or for a row with a `device`, to that device only. So a late or skipped run is made up by the next one; a row whose transaction commits after its `send_at`, once a run has covered that time, is not. The script does not need `pg_cron`: without the job, those rows show at the phone's next periodic check (section 5), and in a browser at its next push |
| `realtime_push_due` | `realtime_push_signal_due` only (RLS on, no policies, revoked from `anon` and `authenticated`) | One row: `signalled_until`, where the last run of `realtime_push_signal_due` stopped |
| `realtime_push_notifications` | the user reads own rows once due (RLS: `send_at` null or past); writes go through the functions below | A ready-made inbox. `device` (references `realtime_push_devices.topic` on delete cascade) is the one device a row is for, null for every device of the user. Any insert or update, and any delete of an unread row that is due and has not expired, signals the owners, once per statement; a row with a `device`, that device only. So does deleting a due row, read or expired, while an older unread row of its key that has not expired, and that the row's device lists, is left, since it may have hidden that row, which comes back. The README's trim keeps those, so trimming read or expired rows wakes nobody, and neither does inserting or deleting rows whose `send_at` is still ahead |
| `realtime_push_send(p_user, p_key, p_title, p_body default '', p_data default '{}', p_silent default false, p_expires_at default null, p_send_at default null, p_device default null)` | your backend, `service_role` | Inserts an inbox row and returns its id; a null body, data or silent takes its default, a null `p_expires_at` never expires, a null `p_send_at` is due now, a null `p_device` is every device of the user. A `p_device` that is not the topic of one of `p_user`'s devices is error `22023`. Same `p_key` = same notification |
| `realtime_push_send_many(p_users uuid[], p_key, p_title, p_body default '', p_data default '{}', p_silent default false, p_expires_at default null, p_send_at default null, p_device default null)` | your backend, `service_role` | `realtime_push_send` to every listed user in one `insert ... select`, so the trigger runs once and signals each device once; returns the row ids. A user listed twice gets one row; a null user, and a null or empty `p_users`, add nothing. A `p_device` must be a device of every listed user (error `22023`), so it takes one user. Every signal leaves at commit: keeping under Realtime's messages per second (README "Limits") is the caller's job, by sending in chunks, each its own transaction and, with `p_send_at`, due a minute or more after the last: `realtime_push_signal_due()` signals everything due since its last run at one commit |
| `realtime_push_mark_read(p_key)` | the app, signed in | Sets `read_at` on the caller's unread rows of that key that are due |
| `realtime_push_mark_all_read()` | the app, signed in | Sets `read_at` on all the caller's unread rows that are due, in one statement, so one signal |
| `realtime_push_send_test(p_title default 'Test notification', p_body default '')` | the app, signed in | Deletes the caller's rows of key `realtime_push:test`, then `realtime_push_send(auth.uid(), 'realtime_push:test', p_title, p_body)` and returns its id: one test notification at most, and only to the caller. Within 10 s of the caller's last test it does nothing and returns `null`, which caps how fast a signed-in user can make signals |

The default snapshot reads only rows that are due (`send_at` null or past):
until then a row is as if not sent, and an older row of its key stays. It
has one notification per `key`: its newest row that is due, if unread, with
`revision` = that row's id, `time` = the later of its `created_at` and
`send_at`, and `expiresAt` = its `expires_at` (null without one or for
`'infinity'`; `'-infinity'` has expired). Newest is by id, so `revision`
only grows: a row of the same key sent while a scheduled one waits replaces
it for good, even once read. A key whose newest due row was read or has
expired is left out, and a row that expires before it is due is never
shown. An older row of an expired key does not come back; one of a read key
only as below. Newest first, at most 20; `badge` counts the unread rows that
are due, have not expired and are not left out as below, of the keys left,
except a scheduled row that a newer row of its key replaced while it waited:
it was never shown. It sets
`markRead` and never sets `reply`, `actions`, `channel`, `largeIcon`, `image`
or `lockScreen`, and translates nothing.

A row with a `device` is in that device's snapshot only, and in no other
device's: for every other device it is as if it did not exist. So on its
device it replaces an older row of its key, as any newer row does, and only
that device's badge counts it. "Mark as read" from a device
(`realtime_push_read_for`) reads only the rows that device lists, and the
rows of other devices that a row for every device read with them replaced,
so they do not come back there; the app's
`realtime_push_mark_read` and `realtime_push_mark_all_read` read the key on
every device.

Every function a device calls with its pair (`realtime_push_snapshot`,
`realtime_push_reply`, `realtime_push_read`, `realtime_push_action`) first
runs `set_config('realtime_push.device', p_topic, true)`: until the
transaction ends, `current_setting('realtime_push.device', true)` is the topic
of the device asking, and its row in `realtime_push_devices` has what it
reported, such as `info ->> 'locale'` or `info ->> 'timeZone'`. A
`realtime_push_snapshot_for` of yours may read it; one that does not works as
before. `anon` and `authenticated` cannot call the `*_for` functions, so no
client can set it for them. `realtime_push_check` does not set it: run
`select set_config('realtime_push.device', '<topic>', true)` in the same
transaction first to check one device's snapshot.

Precisely: an unread row is left out for good once a newer row of its key
was read before the row was due. The read functions read every due row of
the key, so the only older rows a read leaves unread are those not due yet
and one whose transaction was still open at the read and committed after it.
The read could not see that one, so it is listed and counted once committed,
at its lower `revision`: a phone that showed the newer one does not ring for
it, and leaves it out of the shade if the user swiped, tapped or marked that
one read there (section 4).

The `realtime-push-web` Edge Function
(`supabase/functions/realtime-push-web/index.ts`, deployed with
`--no-verify-jwt`) takes that `POST`. A `X-Realtime-Push-Secret` other than
its `REALTIME_PUSH_SECRET` gets 403 and sends nothing; a body without an
`endpoints` array gets 400. Each `https://` endpoint gets an empty `POST`
with `TTL: 2419200`, `Topic: changed`, `Urgency: high` and
`Authorization: vapid t=<JWT>, k=<VAPID_PUBLIC_KEY>` (RFC 8292: ES256, `aud`
the endpoint's origin, `exp` 12 hours ahead, `sub` `VAPID_SUBJECT`), signed
with Web Crypto, all at once. A push service that has not answered in 10 s
is given up on, as a failed push. The endpoints answered 404 or 410 go, in one
call, to `realtime_push_web_gone` with `SUPABASE_SERVICE_ROLE_KEY` in
`apikey` (and as the bearer when it is a JWT). It answers 204.

`secret_hash` is `sha256()` of the secret's UTF-8 bytes, built into Postgres
11 and later, so no extension is needed.

The device's report, `p_info`, holds settings, versions, the language and the
time zone only, never notification content or anything that names the phone or
its user:

```json
{
  "exempt": false,
  "notifications": true,
  "mutedChannels": ["supabase_realtime_push_connection"],
  "foregroundService": true,
  "sdk": 35,
  "appVersion": "1.4.0",
  "locale": "pt-BR",
  "timeZone": "America/Recife"
}
```

`exempt` is the battery-optimization exemption, `notifications`
`areNotificationsEnabled()` of `NotificationManagerCompat`, `mutedChannels`
the ids of the app's channels set to `IMPORTANCE_NONE` (all of them, the
app's own included; empty before Android 8), `foregroundService` the `start`
option, `sdk` `Build.VERSION.SDK_INT`, `appVersion` the package's
`versionName` (left out when it has none), `locale`
`Locale.getDefault().toLanguageTag()` and `timeZone` `TimeZone.getDefault().id`
(an IANA name). A browser's service worker (section 6) sends `notifications`
(the permission granted; on a push, `Notification.permission`, granted where
the worker has no `Notification`), `locale` `navigator.language` and
`timeZone` `Intl.DateTimeFormat().resolvedOptions().timeZone` only, after each
snapshot it applies and at a `start` refused the permission, with the same
rules, keeping the last one sent in IndexedDB as `reported`, which
`forgetDevice` deletes. `POST
<supabaseUrl>/rest/v1/rpc/realtime_push_report`, the snapshot's headers, body
`{"p_topic": "...", "p_secret": "...", "p_info": {...}}`, with the snapshot's
10 s timeout. The service checks it after every snapshot it applies, the
watchdog's included, and sends it only when it differs from the last one sent,
kept in the app's `SharedPreferences`; `start` clears that, so the first
snapshot after it always sends. So a new language reaches the database
after the first snapshot that follows the change: the next signal, or the
watchdog. A network error, HTTP 5xx, 408 or 429 tries
again after the next snapshot. Any other HTTP answer counts as sent: a failure
is logged once and tried again only when something changes or `start` runs. It
never changes the shade or `lastError`.

With `deliveryReceipts` (section 6), after applying a snapshot, the Android
service sends one delivery receipt for
the entries it posted at a revision new to the phone, alerting or silent:
those whose `revision` is above the one it remembers as alerted for that id
(section 4). Not a quiet update of the same revision, a repost after a reboot
or a cleared shade, an entry kept out while the app is on screen (section 4), nor
a post Android refused. `POST <supabaseUrl>/rest/v1/rpc/realtime_push_delivered`,
the snapshot's headers, body
`{"p_topic": "...", "p_secret": "...", "p_items": [{"id": "...", "revision": 1017}]}`,
one per snapshot that posted something, with the snapshot's 10 s timeout.
Never retried: a failure is only logged, and a lost receipt is a missing row.
It is sent whatever the user's notification settings, which device health
reports. Without `deliveryReceipts` it sends none, and neither does the
browser.

## 8. Self-hosted Realtime

Every device holds one connection while its screen is on, while another app
keeps its processor awake, or while it is plugged in with
`keepAliveWhileCharging` (§5: once the processor sleeps the socket drops and
the service waits for the screen to reconnect), and an open app's own Supabase
client holds another. Realtime refuses new connections past the tenant's
`max_concurrent_users` with `429 Too many connected users`. After three
refusals in a row the device waits 5 minutes between tries and reads the
snapshot meanwhile, so its notifications arrive late, and `lastError()`
reports the refusal.

- Supabase Cloud: the plan's quota (200 Free, 500 Pro, then billed per peak).
- Self-hosted: `TENANT_MAX_CONCURRENT_USERS`, **200 by default**. With
  `SEED_SELF_HOST=true` the tenant is recreated on every boot from that
  variable, so set it in the Realtime container's environment.
- Every `realtime.send` counts against the tenant's events per second
  (`TENANT_MAX_EVENTS_PER_SECOND`, **100 by default** when self-hosted). A
  signal to many users at once, such as an announcement to the whole fleet,
  goes past it, and Realtime then drops broadcasts for a while. Raise it before
  fleet-wide sends, or spread them out.

## 9. Replying from the notification

A notification with `"reply": true` gets a Reply action with a text field
(Android `RemoteInput`), as in chat apps; the app is not opened. On Android 12+
the action asks to unlock a locked phone first: whoever holds it must not reply
as its owner. With `actions` or `markRead` too, Reply comes first of at most 3
actions (section 11).

What the user types is sent at once, off the main thread:

`POST <supabaseUrl>/rest/v1/rpc/realtime_push_reply`, the snapshot's headers
(`apikey`, `Content-Profile: public`), body
`{"p_topic": "...", "p_secret": "...", "p_id": "<the notification's id>", "p_text": "..."}`.

The same rules as the snapshot apply: the device's pair is the only
credential, never the user's session, and the key goes in `apikey` only. The
function name is fixed; what a reply does is up to `realtime_push_reply_for`
(section 7).

- **Sent**: the server answered `true`. The notification is removed and counts
  as dismissed at its shown revision, like a tap: the user has read it, and
  the next snapshot would otherwise put it back. It comes back when its
  revision grows, so a reply handler that bumps the revision without clearing
  the notification makes the user's own reply alert.
- **Not sent**: anything else, an HTTP error, a timeout (`replyTimeout`
  from `start`, 5 s unless set, at most 7 s: the shade sends a Reply as a
  foreground broadcast, which Android calls not responding past 10 s, and the
  repost needs some of them), or `null` (the pair is not registered). The
  notification is posted again, alerting, with "Not sent" in its header (or
  "Not sent: <reason>" when `realtime_push_reply_for` raised error `RP001`:
  the reason is its message, trimmed, from the first KB of PostgREST's error
  body; any other error's message is never shown, as it may name the app's
  tables, and none is logged), its launcher badge number, the typed text under it
  (`setRemoteInputHistory`) and the Reply action, so the user can try again,
  plus its buttons (section 11) and "Mark as read" if it had them.
  Its `lockScreen` and `publicTitle` stay: a hidden or redacted notification
  is reposted the same way. So is its `expiresAt`: the Reply intent keeps it on
  the phone's clock, and the repost times out when the original would have.
  One that expired while the reply was in flight is removed, not reposted.
  Its `largeIcon` and `image` pictures, `progress` and `ongoing` stay too.
  This stays until the snapshot changes or removes that notification, or it
  expires; a change a snapshot made while the reply was in flight, a newer
  revision or a quiet update of the same one, comes back with the next
  snapshot. Android
  cannot put the text back in the field. Nothing is retried on its
  own. A timeout can come after the server took the reply, so retrying can
  send it twice: the request carries no id of its own for the reply, so
  `realtime_push_reply_for` should tolerate the same text arriving again.
- After `stop` (or a `rejected` status), a reply still in flight posts
  nothing: the shade was cleared for a reason.
- The Reply intent must be mutable for Android to add the typed text, so any
  app with notification access could change what it carries (the title,
  body and `lockScreen` of the repost, the id); its extras are sealed with an
  HMAC keyed by a per-install secret, which `stop(forgetDevice: true)` replaces, and a reply whose extras were added to or changed is
  ignored (`reply intent not ours` in the log). The tap, swipe and "Mark as
  read" intents carry that secret as is: once it is replaced, a previous
  user's intent kept past its notification (a copy on a watch) does nothing.

"Reply", "Not sent" and "Not sent: %1$s" are the Android string resources
`supabase_realtime_push_reply`, `supabase_realtime_push_reply_failed` and
`supabase_realtime_push_reply_refused`. The
plugin ships them in English, Portuguese, Spanish, French, German and Italian
(`values`, `values-pt`, `values-es`, `values-fr`, `values-de`, `values-it`).
So are what `start` uses for a `null` `channelName`, `connectedTitle` and
`connectedText`: `supabase_realtime_push_channel`,
`supabase_realtime_push_connected_title` and
`supabase_realtime_push_connected_text`, read each time the channel or the
notification is created. The app overrides them, or adds another language, by
defining the same names in its own `res/values-<language>/strings.xml`; its
resources win over the plugin's. They follow the phone's language, also with
the app closed.

## 10. Marking as read from the notification

A notification with `"markRead": true` gets a "Mark as read" action. Tapping
it does not open the app and, unlike Reply, does not ask to unlock the phone.

1. The notification is removed at once and counts as dismissed at its shown
   revision, exactly like a swipe (section 4).
2. Then, off the main thread:
   `POST <supabaseUrl>/rest/v1/rpc/realtime_push_read`, the snapshot's headers
   (`apikey`, `Content-Profile: public`), body
   `{"p_topic": "...", "p_secret": "...", "p_id": "<the notification's id>"}`,
   under the same rules as a reply (section 9), with a 10 s timeout. What it
   does is up to `realtime_push_read_for` (section 7); the default marks the
   inbox rows read, so the notification leaves the user's other devices too.

Anything but `true` (an HTTP error, a timeout, `null` for an unregistered
pair) is only logged and never retried: the notification stays dismissed on
this device, as after a swipe, and the other devices keep it.

"Mark as read" is the Android string resource
`supabase_realtime_push_mark_read`, shipped in the same languages as the
Reply strings and overridden the same way.

## 11. Action buttons from the notification

A notification with `actions` gets one button for each, labelled with its
`title`: Approve and Decline on a leave request, Confirm on a pickup. The
titles come from the snapshot, so the server picks their language. The app is
not opened. As for Reply, on Android 12+ a button asks to unlock a locked
phone first: whoever holds it must not approve anything.

Android shows at most 3 actions on a notification. Reply comes first, then the
buttons in the snapshot's order, then "Mark as read" (section 10). Past 3,
"Mark as read" is left out first, then the last buttons. Mark as read is not
one of `actions` and keeps its own function.

A tap sends, off the main thread:

`POST <supabaseUrl>/rest/v1/rpc/realtime_push_action`, the snapshot's headers
(`apikey`, `Content-Profile: public`), body
`{"p_topic": "...", "p_secret": "...", "p_id": "<the notification's id>", "p_action": "<the button's id>"}`,
under the same rules as a reply (section 9), with a 10 s timeout.

`p_id` and `p_action` come from the phone, so the function hands them to
`realtime_push_action_for` (section 7) only when `realtime_push_snapshot_for`,
called then, returns an entry with that `id` whose `actions` lists that `id`.
Anything else is error `22023`: a button whose request was decided elsewhere,
and left the snapshot, fails. `realtime_push_action_for` still checks what the
action needs, such as the request still being pending.

The outcome works like a reply's (section 9):

- **Sent**: the server answered `true`. The notification is removed and
  counts as dismissed at its shown revision.
- **Not sent**: anything else, an HTTP error, a timeout (10 s), or `null`. The
  notification is posted again, alerting, with "Not sent" in its header (the
  string resource of a failed reply, `supabase_realtime_push_reply_failed`, or
  with the reason of an error `RP001` from `realtime_push_action_for`, as in
  section 9)
  and every field it had, its buttons, Reply and "Mark as read" included, so
  the user can try again. Nothing is retried on its own. A timeout can come
  after the server took the action, so trying again can send it twice.
- After `stop` (or a `rejected` status), a tap still in flight posts nothing.
- Each button's `PendingIntent` is its own: the action's id is in the intent
  data, next to the notification's id. The intent is immutable, goes to the
  Reply receiver and is sealed like the Reply intent (section 9), so a button
  whose extras were changed is ignored (`reply intent not ours` in the log).
  A failed call logs `action not sent:` and the status.

## 12. iOS

An iPhone holds no socket: iOS suspends an app soon after it leaves the
screen. It gets pushes from Apple's service, APNs, and shows one without
running the app, so the server builds the alert and its content passes through
Apple. Not yet checked on a device.

**Registering.** `registerParams` says `p_platform: "ios"`. `start` keeps its
configuration, reads the snapshot and asks iOS for the push token, and every
launch and every return to the screen while the status is `running` does the
last two again. The token goes to
`realtime_push_subscribe` as `{"token": "<hex, lower case>", "env": "sandbox" |
"production", "bundle": "<bundle id>"}`, `env` from the `aps-environment` of
the app's embedded provisioning profile, `production` without one (the App
Store and TestFlight). Another shape is error `22023`; no token length is
assumed. The function clears that token from every other device (a user who
signed out offline on the same phone), and wakes the device when its
subscription changed, so it gets what is unread. A `start` while the status is
not `running` adds `"restart": true` until a call succeeds: the function does
not store it, empties `pushed` and wakes the device, since `stop` cleared the
phone. A call that fails with a network error, 408, 429 or 5xx is tried again
after 5, 30 and 120 s.

**Sending.** `realtime_push_signal` posts the topics to the
`realtime-push-apns` Edge Function
(`supabase/functions/realtime-push-apns/index.ts`, deployed with
`--no-verify-jwt`), which checks the secret as `realtime-push-web` does, then
calls `realtime_push_apns_take`. An entry is new when its `revision` is above
the one in the device's `pushed`, and the take remembers it there, under a
lock, before it is sent: each revision alerts once. Of the snapshot it takes
what a phone keeps (section 3): valid entries, the first of each `id`, of the
first 50, not past `expiresAt`, and also one whose `data` is over 4 KB, which
goes without it. An id that left the snapshot stays remembered, at most 200 of
them (section 4).

| Entry | APNs |
|---|---|
| `id` | `apns-collapse-id`, as the base64url of its SHA-256 (Apple takes 64 bytes): a newer push of the id replaces it in place |
| `title`, `body` | `aps.alert` |
| `lockScreen` other than `null` | `aps.alert` is only `publicTitle`, "New notification" without one, and neither `group` nor `data` is sent |
| `silent` | `"interruption-level": "passive"` and no sound; otherwise `"sound": "default"` |
| `reply`, `markRead` | `aps.category`: `supabase_realtime_push.reply`, `.read` or `.reply.read` |
| `group` | `aps.thread-id` |
| `expiresAt` | `apns-expiration`, in seconds: Apple stops trying to deliver it |
| `data` | `supabase_realtime_push`: `{"id", "data"}`, or `{"id", "locked": true}` with `lockScreen` |

`aps.badge` is the snapshot's `badge` when it is a number. Alerts go one after
the other for each device, the newest last, at `apns-priority: 10`, and with
`content-available: 1`, to wake the app too. Past Apple's 4096 bytes, `data`
is left out, then the end of the text cut. A device with nothing new, and a
deleted one, gets a background push (`apns-push-type: background`, priority 5,
`{"aps": {"content-available": 1}, "supabase_realtime_push": {}}`).

The provider token is an ES256 JWT, `{"alg", "kid": APNS_KEY_ID}` and
`{"iss": APNS_TEAM_ID, "iat"}`, signed with `APNS_PRIVATE_KEY`, kept between
calls. `iat` is the last full half hour: Apple refuses a token over an hour old
and answers 429 to one that changes more often than every 20 minutes. It is
signed before the take, so a bad key loses nothing. A token answered 410 or
`BadDeviceToken` is gone; what Apple did not take, or did not answer for in
10 s, goes back with `realtime_push_apns_result` and out with the device's next
signal.

**On the phone.** The app's `AppDelegate` calls
`SupabaseRealtimePushPlugin.attach(to: self)` as it launches; without it
`start` fails with `start_failed`. It makes `FlutterAppDelegate` the
notification center's delegate and adds the package to those it hands
callbacks to, so a push or a button that starts the app in the background, with
no Flutter engine, is still handled. A push without the
`supabase_realtime_push` key is left to the app's other plugins.

- The pair is in the Keychain (`AfterFirstUnlockThisDeviceOnly`: readable in
  the background, never backed up or moved to another phone), the rest in user
  defaults of its own. The Keychain outlives the app: a pair without the mark
  `device` leaves in the defaults is an uninstalled app's, deleted once the
  phone is unlocked.
- A push that wakes the app, a launch, a return to the screen and `start` read
  the snapshot as in section 3. The phone posts nothing from it: it removes the package's
  notifications it no longer lists and those past `expiresAt`, by the phone's
  clock, sets the app's badge when `badge` is a number (before iOS 16, `-1` for
  0, which would clear every notification of the app), and sends `snapshot`
  to Dart. One that arrived after the read began is left. `null` removes them
  all and sets `rejected`.
- It sends the report of section 7 after each snapshot, when it changed:
  `notifications`, `appVersion`, `locale` and `timeZone` only.
- `setFocus`: while the app is on screen, that id is removed, and one that
  arrives is not shown, nor later.
- Reply and "Mark as read" work as in sections 9 and 10, in the same
  languages; Reply asks to unlock. A reply not sent posts the notification
  again with "Not sent", and the reason of an `RP001`, as its subtitle and the
  typed text under its body, the text only without `lockScreen`.
- A tap sends `tap` as on Android, or waits for `launchTap`: before Dart's
  first call, or when Dart refuses it.
- `stop` removes the notifications, clears the badge and calls
  `unregisterForRemoteNotifications`: a server that still has the token (signed
  out offline) shows nothing. An answer to a read made before it is dropped.
  Where `start` never ran it does none of this: the app's pushes and badge are
  another provider's.
- `lastError` also has `APNs registration failed: <domain> <code>` and
  `subscribe failed: HTTP <status>`. A network error is `URLError <code>`.
- Android's own calls answer `null`, so Dart returns what it does off Android.
