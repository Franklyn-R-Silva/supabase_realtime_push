# Load test

Thousands of simulated Android devices against one Supabase project, to
measure what [#175](https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues/175)
asks: how many phones a plan or a self-hosted stack holds, and what Realtime,
PostgREST and Postgres do when they all connect, rejoin or read their
snapshot at once. It runs by hand, before a release that changes the socket,
the signal or the SQL, from Actions > Run workflow:
[`loadtest.yaml`](../../.github/workflows/loadtest.yaml) is a 50-device smoke
check, [`loadtest-scale.yaml`](../../.github/workflows/loadtest-scale.yaml) the
self-hosted steps ([On a runner](#on-a-runner)). The results are in
[`doc/scale.md`](../../doc/scale.md).

## How it works

| File | What |
|---|---|
| `seed.sql` | Registers the devices in bulk, as `realtime_push_register` stores them: users `loadtest-<n>@example.invalid`, a random topic and secret per device with the secret's sha256 in the table, and unread notifications per user. Prints each device's `topic,secret` |
| `device.js` | The devices, for [k6](https://grafana.com/docs/k6/latest/). Each one does what `RealtimePushService` and `PhoenixSocket` do with the screen on: one WebSocket joined to `push:<topic>`, a heartbeat every 25 s, `realtime_push_snapshot` on join, on each signal and on the 5-minute watch, and the service's backoff, refusal wait and snapshot retries |
| `phoenix.js` | `Phoenix.kt`'s frames (join, heartbeat) and delays, and the timeouts and limits of `PhoenixSocket` and `RealtimePushService`. `PhoenixTest` and `phoenix_test.js` check both against `phoenix_cases.json`. Which frames count (`receive`) and `device.js`'s reconnect, watch and retry logic are copied by hand: change them with the Kotlin |
| `run.sh` | Seeds, runs k6, drives one scenario (a restart, the sends) and prints its numbers |
| `report.sql` | The numbers of one phase, from the events CSV |
| `compose.yaml` | The self-hosted stack's limits, raised |

Why k6 and not the service's own Kotlin: `Phoenix` builds the frames without
Android, but `PhoenixSocket`, which joins, beats and filters the frames, runs on
an Android `Handler`, and a JVM with OkHttp would hold a reading thread per socket.
k6 holds thousands of WebSockets in one process and runs 50 devices per VU
(`PER_VU`) on one event loop.

What it leaves out, so write it down next to the numbers:

- delivery receipts, the settings report and picture downloads, requests a
  phone makes besides its reads;
- the screen-off path: every device keeps its socket, as with the screen on;
- a connection per phone for the reads: k6 reuses connections within a VU, so
  its `PER_VU` devices share them (over https, HTTP/2 can carry them all on
  one), where each phone opens its own. The gateway sees fewer connections and TLS
  handshakes than the phones would make. The WebSockets are one per device.

Every device event is a line of `events.csv`, times in ms since the epoch on
the k6 machine's clock:

| `event` | `ms` | `detail` |
|---|---|---|
| `join` | from connecting to the join's `ok` | |
| `refused` | 0 | a refused join and Realtime's reason, or, with `HANDSHAKE_429`, a failed WebSocket handshake (k6 does not give the script its HTTP status; Realtime's is 429). Without it a failed handshake is a `drop`, as the gateway's 503 while Realtime restarts is for the service |
| `drop` | how long it had been joined | why: socket closed, `phx_close`, heartbeat unanswered |
| `signal` | | |
| `snapshot` | the read's latency | HTTP status, then PostgREST's code (`500 57014` is the statement timeout), or `0` and k6's error code (`0 1050` is the 10 s timeout) |
| `system` | 0 | an error Realtime sent on the channel, such as a quota |

## What you need

- [k6](https://grafana.com/docs/k6/latest/set-up/install-k6/) 2.4.0 or later,
  `psql` and bash 5. Raise the open files limit in the shell that runs it:
  `ulimit -n 65536`.
- The project's SQL: `psql "$DB_URL" -f supabase/realtime_push.sql`.
- A project you can fill with test users: `seed.sql` writes `auth.users` and
  deletes its own users at the start of each run. Remove them at the end with
  `psql "$DB_URL" -v devices=0 -v users=0 -v inbox=0 -f tool/loadtest/seed.sql`.
- k6 on another machine than the stack, if you can: on the same host it takes
  the CPU the stack is being measured on. Write down which you did.

`run.sh` takes:

| Variable | |
|---|---|
| `DB_URL` | a connection string as `postgres` |
| `API_URL` | the project's URL: `http://<host>:8000` self-hosted, `https://<ref>.supabase.co` on Cloud |
| `KEY` | the publishable key, or the legacy anon key |
| `DEVICES` | how many devices |
| `USERS` | how many users they are spread over; default `DEVICES`, one phone each |
| `INBOX` | unread notifications per user before the run; default 1 |
| `RAMP_S` | every device starts within this many seconds; default 10 |
| `PRIVATE_CHANNEL` | set when the project has `private_channels` on in `realtime_push_config`: the devices then join as `start(privateChannel: true)` does. The two must agree, or no device gets a signal ([Private channels](../../README.md#private-channels)) |
| `HANDSHAKE_429` | set on Supabase Cloud, where a failed WebSocket handshake is the connection quota's 429; leave it out on the self-hosted stack, where it is the gateway's 503 during b's restart |

and `PER_VU`, `WATCH_S`, `DURATION_S`, `GAP_S` and `REALTIME_CONTAINER`, in
`run.sh`'s header. Each run writes `tool/loadtest/out/<scenario>-<devices>-<time>/`:
`devices.csv` (the pairs), `events.csv`, `k6.txt` (k6's own summary) and
`report.txt`.

## The self-hosted stack

The [self-hosting guide](https://supabase.com/docs/guides/self-hosting/docker)'s
docker-compose, with every default limit in the path raised, so the test finds
the limits of Realtime, PostgREST and Postgres themselves:

```sh
git clone --depth 1 https://github.com/supabase/supabase
cd supabase/docker
cp .env.example .env   # then set its secrets as the guide says
```

Copy [`compose.yaml`](compose.yaml) there and add it to `COMPOSE_FILE` in
`.env` (`COMPOSE_FILE=docker-compose.yml:compose.yaml`). It raises Realtime's
tenant limits (`TENANT_MAX_*`), its web server's `MAX_CONNECTIONS` and the
open files of Realtime, the gateway and PostgREST, and gives `psql` Postgres
on `localhost:54322`. `SEED_SELF_HOST: "true"` in `docker-compose.yml`
recreates the tenant from these on every boot. Then raise the gateway's
circuit breakers, 10000 per service, or it stops the 10,000 step. Leave
PostgREST's and Postgres's own settings (`PGRST_DB_POOL`, `max_connections`)
as they come: they are part of what is measured.

```sh
sed -i 's/: 10000$/: 20000/' volumes/api/envoy/cds.yaml
docker compose up -d
export DB_URL="postgresql://postgres:$POSTGRES_PASSWORD@localhost:54322/postgres"
export API_URL=http://localhost:8000 KEY="$ANON_KEY"   # from .env
psql "$DB_URL" -f <this repository>/supabase/realtime_push.sql
```

## Running the steps

From this repository's root, each scenario at each step, with an inbox of 1
and of 50 rows per user (a read costs more as the inbox grows):

```sh
for inbox in 1 50; do
  for devices in 1000 2500 5000 10000; do
    for scenario in a b c d; do
      INBOX=$inbox DEVICES=$devices tool/loadtest/run.sh $scenario
    done
  done
done
```

| | Scenario | `run.sh` does | `report.txt` gives |
|---|---|---|---|
| a | Connect storm | starts every device within `RAMP_S` seconds, runs 2 minutes | `ms_99pct_joined`, `ms_all_joined` after the start; refusals by reason |
| b | Realtime restart | waits until all have joined, `docker restart realtime-dev.supabase-realtime`, waits until all have joined again | the same after the restart command. Run it once more with Realtime's default of 100 joins a second, `JOINS_PER_SECOND=100 docker compose up -d realtime` first: the time README "Self-hosted Supabase" gives |
| c | Fleet-wide send | waits until all have joined, then `realtime_push_send_many` to every load test user; 60 s later one `realtime_push_send` per user in one transaction | per send, in ms after the call: the last signal received, the last device to finish its read after its signal, snapshot p50/p95/p99 by status (`500 57014`, `0 1050`, 5xx), drops (whether Realtime closed sockets) |
| d | Steady state | 35 minutes connected, the watch reading every 5 minutes at a random offset | from minute 5: reads per second and p95 |

d takes 35 minutes, so the 32 runs take about 6 hours on one machine. While c and d run,
sample the containers and Postgres into the run's folder, in two more
terminals:

```sh
while sleep 5; do docker stats --no-stream --format "$(date +%s),{{.Name}},{{.CPUPerc}},{{.MemUsage}}"; done > stats.csv
psql "$DB_URL" -At <<<"select now(), count(*) filter (where state = 'active'), count(*) from pg_stat_activity \watch 1" > pg.csv
```

## On a runner

[`loadtest-scale.yaml`](../../.github/workflows/loadtest-scale.yaml) does all
of the above on GitHub's free runners (4 CPUs, 16 GB), from Actions >
loadtest-scale > Run workflow: one job per step and inbox, in parallel, each
with its own stack from the `self-hosted/v*` tag it names, and b once more
under 100 joins a second. It takes about an hour. Each job's artifact holds
its runs (without `devices.csv`) and `host.txt`, `stats.csv`, `pg.csv` and
`vmstat.txt`, which cover [What to write down](#what-to-write-down). k6 runs
on the same 4 CPUs as the stack, so check `vmstat.txt`'s idle column before
reading a step's numbers as the stack's limit.

## Supabase Cloud Free

A throwaway Free project, with `realtime_push.sql` run, and 250 devices, past
its 200 connections, to see the real quota errors (`too_many_connections`,
`too_many_joins`, `tenant_events`) and how the devices back off from them:

```sh
export DB_URL="<Connect > Session pooler>" API_URL=https://<ref>.supabase.co KEY=<publishable key>
export HANDSHAKE_429=1   # a failed handshake here is the quota's 429
DEVICES=250 tool/loadtest/run.sh a
DEVICES=250 RAMP_S=1 tool/loadtest/run.sh a   # 250 joins in one second, past the 100 a second
DEVICES=250 tool/loadtest/run.sh c            # 250 signals in one commit, past the 100 messages a second
```

c answers the open question in [#78](https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues/78)
and [#169](https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues/169):
whether one commit's signals set off the messages per second limit. b needs
the Realtime container, so it is self-hosted only.

## What to write down

For each run, next to its `report.txt`:

- the date, this repository's commit and `k6 version`;
- the host: CPU (`lscpu`), RAM (`free -h`), and whether k6 ran on it;
- the versions: `docker compose images` self-hosted (Realtime, PostgREST,
  Postgres), or the project's Postgres version and region on Cloud;
- what you changed from the defaults above;
- for c and d, the peak CPU of the `db`, `realtime` and `rest` containers and
  the peak of active Postgres connections, from `stats.csv` and `pg.csv`.

## The results

[`doc/scale.md`](../../doc/scale.md): the setup, the date, one table per
scenario and step, and the sizing rule. When a run changes them, update it
and README "Self-hosted Supabase", which quotes b under 100 joins a second,
and add the run's link or folder (without `devices.csv`) to #175.
