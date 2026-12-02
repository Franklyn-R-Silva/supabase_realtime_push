import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_realtime_push/supabase_realtime_push.dart';
import 'package:supabase_realtime_push/testing.dart';

// In this order, before anything sets the package's handler: it is set once,
// on the app's first call, and Flutter holds a message from Android until then.
void main() {
  late FakeSupabaseRealtimePush push;

  setUp(() => push = FakeSupabaseRealtimePush.install());

  test('a test can end with a message held', () async {
    await push.emitSnapshot(const PushSnapshot(badge: 9));
  });

  test('that the next test never receives', () async {
    final held = <ByteData?>[];
    final buffers = ServicesBinding.instance.channelBuffers;
    // What the package's handler would receive when set.
    buffers.setListener('supabase_realtime_push', (data, reply) {
      held.add(data);
      reply(null);
    });
    await pumpEventQueue();
    buffers.clearListener('supabase_realtime_push');

    expect(held, isEmpty);
  });

  test("a tap held until sign-out is the previous user's", () async {
    await push.emitTap(const PushTap(id: 'chat:1'));

    await SupabaseRealtimePush.stop(forgetDevice: true);

    expect(await SupabaseRealtimePush.launchTap(), isNull);
  });
}
