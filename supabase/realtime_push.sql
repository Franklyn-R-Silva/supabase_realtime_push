-- supabase_realtime_push: the database side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again (for example after upgrading the package) changes nothing
-- that is already right.
--
-- Why a topic + secret per device, and not the user's session: the Android
-- service runs with the app closed. If it used the app's refresh token there
-- would be two owners of one token, and GoTrue's refresh-token rotation revokes
-- the whole family when a used token comes back: the user would be signed out
-- for no visible reason. So each device makes its own pair. The topic names a
-- Realtime channel, public unless realtime_push_config says private, that
-- only ever carries an empty "changed" signal; the content comes from
-- realtime_push_snapshot over HTTPS and needs the secret, of which this
-- database keeps only the sha256.
--
-- Why a snapshot, not events: sockets drop. If notifications rode on events,
-- the one that fell in the gap would never be shown. Every signal and every
-- reconnect just says "go look", and the device makes its shade match the
-- snapshot. Nothing is lost and there is no queue to grow.
--
-- How to use:
--   - The app, signed in: realtime_push_register(topic, secret) before start
--     (or the first snapshot can find no device and reject it),
--     realtime_push_unregister(topic) on sign-out. A user keeps at most 10
--     devices: registering an 11th deletes the one seen least recently,
--     which stops. The limit is the 10 in realtime_push_register. A device
--     ends with the session it was registered in: when Supabase Auth deletes
--     that session (sign-out everywhere, a password change, a revoked
--     session), the device is deleted and stops.
--   - Your backend (service_role) notifies with the ready-made inbox:
--       select realtime_push_send(user_id, 'chat:42', 'Ana', 'See you at 3',
--                                 '{"route": "/chat/42"}');
--     Same key = same notification, replaced in place. The same one to many
--     users: realtime_push_send_many(array[...], 'route:7', 'New route'). To
--     one device of the user only: p_device => its topic, from
--     realtime_push_device_health.
--   - Scheduled ones (p_send_at => tomorrow at 9:00) wait until then. To
--     signal the phones at that time, with pg_cron:
--       select cron.schedule('realtime-push-due', '* * * * *',
--                            'select public.realtime_push_signal_due()');
--     Without it they show at the phone's next periodic check, and in a
--     browser at its next push.
--   - The app clears it when the user has seen it:
--       select realtime_push_mark_read('chat:42');
--     or every unread one at once: select realtime_push_mark_all_read();
--   - Already have your own unread data? Replace realtime_push_snapshot_for
--     with `create or replace` (it gets the user id, and must return the JSON
--     in doc/contract.md section 3). It runs inside realtime_push_snapshot,
--     whose search_path is empty: give yours `set search_path = public` or
--     schema-qualify every name, or it fails with "relation does not exist"
--     and the phones show nothing. select * from realtime_push_check(user_id)
--     lists what the phone would skip in it. Then call
--     realtime_push_signal(array[user_id]) from your own triggers. Make that
--     trigger function `security definer set search_path = ''`: the signal is
--     granted to service_role only, so a trigger running as the signed-in
--     user would be refused and take the user's write down with it. Running
--     this file again keeps your version; drop it to get the default back.
--     Keep it `security invoker` and replace it with `create or replace`: a
--     drop and create gets Supabase's default grants, which let anyone call it
--     with any user id. Running this file again revokes them. Which device
--     asks: current_setting('realtime_push.device', true), its topic, set by
--     every function a device calls; its row in realtime_push_devices has the
--     language and time zone it reported (info ->> 'locale', info ->> 'timeZone').
--   - Replies from the notification: add 'reply', true to a notification in
--     your realtime_push_snapshot_for, and replace realtime_push_reply_for
--     (it gets the user id, the notification id and the text) the same way.
--     The id comes from the phone: check that the user may reply there.
--     Raise to refuse; with errcode 'RP001' the phone shows the message
--     after "Not sent" (a button's function too).
--   - "Mark as read" from the notification: the inbox offers it. With your
--     own data, add 'markRead', true and replace realtime_push_read_for (it
--     gets the user id and the notification id) the same way.
--   - Buttons such as Approve and Decline: add 'actions', a list of
--     {"id", "title"}, to a notification, and replace realtime_push_action_for
--     (it gets the user id, the notification id and the action id) the same
--     way. Only an action that the user's snapshot lists for that id reaches it.
--   - Read rows stay, so an app can show its history, and so do expired
--     ones. Trim them on a schedule with the delete in README "5. Send a
--     notification", which wakes no phone.
--   - Which phones will miss notifications, and why (as service_role, or in
--     the SQL editor):
--       select * from public.realtime_push_device_health where problem is not null;
--   - Which Android phone showed a notification, and when, once the app calls
--     start(deliveryReceipts: true) (as service_role):
--       select * from public.realtime_push_deliveries where id = 'chat:42';
--     Trim old rows with the delete in README "Delivery receipts".
--   - Web: a browser holds no socket, so its signal is an empty Web Push sent
--     by the realtime-push-web Edge Function. Deploy it, then insert its URL
--     and secret into realtime_push_web_config (README "Web").
--   - iOS: an iPhone holds no socket either, and a push there shows without
--     running the app: the realtime-push-apns Edge Function builds the alert
--     from the snapshot and sends it through Apple. Deploy it, then insert its
--     URL and secret into realtime_push_apns_config (README "iOS").
--
-- Contract: doc/contract.md, sections 1, 2, 3, 7, 9, 10, 11 and 12.

-- =============================================================================
-- Devices
-- =============================================================================

create table if not exists public.realtime_push_devices (
  -- 32 random bytes, base64url without padding.
  topic       text primary key check (topic ~ '^[A-Za-z0-9_-]{43}$'),
  user_id     uuid not null references auth.users (id) on delete cascade,
  secret_hash bytea not null,
  platform    text not null,
  created_at  timestamptz not null default now(),
  seen_at     timestamptz not null default now()
);

create index if not exists realtime_push_devices_user_id
  on public.realtime_push_devices (user_id);

-- The session that registered the device. Supabase Auth deletes that row
-- when the session ends (sign-out from any device, a password change, a
-- revoked session), and the device goes with it, signalled: a lost phone
-- stops even if its app never runs again. Null on rows from before.
alter table public.realtime_push_devices
  add column if not exists session_id uuid references auth.sessions (id) on delete cascade;

-- Ending a session deletes by this column, inside Supabase Auth's transaction.
create index if not exists realtime_push_devices_session_id
  on public.realtime_push_devices (session_id);

-- What the phone last said about itself (realtime_push_report), and when.
-- Null until it reports.
alter table public.realtime_push_devices
  add column if not exists info jsonb,
  add column if not exists reported_at timestamptz;

-- A web device's push subscription, as the browser gives it: {"endpoint",
-- "keys": {"p256dh", "auth"}}, or an iOS device's {"token", "env", "bundle"}.
-- Null on Android, and elsewhere until start sends one or once its push
-- service says it is gone.
alter table public.realtime_push_devices
  add column if not exists subscription jsonb;

-- iOS only: the last revision pushed of each notification id, so that each
-- alerts once per revision. The phone keeps this on Android and the web.
alter table public.realtime_push_devices
  add column if not exists pushed jsonb not null default '{}';

-- No policies on purpose: only the functions below touch this table.
alter table public.realtime_push_devices enable row level security;
revoke all on table public.realtime_push_devices from public, anon, authenticated;

-- A topic already owned by another user is refused, not taken over: only
-- someone who learned another user's topic could ask for that, and the app
-- never reuses a pair across accounts.
create or replace function public.realtime_push_register(
  p_topic    text,
  p_secret   text,
  p_platform text default 'android'
)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
begin
  if v_user is null then
    raise exception 'realtime_push_register: not signed in' using errcode = '42501';
  end if;
  if p_topic is null or p_topic !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'realtime_push_register: invalid topic' using errcode = '22023';
  end if;
  if p_secret is null or p_secret !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'realtime_push_register: invalid secret' using errcode = '22023';
  end if;
  if p_platform is null or p_platform not in ('android', 'web', 'ios') then
    raise exception 'realtime_push_register: unsupported platform' using errcode = '22023';
  end if;

  -- A session that already ended is refused by the foreign key: its access
  -- token stays valid until it expires, but must not bring the device back.
  insert into public.realtime_push_devices as d (topic, user_id, secret_hash, platform, session_id)
  values (p_topic, v_user, sha256(convert_to(p_secret, 'UTF8')), p_platform,
          (auth.jwt() ->> 'session_id')::uuid)
  on conflict (topic) do update
     set secret_hash = excluded.secret_hash,
         platform    = excluded.platform,
         session_id  = excluded.session_id,
         seen_at     = now()
   where d.user_id = excluded.user_id;

  if not found then
    raise exception 'realtime_push_register: topic belongs to another user' using errcode = '42501';
  end if;

  -- Reinstalling the app makes a new pair and orphans the old one. Devices of
  -- this user that have not fetched a snapshot for 60 days go away here. A
  -- browser reads only when woken and an iPhone when its app opens, so a
  -- subscribed one stays until its push service says it is gone
  -- (realtime_push_web_gone, realtime_push_apns_result).
  delete from public.realtime_push_devices d
   where d.user_id = v_user
     and d.topic <> p_topic
     and d.seen_at < now() - interval '60 days'
     and (d.platform = 'android' or d.subscription is null);

  -- Every signal fans out to each device, so a script registering thousands
  -- of pairs on one account would make every notification cost thousands of
  -- sends. Keep this device and the 9 others seen most recently.
  delete from public.realtime_push_devices d
   where d.topic in (select k.topic from public.realtime_push_devices k
                      where k.user_id = v_user
                      order by k.topic = p_topic desc, k.seen_at desc
                      offset 10);
end;
$$;

-- Called by a web or iOS device without a session, like the snapshot, once its
-- start has subscribed to push: true once stored, null for a wrong pair or a
-- device of another platform. From a browser, anything but an object with an
-- endpoint on a browser's push service and its two keys, at most 4 KB, is error
-- 22023: the Edge Function posts to that URL, so any other host would let any
-- signed-in user aim the project's requests at it. From an iPhone (an object
-- with a token), so is a token that is not hex, which goes in Apple's URL, an
-- env other than sandbox or production, or a bundle that is not a bundle id.
-- Its "restart": true, after a stop cleared the phone, is not stored: it forgets
-- what was pushed, so what is unread is sent again.
create or replace function public.realtime_push_subscribe(p_topic text, p_secret text, p_subscription jsonb)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_old     jsonb;
  v_restart boolean;
begin
  if jsonb_typeof(p_subscription) = 'object' and p_subscription ? 'token' then
    v_restart := coalesce(p_subscription -> 'restart' = 'true', false);
    p_subscription := p_subscription - 'restart';
    -- No fixed token length: Apple says not to assume one.
    if octet_length(p_subscription::text) > 4096
       or not coalesce(p_subscription ->> 'token' ~ '^[0-9a-f]+$'
                       and p_subscription ->> 'env' in ('sandbox', 'production')
                       and p_subscription ->> 'bundle' ~ '^[A-Za-z0-9.-]+$', false) then
      raise exception 'realtime_push_subscribe: not an APNs token with its env and bundle, at most 4 KB'
        using errcode = '22023';
    end if;

    if not exists (select from public.realtime_push_devices d
                    where d.topic = p_topic
                      and d.secret_hash = sha256(convert_to(p_secret, 'UTF8'))
                      and d.platform = 'ios') then
      return null;
    end if;
    -- Every row changed below, in realtime_push_apns_take's order: in another, the two could deadlock.
    perform from public.realtime_push_devices d
      where d.platform = 'ios'
        and (d.topic = p_topic or d.subscription ->> 'token' = p_subscription ->> 'token')
      order by d.topic
        for no key update;
    select d.subscription into v_old from public.realtime_push_devices d where d.topic = p_topic;
    if not found then
      return null;
    end if;
    -- Every start sends the token. A new one gets what is unread now, as a join does.
    if v_restart or v_old is distinct from p_subscription then
      -- A phone has one token for the app: the pair of a user who signed out
      -- offline is still registered with it, and their alerts, content included,
      -- would show to whoever signed in after them.
      update public.realtime_push_devices
         set subscription = null
       where platform = 'ios'
         and topic <> p_topic
         and subscription ->> 'token' = p_subscription ->> 'token';
      update public.realtime_push_devices
         set subscription = p_subscription,
             pushed = case when v_restart then '{}' else pushed end
       where topic = p_topic;
      perform public.realtime_push_wake_apns(array[p_topic]);
    end if;
    return true;
  end if;

  if jsonb_typeof(p_subscription) is distinct from 'object'
     or octet_length(p_subscription::text) > 4096
     or jsonb_typeof(p_subscription -> 'endpoint') is distinct from 'string'
     -- Chrome's, Firefox's, Safari's and Edge's.
     or p_subscription ->> 'endpoint' !~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9-]+\.notify\.windows\.com)/'
     or jsonb_typeof(p_subscription #> '{keys,p256dh}') is distinct from 'string'
     or jsonb_typeof(p_subscription #> '{keys,auth}') is distinct from 'string' then
    raise exception 'realtime_push_subscribe: not a push subscription of a browser''s push service, at most 4 KB'
      using errcode = '22023';
  end if;

  update public.realtime_push_devices
     set subscription = p_subscription
   where topic = p_topic
     and secret_hash = sha256(convert_to(p_secret, 'UTF8'))
     and platform = 'web';

  if not found then
    return null;
  end if;
  return true;
end;
$$;

create or replace function public.realtime_push_unregister(p_topic text)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  delete from public.realtime_push_devices
   where topic = p_topic
     and user_id = auth.uid();
$$;

-- =============================================================================
-- The ready-made inbox
-- =============================================================================

create table if not exists public.realtime_push_notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users (id) on delete cascade,
  key        text not null check (key <> ''),
  title      text not null,
  body       text not null default '',
  data       jsonb not null default '{}' check (jsonb_typeof(data) = 'object'),
  silent     boolean not null default false,
  created_at timestamptz not null default now(),
  read_at    timestamptz
);

-- When the notification stops being true (a sign-in code, an offer that
-- ends): the snapshot leaves it out from then on, and the phone removes it by
-- itself. Null and 'infinity' never expire.
alter table public.realtime_push_notifications
  add column if not exists expires_at timestamptz;

-- When it is due (a reminder for tomorrow at 9:00): until then the snapshot
-- and the badge leave it out, as if it had not been sent. Null is now.
alter table public.realtime_push_notifications
  add column if not exists send_at timestamptz;

-- The one device it is for (p_device), or null for every device of the
-- user: only that device is signalled, and the default snapshot lists and
-- counts it only for that device. The row goes with its device.
alter table public.realtime_push_notifications
  add column if not exists device text references public.realtime_push_devices (topic) on delete cascade;

-- Deleting a device deletes its rows by this column.
create index if not exists realtime_push_notifications_device
  on public.realtime_push_notifications (device)
  where device is not null;

-- realtime_push_signal_due reads it every minute.
create index if not exists realtime_push_notifications_send_at
  on public.realtime_push_notifications (send_at)
  where send_at is not null;

-- Serves both the snapshot and realtime_push_mark_read.
create index if not exists realtime_push_notifications_unread
  on public.realtime_push_notifications (user_id, key, id desc)
  where read_at is null;

-- The snapshot looks up whether a newer row of a key, for every device or for
-- the one asking, was read: by device, so it never walks another device's rows.
drop index if exists public.realtime_push_notifications_read;
create index if not exists realtime_push_notifications_read_device
  on public.realtime_push_notifications (user_id, key, device, id desc)
  where read_at is not null;

-- Serves realtime_push_send_test, deleting a user, and an app listing its history.
create index if not exists realtime_push_notifications_user_id
  on public.realtime_push_notifications (user_id, id desc);

-- Users read their own rows, once due (an app listing its inbox must not show
-- a reminder early); every write goes through the functions below.
alter table public.realtime_push_notifications enable row level security;
revoke all on table public.realtime_push_notifications from public, anon, authenticated;
grant select on table public.realtime_push_notifications to authenticated;

drop policy if exists realtime_push_notifications_own on public.realtime_push_notifications;
create policy realtime_push_notifications_own on public.realtime_push_notifications
  for select to authenticated
  using (user_id = (select auth.uid()) and (send_at is null or send_at <= now()));

-- With one more argument, create or replace would add an overload, and every
-- call that leaves out the defaults would be ambiguous: the old ones go first.
drop function if exists public.realtime_push_send(uuid, text, text, text, jsonb, boolean);
drop function if exists public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz);
drop function if exists public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz);
drop function if exists public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz);
drop function if exists public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz);

create or replace function public.realtime_push_send(
  p_user       uuid,
  p_key        text,
  p_title      text,
  p_body       text default '',
  p_data       jsonb default '{}',
  p_silent     boolean default false,
  p_expires_at timestamptz default null,
  p_send_at    timestamptz default null,
  p_device     text default null
)
returns bigint
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  if p_device is not null
     and not exists (select 1 from public.realtime_push_devices d where d.topic = p_device and d.user_id = p_user) then
    raise exception 'realtime_push_send: p_device is not a device of p_user' using errcode = '22023';
  end if;
  insert into public.realtime_push_notifications (user_id, key, title, body, data, silent, expires_at, send_at, device)
  -- A trigger passing a null column must not fail, and roll back, the write it was called from.
  values (p_user, p_key, p_title, coalesce(p_body, ''), coalesce(p_data, '{}'), coalesce(p_silent, false),
          p_expires_at, p_send_at, p_device)
  returning id into v_id;
  return v_id;
end;
$$;

-- The same notification to many users in one statement, so the trigger runs
-- once and signals each device once. Every signal still goes out at commit:
-- see README "Limits" before sending to a whole fleet. A user listed twice
-- gets one row; a null user is skipped, like a null or empty list. A device
-- has one user: with p_device, every user listed must be its owner.
create or replace function public.realtime_push_send_many(
  p_users      uuid[],
  p_key        text,
  p_title      text,
  p_body       text default '',
  p_data       jsonb default '{}',
  p_silent     boolean default false,
  p_expires_at timestamptz default null,
  p_send_at    timestamptz default null,
  p_device     text default null
)
returns setof bigint
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if p_device is not null
     and exists (select 1 from unnest(p_users) u (user_id)
                  where u.user_id is distinct from (select d.user_id from public.realtime_push_devices d
                                                     where d.topic = p_device)
                    and u.user_id is not null) then
    raise exception 'realtime_push_send_many: p_device is not a device of every user in p_users' using errcode = '22023';
  end if;
  return query
  insert into public.realtime_push_notifications (user_id, key, title, body, data, silent, expires_at, send_at, device)
  select u.user_id, p_key, p_title, coalesce(p_body, ''), coalesce(p_data, '{}'), coalesce(p_silent, false),
         p_expires_at, p_send_at, p_device
    from (select distinct unnest(p_users)) as u (user_id)
   where u.user_id is not null
  returning id;
end;
$$;

-- Rows not due yet are left alone: reading them now would cancel a reminder
-- the user has not seen.
create or replace function public.realtime_push_mark_read(p_key text)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.realtime_push_notifications
     set read_at = now()
   where user_id = auth.uid()
     and key = p_key
     and read_at is null
     and (send_at is null or send_at <= now());
$$;

-- Not mark_read(null): a null key from an app bug must not clear everything.
create or replace function public.realtime_push_mark_all_read()
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.realtime_push_notifications
     set read_at = now()
   where user_id = auth.uid()
     and read_at is null
     and (send_at is null or send_at <= now());
$$;

-- To the caller only. The previous test row goes first, so pressing a test
-- button ten times leaves one row: a badge of 1, and no way for a signed-in
-- user to grow the table. A call within 10 s of the last test does nothing
-- and returns null: it caps how fast a signed-in user can make signals.
create or replace function public.realtime_push_send_test(
  p_title text default 'Test notification',
  p_body  text default ''
)
returns bigint
language sql
volatile
security definer
set search_path = ''
as $$
  delete from public.realtime_push_notifications
   where user_id = auth.uid()
     and key = 'realtime_push:test'
     and created_at < now() - interval '10 seconds';
  select public.realtime_push_send(auth.uid(), 'realtime_push:test', p_title, p_body)
   where not exists (select 1 from public.realtime_push_notifications
                      where user_id = auth.uid()
                        and key = 'realtime_push:test'
                        and created_at >= now() - interval '10 seconds');
$$;

-- =============================================================================
-- The snapshot
-- =============================================================================

-- The default reads the inbox: one notification per key (its newest row that
-- is due; a key whose newest due row was read or expired is gone), newest
-- first, at most 20; badge = the unexpired unread rows of the keys left,
-- not hidden by a newer row read before they were due, nor a scheduled row
-- that a newer row of its key replaced while it waited; more = the keys past
-- those 20. A row for one device (p_device) is there only when that device
-- asks: realtime_push_snapshot sets realtime_push.device to its topic, and
-- every other row is as if it did not exist. Created only when
-- missing, so a version you wrote survives running this file again.
do $do$
begin
  if to_regprocedure('public.realtime_push_snapshot_for(uuid)') is null then
    create function public.realtime_push_snapshot_for(p_user uuid)
    returns jsonb
    language sql
    stable
    set search_path = ''
    as $fn$
      with unread as (
        select n.id, n.key, n.title, n.body, n.data, n.silent, n.created_at, n.expires_at, n.send_at
          from public.realtime_push_notifications n
         where n.user_id = p_user
           and n.read_at is null
           and (n.device is null or n.device = current_setting('realtime_push.device', true))
           -- Not due yet: not sent, so the row it will replace stays until then.
           and (n.send_at is null or n.send_at <= now())
           -- Replaced for good by a newer row of its key read before it was due: a
           -- reminder that waited must not come back once due. A row that was due
           -- then and is still unread was not seen by that read (its transaction
           -- committed after it), so it stays. Only a scheduled row can be hidden:
           -- testing send_at first spares every other row a scan of its key. One
           -- lookup for the rows for every device, one for this device's: a single
           -- one would walk the read rows of every other device, per row.
           and (n.send_at is null
                or not exists (select 1 from public.realtime_push_notifications r
                                where r.user_id = p_user and r.key = n.key and r.device is null and r.id > n.id
                                  and r.read_at is not null and r.read_at < n.send_at)
                   and not exists (select 1 from public.realtime_push_notifications r
                                    where r.user_id = p_user and r.key = n.key
                                      and r.device = current_setting('realtime_push.device', true) and r.id > n.id
                                      and r.read_at is not null and r.read_at < n.send_at))
      ),
      newest as (
        select distinct on (u.key) u.*
          from unread u
         order by u.key, u.id desc
      ),
      -- Same key = replaced in place: an older row must not come back once the newest expires.
      live as (
        select * from newest w where w.expires_at is null or w.expires_at > now()
      ),
      shown as (
        select * from live order by id desc limit 20
      )
      select jsonb_build_object(
        'badge', (select count(*)
                    from (select u.key, u.expires_at, u.send_at,
                                 -- When the first newer row of its key was due. One pass over the key: a lookup
                                 -- per row was quadratic on a busy key of rows sent with p_send_at.
                                 min(greatest(u.created_at, u.send_at))
                                   over (partition by u.key order by u.id desc
                                         rows between unbounded preceding and 1 preceding) as replaced_at
                            from unread u) u
                   where u.key in (select l.key from live l)
                     and (u.expires_at is null or u.expires_at > now())
                     -- Nor a scheduled row whose key had a newer row due by its send_at: it was never
                     -- shown. Unread rows suffice: a newer row not due yet was due after it, and one the
                     -- hide rule left out hid this row too.
                     and not coalesce(u.replaced_at <= u.send_at, false)),
        'more', greatest((select count(*) from live) - 20, 0),
        'notifications', coalesce(
          (select jsonb_agg(jsonb_build_object(
                    'id', s.key,
                    'revision', s.id,
                    'title', s.title,
                    'body', s.body,
                    'silent', s.silent,
                    'data', s.data,
                    -- A scheduled one happened when it became due.
                    'time', (extract(epoch from greatest(s.created_at, s.send_at)) * 1000)::bigint,
                    -- 'infinity' never expires, and its cast to bigint would fail every snapshot.
                    'expiresAt', case when isfinite(s.expires_at)
                                      then (extract(epoch from s.expires_at) * 1000)::bigint end,
                    'markRead', true
                  ) order by s.id desc)
             from shown s),
          '[]'::jsonb
        )
      );
    $fn$;
  end if;
end
$do$;

-- Called by the device without a session. A wrong pair returns null without
-- saying whether the topic or the secret was wrong.
create or replace function public.realtime_push_snapshot(p_topic text, p_secret text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_user uuid;
  v_seen timestamptz;
begin
  select d.user_id, d.seen_at
    into v_user, v_seen
    from public.realtime_push_devices d
   where d.topic = p_topic
     and d.secret_hash = sha256(convert_to(p_secret, 'UTF8'));

  if v_user is null then
    return null;
  end if;

  -- Every signal fetches a snapshot; stamping once a minute is enough.
  if v_seen < now() - interval '1 minute' then
    update public.realtime_push_devices set seen_at = now() where topic = p_topic;
  end if;

  -- Which device asks, until the transaction ends, for realtime_push_snapshot_for
  -- (the reply, read and action functions set it too). anon and authenticated
  -- cannot call the *_for functions, so no client can make it up for them.
  perform set_config('realtime_push.device', p_topic, true);

  -- null means "unknown device" and stops the service for good; a replaced
  -- snapshot_for that finds no rows must mean an empty shade instead. So must
  -- a JSON null (a jsonb column holding null): PostgREST sends it as null too.
  return coalesce(nullif(public.realtime_push_snapshot_for(v_user), 'null'::jsonb), '{"notifications": []}'::jsonb);
end;
$$;

-- =============================================================================
-- Replies from the notification
-- =============================================================================

-- What a reply does is yours: insert a chat message, approve a request. The
-- inbox is one-way and has nobody to deliver a reply to, so its snapshot never
-- offers the Reply action and the default refuses every reply: a snapshot of
-- yours that offers it before you replace this shows "Not sent" on the phone,
-- instead of dropping the text. Created only when missing, so a version you
-- wrote survives running this file again.
do $do$
begin
  if to_regprocedure('public.realtime_push_reply_for(uuid, text, text)') is null then
    create function public.realtime_push_reply_for(p_user uuid, p_id text, p_text text)
    returns void
    language plpgsql
    volatile
    set search_path = ''
    as $fn$
    begin
      raise exception 'realtime_push_reply_for: replace this function to accept replies'
        using errcode = '0A000';
    end;
    $fn$;
  end if;
end
$do$;

-- Called by the device without a session, like the snapshot: true once your
-- function took the reply, null for a wrong pair without saying which half
-- was wrong. Any error reaches the phone as "Not sent".
create or replace function public.realtime_push_reply(p_topic text, p_secret text, p_id text, p_text text)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_user uuid;
begin
  select d.user_id
    into v_user
    from public.realtime_push_devices d
   where d.topic = p_topic
     and d.secret_hash = sha256(convert_to(p_secret, 'UTF8'));

  if v_user is null then
    return null;
  end if;
  if p_id is null or p_id = '' or p_text is null or btrim(p_text) = '' then
    raise exception 'realtime_push_reply: empty id or text' using errcode = '22023';
  end if;

  perform set_config('realtime_push.device', p_topic, true);
  perform public.realtime_push_reply_for(v_user, p_id, p_text);
  return true;
end;
$$;

-- =============================================================================
-- "Mark as read" from the notification
-- =============================================================================

-- What "Mark as read" does is yours, like a reply. The default reads the
-- user's inbox rows of that key that the device asking lists (not those for
-- another device, unless a row for every device read here replaced them),
-- which signals every device that lists them.
-- Created only when missing, so a version you wrote survives running this
-- file again.
do $do$
begin
  if to_regprocedure('public.realtime_push_read_for(uuid, text)') is null then
    create function public.realtime_push_read_for(p_user uuid, p_id text)
    returns void
    language sql
    volatile
    set search_path = ''
    as $fn$
      update public.realtime_push_notifications
         set read_at = now()
       where user_id = p_user
         and key = p_id
         and read_at is null
         and (send_at is null or send_at <= now())
         and (device is null or device = current_setting('realtime_push.device', true)
              -- Another device's row that a row for every device replaced there: once
              -- that row is read, it must not come back on that device.
              or id < (select max(o.id) from public.realtime_push_notifications o
                        where o.user_id = p_user and o.key = p_id and o.device is null and o.read_at is null
                          and (o.send_at is null or o.send_at <= now())));
    $fn$;
  end if;
end
$do$;

-- Called by the device without a session, like the reply: true once your
-- function took it, null for a wrong pair without saying which half was
-- wrong. The phone has already let the notification go either way.
create or replace function public.realtime_push_read(p_topic text, p_secret text, p_id text)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_user uuid;
begin
  select d.user_id
    into v_user
    from public.realtime_push_devices d
   where d.topic = p_topic
     and d.secret_hash = sha256(convert_to(p_secret, 'UTF8'));

  if v_user is null then
    return null;
  end if;
  if p_id is null or p_id = '' then
    raise exception 'realtime_push_read: empty id' using errcode = '22023';
  end if;

  perform set_config('realtime_push.device', p_topic, true);
  perform public.realtime_push_read_for(v_user, p_id);
  return true;
end;
$$;

-- =============================================================================
-- Action buttons from the notification
-- =============================================================================

-- What a button does is yours, like a reply: approve a request, confirm a
-- pickup. The inbox offers none ("Mark as read" has its own function above),
-- so the default refuses every action, as realtime_push_reply_for does: a
-- snapshot of yours that offers buttons before you replace this shows "Not
-- sent". Created only when missing, so a version you wrote survives running
-- this file again.
do $do$
begin
  if to_regprocedure('public.realtime_push_action_for(uuid, text, text)') is null then
    create function public.realtime_push_action_for(p_user uuid, p_id text, p_action text)
    returns void
    language plpgsql
    volatile
    set search_path = ''
    as $fn$
    begin
      raise exception 'realtime_push_action_for: replace this function to accept actions'
        using errcode = '0A000';
    end;
    $fn$;
  end if;
end
$do$;

-- Called by the device without a session, like the reply: true once your
-- function took the action, null for a wrong pair without saying which half
-- was wrong. p_id and p_action come from the phone, so only an entry of the
-- user's snapshot, as it is now, and one of that entry's actions reach your
-- function; anything else is error 22023. Any error reaches the phone as
-- "Not sent".
create or replace function public.realtime_push_action(p_topic text, p_secret text, p_id text, p_action text)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_user uuid;
  v_snapshot jsonb;
begin
  select d.user_id
    into v_user
    from public.realtime_push_devices d
   where d.topic = p_topic
     and d.secret_hash = sha256(convert_to(p_secret, 'UTF8'));

  if v_user is null then
    return null;
  end if;

  perform set_config('realtime_push.device', p_topic, true);
  v_snapshot := public.realtime_push_snapshot_for(v_user);
  if not exists (
    select 1
      from jsonb_array_elements(case when jsonb_typeof(v_snapshot -> 'notifications') = 'array'
                                     then v_snapshot -> 'notifications' end) n,
           jsonb_array_elements(case when jsonb_typeof(n -> 'actions') = 'array' then n -> 'actions' end) a
     where n ->> 'id' = p_id
       and a ->> 'id' = p_action
  ) then
    raise exception 'realtime_push_action: not an action the snapshot offers' using errcode = '22023';
  end if;

  perform public.realtime_push_action_for(v_user, p_id, p_action);
  return true;
end;
$$;

-- =============================================================================
-- Device health
-- =============================================================================

-- Called by the device without a session, like the snapshot: true once
-- stored, null for a wrong pair. p_info comes from the phone, so anything but
-- an object of at most 4 KB is error 22023, and only the keys below are kept.
-- It updates one row and signals nothing: a device calling it in a loop wakes
-- no phone.
create or replace function public.realtime_push_report(p_topic text, p_secret text, p_info jsonb)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if jsonb_typeof(p_info) is distinct from 'object' or octet_length(p_info::text) > 4096 then
    raise exception 'realtime_push_report: info must be an object, at most 4 KB'
      using errcode = '22023';
  end if;
  -- A newer package's keys are left out, not refused: refusing would lose the whole report
  -- until this script is run again.
  p_info := p_info - array(select k from jsonb_object_keys(p_info) k
                           where k <> all (array['exempt', 'notifications', 'mutedChannels', 'foregroundService',
                                                 'sdk', 'appVersion', 'locale', 'timeZone']));

  -- A time zone this database does not know is left out, so at time zone with it never fails a
  -- snapshot_for. Tried, not looked up: pg_timezone_names reads every zone file on each call. Only a
  -- string: a JSON 7 would read as '7', a POSIX offset.
  if jsonb_typeof(p_info -> 'timeZone') = 'string' then
    begin
      perform now() at time zone (p_info ->> 'timeZone');
    exception when invalid_parameter_value then
      p_info := p_info - 'timeZone';
    end;
  else
    p_info := p_info - 'timeZone';
  end if;

  update public.realtime_push_devices
     set info = p_info,
         reported_at = now()
   where topic = p_topic
     and secret_hash = sha256(convert_to(p_secret, 'UTF8'));

  if not found then
    return null;
  end if;
  return true;
end;
$$;

-- For admins: every device, and why it may miss notifications. problem is
-- null when nothing is wrong; topic is what realtime_push_send's p_device
-- takes (never the secret). It compares jsonb values instead of casting
-- them, so a phone that stored odd values cannot make the view fail.
create or replace view public.realtime_push_device_health as
select d.user_id,
       d.seen_at,
       d.info,
       d.reported_at,
       nullif(concat_ws(', ',
         -- A browser or an iPhone reads the snapshot only when woken or started: quiet days are normal there.
         case when d.platform = 'android' and d.seen_at < now() - interval '2 days' then 'unseen for 2 days' end,
         case when d.platform <> 'android' and d.subscription is null then 'no push subscription' end,
         case when d.info -> 'exempt' = 'false' then 'not exempt' end,
         case when d.info -> 'notifications' = 'false' then 'notifications off' end,
         -- A message channel: the "connected" one is the user's to hide.
         case when d.info @? '$.mutedChannels[*] ? (@ starts with "supabase_realtime_push_messages")'
              then 'channel off' end
       ), '') as problem,
       -- Last: create or replace view only adds columns at the end.
       d.topic
  from public.realtime_push_devices d;

-- It reads every user's devices: a view in public is in the API unless
-- revoked, and Supabase grants new ones to anon and authenticated.
revoke all on table public.realtime_push_device_health from public, anon, authenticated;
grant select on table public.realtime_push_device_health to service_role;

-- =============================================================================
-- Delivery receipts
-- =============================================================================

-- With start(deliveryReceipts: true), a row for each revision an Android
-- phone posted: which device showed which notification, and when. Its own
-- table, not a column of the inbox: an update there signals every device of
-- the user. A row goes with its device; nothing else trims it (README
-- "Delivery receipts").
create table if not exists public.realtime_push_deliveries (
  topic        text not null references public.realtime_push_devices (topic) on delete cascade,
  user_id      uuid not null,
  id           text not null,
  revision     bigint not null,
  delivered_at timestamptz not null default now(),
  -- Deleting a device deletes its rows by the first column. Without a key, a publication for all
  -- tables (sync and CDC tools) makes Postgres refuse that delete, and with it sign-out and unregister.
  primary key (topic, id, revision)
);

-- No policies on purpose: only the function below writes it.
alter table public.realtime_push_deliveries enable row level security;
revoke all on table public.realtime_push_deliveries from public, anon, authenticated;

-- Called by the device without a session, like the report: true for the
-- right pair, null for a wrong one. p_items comes from the phone, so anything
-- but an array of at most 50 items, at most 64 KB, is error 22023, and only an
-- item the user's snapshot lists now, at that id and revision, is stored,
-- once: the table holds no more than what was sent. Any other item is
-- skipped. It signals nothing.
create or replace function public.realtime_push_delivered(p_topic text, p_secret text, p_items jsonb)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_user uuid;
  v_snapshot jsonb;
begin
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) > 50
     or octet_length(p_items::text) > 65536 then
    raise exception 'realtime_push_delivered: items must be an array of at most 50, at most 64 KB'
      using errcode = '22023';
  end if;

  select d.user_id
    into v_user
    from public.realtime_push_devices d
   where d.topic = p_topic
     and d.secret_hash = sha256(convert_to(p_secret, 'UTF8'));

  if v_user is null then
    return null;
  end if;

  perform set_config('realtime_push.device', p_topic, true);
  v_snapshot := public.realtime_push_snapshot_for(v_user);
  insert into public.realtime_push_deliveries (topic, user_id, id, revision)
  select p_topic, v_user, n ->> 'id', (n ->> 'revision')::bigint
    from jsonb_array_elements(p_items) i
    join jsonb_array_elements(case when jsonb_typeof(v_snapshot -> 'notifications') = 'array'
                                   then v_snapshot -> 'notifications' end) n
      on n ->> 'id' = i ->> 'id' and n -> 'revision' = i -> 'revision'
  on conflict do nothing;
  return true;
end;
$$;

-- =============================================================================
-- The "changed" signal
-- =============================================================================

-- Where realtime_push_wake_web posts: the realtime-push-web Edge Function's
-- URL and the secret it checks (README "Web"). One row, yours to insert;
-- without it web devices are skipped with a warning.
create table if not exists public.realtime_push_web_config (
  id     boolean primary key default true check (id),
  url    text not null,
  secret text not null
);

-- No policies on purpose: it holds a secret, read only by the function below.
alter table public.realtime_push_web_config enable row level security;
revoke all on table public.realtime_push_web_config from public, anon, authenticated;

-- The same for iOS: the realtime-push-apns Edge Function (README "iOS").
create table if not exists public.realtime_push_apns_config (
  id     boolean primary key default true check (id),
  url    text not null,
  secret text not null
);

-- No policies on purpose: it holds a secret, read only by the function below.
alter table public.realtime_push_apns_config enable row level security;
revoke all on table public.realtime_push_apns_config from public, anon, authenticated;

-- Project-wide settings, one row, kept when this file runs again.
-- private_channels: signal Android devices on private Realtime channels, for
-- an app that starts with privateChannel: true (README "Private channels"):
--   update public.realtime_push_config set private_channels = true;
create table if not exists public.realtime_push_config (
  id               boolean primary key default true check (id),
  private_channels boolean not null default false
);
insert into public.realtime_push_config default values on conflict do nothing;

-- No policies on purpose: read only by the functions below.
alter table public.realtime_push_config enable row level security;
revoke all on table public.realtime_push_config from public, anon, authenticated;

-- Lets a device join its private channel with the publishable key: the topic
-- stays its credential, as on a public channel. No insert policy, so no client
-- can send into these topics, while no other insert policy on realtime.messages
-- covers them: policies add up, so add (select realtime.topic()) !~ '^push:'
-- to yours (README "Private channels"). realtime.send below needs none.
drop policy if exists realtime_push_listen on realtime.messages;
create policy realtime_push_listen on realtime.messages
  for select to anon
  using (extension = 'broadcast' and (select realtime.topic()) ~ '^push:[A-Za-z0-9_-]{43}$');

-- Wakes web devices: hands their endpoints to the Edge Function through
-- pg_net, which sends after commit, in the background. Never raises: without
-- pg_net or a config, web devices are skipped with a warning.
create or replace function public.realtime_push_wake_web(p_endpoints text[])
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_config public.realtime_push_web_config;
begin
  if coalesce(cardinality(p_endpoints), 0) = 0 then
    return;
  end if;
  select * into v_config from public.realtime_push_web_config;
  if not found then
    raise warning 'realtime_push_wake_web: % web device(s) skipped, realtime_push_web_config is empty',
      cardinality(p_endpoints);
    return;
  end if;
  -- shortcut: one request with every endpoint of the signal; chunk it once one signal wakes thousands of browsers.
  perform net.http_post(
    url     := v_config.url,
    body    := jsonb_build_object('endpoints', p_endpoints),
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-Realtime-Push-Secret', v_config.secret)
  );
exception when others then
  raise warning 'realtime_push_wake_web: % (%)', sqlerrm, sqlstate;
end;
$$;

-- Wakes iOS devices, like realtime_push_wake_web: the Edge Function then takes
-- what is new for each topic (realtime_push_apns_take) and sends it. No content
-- goes through pg_net. p_deleted: the subscriptions of deleted devices, whose
-- rows it can no longer read.
create or replace function public.realtime_push_wake_apns(p_topics text[], p_deleted jsonb default '[]')
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_config public.realtime_push_apns_config;
  v_count  int := coalesce(cardinality(p_topics), 0) + jsonb_array_length(p_deleted);
begin
  if v_count = 0 then
    return;
  end if;
  select * into v_config from public.realtime_push_apns_config;
  if not found then
    raise warning 'realtime_push_wake_apns: % iOS device(s) skipped, realtime_push_apns_config is empty', v_count;
    return;
  end if;
  -- shortcut: one request with every device of the signal; chunk it once one signal wakes thousands of iPhones.
  perform net.http_post(
    url     := v_config.url,
    body    := jsonb_build_object('topics', coalesce(p_topics, '{}'), 'deleted', p_deleted),
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-Realtime-Push-Secret', v_config.secret)
  );
exception when others then
  raise warning 'realtime_push_wake_apns: % (%)', sqlerrm, sqlstate;
end;
$$;

-- Called by the realtime-push-apns Edge Function: for each of these iOS devices
-- with a token, its topic, subscription, the snapshot's badge and the entries
-- to alert for, those at a revision above the one last pushed. It remembers
-- them as pushed before they are sent, under a lock, so that two signals at
-- once never ring twice; realtime_push_apns_result gives back what failed. An
-- id that left the snapshot is remembered too, as on Android (at most 200):
-- pushed out by newer ones, it may come back at the same revision.
create or replace function public.realtime_push_apns_take(p_topics text[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_device   record;
  v_snapshot jsonb;
  v_new      jsonb;
  v_pushed   jsonb;
  v_result   jsonb := '[]';
begin
  for v_device in
    select d.topic, d.user_id, d.subscription, d.pushed
      from public.realtime_push_devices d
     where d.topic = any (p_topics)
       and d.platform = 'ios'
       and d.subscription is not null
     order by d.topic
       -- Not "for update", which would hold up every send with p_device: its foreign key locks the device's row.
       for no key update
  loop
    -- Its own block: one user your realtime_push_snapshot_for fails for must not hold the others' alerts.
    begin
      perform set_config('realtime_push.device', v_device.topic, true);
      v_snapshot := public.realtime_push_snapshot_for(v_device.user_id);
      -- The entries a phone keeps (doc/contract.md section 3): valid, the first of each id, of the first 50.
      with listed as (
        select distinct on (t.e ->> 'id') t.e, t.pos, t.e ->> 'id' as id, (t.e ->> 'revision')::numeric as revision
          from jsonb_array_elements(case when jsonb_typeof(v_snapshot -> 'notifications') = 'array'
                                         then v_snapshot -> 'notifications' end) with ordinality as t (e, pos)
         where t.pos <= 50
           and jsonb_typeof(t.e -> 'id') = 'string'
           and t.e ->> 'id' <> ''
           and jsonb_typeof(t.e -> 'revision') = 'number'
           and jsonb_typeof(t.e -> 'title') = 'string'
           and case when jsonb_typeof(t.e -> 'expiresAt') = 'number'
                    then (t.e ->> 'expiresAt')::numeric > extract(epoch from now()) * 1000
                    else true end
         order by t.e ->> 'id', t.pos
      ),
      remembered as (
        select coalesce(l.id, p.id) as id, greatest(l.revision, p.revision::numeric) as revision
          from listed l
          full join jsonb_each_text(v_device.pushed) as p (id, revision) on p.id = l.id
         order by l.id is null, 2 desc
         limit 250
      )
      select (select jsonb_agg(l.e order by l.pos)
                from listed l
               where l.revision > coalesce((v_device.pushed ->> l.id)::numeric, l.revision - 1)),
             (select jsonb_object_agg(r.id, r.revision) from remembered r)
        into v_new, v_pushed;

      update public.realtime_push_devices set pushed = coalesce(v_pushed, '{}') where topic = v_device.topic;
      v_result := v_result || jsonb_build_object(
        'topic', v_device.topic,
        'subscription', v_device.subscription,
        'badge', v_snapshot -> 'badge',
        'notifications', coalesce(v_new, '[]'));
    exception when others then
      raise warning 'realtime_push_apns_take: % (%)', sqlerrm, sqlstate;
    end;
  end loop;
  return v_result;
end;
$$;

-- Called by the realtime-push-apns Edge Function after sending. p_gone: the
-- tokens Apple says are gone; the device stays, without one, until its next
-- start. p_failed: [{"topic", "id", "revision"}] of what Apple did not take,
-- forgotten as pushed, so the device's next signal sends it, unless a newer
-- revision went out meanwhile.
create or replace function public.realtime_push_apns_result(p_gone text[], p_failed jsonb)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  -- In realtime_push_apns_take's order: in the updates' own, the two could deadlock.
  select from public.realtime_push_devices d
   where d.platform = 'ios'
     and (d.subscription ->> 'token' = any (p_gone)
          or d.topic in (select f ->> 'topic' from jsonb_array_elements(p_failed) f))
   order by d.topic
     for no key update;
  update public.realtime_push_devices
     set subscription = null
   where platform = 'ios'
     and subscription ->> 'token' = any (p_gone);
  update public.realtime_push_devices d
     set pushed = d.pushed - array(select f ->> 'id'
                                     from jsonb_array_elements(p_failed) f
                                    where f ->> 'topic' = d.topic
                                      and d.pushed -> (f ->> 'id') = f -> 'revision')
   where d.platform = 'ios'
     and d.topic in (select f ->> 'topic' from jsonb_array_elements(p_failed) f);
$$;

-- Never raises: a push must not fail the write that caused it.
-- Skips Android devices unseen for 60 days (an uninstalled app never comes
-- back to be cleaned up): every live device stamps seen_at on each join and
-- watch, and one that returns reads the snapshot when it joins, so nothing is
-- lost. A web device is seen only when woken, so none is skipped: its push
-- service answers 410 once the browser is gone, and the subscription goes. So
-- for an iOS device, seen when its app opens.
-- p_devices adds single devices by topic (rows sent with p_device).
drop function if exists public.realtime_push_signal(uuid[]);
create or replace function public.realtime_push_signal(p_users uuid[], p_devices text[] default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  perform public.realtime_push_wake_web(array(
    select d.subscription ->> 'endpoint'
      from public.realtime_push_devices d
     where (d.user_id = any (p_users) or d.topic = any (p_devices))
       and d.platform = 'web'
       and d.subscription is not null));
  perform public.realtime_push_wake_apns(array(
    select d.topic
      from public.realtime_push_devices d
     where (d.user_id = any (p_users) or d.topic = any (p_devices))
       and d.platform = 'ios'
       and d.subscription is not null));
  -- Its own block: a failure must not undo the pushes pg_net queued above.
  begin
    perform realtime.send('{}'::jsonb, 'changed', 'push:' || d.topic,
                          coalesce((select c.private_channels from public.realtime_push_config c), false))
       from public.realtime_push_devices d
      where (d.user_id = any (p_users) or d.topic = any (p_devices))
        and d.platform = 'android'
        and d.seen_at > now() - interval '60 days';
  exception when others then
    raise warning 'realtime_push_signal: % (%)', sqlerrm, sqlstate;
  end;
end;
$$;

-- Called by the realtime-push-web Edge Function with the endpoints whose push
-- service answered 404 or 410: the browser dropped that subscription. The
-- device stays, without one, until its next start subscribes again.
create or replace function public.realtime_push_web_gone(p_endpoints text[])
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.realtime_push_devices
     set subscription = null
   where platform = 'web'
     and subscription ->> 'endpoint' = any (p_endpoints);
$$;

-- One signal per statement, not per row: marking ten rows read sends one.
-- Inserts and updates can change the snapshot, and so can deleting an unread
-- row that is due and has not expired, or a due one, read or expired, while
-- an older unread row of its key that has not expired is left: it may have
-- hidden that row, which comes back. Deleting any other row does not, and the
-- README's trim keeps the ones that hide, so a nightly trim of the inbox
-- wakes no phone.
-- Neither does inserting rows not due yet: realtime_push_signal_due signals
-- them then. A row for one device signals that device, the rest every device
-- of the user.
create or replace function public.realtime_push_notifications_changed()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_users            uuid[];
  v_devices          text[];
  v_uncovered        uuid[];
  v_uncovered_device text[];
begin
  -- Planned for each delete by execute: a cached plan keeps the size of the
  -- first delete, then probes a big trim row by row, or scans every unread
  -- row for a one-row delete.
  if tg_op = 'DELETE' then
    execute $q$
      select array_agg(distinct c.user_id) filter (where c.device is null),
             array_agg(distinct c.device) filter (where c.device is not null)
        -- One lookup per key, from its newest deleted row: the deleted rows stay in the
        -- index until vacuum, so one per row walked them all again, quadratic on a busy key.
        from (select d.user_id, d.key, d.device, max(d.id) as id from changed d
               where d.send_at is null or d.send_at <= now()
               group by d.user_id, d.key, d.device) c
       where exists (select 1 from public.realtime_push_notifications o
                      where o.user_id = c.user_id and o.key = c.key and o.id < c.id
                        and o.read_at is null
                        and (o.send_at is null or o.send_at <= now())
                        and (o.expires_at is null or o.expires_at > now())
                        -- A row for one device hid only what that device lists.
                        and (c.device is null or o.device is null or o.device = c.device))
    $q$ into v_uncovered, v_uncovered_device;
  end if;
  select array_agg(distinct c.user_id) filter (where c.device is null),
         array_agg(distinct c.device) filter (where c.device is not null)
    into v_users, v_devices
    from changed c
   where case tg_op
           when 'DELETE' then c.read_at is null
                              and (c.send_at is null or c.send_at <= now())
                              and (c.expires_at is null or c.expires_at > now())
           when 'INSERT' then c.send_at is null or c.send_at <= now()
           else true
         end;
  -- A user in both arrays, or a device of a listed user, is still signalled once.
  perform public.realtime_push_signal(v_users || v_uncovered, v_devices || v_uncovered_device);
  return null;
end;
$$;

drop trigger if exists realtime_push_notifications_inserted on public.realtime_push_notifications;
create trigger realtime_push_notifications_inserted
  after insert on public.realtime_push_notifications
  referencing new table as changed
  for each statement execute function public.realtime_push_notifications_changed();

drop trigger if exists realtime_push_notifications_updated on public.realtime_push_notifications;
create trigger realtime_push_notifications_updated
  after update on public.realtime_push_notifications
  referencing new table as changed
  for each statement execute function public.realtime_push_notifications_changed();

drop trigger if exists realtime_push_notifications_deleted on public.realtime_push_notifications;
create trigger realtime_push_notifications_deleted
  after delete on public.realtime_push_notifications
  referencing old table as changed
  for each statement execute function public.realtime_push_notifications_changed();

-- Where realtime_push_signal_due stopped: the next run starts there, so a row
-- that falls due between two runs more than a minute apart (a late or skipped
-- run) is still signalled. A browser has no periodic check to catch it.
create table if not exists public.realtime_push_due (
  id              boolean primary key default true check (id),
  signalled_until timestamptz not null
);

-- No policies on purpose: only the function below reads and writes it.
alter table public.realtime_push_due enable row level security;
revoke all on table public.realtime_push_due from public, anon, authenticated;

-- Signals the users with rows that became due since the last run, or in the
-- last minute on the first one: run it every minute (pg_cron, see the top of
-- this file). Every user due since then is signalled at one commit: spread a
-- fleet's send_at over several minutes (README "Limits"). A row for one
-- device signals that device only.
create or replace function public.realtime_push_signal_due()
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_from timestamptz;
begin
  -- Locked: a run that overlaps another waits for it, then starts where it stopped.
  select signalled_until into v_from from public.realtime_push_due for update;
  perform public.realtime_push_signal(array_agg(distinct n.user_id) filter (where n.device is null),
                                      array_agg(distinct n.device) filter (where n.device is not null))
     from public.realtime_push_notifications n
    where n.send_at > coalesce(v_from, now() - interval '1 minute')
      and n.send_at <= now()
      and n.read_at is null;
  -- greatest: a run that started before the one it waited for must not move it back, nor
  -- one of two first runs, which find no row to lock.
  insert into public.realtime_push_due as d (signalled_until) values (greatest(v_from, now()))
    on conflict (id) do update set signalled_until = greatest(d.signalled_until, excluded.signalled_until);
end;
$$;

-- A deleted device (unregistered, its session ended, its user deleted, your
-- own cleanup) is told at once: it reads the snapshot, gets null, clears its
-- notifications and stops. Nothing else would ever signal that topic again.
-- Skips Android devices unseen for 60 days, like realtime_push_signal: a bulk
-- cleanup of dead devices must not spend the tenant's events per second. A
-- web or iOS device is pushed, reads null the same way and unsubscribes.
-- Never raises.
create or replace function public.realtime_push_devices_deleted()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.realtime_push_wake_web(array(
    select d.subscription ->> 'endpoint' from deleted d where d.platform = 'web' and d.subscription is not null));
  perform public.realtime_push_wake_apns('{}', (
    select coalesce(jsonb_agg(d.subscription), '[]') from deleted d where d.platform = 'ios' and d.subscription is not null));
  -- Its own block: a failure must not undo the pushes pg_net queued above.
  begin
    perform realtime.send('{}'::jsonb, 'changed', 'push:' || d.topic,
                          coalesce((select c.private_channels from public.realtime_push_config c), false))
       from deleted d
      where d.platform = 'android'
        and d.seen_at > now() - interval '60 days';
  exception when others then
    raise warning 'realtime_push_devices_deleted: % (%)', sqlerrm, sqlstate;
  end;
  return null;
end;
$$;

drop trigger if exists realtime_push_devices_deleted on public.realtime_push_devices;
create trigger realtime_push_devices_deleted
  after delete on public.realtime_push_devices
  referencing old table as deleted
  for each statement execute function public.realtime_push_devices_deleted();

-- =============================================================================
-- Checking a snapshot
-- =============================================================================

-- What the phone would skip or ignore in p_user's snapshot, one row per
-- problem: id is the entry's id (or notifications[n] without one), null for
-- the snapshot as a whole. No rows: the phone shows all of it. Run it in the
-- SQL editor after replacing realtime_push_snapshot_for; it reads any user's
-- snapshot, so only service_role may call it.
-- Mirrors parseSnapshot in android/src/main/kotlin/dev/devfrs/supabase_realtime_push/Snapshot.kt: change the two together.
create or replace function public.realtime_push_check(p_user uuid)
returns table (id text, problem text)
language sql
stable
security definer
set search_path = ''
as $$
  with snap (v) as (
    select public.realtime_push_snapshot_for(p_user)
  ),
  entries (pos, e) as (
    select t.pos - 1, t.e
      from snap,
           jsonb_array_elements(case when jsonb_typeof(v -> 'notifications') = 'array'
                                     then v -> 'notifications' end) with ordinality as t (e, pos)
  ),
  -- An entry's fields in doc/contract.md section 3, with their JSON types
  -- (none for lockScreen, which reads any value).
  known (key, type, required) as (
    values ('id', 'string', true), ('revision', 'number', true), ('title', 'string', true),
           ('body', 'string', false), ('silent', 'boolean', false), ('reply', 'boolean', false),
           ('markRead', 'boolean', false), ('channel', 'string', false),
           ('largeIcon', 'string', false), ('image', 'string', false), ('time', 'number', false),
           ('expiresAt', 'number', false),
           ('lockScreen', null, false), ('publicTitle', 'string', false), ('group', 'string', false),
           ('progress', 'object', false), ('ongoing', 'boolean', false), ('data', 'object', false),
           ('actions', 'array', false), ('sender', 'string', false), ('conversationTitle', 'string', false)
  ),
  -- skipped: the phone leaves the whole entry out, not only the field.
  entry_problems (pos, problem, skipped) as (
    select pos, 'not a JSON object: entry skipped', true
      from entries
     where jsonb_typeof(e) <> 'object'
    union all
    select pos, k.key || case when e ? k.key then ' is not a JSON ' || k.type else ' is missing' end
                || case when k.required then ': entry skipped' else ': ignored' end, k.required
      from entries, known k
     where jsonb_typeof(e) = 'object'
       and case when k.required then jsonb_typeof(e -> k.key) is distinct from k.type
                else jsonb_typeof(e -> k.key) not in (k.type, 'null') end
    union all
    select pos, 'id is empty: entry skipped', true
      from entries
     where e ->> 'id' = ''
    union all
    select pos, format('unknown key "%s": ignored', k), false
      from entries, jsonb_object_keys(case when jsonb_typeof(e) = 'object' then e end) k
     where k not in (select key from known)
    union all
    -- Not checked: a host that is a private, loopback or link-local IP address, which the phone ignores too.
    select pos, k || ' is not https://: ignored', false
      from entries, unnest(array['largeIcon', 'image']) k
     where jsonb_typeof(e -> k) = 'string' and e ->> k not like 'https://%'
    union all
    -- Close to the phone's count, not exact: jsonb's text has a space after each : and ,.
    select pos, 'data is over 4 KB: entry skipped, on iOS sent without data', true
      from entries
     where jsonb_typeof(e -> 'data') = 'object' and octet_length((e -> 'data')::text) > 4096
    union all
    select pos, 'lockScreen is not "hidden" or "redacted": read as "hidden"', false
      from entries
     where jsonb_typeof(e -> 'lockScreen') <> 'null' and e -> 'lockScreen' not in ('"hidden"', '"redacted"')
    union all
    -- With "hidden" only iOS shows it (section 12).
    select pos, 'publicTitle without lockScreen "redacted": ignored', false
      from entries
     where jsonb_typeof(e -> 'publicTitle') = 'string' and coalesce(e -> 'lockScreen', 'null') = 'null'
    union all
    -- The phone reads value and max as 32-bit integers: 3.0 is not one. The case keeps the casts off anything but numbers.
    select pos, 'progress is not {"value": n, "max": m} (whole numbers, 0 <= n <= m, 0 < m <= 2147483647) '
                || 'or {"indeterminate": true}: ignored', false
      from entries, lateral (select e -> 'progress' -> 'value', e -> 'progress' -> 'max') p (v, m)
     where jsonb_typeof(e -> 'progress') = 'object'
       and e -> 'progress' -> 'indeterminate' is distinct from 'true'
       and case when jsonb_typeof(p.v) = 'number' and jsonb_typeof(p.m) = 'number'
                then not (scale(p.v::numeric) = 0 and scale(p.m::numeric) = 0
                          and p.m::numeric between 1 and 2147483647 and p.v::numeric between 0 and p.m::numeric)
                else true end
    union all
    select pos, format('actions[%s] has no non-empty string id and title: ignored', a.i - 1), false
      from entries,
           jsonb_array_elements(case when jsonb_typeof(e -> 'actions') = 'array' then e -> 'actions' end)
             with ordinality as a (x, i)
     where not coalesce(jsonb_typeof(x -> 'id') = 'string' and x ->> 'id' <> ''
                        and jsonb_typeof(x -> 'title') = 'string' and x ->> 'title' <> '', false)
    union all
    -- Android shows 3: Reply, the actions in order, then Mark as read. Close, not exact: every item counts.
    select pos, 'reply, actions and markRead make more than 3 buttons: the phone shows the first 3', false
      from entries
     where jsonb_typeof(e) = 'object'
       and (e @> '{"reply": true}')::int + (e @> '{"markRead": true}')::int
           + jsonb_array_length(case when jsonb_typeof(e -> 'actions') = 'array' then e -> 'actions' else '[]' end) > 3
  ),
  -- Of the entries it does not skip, the phone keeps the first of each id.
  duplicates (pos) as (
    select d.pos
      from (select n.pos, row_number() over (partition by n.e ->> 'id' order by n.pos) as nth
              from entries n
             where not exists (select 1 from entry_problems p where p.pos = n.pos and p.skipped)) d
     where d.nth > 1
  ),
  found (pos, problem) as (
    select null::bigint, 'null: the phone shows no notifications'
      from snap
     where v is null
    union all
    select null, format('a JSON %s, not an object: the phone %s', jsonb_typeof(v),
                        case jsonb_typeof(v) when 'null' then 'shows no notifications'
                                             else 'fails to read it' end)
      from snap
     where jsonb_typeof(v) <> 'object'
    union all
    select null, format('unknown key "%s": ignored', k)
      from snap, jsonb_object_keys(case when jsonb_typeof(v) = 'object' then v end) k
     where k not in ('badge', 'more', 'notifications')
    union all
    select null, k || case jsonb_typeof(v -> k) when 'number' then ' is negative: read as 0'
                                                else ' is not a number: ignored' end
      from snap, unnest(array['badge', 'more']) k
     where case jsonb_typeof(v -> k) when 'number' then (v ->> k)::numeric < 0
                                     else jsonb_typeof(v -> k) <> 'null' end
    union all
    select null, 'notifications is not an array: the phone shows none'
      from snap
     where jsonb_typeof(v -> 'notifications') not in ('array', 'null')
    union all
    select null, format('%s notifications: return at most 20, the rest in more (the phone keeps 50)', count(*))
      from entries
    having count(*) > 20
    union all
    select p.pos, p.problem from entry_problems p
    union all
    select pos, 'duplicate id: entry skipped' from duplicates
  )
  select coalesce(nullif(n.e ->> 'id', ''), 'notifications[' || f.pos || ']'), f.problem
    from found f
    left join entries n on n.pos = f.pos
   order by f.pos nulls first, f.problem;
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Supabase grants execute on new functions to anon and authenticated by
-- default, so revoking from public alone is not enough.
revoke all on function public.realtime_push_register(text, text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_unregister(text) from public, anon, authenticated;
revoke all on function public.realtime_push_subscribe(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text) from public, anon, authenticated;
revoke all on function public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text) from public, anon, authenticated;
revoke all on function public.realtime_push_mark_read(text) from public, anon, authenticated;
revoke all on function public.realtime_push_mark_all_read() from public, anon, authenticated;
revoke all on function public.realtime_push_send_test(text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_snapshot_for(uuid) from public, anon, authenticated;
revoke all on function public.realtime_push_snapshot(text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_reply_for(uuid, text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_reply(text, text, text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_read_for(uuid, text) from public, anon, authenticated;
revoke all on function public.realtime_push_read(text, text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_action_for(uuid, text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_action(text, text, text, text) from public, anon, authenticated;
revoke all on function public.realtime_push_report(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.realtime_push_delivered(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.realtime_push_signal(uuid[], text[]) from public, anon, authenticated;
revoke all on function public.realtime_push_wake_web(text[]) from public, anon, authenticated;
revoke all on function public.realtime_push_web_gone(text[]) from public, anon, authenticated;
revoke all on function public.realtime_push_wake_apns(text[], jsonb) from public, anon, authenticated;
revoke all on function public.realtime_push_apns_take(text[]) from public, anon, authenticated;
revoke all on function public.realtime_push_apns_result(text[], jsonb) from public, anon, authenticated;
revoke all on function public.realtime_push_signal_due() from public, anon, authenticated;
revoke all on function public.realtime_push_notifications_changed() from public, anon, authenticated;
revoke all on function public.realtime_push_devices_deleted() from public, anon, authenticated;
revoke all on function public.realtime_push_check(uuid) from public, anon, authenticated;

grant execute on function public.realtime_push_register(text, text, text) to authenticated;
grant execute on function public.realtime_push_unregister(text) to authenticated;
grant execute on function public.realtime_push_mark_read(text) to authenticated;
grant execute on function public.realtime_push_mark_all_read() to authenticated;
grant execute on function public.realtime_push_send_test(text, text) to authenticated;
grant execute on function public.realtime_push_snapshot(text, text) to anon, authenticated;
grant execute on function public.realtime_push_reply(text, text, text, text) to anon, authenticated;
grant execute on function public.realtime_push_read(text, text, text) to anon, authenticated;
grant execute on function public.realtime_push_action(text, text, text, text) to anon, authenticated;
grant execute on function public.realtime_push_report(text, text, jsonb) to anon, authenticated;
grant execute on function public.realtime_push_delivered(text, text, jsonb) to anon, authenticated;
grant execute on function public.realtime_push_subscribe(text, text, jsonb) to anon, authenticated;
grant execute on function public.realtime_push_send(uuid, text, text, text, jsonb, boolean, timestamptz, timestamptz, text) to service_role;
grant execute on function public.realtime_push_send_many(uuid[], text, text, text, jsonb, boolean, timestamptz, timestamptz, text) to service_role;
grant execute on function public.realtime_push_signal(uuid[], text[]) to service_role;
grant execute on function public.realtime_push_signal_due() to service_role;
grant execute on function public.realtime_push_check(uuid) to service_role;
grant execute on function public.realtime_push_web_gone(text[]) to service_role;
grant execute on function public.realtime_push_apns_take(text[]) to service_role;
grant execute on function public.realtime_push_apns_result(text[], jsonb) to service_role;
