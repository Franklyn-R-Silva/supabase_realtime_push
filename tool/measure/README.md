# Delivery time and bytes per notification

How long one notification takes from `realtime_push_send` to the phone's
shade, where that time goes, and how many bytes it moves:
[#176](https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues/176).
Run it on a real phone, and on the emulator if you want, before a release that
changes the socket, the snapshot or the shade. Label the two apart: emulator
numbers are not a phone's. The results go in `doc/measurements.md`, created
with the first run, and in README "Battery".

## What it measures

A delivery has three legs, so a slow result points at the slow layer:

1. **commit → signal**: Realtime brings the `changed` signal to the phone;
2. **signal → response**: the snapshot read (PostgREST and
   `realtime_push_snapshot_for`);
3. **response → posted**: `Shade.apply`, picture downloads included.

The service logs legs 2 and 3 for each signal whose snapshot it applies,
measured with `SystemClock.elapsedRealtime()`. Leg 1 crosses two clocks:
`run.sh` takes the database's clock right after each send's commit, and the
phone's from `adb logcat -v epoch`. It measures the phone clock's offset
before and after the run; its error is half the round trip plus half the
drift, and the report gives it. `clock_timestamp()` is the database's clock:
the computer's own with a local stack, while a hosted project adds both
machines' NTP error.

The lines it reads never carry a key, a title or a text. They look like this
(made-up numbers):

```text
D SupabaseRealtimePush: bytes changed=312
D SupabaseRealtimePush: shade: 1 posted, 0 removed
D SupabaseRealtimePush: timing signal→response=184ms response→posted=12ms
D SupabaseRealtimePush: bytes snapshot entries=1 connection=reused request=402+102 response=541+237 uid rx=+1210 tx=+760 total rx=1830211 tx=412977
```

- `bytes changed`: the signal's frame as decoded, in every build. On the wire
  add the WebSocket header (2 to 4 B) and the TLS record (about 22 B).
- `bytes snapshot`, in a debuggable build only: how many entries the
  snapshot held, whether the read opened a new connection, the request's and
  the response's headers and body, and what `TrafficStats` counted for the
  app's uid from just before the read to a second later (`uid`) and since boot
  (`total`). Recent Android caches those counts (950 ms on Android 17), so the
  service counts again a second after, once the legs are logged; a second
  read within that second would make the next delta too high. Headers are
  counted as HTTP/1.1 writes them; HTTP/2 compresses them, so the `uid` delta,
  with TCP, TLS and the handshake of a new connection, is what the read cost.
  The body is counted as it came, gzip and all. `-1`: the phone does not count
  that uid.

## What you need

- `adb`, `psql` and Node.js 18 or later, on Linux or macOS.
- An Android phone with USB debugging, alone on `adb devices` (or set
  `ANDROID_SERIAL`).
- A Supabase project with [`realtime_push.sql`](../../supabase/realtime_push.sql)
  and a user, as in [the example's README](../../example/README.md).
- `DB_URL`, a connection string psql can use (Supabase: Connect > Session
  pooler), and `USER_ID`, that user's id:
  `select id from auth.users where email = '…'`. Pass them to `run.sh`, or
  put `DB_URL=…` and `USER_ID=…` lines in `tool/measure/.env` (git-ignored),
  which it reads.
- The example app as a debug build, signed in as that user, notifications
  turned on:

  ```sh
  cd example
  flutter build apk --debug --dart-define-from-file=.env
  adb install -r build/app/outputs/flutter-apk/app-debug.apk
  ```

  For the `foregroundService: false` row, build it again with
  `--dart-define=FOREGROUND_SERVICE=false` added.

## Latency: one run per row

```sh
DB_URL=… USER_ID=… tool/measure/run.sh <label>
```

It sends 50 times, 10 to 30 s apart at random, with one key, so the snapshot
always holds one entry. That is about 17 minutes, plus `TAIL_S` (60 s by default)
for the last delivery. Give each run a label that says the phone and the row,
such as `pixel7-closed-off-exempt` or `emulator-open`.

`pkg` is `dev.devfrs.supabase_realtime_push_example`.

| App | Screen | Mode | Before the run |
|---|---|---|---|
| open | on | default | Keep the app on screen: `adb shell svc power stayon usb` |
| closed | on | exempt | Allow the battery exemption when the app asks (or `adb shell dumpsys deviceidle whitelist +pkg`), then swipe the app away from Recents. Keep the screen on |
| closed | on | not exempt | `adb shell dumpsys deviceidle whitelist -pkg`: the "connected" notification shows. Swipe the app away |
| closed | on | `foregroundService: false` | The build with `FOREGROUND_SERVICE=false`, not exempt. Swipe the app away and wait 2 minutes, until Android stops the service; the watch then reads every 5 minutes or more, so run with `TAIL_S=1200` |
| closed | off for 10 min | exempt; not exempt | `adb shell dumpsys battery unplug` (a phone on USB charges, and Doze waits for that to stop), `adb shell svc power stayon false`, `adb shell input keyevent KEYCODE_SLEEP`, wait 10 minutes, then run with `TAIL_S=1200` |
| closed | forced idle | exempt | As the row above, then `adb shell dumpsys deviceidle force-idle`; run with `TAIL_S=1200` |

After the screen-off rows: `adb shell dumpsys deviceidle unforce` and
`adb shell dumpsys battery reset`.

## Bytes

Screen on, app closed, exempt, from an empty inbox (`run.sh` checks it). To
empty the inbox of that user, mark it read:

```sql
update public.realtime_push_notifications set read_at = now()
 where user_id = '<USER_ID>' and read_at is null;
```

```sh
MODE=bytes DB_URL=… USER_ID=… tool/measure/run.sh <label>
```

Each send has a new key, so the snapshot grows by one entry each time, up to
the default inbox's 20 (the rest go in `more`). Before sends 1, 10 and 50 it
waits `PAUSE_S` (360 s, past OkHttp's 5-minute keep-alive), so that read opens
a new connection, then sends the same key again 10 to 30 s later, which
reuses it with as many entries. About 40 minutes. The pauses also give the
idle cost: what the app moved between two reads 5 minutes or more apart,
which with the screen on is the socket's heartbeats (one every 25 s, both
ways).

## The report

`run.sh` writes `tool/measure/out/<label>-<time>/` (git-ignored) and prints
`report.txt`; `node tool/measure/parse.mjs <that directory>` prints it again.

- Each send is matched to the first read answered after its commit that
  posted something. `total` runs from the commit to that read's `shade:` line.
  The legs come from its `timing` line, and only a signal's read has one: one
  posted by a join, the watch or a retry counts in `total` alone. With the
  screen off that is most of them.
- p50, p95 and max are by nearest rank, in ms.
- `snapshot reads` groups the `bytes snapshot` lines by entries and
  connection, with the median of each count.
- `between reads` is the idle cost per hour: `TrafficStats`' totals at the
  later read, minus that read and the `changed` frames in between, minus the
  totals at the earlier read.

The parser's tests run in CI (`sql.yaml`): `deno test tool/measure/`.

## Publishing the numbers

Put each run's report in `doc/measurements.md` (create it with the first report),
with the phone, its Android version and the date from `meta.txt`. Update README
"Battery"'s delivery times to the p50 and p95 of `total`, and attach the
`out/` folders (`device.log` and `commits.txt` hold no key, title or text) to
the issue.
