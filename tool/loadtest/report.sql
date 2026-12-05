-- The numbers of one phase of a run, from device.js's events.csv on stdin. run.sh
-- calls it; by hand:
--
--   psql "$DB_URL" -X -q -v from=<ms> -v to=<ms> -v devices=<n> -f tool/loadtest/report.sql < events.csv
--
-- Only events in [from, to) count, and every time is in ms after :from.

create temp table e (device int, event text, t bigint, ms bigint, detail text);
\copy e from pstdin with (format csv, header)
delete from e where t < :from or t >= :to;

\echo Joins and signals
with joins as (select min(t) - :from as ms from e where event = 'join' group by device),
     signals as (select device, min(t) as t from e where event = 'signal' group by device),
     -- Each signalled device's first read started after its signal that worked.
     reads as (select min(r.t) - :from as ms
                 from signals s join e r on r.device = s.device and r.event = 'snapshot' and r.detail = '200' and r.t - r.ms >= s.t
                group by s.device)
select (select count(*) from joins) as devices_joined,
       (select ms from joins order by ms offset ceil(0.99 * :devices)::int - 1 limit 1) as ms_99pct_joined,
       (select ms from joins order by ms offset :devices - 1 limit 1) as ms_all_joined,
       (select count(*) from signals) as devices_signalled,
       (select max(t) - :from from signals) as ms_last_signal,
       (select count(*) from reads) as devices_read_after_signal,
       (select max(ms) from reads) as ms_last_read_after_signal;

\echo Snapshot reads, by status
select coalesce(detail, 'all') as status, count(*) as reads,
       round(count(*) * 1000.0 / greatest((select max(t) from e) - :from, 1), 1) as per_s,
       percentile_disc(0.5) within group (order by ms) as p50_ms,
       percentile_disc(0.95) within group (order by ms) as p95_ms,
       percentile_disc(0.99) within group (order by ms) as p99_ms,
       max(ms) as max_ms
  from e where event = 'snapshot'
 group by rollup (detail) order by detail nulls first;

\echo Refusals, drops and errors from Realtime, by reason
select event, detail as reason, count(*) from e
 where event in ('refused', 'drop', 'system')
 group by event, detail order by count(*) desc;
