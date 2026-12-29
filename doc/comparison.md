# Compared with other push services

How this package differs from Firebase Cloud Messaging (FCM), UnifiedPush
(with the ntfy and NextPush distributors), Pushy and OneSignal for push on
Android. Each cell comes from that project's own documentation, linked in the
cell, as read on **2026-12-01**. These services change, so follow the links
for the current state. "Not documented" means the linked docs do not say; it
does not mean the feature is missing. Prices change often, so this page names
only the pricing model.

| | supabase_realtime_push | FCM | UnifiedPush (ntfy, NextPush) | Pushy | OneSignal |
|---|---|---|---|---|---|
| **Needs Google Play services** | No ([README][srp-what]) | Yes: Android 7.0+ with the Google Play Store app ([client setup][fcm-client]); its Android transport layer is restricted to devices with Google Play services ([architecture][fcm-arch]) | No: works on de-Googled Android ([home][up-home]); one distributor, gCompat-UP, uses Google services ([distributors][up-dist]) | No: MQTT reaches "AOSP and non-GMS devices" ([home][pushy-home]); the optional FCM fallback adds Firebase ([FCM fallback][pushy-fcm]) | Yes, through FCM ([FCM credentials][os-fcm]); Huawei devices through HMS, Amazon through ADM ([push setup][os-setup]) |
| **Needs another app on the phone** | No: a service inside your app ([contract §5][srp-c5]) | No: the FCM SDK in your app, plus Google Play (above) ([architecture][fcm-arch]) | Yes: a distributor, such as ntfy, NextPush, Sunup or Conversations ([FAQ][up-faq], [distributors][up-dist]) | No: the SDK's service runs in your app ([manifest][pushy-manifest]) | No: the OneSignal SDK in your app ([SDK setup][os-sdk]), plus Google Play services for FCM (above) |
| **Server you run** | A Supabase project, Cloud or self-hosted, with `realtime_push.sql` ([setup][srp-setup]) | An app server, or a trusted environment such as Cloud Functions ([overview][fcm-overview]) | Your app server, and a push server: ntfy.sh or your own ntfy ([ntfy][up-ntfy]); NextPush is an app on your Nextcloud, with Redis ([NextPush][up-nextpush]) | Your backend calls Pushy's API ([send API][pushy-send]); Pushy runs the service, or Enterprise runs on-premises ([pricing][pushy-pricing]) | None for the dashboard, which sends from OneSignal; its REST API sends from your code ([push overview][os-push]) |
| **Where the content travels** | Realtime carries only an empty `changed` signal; the phone fetches the content from your database over HTTPS ([how it works][srp-how], [contract §3][srp-c3]). On iOS it goes through an Edge Function of yours and APNs ([iOS][srp-ios]) | Your server, FCM's backend, then its Android transport layer or APNs; up to 4096 bytes; the connection is encrypted, not end to end ([architecture][fcm-arch], [message types][fcm-types]) | App server, push server, distributor, app; encrypted by the app server (RFC 8291) and decrypted by the app, though the FAQ says some apps "fake it at this moment" ([FAQ][up-faq], [developers][up-dev]) | Your backend, Pushy's API (up to 4 KB of data), then the device over MQTT on Android ([home][pushy-home]) or APNs on iOS ([send API][pushy-send]); encryption not documented | OneSignal, then FCM, APNs, HMS or ADM ([push overview][os-push]); encryption not documented |
| **Delay with the screen off** | With the battery exemption, up to about 5 minutes, about 15 in deep Doze; without it, up to about 5 minutes or Doze's next maintenance window; with `foregroundService: false`, every 5 minutes or more, an hour or more for an app seldom opened. A second or two with the screen on ([battery][srp-battery], [limits][srp-limits]) | High priority: FCM attempts immediate delivery and may wake the device; normal priority may wait until the device leaves Doze ([message priority][fcm-priority]) | Not documented by UnifiedPush; it depends on the distributor. ntfy's instant delivery, a foreground service with a permanent notification, receives messages "even when your phone is in doze mode"; without it they "may arrive with a significant delay" ([ntfy][ntfy-phone]). NextPush: not documented; it asks for a battery-optimization exemption ([NextPush][up-nextpush]) | Not documented. The SDK keeps an idle background connection and uses exact alarms "so that the connection can be kept active during Doze mode" ([manifest][pushy-manifest]); the optional FCM fallback sends high priority to get through Doze ([FCM fallback][pushy-fcm]) | Not documented. Delivered through FCM, at High priority by default, which sets the urgency "especially in battery-saving modes" ([push overview][os-push]) |
| **Removing a notification read elsewhere** | Yes: a notification read on another device disappears from this one ([contract][srp-idea]); best effort on iOS ([iOS][srp-ios]) | Not documented; a notification with the same `tag` replaces an earlier one ([HTTP v1 reference][fcm-rest]) | Not documented | Not documented; the deletion API removes only a pending, undelivered notification ([deletion API][pushy-delete]) | Not documented; one with the same Collapse ID replaces it, and cancelling a message does not remove it from devices that received it ([push overview][os-push]) |
| **Reply and actions** | Reply, "Mark as read" and buttons that call your SQL function in the shade, chosen per notification ([contract §9][srp-c9], [§10][srp-c10], [§11][srp-c11]) | Not documented: an Android notification message has no action or reply field ([HTTP v1 reference][fcm-rest]); a data message goes to your app's code ([message types][fcm-types]) | Not documented; the message goes to your app ([developers][up-dev]) | Not documented; your app's receiver builds the notification ([receiver][pushy-receiver]) | Action buttons on Android 4.1+ and iOS 8.0+; reply not documented ([push overview][os-push]) |
| **iOS** | Yes, through APNs, from 0.6.0; not yet checked on an iPhone ([iOS][srp-ios]) | Yes, through APNs ([architecture][fcm-arch]) | No: a distributor cannot run in the background on iOS ([FAQ][up-faq]) | Yes, through APNs ([iOS setup][pushy-ios]) | Yes, through APNs ([push overview][os-push]) |
| **Cost** (model only) | The package is free (MIT). Each connected device counts against your Supabase plan's Realtime connection quota ([quotas][supa-quotas], [pricing][supa-pricing]), or your own server's limit when self-hosted | No cost ([pricing][fcm-pricing]) | Open standard. ntfy.sh is free without sign-up, with paid plans for higher limits, or you host ntfy yourself ([pricing][ntfy-pricing], [FAQ][ntfy-faq]); NextPush runs on your Nextcloud (AGPL-3.0) ([NextPush][up-nextpush]) | A free trial capped by devices; paid per active device plus a base fee; Enterprise hosted or on-premises ([pricing][pushy-pricing]) | A free plan up to a number of monthly active users; paid per monthly active user; Enterprise by contract ([pricing][os-pricing]) |

## When this package is the wrong choice

From this package's own [README](../README.md) and [contract](contract.md):

- **Desktop apps.** Every call is a no-op there
  ([platform support][srp-platforms]). iOS works through APNs only, since it
  does not allow a background socket: what a notification says goes through
  Apple, as with any other service ([iOS][srp-ios]).
- **Every user has Google Play services**, an app on the Play Store for
  instance. FCM shares one connection among all the apps on a phone and has
  no screen-off delay. Google Play also accepts the battery-exemption request
  only from messaging apps that cannot use FCM ([battery][srp-battery]).
- **Notifications that must arrive at once with the screen off.** With the
  screen off the service reads the snapshot about every 5 minutes, later in
  deep Doze or without the battery exemption ([limits][srp-limits]). Some
  manufacturers also stop background apps more aggressively than Android
  does ([battery][srp-battery]).
- **Large fleets near the Realtime limits.** Every device holds one Realtime
  connection while its screen is on. Supabase Cloud counts them against the
  plan's quota; self-hosted Realtime accepts 200 by default and refuses the
  rest. A refused phone gets its notifications late, about every 5 minutes,
  and `lastError()` reports the refusal. A signal to the whole fleet at once
  can pass the default 100 events per second, and Realtime then drops
  broadcasts for a while ([self-hosted limit][srp-limit],
  [contract §8][srp-c8]).
- **Projects that turned off public Realtime channels.** Each device listens
  on a public topic ([limits][srp-limits]).

[srp-what]: ../README.md#what-it-does
[srp-how]: ../README.md#how-it-works
[srp-platforms]: ../README.md#platform-support
[srp-ios]: ../README.md#ios
[srp-setup]: ../README.md#1-database
[srp-limit]: ../README.md#self-hosted-supabase-raise-the-realtime-connection-limit-first
[srp-battery]: ../README.md#battery-and-the-connected-notification
[srp-limits]: ../README.md#limits
[srp-idea]: contract.md#the-idea-in-one-paragraph
[srp-c3]: contract.md#3-snapshot
[srp-c5]: contract.md#5-the-android-service
[srp-c8]: contract.md#8-self-hosted-realtime
[srp-c9]: contract.md#9-replying-from-the-notification
[srp-c10]: contract.md#10-marking-as-read-from-the-notification
[srp-c11]: contract.md#11-action-buttons-from-the-notification
[supa-quotas]: https://supabase.com/docs/guides/realtime/quotas
[supa-pricing]: https://supabase.com/pricing
[fcm-overview]: https://firebase.google.com/docs/cloud-messaging
[fcm-client]: https://firebase.google.com/docs/cloud-messaging/android/client
[fcm-arch]: https://firebase.google.com/docs/cloud-messaging/fcm-architecture
[fcm-types]: https://firebase.google.com/docs/cloud-messaging/customize-messages/set-message-type
[fcm-priority]: https://firebase.google.com/docs/cloud-messaging/android/message-priority
[fcm-rest]: https://firebase.google.com/docs/reference/fcm/rest/v1/projects.messages
[fcm-pricing]: https://firebase.google.com/pricing
[up-home]: https://unifiedpush.org/
[up-dist]: https://unifiedpush.org/users/distributors/
[up-faq]: https://unifiedpush.org/users/faq/
[up-dev]: https://unifiedpush.org/developers/intro/
[up-ntfy]: https://unifiedpush.org/users/distributors/ntfy/
[up-nextpush]: https://unifiedpush.org/users/distributors/nextpush/
[ntfy-phone]: https://docs.ntfy.sh/subscribe/phone/
[ntfy-faq]: https://docs.ntfy.sh/faq/
[ntfy-pricing]: https://ntfy.sh/#pricing
[pushy-home]: https://pushy.me/
[pushy-manifest]: https://pushy.me/docs/android/modify-androidmanifest
[pushy-receiver]: https://pushy.me/docs/android/setup-broadcastreceiver
[pushy-send]: https://pushy.me/docs/api/send-notifications
[pushy-delete]: https://pushy.me/docs/api/notification-deletion
[pushy-fcm]: https://pushy.me/docs/resources/fcm-fallback-delivery
[pushy-ios]: https://pushy.me/docs/ios/setup-apns-auth
[pushy-pricing]: https://pushy.me/pricing
[os-push]: https://documentation.onesignal.com/docs/en/push
[os-setup]: https://documentation.onesignal.com/docs/en/mobile-push-setup
[os-sdk]: https://documentation.onesignal.com/docs/en/mobile-sdk-setup
[os-fcm]: https://documentation.onesignal.com/docs/en/android-firebase-credentials
[os-pricing]: https://onesignal.com/pricing
