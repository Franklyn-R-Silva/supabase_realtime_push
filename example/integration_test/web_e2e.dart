// The page of the web end-to-end test. Run web_e2e.sh in this folder, not
// this file: it builds this as a web app, and web_e2e.mjs opens it in a
// browser and reads the console line it ends with (CONTRIBUTING).
import 'package:flutter/widgets.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';

const _url = String.fromEnvironment('SUPABASE_URL');
const _key = String.fromEnvironment('SUPABASE_PUBLISHABLE_KEY');
const _webPushPublicKey = String.fromEnvironment('WEB_PUSH_PUBLIC_KEY');
const _email = String.fromEnvironment('E2E_EMAIL');
const _password = String.fromEnvironment('E2E_PASSWORD');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await Supabase.initialize(url: _url, publishableKey: _key);
    final supabase = Supabase.instance.client;
    await supabase.auth.signInWithPassword(email: _email, password: _password);
    final device = await SupabaseRealtimePush.device();
    await supabase.rpc<void>(
      'realtime_push_register',
      params: device.registerParams,
    );
    // Subscribes the browser and sends the subscription to the database.
    await SupabaseRealtimePush.start(
      supabaseUrl: Uri.parse(_url),
      publishableKey: _key,
      webPushPublicKey: _webPushPublicKey,
    );
    debugPrint('e2e: started');
  } on Object catch (e) {
    debugPrint('e2e: failed: $e');
  }
}
