import Flutter
import UIKit
import UserNotifications
import XCTest

@testable import supabase_realtime_push

/// Answers the package's requests: `answers` by function name, a 503 first for one in `failOnce`, and
/// `sent` with their bodies.
final class FakeDatabase: URLProtocol {
  static var answers: [String: (Int, String)] = [:]
  static var failOnce = Set<String>()
  static var sent: [(name: String, body: [String: Any])] = []
  /// The device under test: a request an earlier test left on its way does not count.
  static var topic: String?

  static var session: URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeDatabase.self]
    return URLSession(configuration: configuration)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let name = request.url!.lastPathComponent
    let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    DispatchQueue.main.async {
      let current = json["p_topic"] as? String == Self.topic
      if current { Self.sent.append((name, json)) }
      let fails = current && Self.failOnce.remove(name) != nil
      let (status, text) = fails ? (503, "") : Self.answers[name] ?? (404, "{}")
      let response = HTTPURLResponse(url: self.request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
      self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      self.client?.urlProtocol(self, didLoad: Data(text.utf8))
      self.client?.urlProtocolDidFinishLoading(self)
    }
  }

  private static func read(_ stream: InputStream) -> Data {
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
    return data
  }
}

final class RunnerTests: XCTestCase {
  /// CI's simulator can take over 5 s to answer the first request.
  private static let patience: TimeInterval = 30

  private var suite = ""
  private var store: Store!
  private var push: RealtimePush!

  override func setUp() {
    suite = "test.\(UUID().uuidString)"
    store = Store(name: suite, unlocked: { true })
    push = RealtimePush(store: store, session: FakeDatabase.session)
    FakeDatabase.answers = [:]
    FakeDatabase.failOnce = []
    FakeDatabase.sent = []
    FakeDatabase.topic = nil
  }

  override func tearDown() { store.forget() }

  private func turnOn() throws -> Pair {
    store.config = Config(
      supabaseUrl: "https://ref.supabase.co", publishableKey: "sb_publishable_x",
      snapshotFunction: "realtime_push_snapshot", replyTimeout: 5)
    let pair = try store.pairOrCreate()
    store.status = "running"
    FakeDatabase.topic = pair.topic
    return pair
  }

  private func call(_ method: String, _ arguments: Any? = nil) -> Any? {
    let answered = expectation(description: method)
    var answer: Any?
    push.handle(FlutterMethodCall(methodName: method, arguments: arguments)) {
      answer = $0
      answered.fulfill()
    }
    wait(for: [answered], timeout: Self.patience)
    return answer
  }

  private func wait(until condition: @escaping () -> Bool) {
    wait(for: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: Self.patience)
  }

  private func finish(_ action: (@escaping () -> Void) -> Void) {
    let done = expectation(description: "done")
    action { done.fulfill() }
    wait(for: [done], timeout: Self.patience)
  }

  func testThePairIsMadeOnceAndForgotten() throws {
    XCTAssertEqual(call("status") as? String, "unregistered")
    let device = call("device") as? [String: String]
    XCTAssertEqual(call("device") as? [String: String], device)
    for value in [device?["topic"], device?["secret"]] {
      XCTAssertNotNil(value?.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression))
    }
    XCTAssertNotEqual(device?["topic"], device?["secret"])
    // Its registration may have failed: only a stop is "stopped", which apps never start again on their own.
    XCTAssertEqual(call("status") as? String, "unregistered")
    _ = call("stop")
    XCTAssertEqual(call("status") as? String, "stopped")

    _ = call("stop", ["forgetDevice": true])
    XCTAssertEqual(call("status") as? String, "unregistered")
    XCTAssertNotEqual(call("device") as? [String: String], device)
  }

  func testARestoredStatusEndsWithTheNewPair() throws {
    store.status = "running"
    _ = try store.pairOrCreate()
    XCTAssertEqual(store.status, "unregistered")
  }

  func testAnEngineThatOnlyRegistersThePluginDoesNotTakeTheChannel() {
    let before = RealtimePush.shared.channel
    let engine = FlutterEngine(name: "background")
    defer { engine.destroyContext() }
    // It must have run to take a plugin; no such entrypoint, so none of its Dart does.
    engine.run(withEntrypoint: "none")
    SupabaseRealtimePushPlugin.register(with: engine.registrar(forPlugin: "SupabaseRealtimePushPlugin")!)
    XCTAssertTrue(RealtimePush.shared.channel === before)
  }

  func testAPairLeftByAnUninstalledAppIsNotUsed() throws {
    let left = try store.pairOrCreate()
    let defaults = UserDefaults(suiteName: suite)!
    // Before the first unlock the defaults read empty too: nothing may be deleted then.
    defaults.set(false, forKey: "paired")
    XCTAssertNil(try Store(name: suite, unlocked: { false }).pair())
    defaults.set(true, forKey: "paired")
    XCTAssertEqual(try store.pair(), left)

    defaults.set(false, forKey: "paired")
    XCTAssertNil(try store.pair())
    XCTAssertNotEqual(try store.pairOrCreate(), left)
  }

  func testStartSaysWhatAppDelegateMisses() {
    let error = call(
      "start",
      ["supabaseUrl": "https://ref.supabase.co", "publishableKey": "k", "snapshotFunction": "realtime_push_snapshot"])
    XCTAssertEqual((error as? FlutterError)?.code, "start_failed")
    XCTAssertEqual(store.status, "unregistered")
  }

  func testASnapshotIsReadWithThePairAndKept() throws {
    let pair = try turnOn()
    store.saveError("snapshot failed: HTTP 500")
    FakeDatabase.answers["realtime_push_snapshot"] = (
      200,
      """
      {"badge": 2, "notifications": [7, {"id": "", "revision": 1, "title": "T"}, {"id": "a", "title": "T"},
        {"id": "old", "revision": 1, "title": "T", "expiresAt": 1000},
        {"id": "chat:42", "revision": 1017, "title": "Ana", "body": "Hi", "silent": true, "data": {"route": "/chat"}},
        {"id": "chat:42", "revision": 1018, "title": "again"}]}
      """
    )
    finish { push.refresh($0) }

    XCTAssertEqual(FakeDatabase.sent.first?.body as? [String: String], ["p_topic": pair.topic, "p_secret": pair.secret])
    let snapshot = call("lastSnapshot") as? [String: Any]
    XCTAssertEqual(snapshot?["badge"] as? Int, 2)
    let entries = snapshot?["notifications"] as? [[String: Any]]
    XCTAssertEqual(entries?.count, 1)
    XCTAssertEqual(entries?.first?["revision"] as? Int64, 1017)
    XCTAssertEqual(entries?.first?["body"] as? String, "Hi")
    XCTAssertEqual(entries?.first?["silent"] as? Bool, true)
    let data = Data((entries?.first?["data"] as? String ?? "").utf8)
    XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? [String: String], ["route": "/chat"])
    XCTAssertNil(store.lastError)
  }

  func testNullIsAnUnknownDevice() throws {
    _ = try turnOn()
    FakeDatabase.answers["realtime_push_snapshot"] = (200, "null")
    finish { push.refresh($0) }
    XCTAssertEqual(store.status, "rejected")
    XCTAssertEqual(FakeDatabase.sent.map { $0.name }, ["realtime_push_snapshot"])
  }

  func testAFailedReadSaysWhy() throws {
    _ = try turnOn()
    FakeDatabase.answers["realtime_push_snapshot"] = (404, #"{"code": "PGRST202", "message": "names a table"}"#)
    finish { push.refresh($0) }
    XCTAssertEqual(store.lastError?["reason"] as? String, "snapshot failed: HTTP 404 (PGRST202)")
    XCTAssertEqual(store.status, "running")
  }

  func testAReadAnsweredAfterStopIsDropped() throws {
    _ = try turnOn()
    FakeDatabase.answers["realtime_push_snapshot"] = (200, "null")
    finish { done in
      push.refresh(done)
      push.handle(FlutterMethodCall(methodName: "stop", arguments: ["forgetDevice": false])) { _ in }
    }
    XCTAssertEqual(store.status, "stopped")
  }

  func testComingBackToTheScreenReadsTheSnapshot() throws {
    // Not running yet, so attaching reads nothing.
    push.attach(to: try XCTUnwrap(UIApplication.shared.delegate as? FlutterAppDelegate))
    let back = { NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil) }
    _ = try turnOn()
    back()
    // A launch may post it right after its own read.
    back()
    wait { !FakeDatabase.sent.isEmpty }
    XCTAssertEqual(FakeDatabase.sent.filter { $0.name == "realtime_push_snapshot" }.count, 1)
  }

  func testStopLeavesAnotherProvidersPushesAloneUnlessStarted() throws {
    var unregistered = 0
    push.unregister = { unregistered += 1 }
    _ = call("stop", ["forgetDevice": true])
    XCTAssertEqual(unregistered, 0)
    _ = try turnOn()
    _ = call("stop", ["forgetDevice": true])
    XCTAssertEqual(unregistered, 1)
  }

  func testAStartAfterStopAsksForWhatIsUnreadUntilTheServerAnswers() throws {
    _ = try turnOn()
    _ = call("stop", ["forgetDevice": false])
    push.attach(to: try XCTUnwrap(UIApplication.shared.delegate as? FlutterAppDelegate))
    push.subscribeRetries = [0]
    FakeDatabase.failOnce = ["realtime_push_subscribe"]
    FakeDatabase.answers["realtime_push_subscribe"] = (200, "true")
    let arguments = [
      "supabaseUrl": "https://ref.supabase.co", "publishableKey": "k", "snapshotFunction": "realtime_push_snapshot",
    ]
    XCTAssertNil(call("start", arguments))
    XCTAssertTrue(store.restart)

    push.application(UIApplication.shared, didRegisterForRemoteNotificationsWithDeviceToken: Data([0xab, 0x01]))
    wait { !self.store.restart }
    // The one that failed and the next.
    let sent = FakeDatabase.sent.filter { $0.name == "realtime_push_subscribe" }.prefix(2)
    XCTAssertEqual(sent.map { ($0.body["p_subscription"] as? [String: Any])?["restart"] as? Bool }, [true, true])

    XCTAssertNil(call("start", arguments))
    XCTAssertFalse(store.restart, "it was running")
  }

  func testMarkAsReadIsSentAndTheSnapshotReadAgain() throws {
    let pair = try turnOn()
    finish { push.read("chat:42", $0) }
    XCTAssertEqual(FakeDatabase.sent.map { $0.name }, ["realtime_push_read", "realtime_push_snapshot"])
    XCTAssertEqual(
      FakeDatabase.sent.first?.body as? [String: String],
      ["p_topic": pair.topic, "p_secret": pair.secret, "p_id": "chat:42"])
  }

  func testTheReportIsSentWhenItChanged() throws {
    _ = try turnOn()
    FakeDatabase.answers["realtime_push_snapshot"] = (200, #"{"notifications": []}"#)
    FakeDatabase.answers["realtime_push_report"] = (200, "true")
    let reports = { FakeDatabase.sent.filter { $0.name == "realtime_push_report" } }
    finish { push.refresh($0) }
    wait { self.store.reported != nil }
    let info = reports().first?.body["p_info"] as? [String: Any]
    XCTAssertNotNil(info?["notifications"] as? Bool)
    XCTAssertEqual(info?["timeZone"] as? String, TimeZone.current.identifier)

    finish { push.refresh($0) }
    let again = expectation(for: NSPredicate { _, _ in reports().count > 1 }, evaluatedWith: nil)
    again.isInverted = true
    wait(for: [again], timeout: 2)
  }

  func testOnlyTheFocusedIdIsNotShown() {
    XCTAssertFalse(push.isFocused("chat:42"))
    _ = call("setFocus", ["id": "chat:42"])
    XCTAssertTrue(push.isFocused("chat:42"))
    XCTAssertFalse(push.isFocused("chat:43"))
    _ = call("setFocus", ["id": NSNull()])
    XCTAssertFalse(push.isFocused("chat:42"))
  }

  func testBeforeIOS16ABadgeOfZeroOnlyTakesTheBadgeOff() {
    XCTAssertEqual(RealtimePush.oldBadge(0), -1)
    XCTAssertEqual(RealtimePush.oldBadge(3), 3)
  }

  func testTheTokenIsSentWithItsEnvironment() throws {
    _ = try turnOn()
    push.application(UIApplication.shared, didRegisterForRemoteNotificationsWithDeviceToken: Data([0xab, 0x01]))
    let sent = expectation(for: NSPredicate { _, _ in !FakeDatabase.sent.isEmpty }, evaluatedWith: nil)
    wait(for: [sent], timeout: Self.patience)
    XCTAssertEqual(FakeDatabase.sent.first?.name, "realtime_push_subscribe")
    let subscription = FakeDatabase.sent.first?.body["p_subscription"] as? [String: String]
    XCTAssertEqual(subscription?["token"], "ab01")

    func profile(_ environment: String) -> Data {
      Data(
        "\u{1}junk<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Entitlements</key><dict><key>aps-environment</key><string>\(environment)</string></dict></dict></plist>junk"
          .utf8)
    }
    XCTAssertEqual(RealtimePush.environment(of: profile("development")), "sandbox")
    XCTAssertEqual(RealtimePush.environment(of: profile("production")), "production")
    XCTAssertEqual(RealtimePush.environment(of: nil), "production")
  }

  func testATapBeforeDartWaitsForLaunchTapAndEndsWithTheDevice() {
    push.tap("chat:42", ["route": "/chat"])
    let tap = call("launchTap") as? [String: Any]
    XCTAssertEqual(tap?["id"] as? String, "chat:42")
    XCTAssertEqual(tap?["data"] as? String, #"{"route":"\/chat"}"#)
    XCTAssertNil(call("launchTap"))

    push.tap("chat:43", nil)
    _ = call("stop", ["forgetDevice": true])
    XCTAssertNil(call("launchTap"))
  }

  func testAReplyIsSentWithThePairAndItsRefusalReachesTheUser() throws {
    let pair = try turnOn()
    let content = UNMutableNotificationContent()
    content.title = "Ana"
    content.body = "See you at 3?"
    content.badge = 1
    content.userInfo = [RealtimePush.key: ["id": "chat:42"]]
    let request = UNNotificationRequest(identifier: "x", content: content, trigger: nil)
    FakeDatabase.answers["realtime_push_reply"] = (400, #"{"code": "RP001", "message": " Chat closed "}"#)
    finish { push.reply("Yes", to: "chat:42", request, $0) }
    XCTAssertEqual(
      FakeDatabase.sent.first?.body as? [String: String],
      ["p_topic": pair.topic, "p_secret": pair.secret, "p_id": "chat:42", "p_text": "Yes"])

    let again = RealtimePush.notSent(request, "Yes", "Chat closed")
    XCTAssertEqual(again.identifier, "x")
    XCTAssertNil(again.content.badge, "the number of when it was pushed")
    XCTAssertTrue(again.content.subtitle.hasSuffix("Chat closed"))
    XCTAssertEqual(again.content.body, "See you at 3?\nYes")
    XCTAssertEqual(RealtimePush.notSent(again, "Ok", nil).content.body, "See you at 3?\nOk")
    content.userInfo = [RealtimePush.key: ["id": "chat:42", "locked": true]]
    let locked = UNNotificationRequest(identifier: "x", content: content, trigger: nil)
    XCTAssertEqual(RealtimePush.notSent(locked, "Yes", nil).content.body, "See you at 3?")
  }

  func testOnlyARefusalShowsTheServersMessage() {
    func failure(_ status: Int, _ body: String) -> Failure? {
      if case .failure(let failure) = RealtimePush.answer(Data(body.utf8), status, nil) { return failure }
      return nil
    }
    XCTAssertEqual(failure(400, #"{"code": "RP001", "message": " Chat closed "}"#)?.refusal, "Chat closed")
    XCTAssertNil(failure(400, #"{"code": "P0001", "message": "table chats"}"#)?.refusal)
    XCTAssertEqual(failure(503, "")?.passing, true)
    XCTAssertEqual(failure(401, "")?.passing, false)
  }
}
