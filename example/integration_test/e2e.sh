#!/usr/bin/env bash
# The end-to-end test: SQL sends, Realtime signals, the service reads the
# snapshot and the emulator's shade shows it. Needs `supabase start` run from
# the repository root and one Android 13+ emulator on adb (CONTRIBUTING).
# Each check is a row of the job summary and of the output: PASS with how long
# it took, or FAIL. A failed check does not stop the ones after it.
set -euo pipefail

cd "$(dirname "$0")/.."
eval "$(supabase status -o env)"
pkg=dev.devfrs.supabase_realtime_push_example
email=e2e@example.com
password=e2e-password
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
failed=0
test_pid=''

sql() { psql "$DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 -c "$1"; }
# realtime_push_send to the test user; $1 is the rest of its arguments.
send() { sql "select realtime_push_send('$uid', $1)" >/dev/null; }

# e2e_test.dart was started and has ended.
ended() { [ -n "$test_pid" ] && ! kill -0 "$test_pid" 2>/dev/null; }

# Waits up to $1 seconds for "${@:2}" to succeed; $took is how long it took.
within() {
  local limit=$1 start=$SECONDS
  shift
  until "$@"; do
    if ((SECONDS - start >= limit)) || ended; then
      echo "Not within $limit s: $*" >&2
      return 1
    fi
    sleep 1
  done
  took=$((SECONDS - start))
  echo "$* within $took s"
}

row() { tee -a "$summary" <<<"| $1 | $2 | $3 |"; }
fail() {
  row "$1" FAIL "$2"
  failed=1
}
# Row $1 for within "${@:2}".
check() {
  local name=$1
  shift
  if within "$@"; then row "$name" PASS "$took s"; else fail "$name" "not within $1 s"; fi
}
# Row $1 for "${@:3}" staying false for $2 seconds.
never() {
  local name=$1
  shift
  if within "$@"; then
    fail "$name" "after $took s"
  elif ended; then
    fail "$name" 'e2e_test.dart ended'
  else
    row "$name" PASS "none in $1 s"
  fi
}

# A line of logcat tag $1 matches $2.
logged() { adb logcat -d -s "$1" | grep "$2" >/dev/null; }

# The dump line of the app's active notification tagged $1, with its flags,
# group key, visibility and public version. The dump also lists recently
# removed ones, but as StatusBarNotification, not NotificationRecord.
record() {
  local dump
  dump=$(adb shell dumpsys notification --noredact) || exit 1
  grep -m1 "NotificationRecord(.* pkg=$pkg .* tag=$1 " <<<"$dump"
}
shown() { record "$1" >/dev/null; }
gone() { ! shown "$1"; }
# Shown, with the extended regex $2 in its dump line.
shows() { record "$1" | grep -E "$2" >/dev/null; }
# Both entries have the group's key, and so does its summary, which is tagged
# with the group and has flag GROUP_SUMMARY (0x200).
bundled() {
  local key='groupKey=supabase_realtime_push\.group\.e2e-group ' flags
  shows group-a "$key" && shows group-b "$key" && shows e2e-group "$key" &&
    flags=$(record e2e-group | grep -om1 'flags=0x[0-9a-f]*') && ((${flags#flags=} & 0x200))
}

# PostgREST answers the snapshot function (null, for an unknown pair).
served() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$API_URL/rest/v1/rpc/realtime_push_snapshot" \
    -H "apikey: $PUBLISHABLE_KEY" -H 'Content-Type: application/json' \
    -d '{"p_topic": "", "p_secret": ""}')" = 200 ]
}

# The status the plugin keeps, from its preferences: the app is debuggable.
status() {
  adb shell run-as "$pkg" cat shared_prefs/dev.devfrs.supabase_realtime_push.xml |
    grep "name=\"status\">$1<" >/dev/null
}
booted() { [[ $(adb shell getprop sys.boot_completed 2>/dev/null) == 1* ]]; }
rebooting() { ! booted; }

# A run stopped halfway leaves its renames and a forced Doze behind.
sql "do \$\$ begin
  if to_regprocedure('public.realtime_push_inbox_for(uuid)') is not null then
    drop function public.realtime_push_snapshot_for(uuid);
    alter function public.realtime_push_inbox_for(uuid) rename to realtime_push_snapshot_for;
  end if;
  drop function if exists public.realtime_push_snapshot_gone(text, text);
end \$\$"
adb shell dumpsys deviceidle unforce >/dev/null
adb shell dumpsys battery reset

sql "$(<../supabase/realtime_push.sql)"
# The script keeps it, so a run stopped halfway would leave it on.
sql "update public.realtime_push_config set private_channels = false"
sql "delete from auth.users where email = '$email'"
uid=$(curl -fsS "$API_URL/auth/v1/admin/users" \
  -H "apikey: $SERVICE_ROLE_KEY" -H "Authorization: Bearer $SERVICE_ROLE_KEY" \
  -H 'Content-Type: application/json' \
  -d "{\"email\": \"$email\", \"password\": \"$password\", \"email_confirm\": true}" |
  jq -r .id)

printf '### End-to-end, Android API %s emulator\n\n%s\n\n| Check | Result | Time |\n|---|---|---|\n' \
  "$(adb shell getprop ro.build.version.sdk | tr -d '\r')" \
  'Times run from the send, or from what the check names, to the shade, polled each second.' >>"$summary"

adb logcat -c
# --no-uninstall: the checks after this test use the app it built.
flutter test integration_test/e2e_test.dart --no-uninstall \
  --dart-define=SUPABASE_URL="${API_URL/127.0.0.1/10.0.2.2}" \
  --dart-define=SUPABASE_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
  --dart-define=E2E_EMAIL="$email" --dart-define=E2E_PASSWORD="$password" &
test_pid=$!
trap 'code=$?; kill "$test_pid" 2>/dev/null || true; [ "$code" = 0 ] || adb logcat -d -s SupabaseRealtimePush | tail -n 50' EXIT

# Includes the build. The service logs each snapshot it applies, and the first
# comes on joining: sending after it tests the Realtime signal, not the
# snapshot every join reads.
check 'Build, install, join' 600 logged SupabaseRealtimePush 'shade:'
((!failed)) || exit 1
# Granted here, not prompted: the test cannot tap a system dialog.
adb shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS

send "'e2e-1', 'Hello', 'From SQL', '{\"route\": \"/e2e\"}'"
check 'App open: shown' 30 shown e2e-1
sql "select realtime_push_read_for('$uid', 'e2e-1')"
check 'App open: gone once read' 30 gone e2e-1

# The service holds its own socket, so the same works from the background.
adb shell input keyevent KEYCODE_HOME
send "'e2e-2', 'Hello again'"
check 'Background: shown' 30 shown e2e-2
sql "select realtime_push_read_for('$uid', 'e2e-2')"
check 'Background: gone once read' 30 gone e2e-2

# The 0.2.0 features, each against its dump line.
send "'expiring', 'Expires', p_expires_at => now() + interval '30 seconds'"
check 'expiresAt: shown' 30 shown expiring
never 'expiresAt: still shown 12 s later' 12 gone expiring
check 'expiresAt: gone at expiry, with no send' 30 gone expiring

send "'due', 'Scheduled', p_send_at => now() + interval '30 seconds'"
never 'send_at: not shown before due' 25 shown due
sql "select pg_sleep(extract(epoch from send_at - now())) from public.realtime_push_notifications where key = 'due'" >/dev/null
sql 'select realtime_push_signal_due()' >/dev/null
check 'send_at: shown once due, by realtime_push_signal_due' 30 shown due

sql "select realtime_push_send_many(array['$uid']::uuid[], 'many', 'To many')" >/dev/null
check 'realtime_push_send_many: shown' 30 shown many

# group and lockScreen need a realtime_push_snapshot_for of one's own (README
# "Your own data instead of the inbox"). This one is the inbox with each
# entry's data.e2e merged into it, so that a send can set them.
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<'SQL'
alter function public.realtime_push_snapshot_for(uuid) rename to realtime_push_inbox_for;
create function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable set search_path = '' as $$
  with inbox (s) as (select public.realtime_push_inbox_for(p_user))
  select s || jsonb_build_object('notifications', coalesce(
           (select jsonb_agg(n || coalesce(n -> 'data' -> 'e2e', '{}') order by i)
              from jsonb_array_elements(s -> 'notifications') with ordinality t (n, i)),
           '[]'))
    from inbox;
$$;
SQL
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 >/dev/null <<SQL
select realtime_push_send('$uid', 'group-a', 'Group A', p_data => '{"e2e": {"group": "e2e-group"}}');
select realtime_push_send('$uid', 'group-b', 'Group B', p_data => '{"e2e": {"group": "e2e-group"}}');
select realtime_push_send('$uid', 'hidden', 'Hidden', p_data => '{"e2e": {"lockScreen": "hidden"}}');
select realtime_push_send('$uid', 'redacted', 'Redacted',
                          p_data => '{"e2e": {"lockScreen": "redacted", "publicTitle": "New message"}}');
SQL
check 'group: two entries share a key, under a summary' 30 bundled
check 'lockScreen "hidden": visibility SECRET' 30 shows hidden ' vis=SECRET'
check 'lockScreen "redacted": a public version' 30 shows redacted ' vis=PRIVATE publicVersion=Notification\('
for tag in group-a group-b e2e-group hidden redacted; do record "$tag" || true; done
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<'SQL'
drop function public.realtime_push_snapshot_for(uuid);
alter function public.realtime_push_inbox_for(uuid) rename to realtime_push_snapshot_for;
SQL

# lastError: the snapshot function gone for a moment, as with a wrong
# snapshotFunction. e2e_test.dart prints each new one to logcat.
adb logcat -c
sql "alter function public.realtime_push_snapshot(text, text) rename to realtime_push_snapshot_gone; notify pgrst, 'reload schema'"
send "'error', 'Not read'"
check 'lastError: says why a snapshot failed' 30 logged flutter 'lastError: snapshot failed'
sql "alter function public.realtime_push_snapshot_gone(text, text) rename to realtime_push_snapshot; notify pgrst, 'reload schema'"
# A signal before PostgREST reloads its schema fails too, and nothing reads
# again until the next one.
within 10 served || true
sql "select realtime_push_read_for('$uid', 'error')" >/dev/null
check 'lastError: null after a snapshot that works' 30 logged flutter 'lastError: null'
adb logcat -d -s flutter | grep 'lastError:' || true

# e2e_test.dart ends on this one, and flutter test force stops the app.
send "'e2e-done', 'Done'"
if within 60 ended && wait "$test_pid"; then
  row 'e2e_test.dart: e2e-1 as SQL wrote it, then ends' PASS "$took s"
else
  fail 'e2e_test.dart: e2e-1 as SQL wrote it, then ends' 'failed, or still running'
  kill "$test_pid" 2>/dev/null || true
fi
test_pid=''

# From here on no Flutter engine runs a test: Android's lifecycle, with the
# service as start left it.
adb logcat -c

# Force stopped, an app gets no alarm or broadcast until it is opened again.
adb shell am force-stop "$pkg"
send "'stopped', 'Force stopped'"
never 'Force stop: nothing until the app opens' 15 shown stopped
adb shell am start -n "$pkg/.MainActivity" >/dev/null
check 'Force stop: shown once the app opens' 60 shown stopped
adb shell input keyevent KEYCODE_HOME

# The sticky service comes back after a crash and reads what it missed. The
# send's signal is held back, as a dead socket would lose it, so only that
# read can show it.
sql 'alter table public.realtime_push_notifications disable trigger realtime_push_notifications_inserted'
send "'crashed', 'Missed while down'"
sql 'alter table public.realtime_push_notifications enable trigger realtime_push_notifications_inserted'
adb shell am crash "$pkg"
check 'Process killed (am crash): shown, from the crash' 60 shown crashed
logged SupabaseRealtimePush 'foreground not allowed' && echo 'The restart was refused the foreground: the watch reads meanwhile.' || true

# An update kills the process; MY_PACKAGE_REPLACED starts the service again.
adb install -r -t build/app/outputs/flutter-apk/app-debug.apk >/dev/null
send "'updated', 'After an update'"
check 'App update (install -r): shown' 60 shown updated

# BOOT_COMPLETED starts it again after a reboot.
adb reboot
within 60 rebooting || fail 'Reboot: went down' 'not within 60 s'
check 'Reboot: boot completed' 240 booted
send "'rebooted', 'After a reboot'"
check 'Reboot: shown, the app not opened' 120 shown rebooted

# Doze, forced: deep idle, screen off, on battery.
adb shell dumpsys battery unplug
adb shell input keyevent KEYCODE_SLEEP
adb shell dumpsys deviceidle enable deep >/dev/null
adb shell dumpsys deviceidle force-idle deep
idle=$(adb shell dumpsys deviceidle get deep | tr -d '\r')
[ "$idle" = IDLE ] || fail 'Doze: entered deep idle' "$idle"
send "'dozing', 'In Doze'"
check "Doze ($idle): shown" 180 shown dozing
adb shell dumpsys deviceidle unforce >/dev/null
adb shell dumpsys battery reset
adb shell input keyevent KEYCODE_WAKEUP

# Unregistered, the service stops itself.
sql "delete from public.realtime_push_devices where user_id = '$uid'"
check 'Unregistered: status rejected' 60 status rejected

# Private channels, without the app: private_join.ts joins as the service does
# with start(privateChannel: true).
topic=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')
probe=$(mktemp)
# Joins topic $1; the probe's output goes to $probe.
private_join() {
  docker run --rm -i --network host denoland/deno:2.5.6 deno run --allow-net - "$API_URL" "$PUBLISHABLE_KEY" "$1" \
    <integration_test/private_join.ts >"$probe" 2>&1
}
docker pull -q denoland/deno:2.5.6 >/dev/null
sql "update public.realtime_push_config set private_channels = true;
     insert into public.realtime_push_devices (topic, user_id, secret_hash, platform)
     values ('$topic', '$uid', sha256('e2e'), 'android')"
private_join "$topic" &
probe_pid=$!
if within 90 grep -q '^joined' "$probe"; then
  sql "select realtime_push_signal(null, array['$topic'])" >/dev/null
  if wait "$probe_pid"; then
    row 'Private channel: joined, then the signal' PASS "joined in $took s"
  else
    fail 'Private channel: joined, then the signal' "$(tail -n1 "$probe")"
  fi
else
  fail 'Private channel: joined, then the signal' "$(tail -n1 "$probe")"
  wait "$probe_pid" || true
fi
# One character short: the policy does not allow it.
code=0
private_join "${topic:0:42}" || code=$?
if [ "$code" = 2 ]; then
  row 'Private channel: a topic the policy does not allow is refused' PASS ''
else
  fail 'Private channel: a topic the policy does not allow is refused' "$(tail -n1 "$probe")"
fi
sql "update public.realtime_push_config set private_channels = false;
     delete from public.realtime_push_devices where topic = '$topic'"

exit "$failed"
