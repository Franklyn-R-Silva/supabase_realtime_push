#!/usr/bin/env bash
# Runs one scenario of the load test (README.md) and prints its numbers:
#
#   DB_URL=postgresql://… API_URL=http://localhost:8000 KEY=<publishable or anon key> \
#     DEVICES=1000 tool/loadtest/run.sh a|b|c|d
#
#   a  connect storm: every device starts within RAMP_S (10) seconds
#   b  Realtime restart: docker restart $REALTIME_CONTAINER once all have joined
#   c  fleet-wide send: realtime_push_send_many to every user, then one
#      realtime_push_send per user in one transaction
#   d  steady state: 35 minutes, reported after the first 5
#
# Also: USERS (default DEVICES), INBOX (unread rows per user, default 1), PER_VU,
# WATCH_S, DURATION_S (seconds; a: 120, d: 2100, b and c: at most 900), GAP_S
# (c: seconds after each send, 60), REALTIME_CONTAINER (b) and HANDSHAKE_429 (set it
# on Supabase Cloud: a failed WebSocket handshake then counts as Realtime's 429) and
# PRIVATE_CHANNEL (set it when the project's realtime_push_config has private_channels on). Everything lands
# in tool/loadtest/out/<scenario>-<devices>-<time>/: devices.csv (the pairs),
# events.csv (one line per device event), k6.txt and report.txt.
set -euo pipefail

scenario=${1:-}
dir=$(cd "$(dirname "$0")" && pwd)
: "${DB_URL:?}" "${API_URL:?}" "${KEY:?}" "${DEVICES:?}"
# realtime_push_register keeps at most 10 devices per user; more would multiply each user's signals.
if ((DEVICES > 10 * ${USERS:-$DEVICES})); then
  echo "USERS must be at least DEVICES / 10: realtime_push_register keeps 10 devices per user" >&2
  exit 2
fi
# a and d run this long; b and c stop once done, at the latest then.
case $scenario in
  a) duration=${DURATION_S:-120} ;;
  b | c) duration=${DURATION_S:-900} ;;
  d) duration=${DURATION_S:-2100} ;;
  *)
    echo "usage: $0 a|b|c|d" >&2
    exit 2
    ;;
esac
out=$dir/out/$scenario-$DEVICES-$(date +%Y%m%d-%H%M%S)
mkdir -p "$out"

# Epoch ms, in bash: `date +%s%3N` is wrong in some date builds (uutils #15697).
now() {
  local us=${EPOCHREALTIME//[!0-9]/}
  echo $((us / 1000))
}
sql() { psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 "$@"; }
# Devices with a join at or after $1 (ms).
joined() { awk -F, -v from="$1" '$2 == "join" && $3 >= from && !seen[$1]++ { n++ } END { print n + 0 }' "$out/events.csv"; }
# Waits until every device has joined at or after $1, at most 5 minutes.
all_joined() {
  local limit=$((SECONDS + 300))
  until (($(joined "$1") >= DEVICES || SECONDS >= limit)); do sleep 1; done
  echo "$(joined "$1") of $DEVICES devices joined"
}
# Stops k6, noting when in $end: the drops of its own shutdown come after it.
finish() {
  end=$(now)
  kill -TERM $k6
  wait $k6 || true
}
# The numbers of the events in [$2, $3) ms, under the title $1.
report() {
  echo "== $1" | tee -a "$out/report.txt"
  sql -v from="$2" -v to="$3" -v devices="$DEVICES" -f "$dir/report.sql" <"$out/events.csv" | tee -a "$out/report.txt"
}

sql -v devices="$DEVICES" -v users="${USERS:-$DEVICES}" -v inbox="${INBOX:-1}" -f "$dir/seed.sql" >"$out/devices.csv"

# Created first: all_joined may read it before k6 writes a line.
: >"$out/events.csv"
start=$(now)
k6 run --quiet --log-format raw --console-output "$out/events.csv" \
  -e SUPABASE_URL="$API_URL" -e KEY="$KEY" -e DEVICES_CSV="$out/devices.csv" \
  -e DURATION_S=$((duration + 60)) -e RAMP_S="${RAMP_S:-10}" -e WATCH_S="${WATCH_S:-}" -e PER_VU="${PER_VU:-50}" \
  -e HANDSHAKE_429="${HANDSHAKE_429:-}" -e PRIVATE_CHANNEL="${PRIVATE_CHANNEL:-}" \
  "$dir/device.js" >"$out/k6.txt" 2>&1 &
k6=$!
trap 'kill $k6 2>/dev/null || true' EXIT

case $scenario in
  a)
    sleep "$duration"
    finish
    report "connect storm" "$start" "$end"
    ;;
  b)
    all_joined "$start"
    sleep 10
    restart=$(now)
    docker restart "${REALTIME_CONTAINER:-realtime-dev.supabase-realtime}" >/dev/null
    all_joined "$restart"
    sleep 10
    finish
    report "connect" "$start" "$restart"
    report "after the Realtime restart" "$restart" "$end"
    ;;
  c)
    all_joined "$start"
    sleep 10
    many=$(now)
    sql -c "select count(*) as notifications from realtime_push_send_many(
              array(select id from auth.users where email like 'loadtest-%@example.invalid'),
              'loadtest-send-many', 'Load test', 'realtime_push_send_many')"
    echo "realtime_push_send_many returned after $(($(now) - many)) ms" | tee -a "$out/report.txt"
    sleep "${GAP_S:-60}"
    each=$(now)
    sql -c "do \$\$ declare u uuid; begin
              for u in select id from auth.users where email like 'loadtest-%@example.invalid' loop
                perform realtime_push_send(u, 'loadtest-send', 'Load test', 'realtime_push_send');
              end loop;
            end \$\$"
    echo "realtime_push_send per user returned after $(($(now) - each)) ms" | tee -a "$out/report.txt"
    sleep "${GAP_S:-60}"
    finish
    report "realtime_push_send_many (ms after the call)" "$many" "$each"
    report "realtime_push_send per user (ms after the call)" "$each" "$end"
    ;;
  d)
    sleep "$duration"
    finish
    report "steady state (from minute 5)" $((start + 300000)) "$end"
    ;;
esac
echo "Results: $out"
