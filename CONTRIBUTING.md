# Contributing

Thanks for helping. Issues and PRs are welcome; a short report beats none.

A small fix you make yourself (a bug, a typo, a missing test) doesn't need an
issue first: open the pull request directly and describe the problem in it. A
new feature or a change to the public API starts with an issue, so we can agree
on the approach before you spend the time. Questions go to
[Discussions](https://github.com/Franklyn-R-Silva/supabase_realtime_push/discussions/categories/q-a).

## Layout

| Path | What |
|---|---|
| `lib/` | The Dart API apps call |
| `android/` | The native service: Realtime client, snapshot fetch, notifications |
| `web/realtime_push_sw.js` | The web side's service worker, a web-only package asset |
| `supabase/` | The SQL your project runs (tables and functions the service talks to), and the Edge Function that wakes browsers |
| `doc/contract.md` | How the three talk to each other. Change it in the same PR as the code |
| `example/` | A small app that registers the device and starts the service |
| `tool/loadtest/` | The load test: thousands of simulated devices in k6, run by hand before a release that changes the socket, the signal or the SQL ([its README](tool/loadtest/README.md)). Not in the package |

## Before you open a PR

```bash
flutter pub get
dart format --output=none --set-exit-if-changed .
flutter analyze --fatal-infos
flutter test
flutter test --platform chrome test/web_test.dart  # needs Chrome
# Kotlin unit tests (from example/android, after `flutter build apk --config-only` in example/)
./gradlew :supabase_realtime_push:testDebugUnitTest
# SQL tests on a throwaway Postgres (needs Docker)
tool/test_sql.sh
# Edge Function, service worker and load test frame tests (needs Deno, or Docker as below)
tar -c --exclude=tool/loadtest/out supabase/functions web tool/loadtest | docker run -i --rm denoland/deno:2.5.6 \
  sh -c 'mkdir /w && tar -x -C /w && cd /w && deno test --allow-env supabase/functions/ web/ tool/loadtest/'
```

CI runs the same checks on every PR.

## Tests

Every change in behaviour comes with a test that fails without it: Dart in
`test/`, Kotlin in `android/src/test/`, SQL in `supabase/test/`. A bug fix
starts with the test that shows the bug.

## End-to-end test

[`e2e.yaml`](.github/workflows/e2e.yaml) checks the whole path on an Android 14
emulator against a local Supabase, from the Supabase CLI's latest release. It
runs every night, from Actions > e2e > Run workflow, and on PRs that change it
or `example/integration_test/`. It takes about 10 minutes and is not a required
check: a red run is a reason to look, not a blocked merge.

[`example/integration_test/e2e.sh`](example/integration_test/e2e.sh) runs
`realtime_push.sql`, creates a user through the Auth admin API and starts
`e2e_test.dart` in the example app, which signs in, registers the device and
calls `start` against `http://10.0.2.2:54321`. Each check reads
`adb shell dumpsys notification --noredact`, where a notification is tagged with
its snapshot id, and is a row of the job summary: PASS with how long it took,
or FAIL. A failed check does not stop the ones after it. With the test
running, it checks that:

- a `realtime_push_send` from `psql`, sent once the service has joined, shows
  and reaches Dart with the title, body and data SQL wrote; marked read, it
  leaves the shade; both again with the app in the background;
- `p_expires_at` 30 s ahead: shown, still there 12 s later, then gone at
  expiry with no send;
- `p_send_at` 30 s ahead: not shown before, shown after
  `realtime_push_signal_due()`;
- `realtime_push_send_many`: shown;
- `group` and `lockScreen`, with a `realtime_push_snapshot_for` that merges
  each entry's `data.e2e` into it: two entries of a group share its key and
  get a summary, `"hidden"` is visibility `SECRET` and `"redacted"` has a
  public version;
- `lastError()`, which the test prints to logcat: with the snapshot function
  renamed for a moment, it says why the snapshot failed, and it is null again
  after one that works.

Then the test ends; flutter test force stops the app and, with
`--no-uninstall`, keeps it. Without a Flutter engine:

- force stopped, nothing shows until the app opens, then it does;
- `am crash`, with the send's signal held back as a dead socket would lose
  it: the service's restart reads it;
- `adb install -r` of the same APK, then a send: shown;
- `adb reboot`, then a send: shown without opening the app;
- Doze (`dumpsys deviceidle force-idle`, screen off, on battery): shown. The
  socket brings it within seconds: Doze leaves a foreground service its
  network, and the emulator never suspends its CPU. The watch's delay in Doze
  is not measured; it needs a phone;
- deleting the device row: status `rejected`.

Last, without the app, with `private_channels` on:
[`private_join.ts`](example/integration_test/private_join.ts), in Deno's
Docker image, joins a device's topic as a private channel, as
`start(privateChannel: true)` does, and gets `realtime_push_signal`'s signal;
a topic one character short, which the `realtime_push_listen` policy does not
allow, is refused.

Those are emulator numbers, not a phone's. `image` is not covered: the emulator
would have to trust an https server's certificate. The table in
[Before a release](#before-a-release) is still for real phones.

To run it yourself, with Docker, the Supabase CLI and one Android 13+ emulator
on `adb`, from the repository root:

```bash
supabase init   # once; do not commit the config it writes under supabase/
supabase start
example/integration_test/e2e.sh
```

The workflow's `web` job checks the web path in headless Google Chrome,
driven by Playwright, against a local Supabase of its own. Chrome, because
Chromium builds lack the keys of Google's push service; with a profile of its
own, because in an incognito-like context subscribing is refused.
[`example/integration_test/web_e2e.sh`](example/integration_test/web_e2e.sh)
makes a VAPID key pair, serves the realtime-push-web Edge Function with
`supabase functions serve`, points `realtime_push_web_config` at it through
`pg_net`, and builds
[`web_e2e.dart`](example/integration_test/web_e2e.dart) as a web app that
signs in, registers the browser and calls `start`.
[`web_e2e.mjs`](example/integration_test/web_e2e.mjs) opens it with the
notification permission granted and reads the worker's notifications with
`getNotifications()`. It checks that:

- `start` subscribes the browser to Google's push service;
- a `realtime_push_send` from `psql` shows the notification, through the
  function and the push service;
- deleting its row removes it.

To run it yourself, with Docker, the Supabase CLI, Flutter, Node, Python 3 and
Google Chrome, from the repository root, after `supabase start`:

```bash
example/integration_test/web_e2e.sh
```

## Changelog

A change an app or its database would notice adds a bullet to `CHANGELOG.md`,
flat under `## x.y.z - Unreleased`, so open PRs don't conflict. The release PR
sorts that version's bullets under these subheadings, in this order, leaving
out empty ones:

- `### Breaking changes`: what makes an existing app or database fail or
  behave differently after upgrading. Each bullet says what to do.
- `### Security`
- `### New features`
- `### Fixes`
- `### Documentation`

They are the category names in [`release.yml`](.github/release.yml), which
groups the PR list of each GitHub Release by label; rename both together. A
bullet that needs `realtime_push.sql` run again stays in its category and says
"Run the script again to get it."

## Before a release

The service's lifecycle runs only on a real Android, so check it by hand on
the example app, against a real project, before tagging:

| Check | Android 8 | 12 | 14 | 15+ |
|---|---|---|---|---|
| Send arrives with the app closed, screen on (exempt, then not exempt) | | | | |
| Screen off, `adb shell dumpsys deviceidle force-idle`: arrives at the next watch | | | | |
| Reboot, then send: arrives without opening the app | | | | |
| Install an update (`flutter install`), then send | | | | |
| Airplane mode on, send, airplane mode off: arrives | | | | |
| Swipe away, then send the same revision: stays away | | | | |
| Tap: the app gets `{id, data}`; reopen from recents: no second tap | | | | |
| `realtime_push_unregister` from SQL: the shade clears, status `rejected` | | | | |
| Sign out: the shade clears, status `stopped` | | | | |

## Measuring delivery time

README "Battery" gives delivery times as estimates. To measure one mode, split
each delivery into three legs, so a slow result points at the slow layer:

1. commit → the `changed` signal reaches the service (Realtime);
2. signal → snapshot response (PostgREST and `realtime_push_snapshot_for`);
3. response → notification posted (`Shade.apply`, picture downloads
   included).

For each signal whose snapshot it applies, the service logs legs 2 and 3,
measured with `SystemClock.elapsedRealtime()`, next to the `shade:` line:

```text
D SupabaseRealtimePush: shade: 1 posted, 0 removed
D SupabaseRealtimePush: timing signal→response=184ms response→posted=12ms
```

Leg 1 crosses two clocks. Send from `psql`, taking the database's clock right
after the commit (each `-c` is its own transaction), 50 times, 10 to 30 s
apart at random, with the device's log running
(`adb logcat -v epoch -s SupabaseRealtimePush > device.log`):

```bash
for n in $(seq 50); do
  psql "$DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 \
    -c "select realtime_push_send('$USER_ID', 'timing', 'Timing $n')" \
    -c "select (extract(epoch from clock_timestamp()) * 1000)::bigint" | tail -n 1 >> commits.txt
  sleep $((RANDOM % 21 + 10))
done
```

Before and after the run, measure the device clock's offset from the
computer's; its error is half the round trip, and is reported with it:

```bash
a=$(date +%s%N); d=$(adb shell date +%s%N | tr -d '\r'); b=$(date +%s%N)
echo "offset=$(( (d - (a + b) / 2) / 1000000 ))ms error=$(( (b - a) / 2000000 ))ms"
```

For each commit, the total is the time of the first `shade: 1 posted` line
after it, minus the offset, minus the commit's time; leg 1 is the total minus
the two legs of the `timing` line right after that `shade:` line. No `timing`
line there means no signal's read posted it: a join, the watch or a retry
after a failed read did, and only the total counts. `clock_timestamp()` reads the database's clock: the computer's own
with a local stack; a hosted project adds both machines' NTP error.

Run each row on one real phone and on the emulator, labelled apart: emulator
numbers are not a phone's. Report p50, p95 and max of each leg and of the
total, with the phone, its Android version and the date.

| App | Screen | Mode |
|---|---|---|
| open | on | default |
| closed | on | exempt; not exempt; `foregroundService: false` |
| closed | off for 10 min | exempt; not exempt |
| closed | forced idle (`adb shell dumpsys deviceidle force-idle`) | exempt |

## Releasing

1. In one PR, titled `chore: release x.y.z`, set `version:` in `pubspec.yaml`,
   date the top `CHANGELOG.md` section (`## x.y.z - YYYY-MM-DD`), sort its
   bullets into the [categories](#changelog), and update the README's `supabase_realtime_push: ^x.y.z` and the tag in
   `https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/vx.y.z/supabase/realtime_push.sql`
   (README "1. Database" and `example/README.md`) and in the Edge Function's
   URL (README "Web").
   `flutter pub publish --dry-run` must report 0 warnings.
2. Merge it, then tag the merge commit and push the tag:

   ```sh
   git tag -a vx.y.z -m "x.y.z" <merge sha>
   git push origin vx.y.z
   ```

3. The tag runs [`release.yaml`](.github/workflows/release.yaml): analyze and
   the Dart tests, the Kotlin tests and lint
   ([`android.yaml`](.github/workflows/android.yaml)), the SQL tests
   ([`sql.yaml`](.github/workflows/sql.yaml)), and a check that the tag matches
   `pubspec.yaml` and that step 1's README line and dated CHANGELOG heading name
   that version. Only when all of them pass does it upload to pub.dev, then
   create the GitHub Release with the CHANGELOG section. pub.dev only accepts
   the upload from this repository, for a `v{{version}}` tag, from the
   `pub.dev` environment, which only `v*` tags can use. Its OIDC token lives
   for the run, so no publish secret is stored.

## Commits and PR titles

[Conventional Commits](https://www.conventionalcommits.org/): `feat: …`,
`fix: …`, `docs: …`. The PR title becomes the squash commit, so it is the one
that matters.

## Behaviour that must not regress

- The device never shows a notification the snapshot does not list, and a
  notification that leaves the snapshot is removed from the device.
- A notification alerts (sound, vibration) once per `revision`. A swipe-away is
  respected until the revision changes.
- Losing the socket loses nothing: every reconnect fetches the snapshot again.
