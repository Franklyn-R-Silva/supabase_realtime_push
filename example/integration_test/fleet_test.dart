// The app's half of the managed device test. Run fleet.sh in this folder, not
// this file: it makes Test DPC the device owner, which grants the permission and
// sends the configuration while this runs (CONTRIBUTING).
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:managed_configurations/managed_configurations.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';

const _url = String.fromEnvironment('FLEET_URL');
const _key = String.fromEnvironment('FLEET_KEY');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // First: fleet.sh sends the configuration after the permission, so once it is
  // here the device owner has done both.
  testWidgets('supabaseUrl and publishableKey arrive', (_) async {
    Map<String, dynamic>? config;
    for (var i = 0; i < 120 && config?['supabaseUrl'] == null; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      config = await ManagedConfigurations().getManagedConfigurations;
    }
    expect(config?['supabaseUrl'], _url);
    expect(config?['publishableKey'], _key);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('requestNotificationPermission: true, no dialog', (_) async {
    // Nobody answers a dialog here, so one would run into the timeout.
    expect(
      await SupabaseRealtimePush.requestNotificationPermission().timeout(
        const Duration(seconds: 10),
      ),
      isTrue,
    );
    expect(await SupabaseRealtimePush.areNotificationsEnabled(), isTrue);
  });

  testWidgets('still not exempt from battery optimization', (_) async {
    expect(
      await SupabaseRealtimePush.isIgnoringBatteryOptimizations(),
      isFalse,
    );
  });
}
