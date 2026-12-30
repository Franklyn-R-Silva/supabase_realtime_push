import Flutter
import Foundation
import UIKit
import UserNotifications

/// Why a call to the database failed, in the short words the package logs.
struct Failure: Error {
  let reason: String
  /// The message of an `RP001` error, which the app wrote for the user (contract §9).
  var refusal: String? = nil
  /// A later try may work.
  var passing = true
}

/// The strings of the Android resources, in the same languages.
struct Texts {
  let reply: String
  let read: String
  let notSent: String
  var colon = ": "

  static var current: Texts {
    switch Locale.preferredLanguages.first?.prefix(2) {
    case "pt": return Texts(reply: "Responder", read: "Marcar como lida", notSent: "Não enviada")
    case "es": return Texts(reply: "Responder", read: "Marcar como leída", notSent: "No enviada")
    case "fr": return Texts(reply: "Répondre", read: "Marquer comme lu", notSent: "Non envoyée", colon: " : ")
    case "de": return Texts(reply: "Antworten", read: "Als gelesen markieren", notSent: "Nicht gesendet")
    case "it": return Texts(reply: "Rispondi", read: "Segna come letto", notSent: "Non inviata")
    default: return Texts(reply: "Reply", read: "Mark as read", notSent: "Not sent")
    }
  }
}

/// The iOS side of the contract (doc/contract.md §12), one per process and apart from any Flutter
/// engine: iOS may start the app in the background for a push or a button, with no screen and so no
/// engine. Everything here runs on the main thread.
final class RealtimePush: NSObject, FlutterApplicationLifeCycleDelegate {
  static let shared = RealtimePush(
    store: Store(unlocked: { UIApplication.shared.isProtectedDataAvailable }),
    session: URLSession(configuration: .ephemeral))

  /// The payload key of the package's pushes, and the prefix of its categories and actions.
  static let key = "supabase_realtime_push"
  private static let replyAction = "\(key).reply"
  private static let readAction = "\(key).read"

  // As on Android (contract §3).
  private static let maxBytes = 1 << 20
  private static let maxEntries = 50

  private let store: Store
  private let session: URLSession
  private var center: UNUserNotificationCenter { .current() }

  /// Whether the app called `attach` in its AppDelegate.
  private var attached = false

  /// Of the engine whose Dart called last.
  // shortcut: that engine only; keep a list once an app runs two that both use the package.
  weak var channel: FlutterMethodChannel?
  /// Dart made its first call. Before it Flutter would hold a message, maybe a previous user's.
  private var dartReady = false
  private var launchTap: [String: Any]?
  /// Counts `stop(forgetDevice: true)`: a tap Dart refuses after one was the previous user's.
  private var forgets = 0
  private var lastSnapshot: [String: Any]?
  private var focus: String?
  /// The latest read or stop: an answer to an older read is dropped.
  private var generation = 0
  /// The latest token sent, or stop: an older one is neither tried again nor believed.
  private var subscribes = 0
  private var resumedAt = Date.distantPast

  // Replaced in tests.
  /// The seconds before each new try of `realtime_push_subscribe`.
  var subscribeRetries: [Double] = [5, 30, 120]
  var unregister = { UIApplication.shared.unregisterForRemoteNotifications() }

  init(store: Store, session: URLSession) {
    self.store = store
    self.session = session
  }

  // MARK: - The app's start

  func attach(to delegate: FlutterAppDelegate) {
    guard !attached else { return }
    attached = true
    delegate.add(self)
    // FlutterAppDelegate hands these on to every delegate added to it, but Flutter does not set it.
    center.delegate = delegate
    registerCategories()
    // iOS mostly suspends the app rather than ending it: coming back is no launch. An app with
    // scenes gets this one too.
    NotificationCenter.default.addObserver(
      self, selector: #selector(cameBack), name: UIApplication.willEnterForegroundNotification, object: nil)
    if store.status == "running" { resume() }
  }

  /// Posted at some launches too, right after `attach` read the snapshot. iOS suspends no app this
  /// soon, so that read is still good.
  @objc private func cameBack() {
    if store.status == "running", abs(resumedAt.timeIntervalSinceNow) > 2 { resume() }
  }

  private func registerCategories() {
    let texts = Texts.current
    // Unlock first: whoever holds the phone must not reply as its owner.
    let reply = UNTextInputNotificationAction(
      identifier: Self.replyAction, title: texts.reply, options: [.authenticationRequired])
    let read = UNNotificationAction(identifier: Self.readAction, title: texts.read, options: [])
    let ours = [".reply": [reply], ".read": [read], ".reply.read": [reply, read]].map { suffix, actions in
      UNNotificationCategory(identifier: Self.key + suffix, actions: actions, intentIdentifiers: [], options: [])
    }
    // Setting them replaces the app's own. iOS keeps ours too, maybe in a language the phone had before.
    center.getNotificationCategories { existing in
      let others = existing.filter { !$0.identifier.hasPrefix(Self.key + ".") }
      self.center.setNotificationCategories(others.union(ours))
    }
  }

  /// Reads the snapshot, then asks Apple for the token, which `subscribe` sends on. On every launch,
  /// as Apple asks: the token can change. And when the app comes back, in case sending it failed.
  private func resume() {
    resumedAt = Date()
    refresh {
      if self.store.status == "running" { UIApplication.shared.registerForRemoteNotifications() }
    }
  }

  // MARK: - Calls from Dart

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    dartReady = true
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "device":
      do {
        let pair = try store.pairOrCreate()
        result(["topic": pair.topic, "secret": pair.secret])
      } catch {
        result(keychainError(call.method, error))
      }
    case "start":
      result(start(arguments))
    case "stop":
      stop(forgetDevice: arguments["forgetDevice"] as? Bool == true) { result(nil) }
    case "status":
      result(store.status)
    case "lastError":
      result(store.lastError)
    case "setFocus":
      focus = arguments["id"] as? String
      if let id = focus, onScreen {
        remove { shown, _ in shown == id }
      }
      result(nil)
    case "launchTap":
      result(launchTap)
      launchTap = nil
    case "lastSnapshot":
      result(lastSnapshot)
    case "requestNotificationPermission":
      center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "areNotificationsEnabled":
      notificationsEnabled(result)
    case "openNotificationSettings":
      var page = UIApplication.openSettingsURLString
      if #available(iOS 16.0, *) { page = UIApplication.openNotificationSettingsURLString }
      if let url = URL(string: page) { UIApplication.shared.open(url) }
      result(nil)
    case "isIgnoringBatteryOptimizations", "requestIgnoreBatteryOptimizations", "openAutostartSettings",
      "openConnectedNotificationSettings", "canUseFullScreenIntent", "openFullScreenIntentSettings",
      "onBackgroundSnapshot":
      // Android's own: nil gives Dart the answer it has off Android.
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func keychainError(_ method: String, _ error: Error) -> FlutterError {
    let status = (error as? KeychainError)?.status ?? 0
    return FlutterError(code: "error", message: "\(method) failed: Keychain error \(status)", details: nil)
  }

  private func start(_ arguments: [String: Any]) -> FlutterError? {
    guard attached else {
      return FlutterError(
        code: "start_failed",
        message: "call SupabaseRealtimePushPlugin.attach(to: self) in AppDelegate.swift (README \"iOS\")", details: nil)
    }
    // Dart checked them already; this is what URLSession cannot take.
    guard let url = arguments["supabaseUrl"] as? String, URL(string: url)?.host != nil,
      let key = arguments["publishableKey"] as? String,
      let function = arguments["snapshotFunction"] as? String
    else { return FlutterError(code: "bad_arguments", message: "supabaseUrl must be a valid http or https URL", details: nil) }
    do {
      _ = try store.pairOrCreate()
    } catch {
      return keychainError("start", error)
    }
    store.config = Config(
      supabaseUrl: url, publishableKey: key, snapshotFunction: function,
      replyTimeout: (arguments["replyTimeout"] as? Double ?? 5000) / 1000)
    // Reported again after the first snapshot: the row may be new.
    store.reported = nil
    // `stop` removed what was unread: the server must send it again.
    if store.status != "running" { store.restart = true }
    store.status = "running"
    resume()
    return nil
  }

  private func stop(forgetDevice: Bool, _ done: @escaping () -> Void) {
    // Never started here: the app's pushes and badge are another provider's.
    let started = store.config != nil
    if forgetDevice {
      store.forget()
      launchTap = nil
      forgets += 1
      focus = nil
    } else {
      store.status = "stopped"
    }
    if started { clear(done) } else { done() }
  }

  /// Leaves nothing of the package on the phone, and tells iOS to show no push of it any more: one
  /// the database still sends (signed out offline) carries its content.
  private func clear(_ done: @escaping () -> Void) {
    generation += 1
    subscribes += 1
    lastSnapshot = nil
    unregister()
    setBadge(0)
    remove({ _, _ in true }, done)
  }

  private func notificationsEnabled(_ done: @escaping (Bool) -> Void) {
    center.getNotificationSettings { settings in
      let off = settings.authorizationStatus == .denied || settings.authorizationStatus == .notDetermined
      DispatchQueue.main.async { done(!off) }
    }
  }

  // MARK: - The database

  /// Calls a function of the database with the device's pair (contract §3): the key goes in `apikey` only.
  func rpc(
    _ function: String, _ config: Config, _ pair: Pair, _ body: [String: Any] = [:], timeout: Double = 10,
    _ done: @escaping (Result<Data, Failure>) -> Void
  ) {
    let base = config.supabaseUrl.hasSuffix("/") ? String(config.supabaseUrl.dropLast()) : config.supabaseUrl
    guard let url = URL(string: "\(base)/rest/v1/rpc/\(function)") else {
      return done(.failure(Failure(reason: "bad supabaseUrl", passing: false)))
    }
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.httpMethod = "POST"
    request.setValue(config.publishableKey, forHTTPHeaderField: "apikey")
    request.setValue("public", forHTTPHeaderField: "Content-Profile")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONSerialization.data(
      withJSONObject: body.merging(["p_topic": pair.topic, "p_secret": pair.secret]) { $1 })
    session.dataTask(with: request) { data, response, error in
      let answer = Self.answer(data ?? Data(), (response as? HTTPURLResponse)?.statusCode, error)
      DispatchQueue.main.async { done(answer) }
    }.resume()
  }

  static func answer(_ data: Data, _ status: Int?, _ error: Error?) -> Result<Data, Failure> {
    guard let status = status, error == nil else {
      return .failure(Failure(reason: "URLError \((error as? URLError)?.code.rawValue ?? 0)"))
    }
    if (200..<300).contains(status) { return .success(data) }
    let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let code = body?["code"] as? String
    let message = (body?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return .failure(
      Failure(
        reason: "HTTP \(status)" + (code.map { " (\($0))" } ?? ""),
        refusal: code == "RP001" && message != "" ? message : nil,
        passing: status >= 500 || status == 408 || status == 429))
  }

  /// Reads the snapshot and removes what it no longer lists. Nothing is posted: the server pushed
  /// each new entry itself, and one the user swiped away must stay away.
  func refresh(_ done: @escaping () -> Void = {}) {
    guard store.status == "running", let config = store.config, let pair = try? store.pair() else { return done() }
    generation += 1
    let read = generation
    let startedAt = Date()
    rpc(config.snapshotFunction, config, pair) { answer in
      // A newer read, or a stop, came in between.
      guard read == self.generation else { return done() }
      switch answer {
      case .failure(let failure):
        self.store.saveError("snapshot failed: \(failure.reason)")
        done()
      case .success(let data) where data.count > Self.maxBytes:
        self.store.saveError("snapshot failed: snapshot too large")
        done()
      case .success(let data):
        self.apply(data, readAt: startedAt, done)
        if self.store.status == "running" { self.report(config, pair) }
      }
    }
  }

  private func apply(_ data: Data, readAt: Date, _ done: @escaping () -> Void) {
    let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    if json is NSNull {
      NSLog("SupabaseRealtimePush: the server does not know this device")
      store.status = "rejected"
      return clear(done)
    }
    guard let snapshot = json as? [String: Any] else {
      store.saveError("snapshot failed: not a snapshot")
      return done()
    }
    store.clearError()
    let entries = Self.entries(snapshot, now: Date())
    let badge = (snapshot["badge"] as? NSNumber).map { max(0, $0.intValue) }
    let map: [String: Any] = ["badge": badge.map { $0 as Any } ?? NSNull(), "notifications": entries]
    lastSnapshot = map
    if dartReady { channel?.invokeMethod("snapshot", arguments: map) }
    if let badge = badge { setBadge(badge) }
    let listed = Set(entries.compactMap { $0["id"] as? String })
    let focused = onScreen ? focus : nil
    // One that arrived after the read began may be newer than what it read.
    remove({ id, date in id == focused || !listed.contains(id) && date < readAt }, done)
  }

  /// The snapshot's entries as Dart takes them (contract §6): the valid ones, the first of each id, not expired.
  static func entries(_ snapshot: [String: Any], now: Date) -> [[String: Any]] {
    var ids = Set<String>()
    return (snapshot["notifications"] as? [Any] ?? []).prefix(maxEntries).compactMap { raw in
      guard let entry = raw as? [String: Any],
        let id = entry["id"] as? String, !id.isEmpty,
        let revision = entry["revision"] as? NSNumber,
        let title = entry["title"] as? String
      else { return nil }
      if let expiresAt = entry["expiresAt"] as? NSNumber, expiresAt.doubleValue <= now.timeIntervalSince1970 * 1000 {
        return nil
      }
      guard ids.insert(id).inserted else { return nil }
      return [
        "id": id,
        "revision": revision.int64Value,
        "title": title,
        "body": entry["body"] as? String ?? NSNull(),
        "silent": entry["silent"] as? Bool == true,
        "data": json(entry["data"]) ?? NSNull(),
      ]
    }
  }

  /// `data` crosses the channel as a JSON string.
  private static func json(_ value: Any?) -> String? {
    guard let object = value as? [String: Any],
      let data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// What the phone says about itself (contract §7), when it changed.
  private func report(_ config: Config, _ pair: Pair) {
    notificationsEnabled { enabled in
      var info: [String: Any] = ["notifications": enabled, "timeZone": TimeZone.current.identifier]
      info["locale"] = Locale.preferredLanguages.first
      info["appVersion"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      let text = Self.json(info)
      guard text != self.store.reported else { return }
      self.rpc("realtime_push_report", config, pair, ["p_info": info]) { answer in
        // Forgotten or another user's by now.
        guard (try? self.store.pair()) == pair else { return }
        if case .failure(let failure) = answer {
          NSLog("SupabaseRealtimePush: report not stored: %@", failure.reason)
          if failure.passing { return }
        }
        self.store.reported = text
      }
    }
  }

  // MARK: - What the phone shows

  private var onScreen: Bool { UIApplication.shared.applicationState == .active }

  private func setBadge(_ count: Int) {
    if #available(iOS 16.0, *) {
      center.setBadgeCount(count)
    } else {
      UIApplication.shared.applicationIconBadgeNumber = Self.oldBadge(count)
    }
  }

  /// Before iOS 16, 0 would also empty Notification Center, other packages' notifications included;
  /// -1 only takes the badge off.
  static func oldBadge(_ count: Int) -> Int { count == 0 ? -1 : count }

  /// Removes the package's notifications that match, by id and time of arrival.
  private func remove(_ matches: @escaping (String, Date) -> Bool, _ done: @escaping () -> Void = {}) {
    center.getDeliveredNotifications { notifications in
      let gone = notifications.filter { shown in
        guard let id = Self.own(shown.request.content.userInfo)?["id"] as? String else { return false }
        return matches(id, shown.date)
      }
      self.center.removeDeliveredNotifications(withIdentifiers: gone.map { $0.request.identifier })
      DispatchQueue.main.async(execute: done)
    }
  }

  /// The package's part of a push, or nil for another provider's.
  private static func own(_ userInfo: [AnyHashable: Any]) -> [String: Any]? { userInfo[key] as? [String: Any] }

  // MARK: - Taps

  /// Hands a tap to Dart, or keeps it for `launchTap` when Dart is not there or not listening.
  func tap(_ id: String, _ data: Any?) {
    let tap: [String: Any] = ["id": id, "data": Self.json(data) ?? NSNull()]
    guard dartReady, let channel = channel else {
      launchTap = tap
      return
    }
    let before = forgets
    channel.invokeMethod("tap", arguments: tap) { answer in
      let refused = answer is FlutterError || (answer as? NSObject) === FlutterMethodNotImplemented
      if refused, before == self.forgets { self.launchTap = tap }
    }
  }

  // MARK: - UIApplicationDelegate, through FlutterAppDelegate

  func application(
    _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    subscribe(deviceToken.map { String(format: "%02x", $0) }.joined(), subscribeRetries)
  }

  /// Sends the token, again after each of `retries` while the failure may pass: without it no push
  /// arrives, not even one that would wake the app to try.
  private func subscribe(_ token: String, _ retries: [Double]) {
    guard store.status == "running", let config = store.config, let pair = try? store.pair() else { return }
    subscribes += 1
    let sent = subscribes
    var subscription: [String: Any] = [
      "token": token, "env": Self.environment, "bundle": Bundle.main.bundleIdentifier ?? "",
    ]
    if store.restart { subscription["restart"] = true }
    rpc("realtime_push_subscribe", config, pair, ["p_subscription": subscription]) { answer in
      guard sent == self.subscribes else { return }
      switch answer {
      case .success:
        self.store.restart = false
      case .failure(let failure):
        self.store.saveError("subscribe failed: \(failure.reason)")
        guard failure.passing, let delay = retries.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
          if sent == self.subscribes { self.subscribe(token, Array(retries.dropFirst())) }
        }
      }
    }
  }

  func application(
    _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    guard store.status == "running" else { return }
    let error = error as NSError
    store.saveError("APNs registration failed: \(error.domain) \(error.code)")
  }

  func application(
    _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) -> Bool {
    guard Self.own(userInfo) != nil else { return false }
    refresh { completionHandler(.newData) }
    return true
  }

  /// Which of Apple's servers knows the token: the app's signature says, in the profile Xcode embeds.
  private static var environment: String {
    #if targetEnvironment(simulator)
      return "sandbox"
    #else
      let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
      return environment(of: profile.flatMap { try? Data(contentsOf: $0) })
    #endif
  }

  /// The App Store and TestFlight strip the profile, and are always production. It is a signed
  /// message with a plain property list inside.
  static func environment(of profile: Data?) -> String {
    guard let profile = profile,
      let start = profile.range(of: Data("<?xml".utf8)),
      let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
      let plist = try? PropertyListSerialization.propertyList(
        from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
      let entitlements = plist["Entitlements"] as? [String: Any]
    else { return "production" }
    return entitlements["aps-environment"] as? String == "development" ? "sandbox" : "production"
  }

  // MARK: - UNUserNotificationCenterDelegate, through FlutterAppDelegate

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    // Another plugin's: FlutterAppDelegate asks that one too, and only one may answer.
    guard let own = Self.own(notification.request.content.userInfo) else { return }
    if let id = own["id"] as? String, isFocused(id) { return completionHandler([]) }
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound, .badge])
    } else {
      completionHandler([.alert, .sound, .badge])
    }
  }

  func isFocused(_ id: String) -> Bool { id == focus }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let request = response.notification.request
    guard let own = Self.own(request.content.userInfo), let id = own["id"] as? String else { return }
    switch response.actionIdentifier {
    case UNNotificationDefaultActionIdentifier:
      tap(id, own["data"])
      completionHandler()
    case Self.replyAction:
      let text = (response as? UNTextInputNotificationResponse)?.userText ?? ""
      reply(text, to: id, request, completionHandler)
    case Self.readAction:
      read(id, completionHandler)
    default:
      completionHandler()
    }
  }

  /// iOS already removed the notification. A failure is only logged, as on Android (contract §10).
  func read(_ id: String, _ done: @escaping () -> Void) {
    guard store.status == "running", let config = store.config, let pair = try? store.pair() else { return done() }
    rpc("realtime_push_read", config, pair, ["p_id": id]) { answer in
      if case .failure(let failure) = answer { NSLog("SupabaseRealtimePush: read not sent: %@", failure.reason) }
      // The badge, now rather than when a push wakes the app.
      self.refresh(done)
    }
  }

  func reply(_ text: String, to id: String, _ request: UNNotificationRequest, _ done: @escaping () -> Void) {
    guard store.status == "running", let config = store.config, let pair = try? store.pair() else { return done() }
    let failed = { (failure: Failure?) in
      // After a stop, or for the next user, nothing comes back.
      guard self.store.status == "running", (try? self.store.pair()) == pair else { return done() }
      NSLog("SupabaseRealtimePush: reply not sent: %@", failure?.reason ?? "refused")
      self.center.add(Self.notSent(request, text, failure?.refusal)) { _ in DispatchQueue.main.async(execute: done) }
    }
    rpc("realtime_push_reply", config, pair, ["p_id": id, "p_text": text], timeout: config.replyTimeout) { answer in
      switch answer {
      case .success(let data) where String(decoding: data, as: UTF8.self) == "true": self.refresh(done)
      case .success: failed(nil)
      case .failure(let failure): failed(failure)
      }
    }
  }

  /// The same notification again, with why and the typed text, so the user can try again (contract §9).
  static func notSent(_ request: UNNotificationRequest, _ text: String, _ reason: String?) -> UNNotificationRequest {
    let content = request.content.mutableCopy() as! UNMutableNotificationContent
    let texts = Texts.current
    content.subtitle = texts.notSent + (reason.map { texts.colon + $0 } ?? "")
    // Not for a hidden or redacted one: it would show on the lock screen.
    if var own = Self.own(content.userInfo), own["locked"] == nil, !text.isEmpty {
      // A second try that fails starts from the body as it was pushed.
      let body = own["body"] as? String ?? content.body
      own["body"] = body
      content.userInfo[key] = own
      content.body = [body, text].filter { !$0.isEmpty }.joined(separator: "\n")
    }
    content.sound = .default
    // The icon's number may have changed since this one was pushed.
    content.badge = nil
    return UNNotificationRequest(identifier: request.identifier, content: content, trigger: nil)
  }
}
