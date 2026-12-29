#!/usr/bin/env bash
# The managed device test, for doc/fleets.md: Google's Test DPC as the device
# owner grants POST_NOTIFICATIONS and sends the managed configuration, and
# fleet_test.dart checks what the app sees. Needs one Android 13+ emulator on
# adb with no account and no device owner (CONTRIBUTING).
set -euo pipefail

cd "$(dirname "$0")/.."
pkg=dev.devfrs.supabase_realtime_push_example
dpc=com.afwsamples.testdpc
url=https://fleet.supabase.co
key=sb_publishable_fleet
permission=android.permission.POST_NOTIFICATIONS
tmp=$(mktemp -d)
test_pid=''
trap 'kill "$test_pid" 2>/dev/null || true; rm -rf "$tmp"' EXIT

# Runs a Test DPC command as the device owner. dumpsys exits 0 on failure too;
# Test DPC prints "Set …" only when it worked.
owner() {
  local out
  out=$(adb shell dumpsys activity service "$dpc/.DeviceAdminService" "$@")
  echo "$out"
  grep -E '^ *Set ' <<<"$out" >/dev/null
}
# The app's permission line has "$1": whether it is granted, and by whom.
permission_is() {
  local line
  line=$(adb shell dumpsys package "$pkg" | grep "$permission" || true)
  echo "$line"
  grep "$permission: $1" <<<"$line" >/dev/null || { echo "Expected $permission: $1" >&2; return 1; }
}

curl -fsSL --retry 3 -o "$tmp/testdpc.apk" \
  https://github.com/googlesamples/android-testdpc/releases/download/v9.0.12/TestDPC_9.0.12.apk
sha256sum -c - <<<"aad38c1f608b1c7289405c4e866977f5d231502643ce2e2401a7c305808f9c00  $tmp/testdpc.apk"
adb install -r "$tmp/testdpc.apk"
adb shell dpm set-device-owner "$dpc/.DeviceAdminReceiver"

# A copy left installed could already hold the permission.
adb uninstall "$pkg" >/dev/null 2>&1 || true
flutter test integration_test/fleet_test.dart \
  --dart-define=FLEET_URL="$url" --dart-define=FLEET_KEY="$key" &
test_pid=$!

# Includes the build.
until adb shell pm path "$pkg" >/dev/null; do
  kill -0 "$test_pid" 2>/dev/null || { echo 'fleet_test.dart ended before the install' >&2 && exit 1; }
  sleep 1
done
permission_is granted=false
# 1 is DevicePolicyManager.PERMISSION_GRANT_STATE_GRANTED.
owner set-permission-grant-state "$pkg" "$permission" 1
# POLICY_FIXED: the user cannot change it.
permission_is 'granted=true.*POLICY_FIXED'
owner set-app-restrictions "$pkg" "supabaseUrl=$url" "publishableKey=$key"

wait "$test_pid"
cat >>"${GITHUB_STEP_SUMMARY:-/dev/null}" <<EOF
### Managed device, Android API $(adb shell getprop ro.build.version.sdk | tr -d '\r') emulator, Test DPC as device owner

- POST_NOTIFICATIONS: not granted at install, then granted by the device owner and fixed by policy
- supabaseUrl and publishableKey: read by the app from the managed configuration
- requestNotificationPermission(): true, with no dialog
- isIgnoringBatteryOptimizations(): still false
EOF
