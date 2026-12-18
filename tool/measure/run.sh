#!/usr/bin/env bash
# Sends notifications to one phone and times them: README.md.
#
#   DB_URL=… USER_ID=… tool/measure/run.sh <label>              50 sends of one key, 10 to 30 s apart
#   MODE=bytes DB_URL=… USER_ID=… tool/measure/run.sh <label>   a new key each send, pauses before 1, 10 and the last
#
# Writes tool/measure/out/<label>-<time>/: commits.txt, offsets.txt, device.log, meta.txt and report.txt.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# DB_URL and USER_ID can live in tool/measure/.env (git-ignored), out of the shell's history.
if [[ -f $here/.env ]]; then
  set -a
  # shellcheck source=/dev/null
  . "$here/.env"
  set +a
fi
: "${DB_URL:?set DB_URL, the database psql connects to}"
: "${USER_ID:?set USER_ID, the id of the user signed in on the phone}"
label=${1:?usage: run.sh <label>, such as pixel7-closed-exempt}
mode=${MODE:-latency}
sends=${SENDS:-50}
pause=${PAUSE_S:-360}
tail=${TAIL_S:-60}
case $mode in latency | bytes) ;; *) echo "MODE is latency or bytes" >&2 && exit 2 ;; esac
for tool in adb psql node; do
  command -v "$tool" > /dev/null || { echo "$tool not found" >&2 && exit 1; }
done
# One phone: with more, set ANDROID_SERIAL.
adb get-state > /dev/null

out="$here/out/$label-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out"

sql() { psql "$DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 -v user="$USER_ID" "$@"; }

if [[ $mode == bytes ]]; then
  # The snapshot must grow from 1 entry: the parser groups reads by how many it held.
  unread=$(sql <<< "select count(*) from public.realtime_push_notifications where user_id = :'user' and read_at is null")
  if [[ $unread != 0 ]]; then
    echo "$unread unread notifications: start from an empty inbox (README.md, \"Bytes\")" >&2
    exit 1
  fi
fi

# The phone's clock minus the computer's, and half the round trip: the offset's error. Both in ns.
offset() {
  local a d b
  a=$(date +%s%N)
  d=$(adb shell date +%s%N | tr -d '\r')
  b=$(date +%s%N)
  [[ $d =~ ^[0-9]+$ ]] || { echo "the phone's date has no %N: $d" >&2 && exit 1; }
  echo "$((d - (a + b) / 2)) $(((b - a) / 2))"
}

prop() { adb shell getprop "$1" | tr -d '\r'; }

# Each statement commits on its own, so clock_timestamp() is read after the send's commit.
send() {
  sql -v key="$1" -v title="Measure $2" << 'SQL' | tail -n 1 >> "$out/commits.txt"
select realtime_push_send(:'user', :'key', :'title');
select (extract(epoch from clock_timestamp()) * 1000)::bigint || ' ' || :'key';
SQL
}

gap() { sleep $((RANDOM % 21 + 10)); }

{
  echo "label $label"
  echo "mode $mode"
  echo "phone $(prop ro.product.manufacturer) $(prop ro.product.model)"
  echo "android $(prop ro.build.version.release)"
  echo "date $(date -u +%Y-%m-%d)"
} > "$out/meta.txt"

offset > "$out/offsets.txt"
adb logcat -v epoch -T 1 -s SupabaseRealtimePush > "$out/device.log" &
logcat=$!
trap 'kill "$logcat" 2> /dev/null || true' EXIT

for n in $(seq "$sends"); do
  key=timing
  if [[ $mode == bytes ]]; then
    key="bytes-$n"
    # Past OkHttp's 5 min keep-alive the read opens a new connection; the same key again 10 to 30 s
    # later reuses it, with as many entries.
    if [[ $n == 1 || $n == 10 || $n == "$sends" ]]; then
      echo "pausing ${pause}s before send $n"
      sleep "$pause"
      send "$key" "$n"
      gap
    fi
  fi
  send "$key" "$n"
  echo "sent $n of $sends"
  if ((n < sends)); then gap; fi
done

# A delivery with the screen off waits for the watch: give it TAIL_S.
sleep "$tail"
offset >> "$out/offsets.txt"
kill "$logcat"
node "$here/parse.mjs" "$out" | tee "$out/report.txt"
