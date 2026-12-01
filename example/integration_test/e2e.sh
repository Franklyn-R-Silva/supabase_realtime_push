#!/usr/bin/env bash
# The end-to-end test: SQL sends, Realtime signals, the service reads the
# snapshot and the emulator's shade shows it. Needs `supabase start` run from
# the repository root and one Android 13+ emulator on adb (CONTRIBUTING).
set -euo pipefail

cd "$(dirname "$0")/.."
eval "$(supabase status -o env)"
pkg=dev.devfrs.supabase_realtime_push_example
email=e2e@example.com
password=e2e-password

sql() { psql "$DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 -c "$1"; }

# Waits up to $1 seconds for "${@:2}" to succeed, and says how long it took.
within() {
  local limit=$1 start=$SECONDS
  shift
  until "$@"; do
    if ((SECONDS - start >= limit)) || ! kill -0 "$test_pid" 2>/dev/null; then
      echo "Not within $limit s: $*" >&2
      return 1
    fi
    sleep 1
  done
  echo "$* within $((SECONDS - start)) s"
}

# The service logs each snapshot it applies; the first comes on joining.
joined() { adb logcat -d -s SupabaseRealtimePush | grep 'shade:' >/dev/null; }

# The app's active notification tagged $1. The dump also lists recently
# removed ones, but as StatusBarNotification, not NotificationRecord.
shown() {
  local dump
  dump=$(adb shell dumpsys notification --noredact) || exit 1
  grep -q "NotificationRecord(.* pkg=$pkg .* tag=$1 " <<<"$dump"
}
gone() { ! shown "$1"; }

sql "$(<../supabase/realtime_push.sql)"
sql "delete from auth.users where email = '$email'"
uid=$(curl -fsS "$API_URL/auth/v1/admin/users" \
  -H "apikey: $SERVICE_ROLE_KEY" -H "Authorization: Bearer $SERVICE_ROLE_KEY" \
  -H 'Content-Type: application/json' \
  -d "{\"email\": \"$email\", \"password\": \"$password\", \"email_confirm\": true}" |
  jq -r .id)

adb logcat -c
flutter test integration_test/e2e_test.dart \
  --dart-define=SUPABASE_URL="${API_URL/127.0.0.1/10.0.2.2}" \
  --dart-define=SUPABASE_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
  --dart-define=E2E_EMAIL="$email" --dart-define=E2E_PASSWORD="$password" &
test_pid=$!
trap 'code=$?; kill "$test_pid" 2>/dev/null || true; [ "$code" = 0 ] || adb logcat -d -s SupabaseRealtimePush | tail -n 50' EXIT

# Includes the build. Sending after the join tests the Realtime signal, not
# the snapshot every join reads.
within 600 joined
# Granted here, not prompted: the test cannot tap a system dialog.
adb shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS

sql "select realtime_push_send('$uid', 'e2e-1', 'Hello', 'From SQL', '{\"route\": \"/e2e\"}')"
within 30 shown e2e-1
sql "select realtime_push_read_for('$uid', 'e2e-1')"
within 30 gone e2e-1

# The service holds its own socket, so the same works from the background.
adb shell input keyevent KEYCODE_HOME
sql "select realtime_push_send('$uid', 'e2e-2', 'Hello again')"
within 30 shown e2e-2
sql "select realtime_push_read_for('$uid', 'e2e-2')"
within 30 gone e2e-2

# Unregistered, the service stops itself; the test sees `rejected` and ends.
sql "delete from public.realtime_push_devices where user_id = '$uid'"
wait "$test_pid"
