# Contributing

Thanks for helping. Issues and PRs are welcome; a short report beats none.

## Layout

| Path | What |
|---|---|
| `lib/` | The Dart API apps call |
| `android/` | The native service: Realtime client, snapshot fetch, notifications |
| `supabase/` | The SQL your project runs (tables and functions the service talks to) |
| `doc/contract.md` | How the three talk to each other. Change it in the same PR as the code |
| `example/` | A small app that registers the device and starts the service |

## Before you open a PR

```bash
flutter pub get
dart format --output=none --set-exit-if-changed .
flutter analyze --fatal-infos
flutter test
# Kotlin unit tests (from example/android, after `flutter build apk --config-only` in example/)
./gradlew :supabase_realtime_push:testDebugUnitTest
# SQL tests on a throwaway Postgres (needs Docker)
tool/test_sql.sh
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
or `example/integration_test/`. It is slow (10 to 15 minutes) and not a required
check: a red run is a reason to look, not a blocked merge.

[`example/integration_test/e2e.sh`](example/integration_test/e2e.sh) runs
`realtime_push.sql`, creates a user through the Auth admin API and starts
`e2e_test.dart` in the example app, which signs in, registers the device and
calls `start` against `http://10.0.2.2:54321`. Then it checks that:

- a `realtime_push_send` from `psql`, sent once the service has joined, shows in
  `adb shell dumpsys notification --noredact`, tagged with its snapshot id, and
  reaches Dart with the title, body and data SQL wrote;
- marked read, it leaves the shade;
- both work again with the app in the background;
- deleting the device row stops the service with status `rejected`.

It prints how long each step took; those are emulator numbers, not a phone's.
It does not cover a killed process, a reboot, an app update, Doze or a force
stop: the table in [Before a release](#before-a-release) still does.

To run it yourself, with Docker, the Supabase CLI and one Android 13+ emulator
on `adb`, from the repository root:

```bash
supabase init   # once; do not commit the config it writes under supabase/
supabase start
example/integration_test/e2e.sh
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

## Releasing

1. In one PR, titled `chore: release x.y.z`, set `version:` in `pubspec.yaml`,
   date the top `CHANGELOG.md` section (`## x.y.z - YYYY-MM-DD`), sort its
   bullets into the [categories](#changelog), and update the README's `supabase_realtime_push: ^x.y.z` and the tag in
   `https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/vx.y.z/supabase/realtime_push.sql`
   (README "1. Database" and `example/README.md`).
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
