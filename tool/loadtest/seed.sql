-- Load test devices, registered in bulk as realtime_push_register stores them:
-- a random topic and secret per device, the secret's sha256 in the table. Run
-- as the postgres role (it writes auth.users directly), with psql:
--
--   psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 -v devices=1000 -v users=1000 -v inbox=1 \
--     -f tool/loadtest/seed.sql > devices.csv
--
-- It first deletes the users of the previous run (email loadtest-…@example.invalid)
-- and everything they own, then makes :users users, :inbox unread notifications
-- for each, and :devices devices spread evenly over the users. stdout gets
-- topic,secret for each device: what device.js reads. devices=0 and users=0
-- only clean up.

-- Unseen for 60 days, a device is not signalled when it goes: the cleanup must
-- not spend the tenant's events per second.
update public.realtime_push_devices
   set seen_at = now() - interval '61 days'
 where user_id in (select id from auth.users where email like 'loadtest-%@example.invalid');
delete from auth.users where email like 'loadtest-%@example.invalid';

create temp table loadtest_users as
select n, gen_random_uuid() as id from generate_series(0, :users - 1) n;

-- 32 random bytes in base64url without padding, as the device makes them.
create temp table loadtest_devices as
select n,
       translate(encode(sha256(convert_to(gen_random_uuid()::text, 'UTF8')), 'base64'), '+/=', '-_') as topic,
       translate(encode(sha256(convert_to(gen_random_uuid()::text, 'UTF8')), 'base64'), '+/=', '-_') as secret
  from generate_series(0, :devices - 1) n;

insert into auth.users (id, aud, role, email, created_at, updated_at)
select id, 'authenticated', 'authenticated', 'loadtest-' || n || '@example.invalid', now(), now()
  from loadtest_users;

-- Before the devices, so these sends signal nobody.
insert into public.realtime_push_notifications (user_id, key, title, body)
select u.id, 'loadtest-inbox-' || k, 'Load test ' || k, 'An unread notification already in the inbox'
  from loadtest_users u cross join generate_series(1, :inbox) k;

insert into public.realtime_push_devices (topic, user_id, secret_hash, platform)
select d.topic, u.id, sha256(convert_to(d.secret, 'UTF8')), 'android'
  from loadtest_devices d join loadtest_users u on u.n = d.n % :users;

copy (select topic, secret from loadtest_devices order by n) to stdout with (format csv, header);
