-- Tests for supabase/realtime_push.sql on a plain Postgres. Run it with
-- tool/test_sql.sh. The first part stands in for what a Supabase project
-- already has; it is not part of what users install.

set client_min_messages = warning;

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;

create schema auth;
grant usage on schema auth to anon, authenticated, service_role;
create table auth.users (id uuid primary key);
create table auth.sessions (
  id      uuid primary key,
  user_id uuid not null references auth.users (id) on delete cascade
);
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;
create function auth.jwt() returns jsonb language sql stable as $$
  select nullif(current_setting('request.jwt.claims', true), '')::jsonb
$$;

-- Records every call; fails while test.realtime_down is 'on'.
create schema realtime;
create table realtime.sent (
  id      bigserial primary key,
  payload jsonb,
  event   text,
  topic   text,
  private boolean
);
create function realtime.send(payload jsonb, event text, topic text, private boolean default true)
returns void language plpgsql as $$
begin
  if current_setting('test.realtime_down', true) = 'on' then
    raise exception 'realtime is down';
  end if;
  insert into realtime.sent (payload, event, topic, private) values (payload, event, topic, private);
end
$$;

-- What Realtime checks a private join against: it inserts a row for the topic
-- with each extension, sets realtime.topic and the role, and reads them back.
create table realtime.messages (
  id        bigserial primary key,
  topic     text not null,
  extension text not null
);
alter table realtime.messages enable row level security;
grant usage on schema realtime to anon, authenticated;
grant select, insert on realtime.messages to anon, authenticated;
create function realtime.topic() returns text language sql stable as $$
  select nullif(current_setting('realtime.topic', true), '')::text
$$;

-- pg_net: records every post. Renamed away, it stands for a project without it.
create schema net;
create table net.posted (
  id      bigserial primary key,
  url     text,
  body    jsonb,
  headers jsonb
);
create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}',
                              headers jsonb default '{"Content-Type": "application/json"}',
                              timeout_milliseconds integer default 5000)
returns bigint language sql as $$
  insert into net.posted (url, body, headers) values (url, body, headers) returning id
$$;

-- What a Supabase project grants on new objects in public, so the script's
-- revokes are really exercised.
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

-- =============================================================================
-- Helpers
-- =============================================================================

create schema test;
grant usage on schema test to public;

-- Acts as p_role (signed in as p_user, in session p_session, if given) until
-- the transaction ends.
create function test.act_as(p_role text, p_user uuid default null, p_session uuid default null)
returns void language plpgsql as $$
begin
  perform set_config('role', p_role, true);
  perform set_config('request.jwt.claim.sub', coalesce(p_user::text, ''), true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_user, 'session_id', p_session)::text, true);
end
$$;

create function test.expect_error(p_sql text, p_state text) returns void language plpgsql as $$
declare
  v_state text;
begin
  begin
    execute p_sql;
  exception when others then
    v_state := sqlstate;
  end;
  if v_state is distinct from p_state then
    raise exception 'expected % but got % from: %', p_state, coalesce(v_state, 'no error'), p_sql;
  end if;
end
$$;

-- A valid 43-character topic or secret that is still readable in the tests.
create function test.pad43(p text) returns text language sql immutable as $$
  select rpad(p, 43, '_')
$$;

insert into auth.users (id)
values (md5('alice')::uuid), (md5('bob')::uuid), (md5('carol')::uuid), (md5('dave')::uuid);

-- =============================================================================
-- The script, twice
-- =============================================================================

\echo '== install the script, then install it again'
\ir ../realtime_push.sql
\ir ../realtime_push.sql

\echo '== an install of 0.1.0 gets expires_at and send_at, and its 6-argument realtime_push_send is replaced'
-- Their select policy, without send_at, which the script replaces.
drop policy realtime_push_notifications_own on public.realtime_push_notifications;
create policy realtime_push_notifications_own on public.realtime_push_notifications
  for select to authenticated using (user_id = (select auth.uid()));
alter table public.realtime_push_notifications drop column expires_at, drop column send_at;
drop function public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text);
drop function public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text);
drop function public.realtime_push_signal_due();
create function public.realtime_push_send(p_user uuid, p_key text, p_title text, p_body text default '',
                                          p_data jsonb default '{}', p_silent boolean default false)
returns bigint language sql as $$ select null::bigint $$;
\ir ../realtime_push.sql

\echo '== an install from before send_at gets the column, and its 7-argument send and send_many are replaced'
-- Their select policy, without send_at, which the script replaces.
drop policy realtime_push_notifications_own on public.realtime_push_notifications;
create policy realtime_push_notifications_own on public.realtime_push_notifications
  for select to authenticated using (user_id = (select auth.uid()));
alter table public.realtime_push_notifications drop column send_at;
drop function public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text);
drop function public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text);
drop function public.realtime_push_signal_due();
create function public.realtime_push_send(p_user uuid, p_key text, p_title text, p_body text default '',
                                          p_data jsonb default '{}', p_silent boolean default false,
                                          p_expires_at timestamptz default null)
returns bigint language sql as $$ select null::bigint $$;
create function public.realtime_push_send_many(p_users uuid[], p_key text, p_title text, p_body text default '',
                                               p_data jsonb default '{}', p_silent boolean default false,
                                               p_expires_at timestamptz default null)
returns setof bigint language sql as $$ select null::bigint $$;
\ir ../realtime_push.sql

\echo '== an install from before p_device gets the column, its 8-argument send and send_many and 1-argument signal are replaced, and device health gets topic'
alter table public.realtime_push_notifications drop column device;
drop function public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text);
drop function public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text);
drop function public.realtime_push_signal(uuid[], text[]);
create function public.realtime_push_send(p_user uuid, p_key text, p_title text, p_body text default '',
                                          p_data jsonb default '{}', p_silent boolean default false,
                                          p_expires_at timestamptz default null, p_send_at timestamptz default null)
returns bigint language sql as $$ select null::bigint $$;
create function public.realtime_push_send_many(p_users uuid[], p_key text, p_title text, p_body text default '',
                                               p_data jsonb default '{}', p_silent boolean default false,
                                               p_expires_at timestamptz default null, p_send_at timestamptz default null)
returns setof bigint language sql as $$ select null::bigint $$;
create function public.realtime_push_signal(p_users uuid[]) returns void language sql as $$ select null $$;
drop view public.realtime_push_device_health;
create view public.realtime_push_device_health as
select d.user_id, d.seen_at, d.info, d.reported_at, null::text as problem from public.realtime_push_devices d;
\ir ../realtime_push.sql

do $$
begin
  assert (select count(*) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'realtime\_push\_%') = 28,
         'twenty-eight functions, no duplicates';
  assert (select count(*) from pg_trigger
           where tgrelid = 'public.realtime_push_notifications'::regclass and not tgisinternal) = 3,
         'three triggers';
  assert (select count(*) from pg_trigger
           where tgrelid = 'public.realtime_push_devices'::regclass and not tgisinternal) = 1,
         'one trigger on devices';
  assert (select count(*) from pg_policies where tablename = 'realtime_push_notifications') = 1,
         'one policy on notifications';
  assert (select count(*) from pg_policies where tablename = 'realtime_push_devices') = 0,
         'no policy on devices';
  assert (select count(*) from pg_policies where schemaname = 'realtime' and tablename = 'messages') = 1,
         'one policy on realtime.messages';
  assert (select array_agg(private_channels) from public.realtime_push_config) = array[false],
         'one config row, private channels off';
  assert (select relrowsecurity from pg_class where oid = 'public.realtime_push_devices'::regclass),
         'RLS on devices';
  assert (select relrowsecurity from pg_class where oid = 'public.realtime_push_notifications'::regclass),
         'RLS on notifications';
  assert (select count(*) from pg_indexes where tablename = 'realtime_push_devices') = 3,
         'three indexes on devices';
  assert (select count(*) from pg_constraint
           where conrelid = 'public.realtime_push_devices'::regclass and contype = 'f') = 2,
         'two foreign keys on devices, to the user and to the session';
  assert (select count(*) from pg_indexes where tablename = 'realtime_push_notifications') = 6,
         'six indexes on notifications';
  assert (select count(*) from pg_constraint
           where conrelid = 'public.realtime_push_notifications'::regclass and contype = 'f') = 2,
         'two foreign keys on notifications, to the user and to the device';
  assert (select array_agg(attname order by attnum) from pg_attribute
           where attrelid = 'public.realtime_push_device_health'::regclass and attnum > 0)
         = array['user_id', 'seen_at', 'info', 'reported_at', 'problem', 'topic']::name[],
         'device health shows the topic, and no secret';
  assert not exists (select 1 from pg_proc
                      where pronamespace = 'public'::regnamespace and proname like 'realtime\_push\_%'
                        and prosecdef and not ('search_path=""' = any (coalesce(proconfig, '{}')))),
         'every security definer function pins an empty search_path';
end
$$;

\echo '== running the script again keeps private_channels'
update public.realtime_push_config set private_channels = true;
\ir ../realtime_push.sql
do $$
begin
  assert (select array_agg(private_channels) from public.realtime_push_config) = array[true], 'still on, one row';
  update public.realtime_push_config set private_channels = false;
end
$$;

-- =============================================================================
-- Devices
-- =============================================================================

\echo '== register and re-register'
do $$
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_register(test.pad43('alice-phone'), test.pad43('alice-secret-1'));
  perform public.realtime_push_register(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  perform public.realtime_push_register(test.pad43('alice-tablet'), test.pad43('alice-secret-3'), 'android');
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform public.realtime_push_register(test.pad43('bob-phone'), test.pad43('bob-secret'));
  perform test.act_as('postgres');

  assert (select count(*) from public.realtime_push_devices) = 3, 'three devices';
  assert (select count(*) from public.realtime_push_devices where user_id = md5('alice')::uuid) = 2,
         'alice has two devices';
  assert (select secret_hash from public.realtime_push_devices where topic = test.pad43('alice-phone'))
         = sha256(convert_to(test.pad43('alice-secret-2'), 'UTF8')),
         're-registering replaces the secret hash';
  assert (select platform from public.realtime_push_devices where topic = test.pad43('bob-phone')) = 'android',
         'platform defaults to android';
end
$$;

\echo '== a topic owned by another user is refused'
do $$
begin
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.expect_error(
    $q$select public.realtime_push_register(test.pad43('alice-phone'), test.pad43('bob-secret'))$q$, '42501');
  perform test.act_as('postgres');

  assert (select user_id from public.realtime_push_devices where topic = test.pad43('alice-phone'))
         = md5('alice')::uuid, 'alice keeps her topic';
  assert (select secret_hash from public.realtime_push_devices where topic = test.pad43('alice-phone'))
         = sha256(convert_to(test.pad43('alice-secret-2'), 'UTF8')), 'and her secret';
end
$$;

\echo '== invalid input is refused'
do $$
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.expect_error($q$select public.realtime_push_register(repeat('a', 42), test.pad43('s'))$q$, '22023');
  perform test.expect_error($q$select public.realtime_push_register(repeat('a', 44), test.pad43('s'))$q$, '22023');
  perform test.expect_error($q$select public.realtime_push_register(repeat('a', 42) || '=', test.pad43('s'))$q$, '22023');
  perform test.expect_error($q$select public.realtime_push_register(repeat('a', 42) || '+', test.pad43('s'))$q$, '22023');
  perform test.expect_error($q$select public.realtime_push_register(null, test.pad43('s'))$q$, '22023');
  perform test.expect_error($q$select public.realtime_push_register(test.pad43('alice-x'), 'short')$q$, '22023');
  perform test.expect_error($q$select public.realtime_push_register(test.pad43('alice-x'), null)$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_register(test.pad43('alice-x'), test.pad43('s'), 'macos')$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_register(test.pad43('alice-x'), test.pad43('s'), null)$q$, '22023');
  perform test.act_as('authenticated');
  perform test.expect_error($q$select public.realtime_push_register(test.pad43('nobody'), test.pad43('s'))$q$, '42501');
  perform test.act_as('postgres');

  assert (select count(*) from public.realtime_push_devices) = 3, 'nothing new was registered';
end
$$;

-- =============================================================================
-- Permissions
-- =============================================================================

\echo '== permissions'
do $$
declare
  r    record;
  priv text;
begin
  -- Read from the catalog: some refused calls give the same 42501 either way.
  for r in
    select *
      from (values
        ('public.realtime_push_register(text, text, text)', array['authenticated']),
        ('public.realtime_push_unregister(text)', array['authenticated']),
        ('public.realtime_push_mark_read(text)', array['authenticated']),
        ('public.realtime_push_mark_all_read()', array['authenticated']),
        ('public.realtime_push_send_test(text, text)', array['authenticated']),
        ('public.realtime_push_snapshot(text, text)', array['anon', 'authenticated']),
        ('public.realtime_push_reply(text, text, text, text)', array['anon', 'authenticated']),
        ('public.realtime_push_read(text, text, text)', array['anon', 'authenticated']),
        ('public.realtime_push_action(text, text, text, text)', array['anon', 'authenticated']),
        ('public.realtime_push_report(text, text, jsonb)', array['anon', 'authenticated']),
        ('public.realtime_push_delivered(text, text, jsonb)', array['anon', 'authenticated']),
        ('public.realtime_push_subscribe(text, text, jsonb)', array['anon', 'authenticated']),
        ('public.realtime_push_wake_web(text[])', array[]::text[]),
        ('public.realtime_push_web_gone(text[])', array[]::text[]),
        ('public.realtime_push_wake_apns(text[], jsonb)', array[]::text[]),
        ('public.realtime_push_apns_take(text[])', array[]::text[]),
        ('public.realtime_push_apns_result(text[], jsonb)', array[]::text[]),
        ('public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text)', array[]::text[]),
        ('public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text)',
         array[]::text[]),
        ('public.realtime_push_signal(uuid[], text[])', array[]::text[]),
        ('public.realtime_push_signal_due()', array[]::text[]),
        ('public.realtime_push_snapshot_for(uuid)', array[]::text[]),
        ('public.realtime_push_reply_for(uuid, text, text)', array[]::text[]),
        ('public.realtime_push_read_for(uuid, text)', array[]::text[]),
        ('public.realtime_push_action_for(uuid, text, text)', array[]::text[]),
        ('public.realtime_push_notifications_changed()', array[]::text[]),
        ('public.realtime_push_devices_deleted()', array[]::text[]),
        ('public.realtime_push_check(uuid)', array[]::text[])
      ) as t (fn, allowed),
      unnest(array['anon', 'authenticated']) as who
  loop
    assert has_function_privilege(r.who, r.fn, 'execute') = (r.who = any (r.allowed)),
           format('%s execute on %s', r.who, r.fn);
  end loop;
  assert has_function_privilege('service_role',
                                'public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text)',
                                'execute'), 'service_role execute on send';
  assert has_function_privilege('service_role',
                                'public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text)',
                                'execute'),
         'service_role execute on send_many';
  assert has_function_privilege('service_role', 'public.realtime_push_signal(uuid[], text[])', 'execute'),
         'service_role execute on signal';
  assert has_function_privilege('service_role', 'public.realtime_push_signal_due()', 'execute'),
         'service_role execute on signal_due';
  assert has_function_privilege('service_role', 'public.realtime_push_check(uuid)', 'execute'),
         'service_role execute on check';
  assert has_function_privilege('service_role', 'public.realtime_push_web_gone(text[])', 'execute'),
         'service_role execute on web_gone';
  assert has_function_privilege('service_role', 'public.realtime_push_apns_take(text[])', 'execute'),
         'service_role execute on apns_take';
  assert has_function_privilege('service_role', 'public.realtime_push_apns_result(text[], jsonb)', 'execute'),
         'service_role execute on apns_result';

  foreach priv in array array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger'] loop
    assert not has_table_privilege('anon', 'public.realtime_push_web_config', priv), 'anon ' || priv || ' on web config';
    assert not has_table_privilege('authenticated', 'public.realtime_push_web_config', priv),
           'authenticated ' || priv || ' on web config';
    assert not has_table_privilege('anon', 'public.realtime_push_apns_config', priv), 'anon ' || priv || ' on apns config';
    assert not has_table_privilege('authenticated', 'public.realtime_push_apns_config', priv),
           'authenticated ' || priv || ' on apns config';
    assert not has_table_privilege('anon', 'public.realtime_push_config', priv), 'anon ' || priv || ' on config';
    assert not has_table_privilege('authenticated', 'public.realtime_push_config', priv),
           'authenticated ' || priv || ' on config';
    assert not has_table_privilege('anon', 'public.realtime_push_due', priv), 'anon ' || priv || ' on due';
    assert not has_table_privilege('authenticated', 'public.realtime_push_due', priv), 'authenticated ' || priv || ' on due';
    assert not has_table_privilege('anon', 'public.realtime_push_deliveries', priv), 'anon ' || priv || ' on deliveries';
    assert not has_table_privilege('authenticated', 'public.realtime_push_deliveries', priv),
           'authenticated ' || priv || ' on deliveries';
    assert not has_table_privilege('anon', 'public.realtime_push_devices', priv), 'anon ' || priv || ' on devices';
    assert not has_table_privilege('authenticated', 'public.realtime_push_devices', priv),
           'authenticated ' || priv || ' on devices';
    assert not has_table_privilege('anon', 'public.realtime_push_notifications', priv),
           'anon ' || priv || ' on notifications';
    assert has_table_privilege('authenticated', 'public.realtime_push_notifications', priv) = (priv = 'select'),
           'authenticated ' || priv || ' on notifications';
    assert not has_table_privilege('anon', 'public.realtime_push_device_health', priv), 'anon ' || priv || ' on device health';
    assert not has_table_privilege('authenticated', 'public.realtime_push_device_health', priv),
           'authenticated ' || priv || ' on device health';
  end loop;
  assert has_table_privilege('service_role', 'public.realtime_push_device_health', 'select'),
         'service_role select on device health';

  perform test.act_as('anon');
  perform test.expect_error($q$select public.realtime_push_register(test.pad43('anon'), test.pad43('s'))$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_unregister(test.pad43('alice-phone'))$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_mark_read('k')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_mark_all_read()$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_send_test()$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_send(md5('alice')::uuid, 'k', 't')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_send_many(array[md5('alice')::uuid], 'k', 't')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_signal(array[md5('alice')::uuid])$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_signal_due()$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_snapshot_for(md5('alice')::uuid)$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_reply_for(md5('alice')::uuid, 'k', 'hi')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_read_for(md5('alice')::uuid, 'k')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_action_for(md5('alice')::uuid, 'k', 'a')$q$, '42501');
  perform test.expect_error($q$select * from public.realtime_push_devices$q$, '42501');
  perform test.expect_error($q$select * from public.realtime_push_notifications$q$, '42501');
  perform test.expect_error($q$select * from public.realtime_push_device_health$q$, '42501');
  perform public.realtime_push_snapshot(test.pad43('x'), test.pad43('y'));
  perform public.realtime_push_reply(test.pad43('x'), test.pad43('y'), 'k', 'hi');
  perform public.realtime_push_read(test.pad43('x'), test.pad43('y'), 'k');
  perform public.realtime_push_action(test.pad43('x'), test.pad43('y'), 'k', 'a');
  perform public.realtime_push_report(test.pad43('x'), test.pad43('y'), '{}');
  perform public.realtime_push_delivered(test.pad43('x'), test.pad43('y'), '[]');

  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.expect_error($q$select public.realtime_push_send(md5('alice')::uuid, 'k', 't')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_send_many(array[md5('alice')::uuid], 'k', 't')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_signal(array[md5('alice')::uuid])$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_signal_due()$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_snapshot_for(md5('alice')::uuid)$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_reply_for(md5('alice')::uuid, 'k', 'hi')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_read_for(md5('alice')::uuid, 'k')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_action_for(md5('alice')::uuid, 'k', 'a')$q$, '42501');
  perform test.expect_error($q$select * from public.realtime_push_devices$q$, '42501');
  perform test.expect_error($q$select * from public.realtime_push_device_health$q$, '42501');
  perform test.expect_error(
    $q$insert into public.realtime_push_notifications (user_id, key, title) values (md5('alice')::uuid, 'k', 't')$q$,
    '42501');
  perform test.expect_error($q$update public.realtime_push_notifications set read_at = now()$q$, '42501');
  perform test.expect_error($q$delete from public.realtime_push_notifications$q$, '42501');
  perform public.realtime_push_snapshot(test.pad43('x'), test.pad43('y'));
  perform public.realtime_push_reply(test.pad43('x'), test.pad43('y'), 'k', 'hi');
  perform public.realtime_push_read(test.pad43('x'), test.pad43('y'), 'k');
  perform public.realtime_push_action(test.pad43('x'), test.pad43('y'), 'k', 'a');
  perform public.realtime_push_report(test.pad43('x'), test.pad43('y'), '{}');
  perform public.realtime_push_delivered(test.pad43('x'), test.pad43('y'), '[]');

  perform test.act_as('service_role');
  perform public.realtime_push_signal(null);
  perform public.realtime_push_signal('{}');
  perform public.realtime_push_signal_due();
  perform count(*) from public.realtime_push_device_health;
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Snapshot
-- =============================================================================

\echo '== the snapshot needs the right pair, and says null otherwise'
do $$
declare
  v jsonb;
begin
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-1')) is null,
         'replaced secret';
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('bob-secret')) is null,
         'another device''s secret';
  assert public.realtime_push_snapshot(test.pad43('nobody'), test.pad43('alice-secret-2')) is null,
         'unknown topic';
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), null) is null, 'null secret';
  assert public.realtime_push_snapshot(null, null) is null, 'null pair';
  v := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  perform test.act_as('postgres');

  assert v = '{"badge": 0, "more": 0, "notifications": []}'::jsonb, format('empty snapshot, got %s', v);
end
$$;

\echo '== the snapshot stamps seen_at, at most once a minute'
do $$
begin
  update public.realtime_push_devices set seen_at = now() - interval '2 minutes'
   where topic = test.pad43('alice-phone');
  perform test.act_as('anon');
  perform public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  perform test.act_as('postgres');
  assert (select seen_at from public.realtime_push_devices where topic = test.pad43('alice-phone')) = now(),
         'a stale seen_at is stamped';

  update public.realtime_push_devices set seen_at = now() - interval '30 seconds'
   where topic = test.pad43('alice-phone');
  perform test.act_as('anon');
  perform public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  perform test.act_as('postgres');
  assert (select seen_at from public.realtime_push_devices where topic = test.pad43('alice-phone'))
         = now() - interval '30 seconds', 'a recent seen_at is left alone';
end
$$;

\echo '== send, the exact snapshot shape and the signal'
do $$
declare
  v_id   bigint;
  v      jsonb;
  -- Rows written in this transaction are created at now(): the time is that, in milliseconds.
  v_time bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  truncate realtime.sent;
  perform test.act_as('service_role');
  v_id := public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'See you at 3', '{"route": "/chat/42"}');
  perform test.act_as('anon');
  v := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  perform test.act_as('postgres');

  assert v = jsonb_build_object(
           'badge', 1, 'more', 0,
           'notifications', jsonb_build_array(jsonb_build_object(
             'id', 'chat:42', 'revision', v_id, 'title', 'Ana', 'body', 'See you at 3',
             'silent', false, 'data', '{"route": "/chat/42"}'::jsonb, 'time', v_time, 'expiresAt', null,
             'markRead', true))),
         format('snapshot shape, got %s', v);

  assert (select count(*) from realtime.sent) = 2, 'one signal per device of alice';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'on her topics';
  assert (select bool_and(payload = '{}'::jsonb and event = 'changed' and not private) from realtime.sent),
         'an empty, public "changed" broadcast';

  truncate realtime.sent;
  perform test.act_as('service_role');
  v_id := public.realtime_push_send(md5('bob')::uuid, 'hello', 'Hi');
  perform test.act_as('anon');
  v := public.realtime_push_snapshot(test.pad43('bob-phone'), test.pad43('bob-secret'));
  perform test.act_as('postgres');

  assert v = jsonb_build_object(
           'badge', 1, 'more', 0,
           'notifications', jsonb_build_array(jsonb_build_object(
             'id', 'hello', 'revision', v_id, 'title', 'Hi', 'body', '', 'silent', false, 'data', '{}'::jsonb,
             'time', v_time, 'expiresAt', null, 'markRead', true))),
         format('defaults for body, data and silent, got %s', v);
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('bob-phone')],
         'only bob''s device is signalled';

  -- A trigger passing null columns must not fail the write it runs in.
  perform test.act_as('service_role');
  v_id := public.realtime_push_send(md5('alice')::uuid, 'nulls', 't', null, null, null);
  perform test.act_as('postgres');
  assert (select (body, data, silent) = ('', '{}'::jsonb, false) from public.realtime_push_notifications where id = v_id),
         'a null body, data and silent take their defaults';
  delete from public.realtime_push_notifications where id = v_id;

  perform test.act_as('service_role');
  perform test.expect_error($q$select public.realtime_push_send(md5('alice')::uuid, 'k', 't', '', '[]')$q$, '23514');
  perform test.expect_error($q$select public.realtime_push_send(md5('alice')::uuid, '', 't')$q$, '23514');
  perform test.expect_error($q$select public.realtime_push_send(md5('alice')::uuid, 'k', null)$q$, '23502');
  perform test.expect_error($q$select public.realtime_push_send(md5('nobody')::uuid, 'k', 't')$q$, '23503');
  perform test.act_as('postgres');
end
$$;

\echo '== send_many: one statement for every listed user, each device signalled once'
do $$
declare
  v_ids bigint[];
begin
  truncate realtime.sent;
  perform test.act_as('service_role');
  -- carol has no device; alice is listed twice.
  v_ids := array(select public.realtime_push_send_many(
             array[md5('alice')::uuid, md5('carol')::uuid, md5('alice')::uuid], 'route:7', 'New route', null, null, null));
  perform test.act_as('postgres');

  assert cardinality(v_ids) = 2, format('one row per user, got %s', v_ids);
  assert (select count(*) from public.realtime_push_notifications where id = any (v_ids) and user_id = md5('alice')::uuid) = 1
     and (select count(*) from public.realtime_push_notifications where id = any (v_ids) and user_id = md5('carol')::uuid) = 1,
         'alice listed twice gets one row, and carol one';
  assert (select bool_and((key, title, body, data, silent) = ('route:7', 'New route', '', '{}'::jsonb, false))
            from public.realtime_push_notifications where id = any (v_ids)),
         'the same notification, a null body, data and silent taking their defaults';
  -- Two statements would signal alice's devices twice.
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'each device of the listed users once, and not bob''s';

  truncate realtime.sent;
  perform test.act_as('service_role');
  v_ids := array(select public.realtime_push_send_many(array[md5('bob')::uuid, null], 'route:8', 'Another route'));
  perform test.act_as('postgres');
  assert (select array_agg(user_id) from public.realtime_push_notifications where id = any (v_ids))
         = array[md5('bob')::uuid], 'a null user is skipped';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('bob-phone')],
         'only bob''s device is signalled';

  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_send_many(null, 'route:9', 't');
  perform public.realtime_push_send_many('{}', 'route:9', 't');
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_notifications where key = 'route:9'),
         'null or empty users insert nothing';
  assert not exists (select 1 from realtime.sent), 'and signal nobody';

  perform test.act_as('service_role');
  v_ids := array(select public.realtime_push_send_many(
             array[md5('alice')::uuid, md5('bob')::uuid], 'route:10', 'Expired route', '', '{}', false,
             now() - interval '1 minute'));
  perform test.act_as('postgres');
  assert (select bool_and(expires_at = now() - interval '1 minute')
            from public.realtime_push_notifications where id = any (v_ids)) and cardinality(v_ids) = 2,
         'p_expires_at is stored on every row';
  assert not (public.realtime_push_snapshot_for(md5('alice')::uuid) -> 'notifications') @> '[{"id": "route:10"}]'
     and not (public.realtime_push_snapshot_for(md5('bob')::uuid) -> 'notifications') @> '[{"id": "route:10"}]',
         'an expired send_many is in nobody''s snapshot';
end
$$;

\echo '== one notification per key: the newest unread row, newest key first'
do $$
declare
  a1 bigint;
  a2 bigint;
  a3 bigint;
  b1 bigint;
  b2 bigint;
  v  jsonb;
  v_time bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  a1 := public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'one');
  b1 := public.realtime_push_send(md5('alice')::uuid, 'chat:7', 'Bruno', 'hey', '{}', true);
  a2 := public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  a3 := public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'three');
  perform test.act_as('postgres');

  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert v = jsonb_build_object(
           'badge', 4, 'more', 0,
           'notifications', jsonb_build_array(
             jsonb_build_object('id', 'chat:42', 'revision', a3, 'title', 'Ana', 'body', 'three',
                                'silent', false, 'data', '{}'::jsonb, 'time', v_time, 'expiresAt', null,
                                'markRead', true),
             jsonb_build_object('id', 'chat:7', 'revision', b1, 'title', 'Bruno', 'body', 'hey',
                                'silent', true, 'data', '{}'::jsonb, 'time', v_time, 'expiresAt', null,
                                'markRead', true))),
         format('grouped by key, got %s', v);

  update public.realtime_push_notifications set read_at = now() where id = a3;
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert (v ->> 'badge')::int = 3, format('badge after one read, got %s', v);
  assert (v #>> '{notifications,0,revision}')::bigint = a2 and v #>> '{notifications,0,body}' = 'two',
         format('the newest unread row of the key takes over, got %s', v);
  update public.realtime_push_notifications set read_at = now() where id = a1;
  update public.realtime_push_notifications set read_at = null where id = a3;
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert (v ->> 'badge')::int = 3 and (v #>> '{notifications,0,revision}')::bigint = a3,
         format('an older read row hides nothing newer, got %s', v);

  perform test.act_as('service_role');
  b2 := public.realtime_push_send(md5('alice')::uuid, 'chat:7', 'Bruno', 'again');
  perform test.act_as('postgres');
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert v #>> '{notifications,0,id}' = 'chat:7' and (v #>> '{notifications,0,revision}')::bigint = b2,
         format('a new row moves its key to the top, got %s', v);
  assert v #>> '{notifications,1,id}' = 'chat:42', format('and the other key follows, got %s', v);
end
$$;

\echo '== at most 20 keys; the badge counts every unread row, more the keys left out'
do $$
declare
  v jsonb;
begin
  perform test.act_as('service_role');
  for i in 1..25 loop
    perform public.realtime_push_send(md5('carol')::uuid, 'k' || i, 'title ' || i);
  end loop;
  perform public.realtime_push_send(md5('carol')::uuid, 'k25', 'title 25 again');
  perform test.act_as('postgres');

  v := public.realtime_push_snapshot_for(md5('carol')::uuid);
  assert (v ->> 'badge')::int = 26, format('badge, got %s', v ->> 'badge');
  assert jsonb_array_length(v -> 'notifications') = 20, 'twenty notifications';
  assert v #>> '{notifications,0,id}' = 'k25' and v #>> '{notifications,0,title}' = 'title 25 again',
         'the newest key first';
  assert v #>> '{notifications,19,id}' = 'k6', 'the oldest five keys are left out';
  assert (v ->> 'more')::int = 5, format('more, got %s', v ->> 'more');
end
$$;

\echo '== an expired row is in neither the snapshot nor the badge, and does not bring back an older row of its key'
do $$
declare
  v_ends bigint := (extract(epoch from now() + interval '1 hour') * 1000)::bigint;
  v      jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'order', 'Being prepared');
  perform public.realtime_push_send(md5('alice')::uuid, 'order', 'Driver arriving, code 1234',
                                    p_expires_at => now() - interval '1 second');
  perform public.realtime_push_send(md5('alice')::uuid, 'code', 'Your code', '', '{}', false, now() - interval '1 second');
  perform public.realtime_push_send(md5('alice')::uuid, 'offer', 'Old offer',
                                    p_expires_at => now() - interval '1 second');
  perform public.realtime_push_send(md5('alice')::uuid, 'offer', 'Ends tonight',
                                    p_expires_at => now() + interval '1 hour');
  -- The calls from before p_expires_at still work.
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'one', '{}', false);
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  perform test.act_as('postgres');

  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].id') = '["chat:42", "offer"]'::jsonb,
         format('a key whose newest row expired is left out, older rows included, got %s', v);
  assert (v ->> 'badge')::int = 3, format('the badge counts neither those nor an expired older row, got %s', v);
  assert v #> '{notifications,0,expiresAt}' = 'null'::jsonb and (v #>> '{notifications,1,expiresAt}')::bigint = v_ends,
         format('expiresAt in milliseconds, null without one, got %s', v);
end
$$;

\echo '== realtime_push_check finds nothing to report in the default inbox'
do $$
declare
  v text[];
begin
  perform test.act_as('service_role');
  v := array(select coalesce(c.id, '-') || ': ' || c.problem from public.realtime_push_check(md5('carol')::uuid) c);
  assert v = '{}', format('twenty notifications and more, got %s', v);
  v := array(select coalesce(c.id, '-') || ': ' || c.problem from public.realtime_push_check(md5('alice')::uuid) c);
  assert v = '{}', format('expiresAt, as a number and as null, got %s', v);
  perform test.act_as('postgres');
end
$$;

\echo '== an infinite expires_at or send_at does not fail the snapshot'
do $$
declare
  v_time bigint := (extract(epoch from now()) * 1000)::bigint;
  v      jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'hi');
  perform public.realtime_push_send(md5('alice')::uuid, 'offer', 'No end date', p_expires_at => 'infinity');
  perform public.realtime_push_send_many(array[md5('alice')::uuid], 'gone', 'Already over', p_expires_at => '-infinity');
  perform public.realtime_push_send(md5('alice')::uuid, 'late', 'Due since ever', p_send_at => '-infinity');
  perform public.realtime_push_send(md5('alice')::uuid, 'never', 'Never due', p_send_at => 'infinity');
  perform test.act_as('postgres');

  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].id') = '["late", "offer", "chat:42"]'::jsonb
     and (v ->> 'badge')::int = 3,
         format('expires_at infinity is kept, -infinity left out; send_at -infinity is due, infinity never; got %s', v);
  assert v #> '{notifications,1,expiresAt}' = 'null'::jsonb, format('''infinity'' never expires, got %s', v);
  assert (v #>> '{notifications,0,time}')::bigint = v_time,
         format('send_at ''-infinity'' takes the time the row was written, got %s', v);
end
$$;

\echo '== a row not due yet is in neither the snapshot nor the badge, signals nobody, and is signalled once due'
do $$
declare
  v_due    bigint;
  v_booked bigint;
  v_soon   bigint;
  v        jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  v_booked := public.realtime_push_send(md5('alice')::uuid, 'appt', 'Booked for 9:00');
  perform test.act_as('postgres');
  truncate realtime.sent;

  perform test.act_as('service_role');
  v_soon := public.realtime_push_send(md5('alice')::uuid, 'appt', 'In one hour', p_send_at => now() + interval '1 hour');
  perform public.realtime_push_send_many(array[md5('alice')::uuid, md5('carol')::uuid], 'pay', 'Payment due today',
                                         '', '{}', false, null, now() + interval '1 hour');
  -- Already expired when it becomes due: never shown.
  perform public.realtime_push_send(md5('alice')::uuid, 'code', 'Your code', p_expires_at => now() - interval '1 second',
                                    p_send_at => now() + interval '1 hour');
  perform test.act_as('postgres');

  assert not exists (select 1 from realtime.sent), 'inserting rows not due yet signals nobody';
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].revision') = jsonb_build_array(v_booked)
     and (v ->> 'badge')::int = 1 and (v ->> 'more')::int = 0,
         format('only the due row, which the newer row of its key does not hide before it is due, got %s', v);
  assert public.realtime_push_snapshot_for(md5('carol')::uuid) = '{"badge": 0, "more": 0, "notifications": []}'::jsonb,
         'send_many waits too';
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert (select array_agg(id) from public.realtime_push_notifications) = array[v_booked],
         'alice''s select on the table shows her due row, not the ones not due yet';
  perform test.act_as('postgres');

  -- Reading now would cancel what the user has not seen yet.
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_read('pay');
  perform public.realtime_push_mark_all_read();
  perform test.act_as('anon');
  perform public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'appt');
  perform test.act_as('postgres');
  assert (select count(*) from public.realtime_push_notifications where read_at is null and send_at is not null) = 4,
         'reading leaves the rows not due yet unread';
  assert (select read_at is not null from public.realtime_push_notifications where id = v_booked), 'and reads the due one';
  update public.realtime_push_notifications set read_at = null where id = v_booked;

  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal_due();
  perform test.act_as('postgres');
  assert not exists (select 1 from realtime.sent), 'signal_due signals nobody before the time';

  -- An hour later: the rows, written an hour ago, became due 30 s ago, and the last run was a minute ago.
  update public.realtime_push_due set signalled_until = now() - interval '1 minute';
  update public.realtime_push_notifications
     set created_at = now() - interval '1 hour', send_at = now() - interval '30 seconds'
   where send_at is not null;
  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal_due();
  perform test.act_as('postgres');
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'signal_due signals each of alice''s devices once, and carol has none';

  v_due := (extract(epoch from now() - interval '30 seconds') * 1000)::bigint;
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].id') = '["pay", "appt"]'::jsonb,
         format('the due rows show, the expired one does not, got %s', v);
  assert (v #>> '{notifications,1,revision}')::bigint = v_soon and v #>> '{notifications,1,title}' = 'In one hour'
     and (v #>> '{notifications,1,time}')::bigint = v_due and (v #>> '{notifications,0,time}')::bigint = v_due,
         format('the scheduled row replaces the older one of its key, with its due time as time, got %s', v);
  assert (v ->> 'badge')::int = 3, format('the badge counts both rows of appt and pay, got %s', v);
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert (select count(*) from public.realtime_push_notifications) = 4
     and exists (select 1 from public.realtime_push_notifications where id = v_soon),
         'once due, her select shows all four';
  perform test.act_as('postgres');

  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal_due();
  perform test.act_as('postgres');
  assert not exists (select 1 from realtime.sent), 'the next run starts where the last one stopped';

  -- The last run 60.5 s ago, and the rows due just after it: a run that came half a second late.
  update public.realtime_push_due set signalled_until = now() - interval '60.5 seconds';
  update public.realtime_push_notifications set send_at = now() - interval '60.2 seconds' where send_at is not null;
  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal_due();
  perform test.act_as('postgres');
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'a row due between two runs more than a minute apart is signalled';

  delete from public.realtime_push_due;
  update public.realtime_push_notifications set send_at = now() - interval '2 minutes' where send_at is not null;
  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal_due();
  perform test.act_as('postgres');
  assert not exists (select 1 from realtime.sent), 'the first run looks back one minute only';
end
$$;

\echo '== a newer row of its key read before a scheduled one is due replaced it for good'
do $$
declare
  v_reminder bigint;
  v          jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  -- 7:00, the reminder for 9:00; 8:00, a newer row of its key, which the user reads.
  v_reminder := public.realtime_push_send(md5('alice')::uuid, 'appointment:7', 'Dentist at 9:00',
                                          p_send_at => now() + interval '1 hour');
  perform public.realtime_push_send(md5('alice')::uuid, 'appointment:7', 'Moved to 10:30');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'hi');
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_read('appointment:7');
  perform test.act_as('postgres');
  assert (select read_at is null from public.realtime_push_notifications where id = v_reminder),
         'marking read leaves the reminder not due yet unread';

  -- 9:00: the reminder is due, 55 minutes after the read.
  update public.realtime_push_notifications set read_at = now() - interval '55 minutes' where read_at is not null;
  update public.realtime_push_notifications set send_at = now() - interval '30 seconds' where id = v_reminder;
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].id') = '["chat:42"]'::jsonb and (v ->> 'badge')::int = 1,
         format('the key stays hidden and uncounted, got %s', v);

  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'appointment:7', 'Starts in 5 minutes');
  perform test.act_as('postgres');
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert v #>> '{notifications,0,title}' = 'Starts in 5 minutes' and (v ->> 'badge')::int = 2,
         format('a newer row shows, and the badge still leaves the replaced reminder out, got %s', v);
end
$$;

\echo '== a row whose transaction commits after a newer row of its key was read still shows'
do $$
declare
  v_late bigint;
  v      jsonb;
begin
  delete from public.realtime_push_notifications;
  -- Transaction A takes its id at insert and stays open. One session plays it
  -- by taking the id now and writing the row only after the read, when A commits.
  v_late := nextval(pg_get_serial_sequence('public.realtime_push_notifications', 'id'));
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_read('chat:42');
  perform test.act_as('postgres');
  insert into public.realtime_push_notifications (id, user_id, key, title, body)
    overriding system value values (v_late, md5('alice')::uuid, 'chat:42', 'Ana', 'one');

  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert (v #>> '{notifications,0,revision}')::bigint = v_late and (v ->> 'badge')::int = 1,
         format('the read could not see it, so it is listed and counted, got %s', v);
end
$$;

\echo '== the badge leaves out a scheduled row that a newer row of its key replaced while it waited'
do $$
declare
  v jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  -- 8:00: the reminder for 9:00, a newer row of its key, and a bill for 9:00.
  perform public.realtime_push_send(md5('alice')::uuid, 'appointment:7', 'Dentist at 9:00',
                                    p_send_at => now() + interval '1 hour');
  perform public.realtime_push_send(md5('alice')::uuid, 'appointment:7', 'Moved to 10:30');
  perform public.realtime_push_send(md5('alice')::uuid, 'pay', 'Payment due today', p_send_at => now() + interval '1 hour');
  perform test.act_as('postgres');
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert v #>> '{notifications,0,title}' = 'Moved to 10:30' and (v ->> 'badge')::int = 1,
         format('before 9:00 only the newer row counts, got %s', v);

  -- 9:00: the rows were written an hour ago, and the scheduled ones are due.
  update public.realtime_push_notifications
     set created_at = created_at - interval '1 hour', send_at = send_at - interval '1 hour 30 seconds';
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].title') = '["Payment due today", "Moved to 10:30"]'::jsonb
     and (v ->> 'badge')::int = 2,
         format('the replaced reminder, never shown, does not raise the badge; the bill does, got %s', v);

  -- A newer row of the bill's key, after the bill was shown: like a chat, both count.
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'pay', 'Still due today');
  perform test.act_as('postgres');
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert (v ->> 'badge')::int = 3, format('a scheduled row that was shown still counts, got %s', v);
end
$$;

\echo '== a key with 8,000 unread rows and as many read ones between them stays fast'
-- Both rules above used to scan the key for every row, scheduled or not,
-- which passed anon's 3 s statement_timeout. Interleaved, so no plan skips that.
delete from public.realtime_push_notifications;
insert into public.realtime_push_notifications (user_id, key, title, read_at)
select md5('alice')::uuid, 'chat:1', 'm', case when g % 2 = 1 then now() end
  from generate_series(1, 16000) g;
analyze public.realtime_push_notifications;
begin;
set local statement_timeout = '500ms';
do $$
declare
  v jsonb := public.realtime_push_snapshot_for(md5('alice')::uuid);
begin
  assert (v ->> 'badge')::int = 8000, format('every unread row counts, got %s', v ->> 'badge');
end
$$;
commit;

\echo '== so does one of 8,000 unread rows sent with p_send_at, a second apart'
-- The badge rule then looked up the newer rows of the key for each row.
delete from public.realtime_push_notifications;
insert into public.realtime_push_notifications (user_id, key, title, created_at, send_at)
select md5('alice')::uuid, 'chat:1', 'm', now() - make_interval(secs => 8000 - g), now() - make_interval(secs => 8000 - g)
  from generate_series(1, 8000) g;
analyze public.realtime_push_notifications;
begin;
set local statement_timeout = '500ms';
do $$
declare
  v jsonb := public.realtime_push_snapshot_for(md5('alice')::uuid);
begin
  assert (v ->> 'badge')::int = 8000, format('every row was shown when due, so each counts, got %s', v ->> 'badge');
end
$$;
commit;

\echo '== a key with 8,000 rows for the phone and 8,000 for the tablet between them stays fast on each'
-- The device filter must not bring back a scan of the key per row.
delete from public.realtime_push_notifications;
insert into public.realtime_push_notifications (user_id, key, title, device, created_at, send_at)
select md5('alice')::uuid, 'chat:1', 'm', test.pad43(case when g % 2 = 1 then 'alice-phone' else 'alice-tablet' end),
       now() - make_interval(secs => 16000 - g), now() - make_interval(secs => 16000 - g)
  from generate_series(1, 16000) g;
analyze public.realtime_push_notifications;
begin;
set local statement_timeout = '500ms';
do $$
declare
  v jsonb;
begin
  perform test.act_as('anon');
  v := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  assert (v ->> 'badge')::int = 8000, format('the phone counts its own rows, got %s', v ->> 'badge');
end
$$;
do $$
declare
  v jsonb := public.realtime_push_snapshot(test.pad43('alice-tablet'), test.pad43('alice-secret-3'));
begin
  assert (v ->> 'badge')::int = 8000, format('so does the tablet, got %s', v ->> 'badge');
  perform test.act_as('postgres');
end
$$;
commit;

\echo '== so does the phone on a key with 8,000 of its scheduled rows between 8,000 rows the tablet read'
-- The hide rule walked the tablet's newer read rows for each of the phone's
-- scheduled rows. Other users' rows make the planner look the user up by
-- index, as on a real project.
delete from public.realtime_push_notifications;
insert into auth.users (id) select md5('other-' || g)::uuid from generate_series(1, 2000) g;
insert into public.realtime_push_notifications (user_id, key, title, read_at)
select md5('other-' || (1 + g % 2000))::uuid, 'k' || (g % 7), 'm', case when g % 3 = 0 then now() end
  from generate_series(1, 16000) g;
insert into public.realtime_push_notifications (user_id, key, title, device, created_at, send_at, read_at)
select md5('alice')::uuid, 'chat:1', 'm', test.pad43(case when g % 2 = 1 then 'alice-phone' else 'alice-tablet' end),
       now() - make_interval(secs => 16000 - g),
       case when g % 2 = 1 then now() - make_interval(secs => 16000 - g) end,
       case when g % 2 = 0 then now() end
  from generate_series(1, 16000) g;
analyze public.realtime_push_notifications;
begin;
set local statement_timeout = '500ms';
do $$
declare
  v jsonb;
begin
  perform test.act_as('anon');
  v := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  assert (v ->> 'badge')::int = 8000, format('the tablet''s read rows hide none of the phone''s, got %s', v ->> 'badge');
  perform test.act_as('postgres');
end
$$;
commit;
delete from auth.users where id in (select md5('other-' || g)::uuid from generate_series(1, 2000) g);

\echo '== deleting 16,000 unread rows of one key stays fast'
-- The delete trigger looked for an older unread row once per deleted row, and
-- each lookup walked the deleted rows still in the index.
delete from public.realtime_push_notifications;
insert into public.realtime_push_notifications (user_id, key, title)
select md5('alice')::uuid, 'chat:1', 'm' from generate_series(1, 16000);
analyze public.realtime_push_notifications;
begin;
set local statement_timeout = '500ms';
-- The plan Postgres picks on a big table, where hashing every unread row costs more.
set local enable_hashjoin = off;
set local enable_mergejoin = off;
delete from public.realtime_push_notifications where user_id = md5('alice')::uuid;
commit;

\echo '== mark_read clears a key, for its owner only, with one signal'
do $$
declare
  v jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'one');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:7', 'Bruno', 'hey');
  perform public.realtime_push_send(md5('bob')::uuid, 'chat:42', 'Ana', 'for bob');
  perform test.act_as('postgres');
  truncate realtime.sent;

  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_read('chat:42');
  assert (select count(*) from public.realtime_push_notifications) = 3, 'alice reads her own three rows';
  assert not exists (select 1 from public.realtime_push_notifications where user_id <> md5('alice')::uuid),
         'and nobody else''s';
  perform test.act_as('postgres');

  assert not exists (select 1 from public.realtime_push_notifications
                      where user_id = md5('alice')::uuid and key = 'chat:42' and read_at is null),
         'alice''s chat:42 is read';
  assert (select count(*) from public.realtime_push_notifications
           where user_id = md5('bob')::uuid and read_at is null) = 1, 'bob''s chat:42 is untouched';
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert (v ->> 'badge')::int = 1 and jsonb_array_length(v -> 'notifications') = 1
         and v #>> '{notifications,0,id}' = 'chat:7', format('only chat:7 is left, got %s', v);
  assert (select count(*) from realtime.sent) = 2, 'two rows read, still one signal per device';

  truncate realtime.sent;
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_read('chat:42');
  perform test.act_as('postgres');
  assert (select count(*) from realtime.sent) = 0, 'nothing to mark, no signal';

  delete from public.realtime_push_notifications where user_id = md5('bob')::uuid;
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('bob-phone')],
         'a delete signals too';

  truncate realtime.sent;
  delete from public.realtime_push_notifications where read_at is not null;
  assert (select count(*) from realtime.sent) = 0, 'trimming read rows wakes nobody';
end
$$;

\echo '== deleting an expired or not yet due row signals nobody, deleting live unread rows signals once'
do $$
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'code', 'Your code', p_expires_at => now() - interval '1 second');
  perform public.realtime_push_send(md5('alice')::uuid, 'appt', 'Dentist at 9:00', p_send_at => now() + interval '1 hour');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'one');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  perform test.act_as('postgres');

  truncate realtime.sent;
  delete from public.realtime_push_notifications where key = 'code';
  assert not exists (select 1 from realtime.sent), 'deleting an expired unread row signals nobody';
  delete from public.realtime_push_notifications where key = 'appt';
  assert not exists (select 1 from realtime.sent), 'nor does deleting one not due yet';
  delete from public.realtime_push_notifications where key = 'chat:42';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'deleting two live unread rows signals each of alice''s devices once';
end
$$;

\echo '== deleting a read or expired row that hid an older unread row of its key signals once'
do $$
declare
  v jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  -- 8:00: a visit for 9:00, and a newer row of its key.
  perform public.realtime_push_send(md5('alice')::uuid, 'visit', 'Visit at 9:00', p_send_at => now() + interval '1 hour');
  perform public.realtime_push_send(md5('alice')::uuid, 'visit', 'Visit moved');
  perform public.realtime_push_send(md5('alice')::uuid, 'code', 'Code 1');
  perform public.realtime_push_send(md5('alice')::uuid, 'code', 'Code 2', p_expires_at => now() - interval '1 second');
  perform public.realtime_push_send(md5('alice')::uuid, 'appt', 'Dentist at 9:00');
  perform public.realtime_push_send(md5('alice')::uuid, 'appt', 'Moved to 10:30', p_send_at => now() + interval '1 hour');
  perform test.act_as('postgres');
  -- 9:00: the newer row was read at 8:00, before the visit was due, so it hides it.
  update public.realtime_push_notifications set read_at = now() - interval '1 hour' where title = 'Visit moved';
  update public.realtime_push_notifications set send_at = now() - interval '1 second' where title = 'Visit at 9:00';
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert not v @? '$.notifications[*] ? (@.title == "Visit at 9:00")', format('the read row hides the visit, got %s', v);

  truncate realtime.sent;
  delete from public.realtime_push_notifications where title = 'Visit moved';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'deleting the read row that hid the visit signals each of alice''s devices once';
  truncate realtime.sent;
  delete from public.realtime_push_notifications where title = 'Code 2';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'so does deleting the expired row that hid Code 1';
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_path_query_array(v, '$.notifications[*].title') = '["Dentist at 9:00", "Code 1", "Visit at 9:00"]'::jsonb,
         format('both come back, got %s', v);

  truncate realtime.sent;
  delete from public.realtime_push_notifications where title = 'Moved to 10:30';
  assert not exists (select 1 from realtime.sent), 'deleting a row not due yet still signals nobody';
end
$$;

\echo '== the README''s trim deletes old read and expired rows, a key''s whole run of expired ones at once, but not those hiding an older unread row, and wakes nobody'
do $$
declare
  v_before jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'old', 'Read long ago');
  perform public.realtime_push_send(md5('alice')::uuid, 'code', 'Your code', p_expires_at => now() - interval '31 days');
  -- Signed in three times, never read: each code hides the one before.
  perform public.realtime_push_send(md5('alice')::uuid, 'login-code', 'Code 1', p_expires_at => now() - interval '33 days');
  perform public.realtime_push_send(md5('alice')::uuid, 'login-code', 'Code 2', p_expires_at => now() - interval '32 days');
  perform public.realtime_push_send(md5('alice')::uuid, 'login-code', 'Code 3', p_expires_at => now() - interval '31 days');
  perform public.realtime_push_send(md5('alice')::uuid, 'order', 'Being prepared');
  perform public.realtime_push_send(md5('alice')::uuid, 'order', 'Driver arriving',
                                    p_expires_at => now() - interval '31 days');
  perform public.realtime_push_send(md5('alice')::uuid, 'appt', 'Dentist at 9:00');
  perform public.realtime_push_send(md5('alice')::uuid, 'appt', 'Moved to 10:30');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'hi');
  perform test.act_as('postgres');
  update public.realtime_push_notifications set read_at = now() - interval '31 days'
   where key = 'old' or title = 'Moved to 10:30';
  v_before := public.realtime_push_snapshot_for(md5('alice')::uuid);
  truncate realtime.sent;

  -- Verbatim from README.md, "5. Send a notification": keep the two in sync.
  delete from public.realtime_push_notifications n
   where (n.read_at < now() - interval '30 days' or n.expires_at < now() - interval '30 days')
     -- Not while it hides an older unread row of its key that has not expired,
     -- which would come back. An expired one never shows, hidden or not.
     and not exists (select 1 from public.realtime_push_notifications o
                      where o.user_id = n.user_id and o.key = n.key
                        and o.id < n.id and o.read_at is null
                        and (o.expires_at is null or o.expires_at > now()));

  assert (select array_agg(title order by id) from public.realtime_push_notifications)
         = array['Being prepared', 'Driver arriving', 'Dentist at 9:00', 'Moved to 10:30', 'Ana'],
         'the old read row and the old expired ones go; the ones hiding Being prepared and Dentist at 9:00 stay';
  assert not exists (select 1 from public.realtime_push_notifications where key = 'login-code'),
         'every old expired login-code goes in one run, not only the oldest';
  assert public.realtime_push_snapshot_for(md5('alice')::uuid) = v_before, 'the snapshot is the same';
  assert not exists (select 1 from realtime.sent), 'and nobody is signalled';
end
$$;

\echo '== mark_all_read clears every key of the caller only, with one signal'
do $$
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'one');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:7', 'Bruno', 'hey');
  perform public.realtime_push_send(md5('bob')::uuid, 'chat:42', 'Ana', 'for bob');
  perform test.act_as('postgres');
  truncate realtime.sent;

  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_all_read();
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'))
         = '{"badge": 0, "more": 0, "notifications": []}'::jsonb, 'alice''s next snapshot is empty';
  perform test.act_as('postgres');

  assert not exists (select 1 from public.realtime_push_notifications
                      where user_id = md5('alice')::uuid and read_at is null), 'every row of alice''s is read';
  assert (select count(*) from public.realtime_push_notifications
           where user_id = md5('bob')::uuid and read_at is null) = 1, 'bob''s is untouched';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'three rows read, one signal to each of alice''s devices';

  truncate realtime.sent;
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_all_read();
  perform test.act_as('postgres');
  assert (select count(*) from realtime.sent) = 0, 'nothing to mark, no signal';
end
$$;

\echo '== send_test sends to the caller only, at most once per 10 s, and a later call replaces the first'
do $$
declare
  v_first  bigint;
  v_second bigint;
  v        jsonb;
begin
  delete from public.realtime_push_notifications;
  truncate realtime.sent;
  perform test.act_as('authenticated', md5('alice')::uuid);
  v_first := public.realtime_push_send_test();
  perform test.act_as('postgres');

  assert (select (user_id, key, title, body) = (md5('alice')::uuid, 'realtime_push:test', 'Test notification', '')
            from public.realtime_push_notifications where id = v_first), 'the defaults, to alice';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'only alice''s devices are signalled';

  truncate realtime.sent;
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert public.realtime_push_send_test('Too soon') is null, 'a call within 10 s returns null';
  perform test.act_as('postgres');
  assert (select array_agg(id) from public.realtime_push_notifications) = array[v_first],
         'and leaves the first one alone';
  assert (select count(*) from realtime.sent) = 0, 'and sends no signal';

  update public.realtime_push_notifications set created_at = now() - interval '11 seconds' where id = v_first;
  perform test.act_as('authenticated', md5('alice')::uuid);
  v_second := public.realtime_push_send_test('Again', 'Still here');
  perform test.act_as('postgres');

  assert v_second is not null and (select array_agg(id) from public.realtime_push_notifications) = array[v_second],
         'a call 10 s later replaces the first, and nobody else got one';
  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert (v ->> 'badge')::int = 1 and jsonb_array_length(v -> 'notifications') = 1
         and v #>> '{notifications,0,title}' = 'Again' and v #>> '{notifications,0,body}' = 'Still here',
         format('one test notification, got %s', v);
  assert (select array_agg(distinct topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'still only alice''s devices';
end
$$;

\echo '== a failing realtime.send does not fail the write (two WARNINGs below are expected)'
do $$
declare
  v_id bigint;
begin
  truncate realtime.sent;
  perform set_config('test.realtime_down', 'on', true);
  perform test.act_as('service_role');
  v_id := public.realtime_push_send(md5('alice')::uuid, 'chat:9', 'Caio', 'still saved');
  perform test.act_as('postgres');
  insert into public.realtime_push_devices (topic, user_id, secret_hash, platform)
  values (test.pad43('alice-old'), md5('alice')::uuid, '\x00', 'android');
  delete from public.realtime_push_devices where topic = test.pad43('alice-old');
  perform set_config('test.realtime_down', 'off', true);

  assert exists (select 1 from public.realtime_push_notifications where id = v_id), 'the row was written';
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-old')),
         'the device was deleted';
  assert (select count(*) from realtime.sent) = 0, 'and no signal went out';
end
$$;

-- =============================================================================
-- Replies
-- =============================================================================

\echo '== a reply needs the right pair, and the default refuses it'
do $$
declare
  v jsonb;
begin
  perform test.act_as('anon');
  assert public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-1'), 'chat:42', 'hi') is null,
         'replaced secret';
  assert public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('bob-secret'), 'chat:42', 'hi') is null,
         'another device''s secret';
  assert public.realtime_push_reply(test.pad43('nobody'), test.pad43('alice-secret-2'), 'chat:42', 'hi') is null,
         'unknown topic';
  assert public.realtime_push_reply(test.pad43('alice-phone'), null, 'chat:42', 'hi') is null, 'null secret';
  assert public.realtime_push_reply(test.pad43('nobody'), test.pad43('s'), null, null) is null,
         'a wrong pair is null before the rest is looked at';

  -- The inbox never offers the Reply action; a reply that comes anyway is refused, not dropped.
  perform test.expect_error(
    $q$select public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42', 'hi')$q$,
    '0A000');
  perform test.expect_error(
    $q$select public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42', ' ')$q$,
    '22023');
  perform test.expect_error(
    $q$select public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42', null)$q$,
    '22023');
  perform test.expect_error(
    $q$select public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-2'), '', 'hi')$q$,
    '22023');
  perform test.act_as('postgres');

  v := public.realtime_push_snapshot_for(md5('alice')::uuid);
  assert jsonb_array_length(v -> 'notifications') > 0
         and not exists (select 1 from jsonb_array_elements(v -> 'notifications') e where e ? 'reply'),
         format('the inbox snapshot does not offer the Reply action, got %s', v);
end
$$;

-- =============================================================================
-- Mark as read
-- =============================================================================

\echo '== mark as read needs the right pair, and reads that key on every device'
do $$
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'one');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'two');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:7', 'Bruno', 'hey');
  perform public.realtime_push_send(md5('bob')::uuid, 'chat:42', 'Ana', 'for bob');
  perform test.act_as('postgres');
  truncate realtime.sent;

  perform test.act_as('anon');
  assert public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-1'), 'chat:42') is null,
         'replaced secret';
  assert public.realtime_push_read(test.pad43('alice-phone'), test.pad43('bob-secret'), 'chat:42') is null,
         'another device''s secret';
  assert public.realtime_push_read(test.pad43('nobody'), test.pad43('alice-secret-2'), 'chat:42') is null,
         'unknown topic';
  assert public.realtime_push_read(test.pad43('alice-phone'), null, 'chat:42') is null, 'null secret';
  assert public.realtime_push_read(test.pad43('nobody'), test.pad43('s'), null) is null,
         'a wrong pair is null before the id is looked at';
  perform test.expect_error(
    $q$select public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), '')$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), null)$q$, '22023');
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_notifications where read_at is not null),
         'a refused call reads nothing';
  assert (select count(*) from realtime.sent) = 0, 'and signals nobody';

  perform test.act_as('anon');
  assert public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42') is true,
         'the right pair answers true';
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_notifications
                      where user_id = md5('alice')::uuid and key = 'chat:42' and read_at is null),
         'alice''s chat:42 is read';
  assert (select count(*) from public.realtime_push_notifications where read_at is null) = 2,
         'her chat:7 and bob''s chat:42 are not';
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-phone'), 'push:' || test.pad43('alice-tablet')],
         'two rows read, one signal to each of alice''s devices';
end
$$;

-- =============================================================================
-- One device (p_device)
-- =============================================================================

\echo '== a row for one device is listed, counted and signalled on that device only'
do $$
declare
  v_phone  jsonb;
  v_tablet jsonb;
  v_id     bigint;
  v_ids    bigint[];
begin
  delete from public.realtime_push_notifications;
  truncate realtime.sent;
  perform test.act_as('service_role');
  v_id := public.realtime_push_send(md5('alice')::uuid, 'update', 'Update the app', p_device => test.pad43('alice-tablet'));
  perform test.act_as('postgres');
  assert (select device from public.realtime_push_notifications where id = v_id) = test.pad43('alice-tablet'),
         'the device is stored on the row';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-tablet')],
         'only the tablet is signalled';

  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'to every device');
  perform public.realtime_push_send(md5('alice')::uuid, 'chat:42', 'Ana', 'to the tablet', p_device => test.pad43('alice-tablet'));
  perform public.realtime_push_send(md5('alice')::uuid, 'update', 'Update the app', p_device => test.pad43('alice-phone'));
  perform test.act_as('anon');
  v_phone := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  v_tablet := public.realtime_push_snapshot(test.pad43('alice-tablet'), test.pad43('alice-secret-3'));
  perform test.act_as('postgres');
  assert jsonb_path_query_array(v_phone, '$.notifications[*].body') = '["", "to every device"]'
     and (v_phone ->> 'badge')::int = 2,
         format('the phone lists its update and the row for every device, not the tablet''s, got %s', v_phone);
  assert jsonb_path_query_array(v_tablet, '$.notifications[*].body') = '["to the tablet", ""]'
     and (v_tablet ->> 'badge')::int = 3,
         format('on the tablet its own chat:42 replaces the one for every device, and all three count, got %s', v_tablet);

  -- "Mark as read" on the tablet reads what the tablet lists, not the phone's update.
  truncate realtime.sent;
  perform test.act_as('anon');
  perform public.realtime_push_read(test.pad43('alice-tablet'), test.pad43('alice-secret-3'), 'update');
  perform test.act_as('postgres');
  assert (select array_agg(device) from public.realtime_push_notifications where key = 'update' and read_at is null)
         = array[test.pad43('alice-phone')], 'the phone''s update is still unread';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-tablet')],
         'and only the tablet is signalled';

  -- The app's mark_read reads the key on every device.
  truncate realtime.sent;
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_mark_read('update');
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_notifications where key = 'update' and read_at is null),
         'mark_read reads every device''s row of the key';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-phone')],
         'and signals the phone, whose row it read';

  -- Deleting a live unread row of one device signals that device.
  truncate realtime.sent;
  delete from public.realtime_push_notifications where body = 'to the tablet';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-tablet')],
         'deleting the tablet''s chat:42 signals the tablet only';

  perform test.act_as('service_role');
  perform test.expect_error(
    $q$select public.realtime_push_send(md5('alice')::uuid, 'k', 't', p_device => test.pad43('bob-phone'))$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_send(md5('alice')::uuid, 'k', 't', p_device => test.pad43('nobody'))$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_send_many(array[md5('alice')::uuid, md5('bob')::uuid], 'k', 't',
                                             p_device => test.pad43('alice-phone'))$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_send_many(array[md5('alice')::uuid], 'k', 't', p_device => test.pad43('nobody'))$q$,
    '22023');
  v_ids := array(select public.realtime_push_send_many(array[md5('alice')::uuid, null], 'k', 't',
                                                        p_device => test.pad43('alice-phone')));
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_notifications where key = 'k' and not id = any (v_ids)),
         'a device of another user, or none, is refused and stores nothing';
  assert (select array_agg(device) from public.realtime_push_notifications where id = any (v_ids))
         = array[test.pad43('alice-phone')], 'send_many takes a device of its one user';

  perform test.act_as('service_role');
  assert (select array_agg(topic order by topic) from public.realtime_push_device_health where user_id = md5('alice')::uuid)
         = array[test.pad43('alice-phone'), test.pad43('alice-tablet')], 'device health shows what p_device takes';
  perform test.act_as('postgres');
end
$$;

\echo '== a scheduled row for one device signals that device once due'
do $$
begin
  delete from public.realtime_push_notifications;
  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'appt', 'Dentist', p_send_at => now() + interval '1 hour',
                                    p_device => test.pad43('alice-tablet'));
  perform public.realtime_push_send(md5('bob')::uuid, 'appt', 'Dentist', p_send_at => now() + interval '1 hour');
  perform test.act_as('postgres');
  assert not exists (select 1 from realtime.sent), 'not due yet: nobody is signalled';

  update public.realtime_push_notifications set send_at = now() - interval '1 second';
  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal_due();
  perform test.act_as('postgres');
  assert (select array_agg(topic order by topic) from realtime.sent)
         = array['push:' || test.pad43('alice-tablet'), 'push:' || test.pad43('bob-phone')],
         'once due: alice''s tablet, not her phone, and every device of bob';
end
$$;

\echo '== a row for one device goes with the device'
do $$
declare
  v_id bigint;
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_register(test.pad43('alice-scanner'), test.pad43('alice-secret-4'));
  perform test.act_as('service_role');
  v_id := public.realtime_push_send(md5('alice')::uuid, 'update', 'Update the app', p_device => test.pad43('alice-scanner'));
  perform test.act_as('postgres');
  truncate realtime.sent;
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_unregister(test.pad43('alice-scanner'));
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_notifications where id = v_id), 'the row is deleted';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-scanner')],
         'and only the deleted device is told';
end
$$;

\echo '== "Mark as read" on the phone of a row for every device does not bring back the tablet''s row it replaced'
do $$
declare
  v jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'update', 'Update to 1.4', p_device => test.pad43('alice-tablet'));
  perform public.realtime_push_send(md5('alice')::uuid, 'update', 'Update to 1.5');
  perform test.act_as('anon');
  perform public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'update');
  v := public.realtime_push_snapshot(test.pad43('alice-tablet'), test.pad43('alice-secret-3'));
  assert v -> 'notifications' = '[]' and (v ->> 'badge')::int = 0,
         format('the tablet''s 1.4 was replaced by 1.5, so it is read with it, got %s', v);

  -- A newer row for the tablet is not the phone's to read.
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('alice')::uuid, 'update', 'Update to 1.6');
  perform public.realtime_push_send(md5('alice')::uuid, 'update', 'Update to 1.7', p_device => test.pad43('alice-tablet'));
  perform test.act_as('anon');
  perform public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'update');
  v := public.realtime_push_snapshot(test.pad43('alice-tablet'), test.pad43('alice-secret-3'));
  perform test.act_as('postgres');
  assert v #>> '{notifications,0,title}' = 'Update to 1.7' and (v ->> 'badge')::int = 1,
         format('the tablet''s 1.7 stays, got %s', v);
end
$$;

\echo '== a row the tablet read before a scheduled row was due hides it on the tablet only'
do $$
declare
  v_phone  jsonb;
  v_tablet jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  -- 8:00: the visit for 9:00, then a newer row of its key for the tablet, read there.
  perform public.realtime_push_send(md5('alice')::uuid, 'visit', 'Visit at 9:00', p_send_at => now() + interval '1 hour');
  perform public.realtime_push_send(md5('alice')::uuid, 'visit', 'Visit moved', p_device => test.pad43('alice-tablet'));
  perform test.act_as('anon');
  perform public.realtime_push_read(test.pad43('alice-tablet'), test.pad43('alice-secret-3'), 'visit');
  perform test.act_as('postgres');
  -- 9:00.
  update public.realtime_push_notifications
     set created_at = created_at - interval '1 hour', read_at = read_at - interval '1 hour',
         send_at = send_at - interval '1 hour 1 second';
  perform test.act_as('anon');
  v_phone := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  v_tablet := public.realtime_push_snapshot(test.pad43('alice-tablet'), test.pad43('alice-secret-3'));
  perform test.act_as('postgres');
  assert v_tablet -> 'notifications' = '[]', format('the tablet''s read row hides the visit there, got %s', v_tablet);
  assert v_phone #>> '{notifications,0,title}' = 'Visit at 9:00',
         format('the phone never listed that row, so it shows the visit, got %s', v_phone);
end
$$;

-- =============================================================================
-- Device health
-- =============================================================================

\echo '== a report needs the right pair, takes only a small object, keeps its known keys, and signals nothing'
do $$
declare
  v_info jsonb := '{"exempt": true, "notifications": true, "mutedChannels": [], "foregroundService": true,
                    "sdk": 35, "appVersion": "1.4.0", "locale": "pt-BR", "timeZone": "America/Recife"}';
begin
  truncate realtime.sent;
  perform test.act_as('anon');
  assert public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-1'), v_info) is null,
         'replaced secret';
  assert public.realtime_push_report(test.pad43('alice-phone'), test.pad43('bob-secret'), v_info) is null,
         'another device''s secret';
  assert public.realtime_push_report(test.pad43('nobody'), test.pad43('alice-secret-2'), v_info) is null,
         'unknown topic';
  assert public.realtime_push_report(test.pad43('alice-phone'), null, v_info) is null, 'null secret';
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_devices where info is not null or reported_at is not null),
         'a refused report stores nothing';

  perform test.act_as('anon');
  perform test.expect_error(
    $q$select public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'), '[]')$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'), null)$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'),
                                          jsonb_build_object('appVersion', repeat('x', 4096)))$q$, '22023');
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_devices where info is not null),
         'nor does one that is not an object, or too large';

  perform test.act_as('anon');
  assert public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'), v_info) is true,
         'the right pair answers true';
  perform test.act_as('postgres');
  assert (select (info, reported_at) = (v_info, now()) from public.realtime_push_devices
           where topic = test.pad43('alice-phone')), 'the info is stored with its time';
  assert (select count(*) from public.realtime_push_devices where info is not null) = 1, 'on that device only';
  assert (select count(*) from realtime.sent) = 0, 'and nobody is signalled';

  perform test.act_as('anon');
  assert public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'),
                                     v_info || '{"name": "x", "battery": 80}') is true,
         'keys this script does not know yet are no refusal';
  perform test.act_as('postgres');
  assert (select info from public.realtime_push_devices where topic = test.pad43('alice-phone')) = v_info,
         'they are left out, and the rest is stored';
end
$$;

\echo '== a delivery receipt needs the right pair, takes at most 50 items, stores once each item the snapshot lists, and signals nothing'
do $$
declare
  v_a     bigint;
  v_b     bigint;
  v_c     bigint;
  v_items jsonb;
begin
  delete from public.realtime_push_notifications;
  perform test.act_as('service_role');
  v_a := public.realtime_push_send(md5('alice')::uuid, 'a', 'A');
  v_b := public.realtime_push_send(md5('alice')::uuid, 'b', 'B', p_device => test.pad43('alice-phone'));
  v_c := public.realtime_push_send(md5('alice')::uuid, 'c', 'C', p_device => test.pad43('alice-tablet'));
  perform test.act_as('postgres');
  v_items := jsonb_build_array(jsonb_build_object('id', 'a', 'revision', v_a), jsonb_build_object('id', 'b', 'revision', v_b));
  truncate realtime.sent;
  perform test.act_as('anon');
  assert public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('alice-secret-1'), v_items) is null,
         'replaced secret';
  assert public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('bob-secret'), v_items) is null,
         'another device''s secret';
  assert public.realtime_push_delivered(test.pad43('nobody'), test.pad43('alice-secret-2'), v_items) is null,
         'unknown topic';
  perform test.expect_error(
    $q$select public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('alice-secret-2'), '{}')$q$, '22023');
  perform test.expect_error(
    $q$select public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('alice-secret-2'),
         (select jsonb_agg(jsonb_build_object('id', 'k' || n, 'revision', n)) from generate_series(1, 51) n))$q$, '22023');
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_deliveries), 'a refused receipt stores nothing';

  perform test.act_as('anon');
  assert public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('alice-secret-2'),
           jsonb_build_array(jsonb_build_object('id', 'a', 'revision', v_a - 1),
                             jsonb_build_object('id', 'x', 'revision', v_a),
                             jsonb_build_object('id', 'c', 'revision', v_c),
                             jsonb_build_object('id', 'a'), 'null'::jsonb)) is true,
         'items the snapshot does not list are no refusal';
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_deliveries),
         'but an old revision, an unknown id, another device''s row or an item without a revision stores nothing';

  perform test.act_as('anon');
  assert public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('alice-secret-2'), v_items) is true,
         'the right pair answers true';
  assert public.realtime_push_delivered(test.pad43('alice-phone'), test.pad43('alice-secret-2'), v_items) is true,
         'and again for the same receipt';
  perform test.act_as('postgres');
  assert (select array_agg(id || '@' || revision order by id) from public.realtime_push_deliveries
           where topic = test.pad43('alice-phone') and user_id = md5('alice')::uuid and delivered_at = now())
         = array['a@' || v_a, 'b@' || v_b], 'a row per item, with its device, its user and the time';
  assert (select count(*) from public.realtime_push_deliveries) = 2, 'once, and no other';
  assert (select count(*) from realtime.sent) = 0, 'and nobody is signalled';
  assert (select confdeltype from pg_constraint
           where conrelid = 'public.realtime_push_deliveries'::regclass and contype = 'f') = 'c',
         'the rows go with their device';
end
$$;

\echo '== device health flags each problem'
do $$
declare
  v_ok jsonb := '{"exempt": true, "notifications": true, "foregroundService": true, "sdk": 35, "appVersion": "1.4.0",
                  "mutedChannels": ["supabase_realtime_push_connection", "promotions"]}';
  v    text[];
begin
  perform test.act_as('anon');
  perform public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'), v_ok);
  perform public.realtime_push_report(test.pad43('alice-tablet'), test.pad43('alice-secret-3'),
    v_ok || '{"exempt": false, "notifications": false, "mutedChannels": ["supabase_realtime_push_messages.chat"]}');
  -- Odd values from a phone flag nothing, and must not make the view fail.
  perform public.realtime_push_report(test.pad43('bob-phone'), test.pad43('bob-secret'),
    '{"exempt": "no", "notifications": 0, "mutedChannels": 7, "timeZone": 7}');
  perform test.act_as('postgres');
  update public.realtime_push_devices set seen_at = now() where topic <> test.pad43('alice-tablet');
  update public.realtime_push_devices set seen_at = now() - interval '3 days' where topic = test.pad43('alice-tablet');

  perform test.act_as('service_role');
  -- alice's tablet (seen 3 days ago), her phone, then bob's phone.
  v := array(select coalesce(problem, '-') from public.realtime_push_device_health
              order by user_id = md5('bob')::uuid, seen_at);
  perform test.act_as('postgres');
  assert v = array['unseen for 2 days, not exempt, notifications off, channel off', '-', '-'],
         format('alice''s tablet has every problem, her phone (only the "connected" and an app channel off) and bob''s none, got %s', v);

  update public.realtime_push_devices set info = v_ok || '{"notifications": false}' where topic = test.pad43('alice-phone');
  assert (select problem from public.realtime_push_device_health
           where user_id = md5('alice')::uuid and seen_at = now()) = 'notifications off',
         'one problem alone';
  update public.realtime_push_devices set info = null, seen_at = now() where topic = test.pad43('alice-tablet');
  assert (select count(*) from public.realtime_push_device_health where problem is not null) = 1,
         'a device that never reported, seen today, has no problem';
end
$$;

-- =============================================================================
-- Device lifetime
-- =============================================================================

\echo '== unregister removes only the caller''s own device, and signals it'
do $$
begin
  truncate realtime.sent;
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform public.realtime_push_unregister(test.pad43('alice-tablet'));
  perform test.act_as('postgres');
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-tablet')),
         'bob cannot remove alice''s device';

  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_unregister(test.pad43('alice-tablet'));
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-tablet'), test.pad43('alice-secret-3')) is null,
         'an unregistered device gets null';
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-tablet')),
         'alice removed her tablet';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-phone')),
         'and kept her phone';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-tablet')],
         'the removed device, and only it, is told at once';
end
$$;

\echo '== registering drops the caller''s devices unseen for 60 days'
do $$
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_register(test.pad43('alice-tablet'), test.pad43('alice-secret-3'));
  perform test.act_as('postgres');
  update public.realtime_push_devices set seen_at = now() - interval '61 days'
   where topic in (test.pad43('alice-tablet'), test.pad43('bob-phone'));

  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.realtime_push_register(test.pad43('alice-phone'), test.pad43('alice-secret-2'));
  perform test.act_as('postgres');

  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-tablet')),
         'alice''s stale tablet is gone';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-phone')),
         'her phone stays';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('bob-phone')),
         'bob''s stale phone is not hers to drop';

  truncate realtime.sent;
  perform public.realtime_push_signal(array[md5('alice')::uuid, md5('bob')::uuid]);
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-phone')],
         'a device unseen for 60 days gets no signal';
end
$$;

\echo '== an 11th device deletes the caller''s device seen least recently, and signals it'
do $$
declare
  v_others bigint := (select count(*) from public.realtime_push_devices where user_id <> md5('carol')::uuid);
begin
  -- carol-1 was seen least recently, carol-10 most.
  for i in 1..10 loop
    perform test.act_as('authenticated', md5('carol')::uuid);
    perform public.realtime_push_register(test.pad43('carol-' || i), test.pad43('carol-secret-' || i));
    perform test.act_as('postgres');
    update public.realtime_push_devices set seen_at = now() - (11 - i) * interval '1 minute'
     where topic = test.pad43('carol-' || i);
  end loop;
  assert (select count(*) from public.realtime_push_devices where user_id = md5('carol')::uuid) = 10,
         'ten devices are all kept';

  truncate realtime.sent;
  perform test.act_as('authenticated', md5('carol')::uuid);
  perform public.realtime_push_register(test.pad43('carol-11'), test.pad43('carol-secret-11'));
  perform test.act_as('postgres');

  assert (select count(*) from public.realtime_push_devices where user_id = md5('carol')::uuid) = 10,
         'still ten devices';
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('carol-1')),
         'the one seen least recently is gone';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('carol-11')),
         'the new one is in';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('carol-1')],
         'the removed device, and only it, is told at once';
  assert (select count(*) from public.realtime_push_devices where user_id <> md5('carol')::uuid) = v_others,
         'nobody else''s devices are touched, not even bob''s stale phone';
end
$$;

\echo '== the device being registered is never the one removed'
do $$
begin
  -- Stamped after this transaction's now(), as by snapshot reads that started later.
  update public.realtime_push_devices set seen_at = now() + interval '2 minutes'
   where user_id = md5('carol')::uuid;
  update public.realtime_push_devices set seen_at = now() + interval '1 minute'
   where topic = test.pad43('carol-2');

  truncate realtime.sent;
  perform test.act_as('authenticated', md5('carol')::uuid);
  perform public.realtime_push_register(test.pad43('carol-12'), test.pad43('carol-secret-12'));
  perform test.act_as('postgres');

  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('carol-12')),
         'the new device stays, though its seen_at is the oldest';
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('carol-2')),
         'the least recently seen of the others goes instead';
  assert (select count(*) from public.realtime_push_devices where user_id = md5('carol')::uuid) = 10,
         'still ten devices';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('carol-2')],
         'and only it is signalled';
end
$$;

\echo '== ending a session deletes the device registered in it, and signals it'
do $$
declare
  s1 uuid := md5('dave-session-1')::uuid;
  s2 uuid := md5('dave-session-2')::uuid;
begin
  insert into auth.sessions (id, user_id) values (s1, md5('dave')::uuid), (s2, md5('dave')::uuid);
  perform test.act_as('authenticated', md5('dave')::uuid, s1);
  perform public.realtime_push_register(test.pad43('dave-phone'), test.pad43('dave-secret-1'));
  perform test.act_as('authenticated', md5('dave')::uuid, s2);
  perform public.realtime_push_register(test.pad43('dave-tablet'), test.pad43('dave-secret-2'));
  perform test.act_as('authenticated', md5('dave')::uuid);
  perform public.realtime_push_register(test.pad43('dave-watch'), test.pad43('dave-secret-3'));
  perform test.act_as('postgres');
  assert (select session_id from public.realtime_push_devices where topic = test.pad43('dave-phone')) = s1,
         'the device keeps the session it was registered in';
  assert (select session_id from public.realtime_push_devices where topic = test.pad43('dave-watch')) is null,
         'a token without a session leaves it null';

  -- What Supabase Auth does on sign-out, a password change or a revoked session.
  truncate realtime.sent;
  delete from auth.sessions where id = s1;

  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-phone')),
         'the device of the ended session is gone';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-tablet')),
         'the device of his other session stays';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('dave-phone')],
         'the removed device, and only it, is told at once';

  perform test.act_as('authenticated', md5('dave')::uuid, s1);
  perform test.expect_error(
    $q$select public.realtime_push_register(test.pad43('dave-phone'), test.pad43('dave-secret-1'))$q$, '23503');
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-phone')),
         'a session that ended cannot register the device again';
end
$$;

\echo '== re-registering moves the device to the new session; devices without one are left alone'
do $$
declare
  s2 uuid := md5('dave-session-2')::uuid;
  s3 uuid := md5('dave-session-3')::uuid;
begin
  insert into auth.sessions (id, user_id) values (s3, md5('dave')::uuid);
  perform test.act_as('authenticated', md5('dave')::uuid, s3);
  perform public.realtime_push_register(test.pad43('dave-tablet'), test.pad43('dave-secret-2'));
  perform test.act_as('postgres');
  assert (select session_id from public.realtime_push_devices where topic = test.pad43('dave-tablet')) = s3,
         'the device moved to the new session';

  delete from auth.sessions where id = s2;
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-tablet')),
         'ending its old session leaves it';

  -- Signing out everywhere ends every session of the user.
  truncate realtime.sent;
  delete from auth.sessions where user_id = md5('dave')::uuid;
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-tablet')),
         'ending its new session deletes it';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('dave-tablet')],
         'and signals it';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-watch')),
         'a device without a session is left alone';
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('alice-phone')),
         'and so is everybody else''s';
end
$$;

\echo '== with a publication for all tables, register, unregister and ending a session still delete devices'
do $$
declare
  s uuid := md5('dave-session-4')::uuid;
begin
  -- Postgres refuses a delete on a published table without a key, even when no row matches. Its warning
  -- that wal_level is not logical says nothing here.
  perform set_config('client_min_messages', 'error', true);
  create publication test_all for all tables;
  insert into auth.sessions (id, user_id) values (s, md5('dave')::uuid);
  perform test.act_as('authenticated', md5('dave')::uuid, s);
  perform public.realtime_push_register(test.pad43('dave-phone'), test.pad43('dave-secret-1'));
  perform public.realtime_push_register(test.pad43('dave-tablet'), test.pad43('dave-secret-2'));
  perform public.realtime_push_unregister(test.pad43('dave-phone'));
  perform test.act_as('postgres');
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-phone')),
         'unregister deleted the phone';
  delete from auth.sessions where id = s;
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('dave-tablet')),
         'ending the session deleted the tablet';
  drop publication test_all;
end
$$;

\echo '== deleting a user deletes their devices and notifications'
do $$
begin
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('bob')::uuid, 'k', 't');
  perform test.act_as('postgres');
  insert into public.realtime_push_devices (topic, user_id, secret_hash, platform)
  values (test.pad43('bob-tablet'), md5('bob')::uuid, '\x00', 'android');
  truncate realtime.sent;
  delete from auth.users where id = md5('bob')::uuid;
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('bob-tablet')],
         'bob''s live tablet is told at once, his phone unseen for 60 days is not';

  assert not exists (select 1 from public.realtime_push_devices where user_id = md5('bob')::uuid), 'devices';
  assert not exists (select 1 from public.realtime_push_notifications where user_id = md5('bob')::uuid),
         'notifications';
end
$$;

-- =============================================================================
-- Web
-- =============================================================================

\echo '== a web device registers, then stores its push subscription with its pair'
do $$
declare
  v_sub jsonb := '{"endpoint": "https://fcm.googleapis.com/fcm/send/erin-1", "expirationTime": null,
                   "keys": {"p256dh": "BPk", "auth": "au"}}';
  v_bad jsonb;
  v_endpoint text;
begin
  insert into auth.users (id) values (md5('erin')::uuid);
  perform test.act_as('authenticated', md5('erin')::uuid);
  perform public.realtime_push_register(test.pad43('erin-browser'), test.pad43('erin-secret-1'), 'web');
  perform public.realtime_push_register(test.pad43('erin-laptop'), test.pad43('erin-secret-2'), 'web');
  perform public.realtime_push_register(test.pad43('erin-phone'), test.pad43('erin-secret-3'));

  perform test.act_as('anon');
  assert public.realtime_push_subscribe(test.pad43('erin-browser'), test.pad43('erin-secret-2'), v_sub) is null,
         'a wrong pair gets null';
  assert public.realtime_push_subscribe(test.pad43('erin-phone'), test.pad43('erin-secret-3'), v_sub) is null,
         'so does an Android device';
  foreach v_bad in array array[
    null, 'null', '"https://fcm.googleapis.com/fcm/send/x"',
    '{"endpoint": "http://fcm.googleapis.com/fcm/send/x", "keys": {"p256dh": "p", "auth": "a"}}',
    '{"endpoint": 7, "keys": {"p256dh": "p", "auth": "a"}}',
    '{"endpoint": "https://fcm.googleapis.com/fcm/send/x", "keys": {"p256dh": "p"}}',
    jsonb_build_object('endpoint', 'https://fcm.googleapis.com/' || repeat('x', 4096), 'keys', '{"p256dh": "p", "auth": "a"}'::jsonb),
    -- Not a push service: the Edge Function would post wherever it says.
    '{"endpoint": "https://10.0.0.5/x", "keys": {"p256dh": "p", "auth": "a"}}',
    '{"endpoint": "https://fcm.googleapis.com.evil.example/x", "keys": {"p256dh": "p", "auth": "a"}}',
    '{"endpoint": "https://fcm.googleapis.com@evil.example/x", "keys": {"p256dh": "p", "auth": "a"}}'
  ]::jsonb[] loop
    perform test.expect_error(format('select public.realtime_push_subscribe(%L, %L, %L)',
                                     test.pad43('erin-browser'), test.pad43('erin-secret-1'), v_bad), '22023');
  end loop;
  foreach v_endpoint in array array[
    'https://updates.push.services.mozilla.com/wpush/v2/x', 'https://web.push.apple.com/x',
    'https://wns2-par02p.notify.windows.com/w/?token=x'] loop
    assert public.realtime_push_subscribe(test.pad43('erin-laptop'), test.pad43('erin-secret-2'),
             jsonb_build_object('endpoint', v_endpoint, 'keys', '{"p256dh": "p", "auth": "a"}'::jsonb)),
           format('Firefox, Safari and Edge are taken too: %s', v_endpoint);
  end loop;
  assert public.realtime_push_subscribe(test.pad43('erin-browser'), test.pad43('erin-secret-1'), v_sub),
         'the right pair stores it';
  perform test.act_as('postgres');

  assert (select subscription from public.realtime_push_devices where topic = test.pad43('erin-browser')) = v_sub,
         'as the browser gave it';
  assert (select platform from public.realtime_push_devices where topic = test.pad43('erin-browser')) = 'web',
         'on a web device';
  update public.realtime_push_devices set subscription = null where topic = test.pad43('erin-laptop');
  assert (select count(*) from public.realtime_push_devices where subscription is not null) = 1, 'and no other';
end
$$;

\echo '== a signal posts the web endpoints to the Edge Function, and signals Android over Realtime (a WARNING below is expected)'
do $$
begin
  truncate realtime.sent;
  truncate net.posted;
  perform test.act_as('service_role');
  perform public.realtime_push_signal(array[md5('erin')::uuid]);
  perform test.act_as('postgres');
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('erin-phone')],
         'without a config the phone is still signalled, and only it';
  assert not exists (select 1 from net.posted), 'and nothing is posted';

  insert into public.realtime_push_web_config (url, secret)
  values ('https://ref.supabase.co/functions/v1/realtime-push-web', 'web-secret');
  -- Seen only when woken: a quiet browser must still be woken.
  update public.realtime_push_devices set seen_at = now() - interval '61 days' where topic = test.pad43('erin-browser');
  truncate realtime.sent;
  perform test.act_as('service_role');
  perform public.realtime_push_signal(array[md5('erin')::uuid]);
  perform test.act_as('postgres');

  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('erin-phone')],
         'Realtime signals the phone only';
  assert (select array_agg(url) from net.posted) = array['https://ref.supabase.co/functions/v1/realtime-push-web'],
         'one post, to the configured function';
  assert (select body from net.posted) = '{"endpoints": ["https://fcm.googleapis.com/fcm/send/erin-1"]}',
         'with the endpoint of the subscribed browser, unseen for 61 days, and not the laptop without one';
  assert (select headers from net.posted)
         = '{"Content-Type": "application/json", "X-Realtime-Push-Secret": "web-secret"}',
         'and the secret';
end
$$;

\echo '== without pg_net, or with Realtime down, the other half still goes out (two WARNINGs below are expected)'
do $$
begin
  truncate realtime.sent;
  truncate net.posted;
  alter function net.http_post(text, jsonb, jsonb, jsonb, integer) rename to http_post_off;
  perform test.act_as('service_role');
  perform public.realtime_push_signal(array[md5('erin')::uuid]);
  perform test.act_as('postgres');
  alter function net.http_post_off(text, jsonb, jsonb, jsonb, integer) rename to http_post;
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('erin-phone')],
         'without pg_net the phone is still signalled';

  perform set_config('test.realtime_down', 'on', true);
  perform test.act_as('service_role');
  perform public.realtime_push_signal(array[md5('erin')::uuid]);
  perform test.act_as('postgres');
  perform set_config('test.realtime_down', 'off', true);
  assert (select count(*) from net.posted) = 1, 'and a failing realtime.send does not undo the web post';
end
$$;

\echo '== a gone endpoint loses its subscription, the device stays, and device health says so'
do $$
declare
  v text[];
begin
  perform test.act_as('service_role');
  perform public.realtime_push_web_gone(array['https://fcm.googleapis.com/fcm/send/erin-1', 'https://fcm.googleapis.com/fcm/send/nobody']);
  v := array(select coalesce(problem, '-') from public.realtime_push_device_health
              where user_id = md5('erin')::uuid order by problem nulls first);
  perform test.act_as('postgres');

  assert (select subscription from public.realtime_push_devices where topic = test.pad43('erin-browser')) is null,
         'the subscription is gone, the device stays';
  assert v = array['-', 'no push subscription', 'no push subscription'],
         format('the phone is fine, both browsers have no subscription, and 61 days unseen is no problem there, got %s', v);
end
$$;

\echo '== registering keeps a subscribed browser unseen for 60 days, and drops one without a subscription'
do $$
begin
  perform test.act_as('anon');
  perform public.realtime_push_subscribe(test.pad43('erin-browser'), test.pad43('erin-secret-1'),
    '{"endpoint": "https://fcm.googleapis.com/fcm/send/erin-2", "keys": {"p256dh": "p", "auth": "a"}}');
  perform test.act_as('postgres');
  update public.realtime_push_devices set seen_at = now() - interval '61 days'
   where topic in (test.pad43('erin-browser'), test.pad43('erin-laptop'));
  perform test.act_as('authenticated', md5('erin')::uuid);
  perform public.realtime_push_register(test.pad43('erin-phone'), test.pad43('erin-secret-3'));
  perform test.act_as('postgres');

  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('erin-browser')),
         'a browser reads only when woken: its push service says when it is gone';
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('erin-laptop')),
         'one without a subscription goes, as a phone would';
end
$$;

\echo '== a browser''s report is taken, and flags only what it says'
do $$
declare
  v_info jsonb := '{"notifications": true, "locale": "pt-BR", "timeZone": "America/Recife"}';
  v_problem text;
begin
  perform test.act_as('anon');
  assert public.realtime_push_report(test.pad43('erin-browser'), test.pad43('erin-secret-1'), v_info),
         'the keys a browser sends are all known';
  perform test.act_as('service_role');
  v_problem := (select problem from public.realtime_push_device_health where topic = test.pad43('erin-browser'));
  assert v_problem is null, format('without exempt, sdk or mutedChannels nothing is wrong, got %s', v_problem);

  perform test.act_as('anon');
  perform public.realtime_push_report(test.pad43('erin-browser'), test.pad43('erin-secret-1'),
                                      v_info || '{"notifications": false}');
  perform test.act_as('service_role');
  v_problem := (select problem from public.realtime_push_device_health where topic = test.pad43('erin-browser'));
  perform test.act_as('postgres');
  assert v_problem = 'notifications off', format('a refused permission is, got %s', v_problem);
end
$$;

\echo '== a row for a web device pushes that browser only, and only its snapshot lists it'
do $$
declare
  v jsonb;
begin
  truncate realtime.sent;
  truncate net.posted;
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('erin')::uuid, 'update', 'Update the app', p_device => test.pad43('erin-browser'));
  perform test.act_as('anon');
  v := public.realtime_push_snapshot(test.pad43('erin-browser'), test.pad43('erin-secret-1'));
  assert v #>> '{notifications,0,id}' = 'update', format('the browser lists it, got %s', v);
  v := public.realtime_push_snapshot(test.pad43('erin-phone'), test.pad43('erin-secret-3'));
  assert v -> 'notifications' = '[]', format('the phone does not, got %s', v);
  perform test.act_as('postgres');
  assert (select body from net.posted) = '{"endpoints": ["https://fcm.googleapis.com/fcm/send/erin-2"]}',
         'the browser is pushed';
  assert not exists (select 1 from realtime.sent), 'and the phone is not signalled';
end
$$;

\echo '== deleting a web device pushes it, so it reads null and unsubscribes'
do $$
begin
  perform test.act_as('anon');
  perform public.realtime_push_subscribe(test.pad43('erin-browser'), test.pad43('erin-secret-1'),
    '{"endpoint": "https://fcm.googleapis.com/fcm/send/erin-2", "keys": {"p256dh": "p", "auth": "a"}}');
  perform test.act_as('postgres');
  truncate realtime.sent;
  truncate net.posted;
  perform test.act_as('authenticated', md5('erin')::uuid);
  perform public.realtime_push_unregister(test.pad43('erin-browser'));
  perform test.act_as('postgres');

  assert (select body from net.posted) = '{"endpoints": ["https://fcm.googleapis.com/fcm/send/erin-2"]}', 'its endpoint is posted';
  assert not exists (select 1 from realtime.sent), 'and Realtime sends nothing';

  delete from auth.users where id = md5('erin')::uuid;
  delete from public.realtime_push_web_config;
end
$$;

-- =============================================================================
-- iOS
-- =============================================================================

\echo '== an iOS device registers, then stores its APNs token with its pair (a WARNING below is expected)'
do $$
declare
  v_sub jsonb := '{"token": "ab01", "env": "sandbox", "bundle": "dev.example.app"}';
  v_bad jsonb;
begin
  insert into auth.users (id) values (md5('frank')::uuid), (md5('grace')::uuid);
  perform test.act_as('authenticated', md5('frank')::uuid);
  perform public.realtime_push_register(test.pad43('frank-iphone'), test.pad43('frank-secret-1'), 'ios');
  perform public.realtime_push_register(test.pad43('frank-ipad'), test.pad43('frank-secret-2'), 'ios');
  perform public.realtime_push_register(test.pad43('frank-pixel'), test.pad43('frank-secret-3'));
  perform public.realtime_push_register(test.pad43('frank-browser'), test.pad43('frank-secret-4'), 'web');

  perform test.act_as('anon');
  assert public.realtime_push_subscribe(test.pad43('frank-iphone'), test.pad43('frank-secret-2'), v_sub) is null,
         'a wrong pair gets null';
  assert public.realtime_push_subscribe(test.pad43('frank-pixel'), test.pad43('frank-secret-3'), v_sub) is null,
         'so does an Android device';
  assert public.realtime_push_subscribe(test.pad43('frank-browser'), test.pad43('frank-secret-4'), v_sub) is null,
         'and a browser';
  assert public.realtime_push_subscribe(test.pad43('frank-iphone'), test.pad43('frank-secret-1'),
           '{"endpoint": "https://web.push.apple.com/x", "keys": {"p256dh": "p", "auth": "a"}}') is null,
         'an iPhone takes no browser subscription';
  foreach v_bad in array array[
    v_sub - 'env', v_sub - 'bundle', v_sub || '{"token": null}', v_sub || '{"token": ""}',
    -- The token goes in Apple's URL and the bundle in a header.
    v_sub || '{"token": "ab01/../x"}', v_sub || '{"bundle": "dev.example\r\nx: y"}',
    v_sub || '{"env": "https://evil.example"}', v_sub || jsonb_build_object('token', repeat('ab', 2048))
  ]::jsonb[] loop
    perform test.expect_error(format('select public.realtime_push_subscribe(%L, %L, %L)',
                                     test.pad43('frank-iphone'), test.pad43('frank-secret-1'), v_bad), '22023');
  end loop;
  assert public.realtime_push_subscribe(test.pad43('frank-iphone'), test.pad43('frank-secret-1'), v_sub),
         'the right pair stores it';
  perform test.act_as('postgres');
  assert (select subscription from public.realtime_push_devices where topic = test.pad43('frank-iphone')) = v_sub, 'as sent';
end
$$;

\echo '== a signal posts the topics of the iOS devices with a token, and no content; Realtime gets the Android one only'
do $$
begin
  truncate realtime.sent;
  truncate net.posted;
  insert into public.realtime_push_apns_config (url, secret)
  values ('https://ref.supabase.co/functions/v1/realtime-push-apns', 'apns-secret');
  -- Seen when the app opens: a quiet iPhone must still get its alerts.
  update public.realtime_push_devices set seen_at = now() - interval '61 days' where topic = test.pad43('frank-iphone');
  perform test.act_as('service_role');
  perform public.realtime_push_send(md5('frank')::uuid, 'chat:1', 'Ana', 'See you at 3');
  perform test.act_as('postgres');

  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('frank-pixel')], 'Realtime signals Android only';
  assert (select array_agg(url) from net.posted) = array['https://ref.supabase.co/functions/v1/realtime-push-apns'], 'one post';
  assert (select body from net.posted) = jsonb_build_object('topics', array[test.pad43('frank-iphone')], 'deleted', '[]'::jsonb),
         'the topic of the iPhone unseen for 61 days, not of the iPad without a token';
  assert (select headers ->> 'X-Realtime-Push-Secret' from net.posted) = 'apns-secret', 'and the secret';
end
$$;

\echo '== take gives each revision once, and an id that comes back at the same one is not new'
do $$
declare
  v jsonb;
  v_id bigint;
begin
  perform test.act_as('service_role');
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone'), test.pad43('frank-ipad'), test.pad43('frank-pixel')]);
  assert jsonb_array_length(v) = 1, format('only the iOS device with a token, got %s', v);
  assert v #>> '{0,topic}' = test.pad43('frank-iphone') and v #>> '{0,subscription,token}' = 'ab01'
         and v #> '{0,badge}' = '1' and v #>> '{0,notifications,0,title}' = 'Ana', format('what it needs to alert, got %s', v);
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  assert v #> '{0,notifications}' = '[]', format('nothing new the second time, got %s', v);

  v_id := public.realtime_push_send(md5('frank')::uuid, 'chat:1', 'Ana', 'Or at 4');
  perform public.realtime_push_send(md5('frank')::uuid, 'chat:2', 'Bia', p_expires_at => now() - interval '1 second');
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  assert v #> '{0,notifications,0,revision}' = to_jsonb(v_id) and jsonb_array_length(v #> '{0,notifications}') = 1,
         format('a new revision is new, an expired entry is not, got %s', v);

  -- Past the inbox's 20, chat:1 leaves the snapshot, then comes back.
  for i in 1..20 loop
    perform public.realtime_push_send(md5('frank')::uuid, 'bulk:' || i, 'Bulk');
  end loop;
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  assert jsonb_array_length(v #> '{0,notifications}') = 20, format('20 new ones, got %s', v);
  perform test.act_as('postgres');
  update public.realtime_push_notifications set read_at = now() where user_id = md5('frank')::uuid and key like 'bulk:%';
  perform test.act_as('service_role');
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  perform test.act_as('postgres');
  assert v #> '{0,badge}' = '2' and v #> '{0,notifications}' = '[]', format('back in the snapshot, but it must not ring again, got %s', v);
end
$$;

\echo '== the default is replaced by one that fails for one user: the other devices still get theirs (a WARNING below is expected)'
begin;
create or replace function public.realtime_push_snapshot_for(p_user uuid) returns jsonb language plpgsql stable set search_path = '' as $$
begin
  if p_user = md5('grace')::uuid then
    raise exception 'broken for grace';
  end if;
  -- Entries a phone skips, and one id twice.
  return '{"badge": "x", "notifications": [7, {"id": "", "revision": 1, "title": "T"}, {"id": "a", "revision": "1", "title": "T"},
           {"id": "b", "revision": 1}, {"id": "ok", "revision": 5, "title": "first"}, {"id": "ok", "revision": 9, "title": "second"}]}';
end
$$;
do $$
declare
  v jsonb;
begin
  insert into public.realtime_push_devices (topic, user_id, secret_hash, platform, subscription)
  values (test.pad43('a-grace-iphone'), md5('grace')::uuid, sha256('x'), 'ios', '{"token": "ff", "env": "production", "bundle": "a.b"}');
  perform test.act_as('service_role');
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone'), test.pad43('a-grace-iphone')]);
  assert jsonb_array_length(v) = 1 and jsonb_path_query_array(v, '$[0].notifications[*].title') = '["first"]',
         format('only what a phone would show, got %s', v);
end
$$;
rollback;

\echo '== what Apple did not take is new again, unless a newer revision went out, and a gone token leaves the device without one'
do $$
declare
  v     jsonb;
  v_old bigint;
begin
  perform test.act_as('service_role');
  v_old := public.realtime_push_send(md5('frank')::uuid, 'chat:3', 'Caio', 'one');
  perform public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  perform public.realtime_push_apns_result('{}', jsonb_build_array(
    jsonb_build_object('topic', test.pad43('frank-iphone'), 'id', 'chat:3', 'revision', v_old)));
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  assert v #>> '{0,notifications,0,id}' = 'chat:3' and jsonb_array_length(v #> '{0,notifications}') = 1,
         format('the failed one only, got %s', v);

  perform public.realtime_push_send(md5('frank')::uuid, 'chat:3', 'Caio', 'two');
  perform public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  perform public.realtime_push_apns_result('{}', jsonb_build_array(
    jsonb_build_object('topic', test.pad43('frank-iphone'), 'id', 'chat:3', 'revision', v_old)));
  v := public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  assert v #> '{0,notifications}' = '[]', format('a late failure of the old revision must not ring the new one twice, got %s', v);

  perform public.realtime_push_apns_result(array['ab01', 'nobody'], '[]');
  assert (select array_agg(problem order by topic) from public.realtime_push_device_health
           where topic in (test.pad43('frank-iphone'), test.pad43('frank-ipad')))
         = array['no push subscription', 'no push subscription'], 'device health says so, and 61 days unseen is no problem there';
  perform test.act_as('postgres');
end
$$;

\echo '== a new token is woken for what is unread, the same one is not, and it leaves the previous user of the phone'
do $$
declare
  v_sub jsonb := '{"token": "cd02", "env": "production", "bundle": "dev.example.app"}';
begin
  truncate net.posted;
  perform test.act_as('anon');
  perform public.realtime_push_subscribe(test.pad43('frank-iphone'), test.pad43('frank-secret-1'), v_sub);
  perform public.realtime_push_subscribe(test.pad43('frank-iphone'), test.pad43('frank-secret-1'), v_sub);
  perform test.act_as('postgres');
  assert (select array_agg(body -> 'topics') from net.posted) = array[to_jsonb(array[test.pad43('frank-iphone')])], 'woken once';

  -- A start after stop, which cleared the phone: what is unread is new again, with the same token.
  perform test.act_as('service_role');
  perform public.realtime_push_apns_take(array[test.pad43('frank-iphone')]);
  assert public.realtime_push_apns_take(array[test.pad43('frank-iphone')]) #> '{0,notifications}' = '[]', 'all pushed';
  perform test.act_as('postgres');
  truncate net.posted;
  perform test.act_as('anon');
  perform public.realtime_push_subscribe(test.pad43('frank-iphone'), test.pad43('frank-secret-1'), v_sub || '{"restart": true}');
  perform test.act_as('postgres');
  assert (select count(*) from net.posted) = 1, 'woken';
  assert (select subscription from public.realtime_push_devices where topic = test.pad43('frank-iphone')) = v_sub,
         'restart is not stored, or the next plain start would look like a new token';
  perform test.act_as('service_role');
  assert jsonb_array_length(public.realtime_push_apns_take(array[test.pad43('frank-iphone')]) #> '{0,notifications}') > 0,
         'what is unread is sent again';
  perform test.act_as('postgres');

  -- Frank signed out offline: his row is still there when Grace signs in on the same phone.
  perform test.act_as('authenticated', md5('grace')::uuid);
  perform public.realtime_push_register(test.pad43('grace-iphone'), test.pad43('grace-secret'), 'ios');
  perform test.act_as('anon');
  assert public.realtime_push_subscribe(test.pad43('grace-iphone'), test.pad43('grace-secret'), v_sub), 'stored';
  perform test.act_as('postgres');
  assert (select array_agg(topic) from public.realtime_push_devices where subscription ->> 'token' = 'cd02')
         = array[test.pad43('grace-iphone')], 'his alerts must not reach her';
end
$$;

\echo '== two sessions at once: the iOS locks are taken in topic order, and hold up no send'
create extension dblink;
do $$
declare
  v_db   text := 'host=127.0.0.1 password=postgres user=postgres dbname=' || current_database();
  v_dual jsonb := '{"token": "ee02", "env": "production", "bundle": "a.b"}';
begin
  perform dblink_connect(c, v_db) from unnest(array['one', 'two', 'three']) c;
  -- lock-z first in the table: without an order it is locked first.
  perform dblink_exec('one', format(
    $q$insert into public.realtime_push_devices (topic, user_id, secret_hash, platform, subscription)
       values (%L, md5('frank')::uuid, sha256('lock'), 'ios', '{"token": "ee01", "env": "production", "bundle": "a.b"}'),
              (%L, md5('frank')::uuid, sha256('lock'), 'ios', %L)$q$, test.pad43('lock-z'), test.pad43('lock-a'), v_dual));
  perform dblink_exec('three', 'set lock_timeout = ''1s''');

  -- A take, still running, holds the devices it alerts.
  perform dblink_exec('one', 'begin');
  perform * from dblink('one', format('select public.realtime_push_apns_take(array[%L])::text', test.pad43('lock-z'))) as t (r text);
  begin
    perform * from dblink('three', format(
      $q$select public.realtime_push_send(md5('frank')::uuid, 'lock', 'Lock', p_device => %L)::text$q$, test.pad43('lock-z'))) as t (r text);
  exception when lock_not_available then
    raise exception 'a send to one iPhone must not wait for a take';
  end;
  perform dblink_exec('one', 'rollback');

  -- Another one got as far as lock-a: whoever wants both must wait there, not hold lock-z.
  for i in 1..2 loop
    perform dblink_exec('one', 'begin');
    perform * from dblink('one', format('select topic from public.realtime_push_devices where topic = %L for no key update',
                                        test.pad43('lock-a'))) as t (topic text);
    perform dblink_send_query('two', case i
      -- A start of lock-z with the token that lock-a holds takes it from there.
      when 1 then format('select public.realtime_push_subscribe(%L, ''lock'', %L)::text', test.pad43('lock-z'), v_dual)
      else $q$select public.realtime_push_apns_result(array['ee01', 'ee02'], '[]')::text$q$ end);
    for n in 1..100 loop
      exit when exists (select from pg_locks where not granted);
      perform pg_sleep(0.05);
    end loop;
    assert exists (select from pg_locks where not granted), format('case %s waits for lock-a', i);
    begin
      perform * from dblink('three', format('select topic from public.realtime_push_devices where topic = %L for no key update nowait',
                                            test.pad43('lock-z'))) as t (topic text);
    exception when lock_not_available then
      raise exception 'case % holds lock-z while it waits for lock-a: a deadlock with a take', i;
    end;
    perform dblink_exec('one', 'rollback');
    -- Until null, or the connection stays busy.
    perform * from dblink_get_result('two') as t (r text);
    perform * from dblink_get_result('two') as t (r text);
    -- As before case 1, which gave both the same token.
    perform dblink_exec('one', format($q$update public.realtime_push_devices set subscription = %L where topic = %L$q$,
                                      v_dual, test.pad43('lock-a')));
  end loop;

  perform dblink_exec('one', format('delete from public.realtime_push_devices where topic in (%L, %L)', test.pad43('lock-a'), test.pad43('lock-z')));
  perform dblink_disconnect(c) from unnest(array['one', 'two', 'three']) c;
end
$$;
drop extension dblink;

\echo '== registering keeps an iPhone with a token unseen for 60 days, and drops one without'
do $$
begin
  update public.realtime_push_devices
     set seen_at = now() - interval '61 days',
         subscription = case when topic = test.pad43('frank-iphone')
                             then '{"token": "ef03", "env": "sandbox", "bundle": "dev.example.app"}'::jsonb end
   where topic in (test.pad43('frank-iphone'), test.pad43('frank-ipad'));
  perform test.act_as('authenticated', md5('frank')::uuid);
  perform public.realtime_push_register(test.pad43('frank-pixel'), test.pad43('frank-secret-3'));
  perform test.act_as('postgres');
  assert exists (select 1 from public.realtime_push_devices where topic = test.pad43('frank-iphone')), 'Apple says when it is gone';
  assert not exists (select 1 from public.realtime_push_devices where topic = test.pad43('frank-ipad')), 'no token, gone';
end
$$;

\echo '== deleting an iOS device posts its subscription, so it reads null and clears'
do $$
begin
  truncate realtime.sent;
  truncate net.posted;
  perform test.act_as('authenticated', md5('frank')::uuid);
  perform public.realtime_push_unregister(test.pad43('frank-iphone'));
  perform test.act_as('postgres');
  assert (select body from net.posted)
         = '{"topics": [], "deleted": [{"token": "ef03", "env": "sandbox", "bundle": "dev.example.app"}]}', 'its row can no longer be read';
  assert not exists (select 1 from realtime.sent), 'and Realtime sends nothing';

  delete from auth.users where id in (md5('frank')::uuid, md5('grace')::uuid);
  delete from public.realtime_push_apns_config;
end
$$;

-- =============================================================================
-- Replaced realtime_push_snapshot_for, realtime_push_reply_for and
-- realtime_push_read_for survive running the script again
-- =============================================================================

\echo '== running the script again keeps a replaced realtime_push_snapshot_for, realtime_push_reply_for and realtime_push_read_for'
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable as $$
  select '{"badge": 7, "notifications": []}'::jsonb
$$;

create table test.replies (user_id uuid, id text, text text, device text);
create or replace function public.realtime_push_reply_for(p_user uuid, p_id text, p_text text)
returns void language sql as $$
  insert into test.replies values (p_user, p_id, p_text, current_setting('realtime_push.device', true))
$$;

create table test.reads (user_id uuid, id text);
create or replace function public.realtime_push_read_for(p_user uuid, p_id text)
returns void language sql as $$
  insert into test.reads values (p_user, p_id)
$$;

\ir ../realtime_push.sql

do $$
begin
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'))
         = '{"badge": 7, "notifications": []}'::jsonb, 'the replacement is kept';
  assert public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42', 'See you')
         is true, 'the replaced reply handler is kept and answers true';
  assert public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('wrong'), 'chat:42', 'nope') is null,
         'a wrong pair still reaches nothing';
  assert public.realtime_push_read(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42') is true,
         'the replaced read handler is kept and answers true';
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.expect_error($q$select public.realtime_push_snapshot_for(md5('alice')::uuid)$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_reply_for(md5('alice')::uuid, 'k', 'hi')$q$, '42501');
  perform test.expect_error($q$select public.realtime_push_read_for(md5('alice')::uuid, 'k')$q$, '42501');
  perform test.act_as('postgres');

  assert (select count(*) from test.reads) = 1
         and exists (select 1 from test.reads where user_id = md5('alice')::uuid and id = 'chat:42'),
         'one read handed over, with the device''s user and the notification id';
  assert (select count(*) from test.replies) = 1, 'one reply handed over';
  assert exists (select 1 from test.replies
                  where user_id = md5('alice')::uuid and id = 'chat:42' and text = 'See you'
                    and device = test.pad43('alice-phone')),
         'with the device''s user, the notification id and the text, and realtime_push.device set to its topic';
end
$$;

\echo '== a reply refused with error RP001 reaches the phone with that code and its message, its reason'
create or replace function public.realtime_push_reply_for(p_user uuid, p_id text, p_text text)
returns void language plpgsql as $$
begin
  raise exception 'Wait a minute' using errcode = 'RP001';
end
$$;

do $$
declare
  v_state text;
  v_message text;
begin
  perform test.act_as('anon');
  begin
    perform public.realtime_push_reply(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'chat:42', 'hi');
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_message = message_text;
  end;
  perform test.act_as('postgres');
  assert v_state = 'RP001' and v_message = 'Wait a minute', format('got %s: %s', v_state, v_message);
end
$$;

\echo '== a replacement that returns null is an empty shade, not a rejection'
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable as $$
  select null::jsonb
$$;

do $$
begin
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'))
         = '{"notifications": []}'::jsonb, 'null from the replacement becomes an empty snapshot';
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('wrong')) is null,
         'a wrong pair still gets null';
  perform test.act_as('postgres');
end
$$;

\echo '== a replacement that returns a JSON null is an empty shade too'
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable as $$
  select 'null'::jsonb
$$;

do $$
begin
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'))
         = '{"notifications": []}'::jsonb, 'a JSON null from the replacement becomes an empty snapshot';
  perform test.act_as('postgres');
end
$$;

\echo '== the snapshot sets realtime_push.device to the topic, for the transaction'
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable as $$
  select jsonb_build_object('notifications', '[]'::jsonb, 'device', current_setting('realtime_push.device', true))
$$;

do $$
begin
  perform test.act_as('anon');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2')) ->> 'device'
         = test.pad43('alice-phone'), 'the topic of the device asking';
  perform test.act_as('postgres');
end
$$;

\echo '== the README''s realtime_push_snapshot_for reads the language the device reported'
-- A stand-in for the app's data. Its name does not start with realtime_push_, so the counts at the top hold.
create function public.my_shipped_orders(p_user uuid) returns table (id bigint, revision bigint)
language sql stable as $$ select 42::bigint, 7::bigint $$;

-- Verbatim from README.md, "Your own data instead of the inbox": keep the two in sync.
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable
set search_path = public, pg_temp as $$
  select jsonb_build_object('notifications', coalesce(jsonb_agg(jsonb_build_object(
    'id', 'order:' || o.id,
    'revision', o.revision,
    'title', case split_part(d.info ->> 'locale', '-', 1)
               when 'pt' then 'Pedido enviado'
               else 'Order shipped'
             end
  )), '[]'::jsonb))
  from my_shipped_orders(p_user) o
  -- The device asking, and the language it reported ('pt-BR'), if any.
  left join realtime_push_devices d on d.topic = current_setting('realtime_push.device', true);
$$;

do $$
begin
  perform test.act_as('anon');
  perform public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'), '{"locale": "en-US"}');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'))
         = '{"notifications": [{"id": "order:42", "revision": 7, "title": "Order shipped"}]}', 'in English';
  perform public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'), '{"locale": "pt-BR"}');
  assert public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2'))
         = '{"notifications": [{"id": "order:42", "revision": 7, "title": "Pedido enviado"}]}',
         'in Portuguese, once the phone reports it';
  perform test.act_as('postgres');
end
$$;

\echo '== the README''s quiet hours keep notifications silent on the phone''s clock'
-- The app's quiet hours, from test.quiet_from and test.quiet_until.
create function public.my_quiet_hours(p_user uuid) returns table (quiet_from time, quiet_until time)
language sql stable as $$
  select current_setting('test.quiet_from')::time, current_setting('test.quiet_until')::time
$$;

-- Verbatim from README.md, "Your own data instead of the inbox": keep the two in sync.
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable
set search_path = public, pg_temp as $$
  select jsonb_build_object('notifications', coalesce(jsonb_agg(jsonb_build_object(
    'id', 'order:' || o.id,
    'revision', o.revision,
    'title', 'Order shipped',
    'silent', coalesce(case when q.quiet_from <= q.quiet_until
                            then t.clock >= q.quiet_from and t.clock < q.quiet_until
                            else t.clock >= q.quiet_from or t.clock < q.quiet_until
                       end, false)
  )), '[]'::jsonb))
  from my_shipped_orders(p_user) o
  -- The user's quiet hours, such as 22:00 to 07:00: your own data.
  left join my_quiet_hours(p_user) q on true
  left join realtime_push_devices d on d.topic = current_setting('realtime_push.device', true)
  -- The time on the phone's clock; null without a zone, which is never quiet.
  cross join lateral (select (now() at time zone (d.info ->> 'timeZone'))::time as clock) t;
$$;

-- Fails unless alice's phone, reporting p_zone, reads silent = p_silent.
create function test.expect_silent(p_zone jsonb, p_silent boolean) returns void language plpgsql as $$
declare
  v_got jsonb;
begin
  perform test.act_as('anon');
  perform public.realtime_push_report(test.pad43('alice-phone'), test.pad43('alice-secret-2'),
                                      jsonb_build_object('timeZone', p_zone));
  v_got := public.realtime_push_snapshot(test.pad43('alice-phone'), test.pad43('alice-secret-2')) #> '{notifications,0,silent}';
  perform test.act_as('postgres');
  if v_got is distinct from to_jsonb(p_silent) then
    raise exception 'timeZone %: expected silent %, got %', p_zone, p_silent, v_got;
  end if;
end
$$;

do $$
declare
  v_recife time := (now() at time zone 'America/Recife')::time;
begin
  -- An hour either side of now in Recife, across midnight or not; Tokyo is 12 hours away.
  perform set_config('test.quiet_from', (v_recife - interval '1 hour')::text, true);
  perform set_config('test.quiet_until', (v_recife + interval '1 hour')::text, true);
  perform test.expect_silent('"America/Recife"', true);
  perform test.expect_silent('"Asia/Tokyo"', false);
  -- One this database does not know, or none: never quiet, and the snapshot still answers.
  perform test.expect_silent('"Mars/Olympus"', false);
  perform test.expect_silent('7', false);
  perform test.expect_silent('null', false);

  -- Quiet hours that end before they start, such as 22:00 to 07:00, span midnight.
  perform set_config('test.quiet_from', (v_recife + interval '1 hour')::text, true);
  perform set_config('test.quiet_until', (v_recife - interval '1 hour')::text, true);
  perform test.expect_silent('"America/Recife"', false);
  perform test.expect_silent('"Asia/Tokyo"', true);
end
$$;

-- =============================================================================
-- realtime_push_check
-- =============================================================================

\echo '== realtime_push_check reports what the phone would skip or ignore'
-- Returns what test.snapshot holds, or SQL null when it is empty.
create or replace function public.realtime_push_snapshot_for(p_user uuid)
returns jsonb language sql stable as $$
  select nullif(current_setting('test.snapshot', true), '')::jsonb
$$;

-- Fails unless realtime_push_check reports exactly p_expected, each row as
-- 'id: problem' ('-' for a null id), for a snapshot_for returning p_snapshot.
create function test.expect_check(p_snapshot jsonb, p_expected text[]) returns void language plpgsql as $$
declare
  v_got text[];
begin
  perform set_config('test.snapshot', coalesce(p_snapshot::text, ''), true);
  v_got := array(select coalesce(c.id, '-') || ': ' || c.problem
                   from public.realtime_push_check(md5('alice')::uuid) c);
  if v_got is distinct from p_expected then
    raise exception 'for %: expected % but got %', p_snapshot, p_expected, v_got;
  end if;
end
$$;

create function test.entries(variadic p_entries jsonb[]) returns jsonb language sql immutable as $$
  select jsonb_build_object('notifications', to_jsonb(p_entries))
$$;

do $$
declare
  ok jsonb := '{"id": "a", "revision": 1, "title": "t"}';
  p jsonb;
begin
  -- The snapshot as a whole.
  perform test.expect_check(null, array['-: null: the phone shows no notifications']);
  perform test.expect_check('null', array['-: a JSON null, not an object: the phone shows no notifications']);
  perform test.expect_check('[]', array['-: a JSON array, not an object: the phone fails to read it']);
  perform test.expect_check('{"notifications": [], "bagde": 1}', array['-: unknown key "bagde": ignored']);
  perform test.expect_check('{"badge": "3"}', array['-: badge is not a number: ignored']);
  perform test.expect_check('{"badge": -1, "more": -2}',
                            array['-: badge is negative: read as 0', '-: more is negative: read as 0']);
  perform test.expect_check('{"badge": null, "more": null, "notifications": null}', '{}');
  perform test.expect_check('{"notifications": {}}', array['-: notifications is not an array: the phone shows none']);
  perform test.expect_check(
    jsonb_build_object('notifications', (select jsonb_agg(ok || jsonb_build_object('id', 'k' || i))
                                           from generate_series(1, 21) i)),
    array['-: 21 notifications: return at most 20, the rest in more (the phone keeps 50)']);

  -- Every field of contract section 3, of the right type, or null when optional.
  perform test.expect_check(test.entries(
    ok || '{"body": "b", "silent": true, "reply": true, "markRead": true, "channel": "c",
            "largeIcon": "https://example.com/a.png", "image": "https://example.com/map.png",
            "time": 1, "expiresAt": 2, "lockScreen": "redacted",
            "publicTitle": "New message", "group": "g", "progress": {"value": 3, "max": 5},
            "ongoing": true, "data": {"route": "/"},
            "actions": [{"id": "approve", "title": "Approve"}], "sender": "Ana", "conversationTitle": "Team"}',
    '{"id": "b", "revision": 2, "title": "t", "body": null, "lockScreen": "hidden", "publicTitle": "New message",
      "progress": {"indeterminate": true}, "data": null}'), '{}');

  -- One entry each.
  perform test.expect_check(test.entries('"a"'), array['notifications[0]: not a JSON object: entry skipped']);
  perform test.expect_check(test.entries(ok - 'id'), array['notifications[0]: id is missing: entry skipped']);
  perform test.expect_check(test.entries(ok || '{"id": ""}'), array['notifications[0]: id is empty: entry skipped']);
  perform test.expect_check(test.entries(ok || '{"revision": "1"}'),
                            array['a: revision is not a JSON number: entry skipped']);
  perform test.expect_check(test.entries(ok || '{"title": null}'), array['a: title is not a JSON string: entry skipped']);
  perform test.expect_check(test.entries(ok || '{"silent": "true"}'), array['a: silent is not a JSON boolean: ignored']);
  perform test.expect_check(test.entries(ok || '{"data": "x"}'), array['a: data is not a JSON object: ignored']);
  perform test.expect_check(test.entries(ok || '{"expiresAt": "2026-12-01"}'),
                            array['a: expiresAt is not a JSON number: ignored']);
  perform test.expect_check(test.entries(ok || '{"largeicon": "https://example.com/a.png"}'),
                            array['a: unknown key "largeicon": ignored']);
  perform test.expect_check(test.entries(ok || '{"largeIcon": "http://example.com/a.png"}'),
                            array['a: largeIcon is not https://: ignored']);
  perform test.expect_check(test.entries(ok || '{"image": "http://example.com/map.png"}'),
                            array['a: image is not https://: ignored']);
  perform test.expect_check(test.entries(ok || jsonb_build_object('data', jsonb_build_object('x', repeat('x', 4096)))),
                            array['a: data is over 4 KB: entry skipped, on iOS sent without data']);
  perform test.expect_check(test.entries(ok || '{"lockScreen": "secret"}'),
                            array['a: lockScreen is not "hidden" or "redacted": read as "hidden"']);
  perform test.expect_check(test.entries(ok || '{"publicTitle": "New message"}'),
                            array['a: publicTitle without lockScreen "redacted": ignored']);
  perform test.expect_check(test.entries(ok || '{"ongoing": "true"}'), array['a: ongoing is not a JSON boolean: ignored']);
  perform test.expect_check(test.entries(ok || '{"progress": 3}'), array['a: progress is not a JSON object: ignored']);
  -- What the phone draws, then each progress it ignores.
  foreach p in array array['{"value": 0, "max": 5}', '{"value": 5, "max": 5}', '{"value": 1, "max": 2147483647}',
                           '{"indeterminate": true, "value": "x"}']::jsonb[] loop
    perform test.expect_check(test.entries(ok || jsonb_build_object('progress', p)), '{}');
  end loop;
  foreach p in array array['{}', '{"value": 6, "max": 5}', '{"value": -1, "max": 5}', '{"value": 0, "max": 0}',
                           '{"value": 1.5, "max": 5}', '{"value": 3.0, "max": 5}', '{"value": "3", "max": 5}',
                           '{"value": 1, "max": 2147483648}', '{"value": 3}', '{"indeterminate": "true"}',
                           '{"indeterminate": false}']::jsonb[] loop
    perform test.expect_check(test.entries(ok || jsonb_build_object('progress', p)),
      array['a: progress is not {"value": n, "max": m} (whole numbers, 0 <= n <= m, 0 < m <= 2147483647) '
            || 'or {"indeterminate": true}: ignored']);
  end loop;
  perform test.expect_check(test.entries(ok || '{"actions": {"id": "approve", "title": "Approve"}}'),
                            array['a: actions is not a JSON array: ignored']);
  perform test.expect_check(test.entries(ok || '{"actions": [{"id": "approve"}, "decline", {"id": "", "title": "Ask"}]}'),
                            array['a: actions[0] has no non-empty string id and title: ignored',
                                  'a: actions[1] has no non-empty string id and title: ignored',
                                  'a: actions[2] has no non-empty string id and title: ignored']);
  perform test.expect_check(test.entries(ok || '{"actions": [{"id": "a", "title": "A"}, {"id": "b", "title": "B"},
                                                             {"id": "c", "title": "C"}]}'), '{}');
  perform test.expect_check(test.entries(ok || '{"reply": true, "markRead": true,
                                                 "actions": [{"id": "a", "title": "A"}, {"id": "b", "title": "B"}]}'),
                            array['a: reply, actions and markRead make more than 3 buttons: the phone shows the first 3']);

  -- The phone keeps the first entry of an id that it does not skip.
  perform test.expect_check(test.entries(ok, ok || '{"revision": 2}'), array['a: duplicate id: entry skipped']);
  perform test.expect_check(test.entries(ok - 'title', ok), array['a: title is missing: entry skipped']);
end
$$;

-- =============================================================================
-- Action buttons
-- =============================================================================

\echo '== the default realtime_push_action_for refuses an action the snapshot offers'
do $$
begin
  -- The realtime_push_snapshot_for of the realtime_push_check tests returns test.snapshot.
  perform set_config('test.snapshot', test.entries(
    '{"id": "leave:7", "revision": 1, "title": "Leave request",
      "actions": [{"id": "approve", "title": "Approve"}, {"id": "decline", "title": "Decline"}]}')::text, true);
  perform test.act_as('anon');
  perform test.expect_error(
    $q$select public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'leave:7', 'approve')$q$,
    '0A000');
  perform test.act_as('postgres');
end
$$;

create table test.actions (user_id uuid, id text, action text, device text);
create or replace function public.realtime_push_action_for(p_user uuid, p_id text, p_action text)
returns void language sql as $$
  insert into test.actions values (p_user, p_id, p_action, current_setting('realtime_push.device', true))
$$;

\ir ../realtime_push.sql

\echo '== an action needs the right pair and an action the snapshot lists, and the replaced handler survives the script'
do $$
begin
  perform set_config('test.snapshot', test.entries(
    '{"id": "leave:7", "revision": 1, "title": "Leave request",
      "actions": [{"id": "approve", "title": "Approve"}, {"id": "decline", "title": "Decline"}]}',
    '{"id": "leave:8", "revision": 1, "title": "Expense", "markRead": true}')::text, true);
  perform test.act_as('anon');
  assert public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-1'), 'leave:7', 'approve') is null,
         'replaced secret';
  assert public.realtime_push_action(test.pad43('alice-phone'), test.pad43('bob-secret'), 'leave:7', 'approve') is null,
         'another device''s secret';
  assert public.realtime_push_action(test.pad43('nobody'), test.pad43('alice-secret-2'), 'leave:7', 'approve') is null,
         'unknown topic';
  assert public.realtime_push_action(test.pad43('alice-phone'), null, 'leave:7', 'approve') is null, 'null secret';
  -- p_id and p_action come from the phone: only an action the snapshot lists for that id gets through.
  perform test.expect_error(
    $q$select public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'leave:7', 'delete')$q$,
    '22023');
  perform test.expect_error(
    $q$select public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'leave:8', 'approve')$q$,
    '22023');
  perform test.expect_error(
    $q$select public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'leave:9', 'approve')$q$,
    '22023');
  perform test.expect_error(
    $q$select public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-2'), null, null)$q$,
    '22023');
  perform test.act_as('postgres');
  assert not exists (select 1 from test.actions), 'a refused action reaches nothing';

  perform test.act_as('anon');
  assert public.realtime_push_action(test.pad43('alice-phone'), test.pad43('alice-secret-2'), 'leave:7', 'decline')
         is true, 'a listed action answers true';
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.expect_error($q$select public.realtime_push_action_for(md5('alice')::uuid, 'leave:7', 'approve')$q$,
                            '42501');
  perform test.act_as('postgres');
  assert (select count(*) from test.actions) = 1
         and exists (select 1 from test.actions
                      where user_id = md5('alice')::uuid and id = 'leave:7' and action = 'decline'
                        and device = test.pad43('alice-phone')),
         'one action handed over, with the device''s user, the notification id and the action, and the device set';
end
$$;

-- =============================================================================
-- Private channels
-- =============================================================================

-- Whether p_role may join p_topic, checked as Realtime does: a row for the
-- topic and the extension, read back as that role with realtime.topic set.
create function test.may_read(p_role text, p_topic text, p_extension text default 'broadcast')
returns boolean language plpgsql as $$
declare
  v_id bigint;
  v    boolean;
begin
  insert into realtime.messages (topic, extension) values (p_topic, p_extension) returning id into v_id;
  perform test.act_as(p_role);
  perform set_config('realtime.topic', p_topic, true);
  v := exists (select 1 from realtime.messages where id = v_id);
  perform test.act_as('postgres');
  perform set_config('realtime.topic', '', true);
  delete from realtime.messages where id = v_id;
  return v;
end
$$;

\echo '== the publishable key may read a private push: channel, and nothing else, and send into none'
do $$
declare
  v_topic text := 'push:' || test.pad43('private-phone');
begin
  assert test.may_read('anon', v_topic), 'anon reads a device topic''s broadcasts';
  assert not test.may_read('anon', v_topic, 'presence'), 'not its presence';
  assert not test.may_read('authenticated', v_topic), 'only anon';
  assert not test.may_read('anon', left(v_topic, -1)), 'not a topic one character short';
  assert not test.may_read('anon', v_topic || 'x'), 'or one too long';
  assert not test.may_read('anon', 'push:' || rpad('a.b', 43, '_')), 'or with a character outside base64url';
  assert not test.may_read('anon', 'room:' || test.pad43('private-phone')), 'nor any other topic';

  perform test.act_as('anon');
  perform set_config('realtime.topic', v_topic, true);
  perform test.expect_error(
    format('insert into realtime.messages (topic, extension) values (%L, %L)', v_topic, 'broadcast'), '42501');
  perform test.act_as('postgres');
end
$$;

\echo '== with private_channels on, the signal and a deleted device''s signal are private'
do $$
begin
  update public.realtime_push_config set private_channels = true;
  insert into public.realtime_push_devices (topic, user_id, secret_hash, platform)
  values (test.pad43('private-phone'), md5('dave')::uuid, '\x00', 'android');
  truncate realtime.sent;

  perform public.realtime_push_signal(null, array[test.pad43('private-phone')]);
  delete from public.realtime_push_devices where topic = test.pad43('private-phone');

  assert (select array_agg((topic, private)::text order by id) from realtime.sent)
         = array[('push:' || test.pad43('private-phone'), true)::text, ('push:' || test.pad43('private-phone'), true)::text],
         'both private, to the device''s topic';
  update public.realtime_push_config set private_channels = false;
end
$$;

\echo '== a signed-in user''s send and unregister signal privately too: the config is read as its owner'
do $$
begin
  update public.realtime_push_config set private_channels = true;
  insert into auth.users (id) values (md5('erin')::uuid);
  insert into public.realtime_push_devices (topic, user_id, secret_hash, platform)
  values (test.pad43('erin-phone'), md5('erin')::uuid, '\x00', 'android');
  truncate realtime.sent;

  -- authenticated cannot read realtime_push_config: a function on these paths running as the caller would fail
  -- the send, and the exception block around realtime.send would hide it.
  perform test.act_as('authenticated', md5('erin')::uuid);
  perform public.realtime_push_send_test();
  perform public.realtime_push_unregister(test.pad43('erin-phone'));
  perform test.act_as('postgres');

  assert (select array_agg((topic, private)::text order by id) from realtime.sent)
         = array[('push:' || test.pad43('erin-phone'), true)::text, ('push:' || test.pad43('erin-phone'), true)::text],
         'the send and the unregistered device both signalled, private';
  delete from auth.users where id = md5('erin')::uuid;
  update public.realtime_push_config set private_channels = false;
end
$$;

-- =============================================================================
-- The README's trigger example
-- =============================================================================

\echo '== the README''s trigger on a messages table notifies the recipient'
-- A stand-in for the app's table, with only the columns the trigger reads. Its
-- names do not start with realtime_push_, so the counts at the top hold.
create table public.messages (
  chat_id      bigint not null,
  recipient_id uuid not null,
  body         text not null
);
grant insert on table public.messages to authenticated;

-- Verbatim from README.md, "5. Send a notification": keep the two in sync.
create or replace function public.notify_new_message()
returns trigger language plpgsql security definer
set search_path = '' as $$
begin
  perform public.realtime_push_send(
    new.recipient_id,                                    -- the user
    'chat:' || new.chat_id,                              -- one notification per chat
    'New message',
    new.body,
    jsonb_build_object('route', '/chat/' || new.chat_id)
  );
  return new;
end $$;

create trigger notify_new_message after insert on public.messages
  for each row execute function public.notify_new_message();

do $$
begin
  truncate realtime.sent;
  perform test.act_as('authenticated', md5('carol')::uuid);
  insert into public.messages (chat_id, recipient_id, body) values (1234, md5('alice')::uuid, 'See you at 3');
  perform test.act_as('postgres');

  assert (select count(*) from public.realtime_push_notifications
           where user_id = md5('alice')::uuid and key = 'chat:1234' and title = 'New message'
             and body = 'See you at 3' and data = '{"route": "/chat/1234"}'::jsonb and read_at is null) = 1,
         'the signed-in sender''s insert puts one inbox row for the recipient';
  assert (select array_agg(topic) from realtime.sent) = array['push:' || test.pad43('alice-phone')],
         'and signals her device';
end
$$;

\echo 'All SQL tests passed.'
