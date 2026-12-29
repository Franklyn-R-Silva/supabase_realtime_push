# supabase_realtime_push example

A small app for Android and iOS that goes through the whole flow: sign in, register the
device, start the service, get a notification sent from SQL, tap it and sign
out. Every step is explained in the
[package README](https://github.com/Franklyn-R-Silva/supabase_realtime_push#readme).

## What you need

- An Android phone or emulator (Android 7.0 or later) and Flutter 3.44 or later.
- A Supabase project, on Supabase Cloud or self-hosted.

## Run it

1. **Database:** run
   [`supabase/realtime_push.sql`](https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_realtime_push/v0.6.0/supabase/realtime_push.sql)
   in the SQL editor. It is safe to run again.
2. **A user:** in Authentication > Users, add a user with an email and a
   password.
3. **Keys:** copy `.env.example` to `.env` and fill in `SUPABASE_URL` and
   `SUPABASE_PUBLISHABLE_KEY` (Project Settings > API Keys). `.env` is
   git-ignored.
4. **Start the app** from this folder:

   ```sh
   flutter run --dart-define-from-file=.env
   ```

**Local Supabase:** with `supabase start` from the
[Supabase CLI](https://supabase.com/docs/guides/local-development), run the SQL
in the local Studio and set `SUPABASE_URL=http://10.0.2.2:54321`, the
emulator's address for your computer (from a phone, use the computer's LAN
address). Debug builds of this example allow cleartext `http`
(`android/app/src/debug/AndroidManifest.xml`); a release build refuses it.

**On an iPhone:** do the setup of the package README's
[iOS](https://github.com/Franklyn-R-Silva/supabase_realtime_push#ios) section
first. Its step 4 is already done here: only pick your team and a bundle id of
yours in Xcode (Runner > Signing & Capabilities). It needs a paid Apple
Developer account, because a free one cannot sign an app for push.

## Try it

1. Sign in with that user.
2. Tap **Turn on notifications**, allow them, and allow the app to ignore
   battery optimization when Android asks: then there is no "connected"
   notification. **Service** turns `running`.
3. Copy the **User id** shown on the screen and send a notification from the
   SQL editor:

   ```sql
   select realtime_push_send(
     '<user id>'::uuid,
     'hello',                 -- id: sending 'hello' again replaces it
     'Hello',
     'Sent from the database',
     '{"route": "/hello"}'    -- handed back to the app on tap
   );
   ```

   Swipe the app away from recents and send again: the notification still
   arrives, because the service keeps its own connection. **Send test
   notification** sends one to yourself without the SQL editor.
4. Tap the notification. The app opens, **Last tap** shows its id and data,
   and the app marks it read, so it leaves your other phones too.
5. **Battery exemption:** if you refused it, Android keeps a "connected"
   notification on screen. Tap **Ask** to grant it after all, or **Settings**
   on the row below to turn that notification off while the service keeps
   running.
6. **Sign out** unregisters the phone and stops the service, so this user's
   notifications stop arriving on it.
