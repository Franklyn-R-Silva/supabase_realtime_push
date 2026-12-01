// The app's half of the end-to-end test. Run e2e.sh in this folder, not this
// file: it sends from SQL and checks the shade while this runs (CONTRIBUTING).
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';

const _url = String.fromEnvironment('SUPABASE_URL');
const _key = String.fromEnvironment('SUPABASE_PUBLISHABLE_KEY');
const _email = String.fromEnvironment('E2E_EMAIL');
const _password = String.fromEnvironment('E2E_PASSWORD');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a notification sent from SQL reaches the app', (_) async {
    await Supabase.initialize(url: _url, publishableKey: _key);
    final supabase = Supabase.instance.client;
    await supabase.auth.signInWithPassword(email: _email, password: _password);
    final device = await SupabaseRealtimePush.device();
    await supabase.rpc<void>(
      'realtime_push_register',
      params: device.registerParams,
    );

    // Listening before start: e2e.sh sends once the service has joined.
    final sent = SupabaseRealtimePush.snapshots
        .expand((snapshot) => snapshot.notifications)
        .firstWhere((n) => n.id == 'e2e-1');
    await SupabaseRealtimePush.start(
      supabaseUrl: Uri.parse(_url),
      publishableKey: _key,
    );
    expect(await SupabaseRealtimePush.status(), PushStatus.running);

    // The fields as SQL wrote them, after the service parsed the snapshot.
    final n = await sent;
    expect(n.title, 'Hello');
    expect(n.body, 'From SQL');
    expect(n.data, {'route': '/e2e'});

    // e2e.sh deletes the device row last, once it has checked the shade.
    while (await SupabaseRealtimePush.status() != PushStatus.rejected) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
