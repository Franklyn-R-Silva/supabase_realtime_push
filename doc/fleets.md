# Managed fleets

What a device management (MDM) tool can do for this package: exempt the app
from battery optimization, grant the notification permission, and hand the
app its Supabase URL and key, so nobody types or taps anything.

**This page comes from the documentation linked on each point, as read on
2026-12-04. None of it has been checked on a real MDM yet**
([#80][issue]). If you run one, a report of what worked is welcome there.
[fleet.yaml](../.github/workflows/fleet.yaml) is an emulator test of the
notification permission, the URL and key, and the "not exempt" row, with a test
app as the device owner; the Samsung and Zebra settings need a real device.

## Battery exemption

Android Enterprise has no setting that puts an app of your choice on the
battery-optimization allowlist. Android's Doze guide names only the user, in
Settings, and the app asking ([Doze][doze]), and `DevicePolicyManager` has no
call for it ([DevicePolicyManager][dpm]). The Android Management API exempts
from power restrictions, on Android 14+, only apps with a companion, threat
defense (MTD/EDR) or system health monitoring role, and keeps an extension
app out of the restricted App Standby bucket ([policies][amapi]). Those are
roles for other kinds of app.

Vendors fill the gap:

- **Samsung:** in the MDM console's Knox Service Plugin configuration, under
  Device-wide policies, turn on "Enable device policy controls" and
  Application management policies > "Enable application management controls",
  then add the app's package name to that section's Battery optimization
  allowlist. It needs a fully managed device or a work profile and
  a Knox Platform for Enterprise premium license ([Knox KBA][knox-kba]). From
  code: Knox SDK `ApplicationPolicy.addPackageToBatteryOptimizationWhiteList`
  ([Knox SDK][knox-sdk]).
- **Zebra:** Zebra OEMConfig, Package Configuration > Feature Variance
  "Exempt from Battery Optimization", MX 9.3+ ([OEMConfig][zebra-oem]); or
  the MX App Manager's `BatteryOptimization` action, MX 7.0+, with the
  package name in "Exclude App(s) from Battery Optimization"
  (`RemovePackageNames`; "Add App(s) to Battery Optimization" does the
  opposite) ([App Manager][zebra-appmgr]).

Neither says whether its list is the one
`PowerManager.isIgnoringBatteryOptimizations` reads, which is what this
package checks. After rollout, [Device health](../README.md#device-health)
shows `not exempt` for every phone it did not reach.

Elsewhere someone taps once per phone. Keep the README's
`requestIgnoreBatteryOptimizations` call: on a phone that is already exempt
it returns without showing anything.

## Notification permission

On Android 13+ notifications need the `POST_NOTIFICATIONS` runtime
permission ([notification permission][np]). A device owner (fully managed)
and a profile owner (work profile) can both grant it:
`DevicePolicyManager.setPermissionGrantState` stops a profile owner only from
granting sensor permissions and `READ_SMS`
([setPermissionGrantState][dpm-grant]), and the Android Management API's
`GRANT` keeps only `READ_SMS` and sensor permissions to fully managed devices
([policies][amapi]).
The user cannot change a permission granted this way, and
`requestNotificationPermission()` then returns `true` without a dialog.

## Supabase URL and key

The MDM can send them as managed configurations, also called app
restrictions ([managed configurations][mc]). Your app declares them, not this
package. In `android/app/src/main/res/xml/app_restrictions.xml`:

```xml
<?xml version="1.0" encoding="utf-8"?>
<restrictions xmlns:android="http://schemas.android.com/apk/res/android">
    <restriction
        android:key="supabaseUrl"
        android:title="Supabase URL"
        android:restrictionType="string" />
    <restriction
        android:key="publishableKey"
        android:title="Publishable key"
        android:restrictionType="string" />
</restrictions>
```

`key`, `title` and `restrictionType` are required
([RestrictionsManager][rm]). Then, inside `<application>` in
`android/app/src/main/AndroidManifest.xml`:

```xml
<meta-data
    android:name="android.content.APP_RESTRICTIONS"
    android:resource="@xml/app_restrictions" />
```

Read them before `start` with the [`managed_configurations`][pkg] package
(1.2.0, June 2026), which reads Android's `RestrictionsManager`:

```dart
import 'package:managed_configurations/managed_configurations.dart';

final config = await ManagedConfigurations().getManagedConfigurations;
final url = config?['supabaseUrl'] as String?;
final key = config?['publishableKey'] as String?;
if (url != null && key != null) {
  await SupabaseRealtimePush.start(
    supabaseUrl: Uri.parse(url),
    publishableKey: key,
  );
}
```

Give `Supabase.initialize` the same two values, so the service never gets a
key from another project
([3. Register and start](../README.md#3-register-and-start-after-sign-in)).

With the Android Management API, the permission and the configuration go in
the app's policy; each `managedConfiguration` key must match one in
`app_restrictions.xml` ([policies][amapi]):

```json
{
  "applications": [{
    "packageName": "com.example.app",
    "permissionGrants": [
      {"permission": "android.permission.POST_NOTIFICATIONS", "policy": "GRANT"}
    ],
    "managedConfiguration": {
      "supabaseUrl": "https://<ref>.supabase.co",
      "publishableKey": "<publishable key>"
    }
  }]
}
```

That API enforces policies through Google's Android Device Policy app, which
enrollment installs ([provisioning][amapi-prov]); for phones without Google
Play services, ask your MDM how it enrolls them. A device owner app of your
own calls `DevicePolicyManager.setPermissionGrantState` and
`setApplicationRestrictions` instead ([DevicePolicyManager][dpm]).

## Which Battery row

In the README's [Battery table](../README.md#battery-and-the-connected-notification):

- A Samsung or Zebra fleet with the allowlist above, once Device health no
  longer shows `not exempt`: **Exempt**, no "connected" notification.
- Any other fleet: **Not exempt** until someone taps the exemption dialog on
  the phone, then **Exempt**. Granting the notification permission or sending
  the configuration does not change the row.

[issue]: https://github.com/Franklyn-R-Silva/supabase_realtime_push/issues/80
[doze]: https://developer.android.com/training/monitoring-device-state/doze-standby#support_for_other_use_cases
[dpm]: https://developer.android.com/reference/android/app/admin/DevicePolicyManager
[dpm-grant]: https://developer.android.com/reference/android/app/admin/DevicePolicyManager#setPermissionGrantState(android.content.ComponentName,%20java.lang.String,%20java.lang.String,%20int)
[amapi]: https://developers.google.com/android/management/reference/rest/v1/enterprises.policies
[amapi-prov]: https://developers.google.com/android/management/provision-device
[knox-kba]: https://docs.samsungknox.com/admin/knox-platform-for-enterprise/kbas/kba-1735-apps-not-working-when-the-device-is-in-battery-optimization-mode/
[knox-sdk]: https://docs.samsungknox.com/devref/knox-sdk/reference/com/samsung/android/knox/application/ApplicationPolicy.html
[zebra-oem]: https://techdocs.zebra.com/oemconfig/latest/mc2/
[zebra-appmgr]: https://techdocs.zebra.com/mx/appmgr/
[np]: https://developer.android.com/develop/ui/views/notifications/notification-permission
[mc]: https://developer.android.com/work/managed-configurations
[rm]: https://developer.android.com/reference/android/content/RestrictionsManager
[pkg]: https://pub.dev/packages/managed_configurations
