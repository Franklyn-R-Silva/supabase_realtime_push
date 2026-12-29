import Flutter
import UIKit

/// The `supabase_realtime_push` MethodChannel (contract §6). `RealtimePush` does the work.
public class SupabaseRealtimePushPlugin: NSObject, FlutterPlugin {
  /// Takes the app's pushes, taps and notification buttons, also while no Flutter engine runs. Call it
  /// in `AppDelegate`'s `application(_:didFinishLaunchingWithOptions:)`, before `super`'s.
  public static func attach(to delegate: FlutterAppDelegate) {
    RealtimePush.shared.attach(to: delegate)
  }

  private let channel: FlutterMethodChannel

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "supabase_realtime_push", binaryMessenger: registrar.messenger())
    // The registrar keeps the instance, and it the channel, until the engine goes.
    registrar.addMethodCallDelegate(SupabaseRealtimePushPlugin(channel: channel), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // Not in register: another package's background engine registers every plugin and never calls this one.
    RealtimePush.shared.channel = channel
    RealtimePush.shared.handle(call, result: result)
  }
}
