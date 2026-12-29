import Foundation
import Security

/// The device's credentials (doc/contract.md §1).
struct Pair: Equatable {
  let topic: String
  let secret: String
}

/// What `start` received and the phone needs with the app closed.
struct Config: Equatable {
  let supabaseUrl: String
  let publishableKey: String
  let snapshotFunction: String
  /// How long a reply waits for the server, in seconds.
  let replyTimeout: Double
}

struct KeychainError: Error {
  let status: OSStatus
}

/// The package's private storage: the pair in the Keychain, never backed up nor moved to another
/// phone, the rest in its own user defaults. Never log what comes out of here.
final class Store {
  private static let name = "dev.devfrs.supabase_realtime_push"

  private let defaults: UserDefaults
  private let service: String
  /// Whether the phone is unlocked now.
  private let unlocked: () -> Bool

  init(name: String = Store.name, unlocked: @escaping () -> Bool) {
    defaults = UserDefaults(suiteName: name)!
    service = name
    self.unlocked = unlocked
  }

  private var item: [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "device"]
  }

  /// Nil without one. Throws when the Keychain cannot tell, such as before the first unlock after a restart.
  func pair() throws -> Pair? {
    guard defaults.bool(forKey: "paired") else {
      // Uninstalling the app keeps its Keychain: that pair may be a previous user's. Locked, the
      // defaults may only be unreadable.
      if unlocked() { SecItemDelete(item as CFDictionary) }
      return nil
    }
    var found: CFTypeRef?
    let query = item.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    // Restored on another phone: the defaults come along, the pair does not.
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = found as? Data else { throw KeychainError(status: status) }
    let parts = String(decoding: data, as: UTF8.self).split(separator: ".").map(String.init)
    return parts.count == 2 ? Pair(topic: parts[0], secret: parts[1]) : nil
  }

  func pairOrCreate() throws -> Pair {
    if let pair = try pair() { return pair }
    let pair = Pair(topic: try Store.randomToken(), secret: try Store.randomToken())
    SecItemDelete(item as CFDictionary)
    let new = item.merging([
      kSecValueData: Data("\(pair.topic).\(pair.secret)".utf8),
      // Readable while locked: a push wakes the app then too.
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]) { $1 }
    let status = SecItemAdd(new as CFDictionary, nil)
    guard status == errSecSuccess else { throw KeychainError(status: status) }
    // Restored from a backup, it is about another phone's pair.
    defaults.removeObject(forKey: "status")
    defaults.set(true, forKey: "paired")
    return pair
  }

  /// The pair and everything the previous user left.
  func forget() {
    SecItemDelete(item as CFDictionary)
    for key in ["paired", "config", "status", "lastError", "reported", "restart"] { defaults.removeObject(forKey: key) }
  }

  /// 32 random bytes, base64url without padding.
  private static func randomToken() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else { throw KeychainError(status: status) }
    return Data(bytes).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// `stopped`, `running`, `rejected` or, without a pair or before its first start, `unregistered`.
  var status: String {
    get {
      do {
        if try pair() == nil { return "unregistered" }
      } catch {
        // Locked: what was saved still holds.
      }
      return defaults.string(forKey: "status") ?? "unregistered"
    }
    set { defaults.set(newValue, forKey: "status") }
  }

  var config: Config? {
    get {
      guard let saved = defaults.dictionary(forKey: "config"),
        let url = saved["supabaseUrl"] as? String,
        let key = saved["publishableKey"] as? String,
        let function = saved["snapshotFunction"] as? String
      else { return nil }
      return Config(
        supabaseUrl: url, publishableKey: key, snapshotFunction: function,
        replyTimeout: saved["replyTimeout"] as? Double ?? 5)
    }
    set {
      guard let value = newValue else { return defaults.removeObject(forKey: "config") }
      defaults.set(
        [
          "supabaseUrl": value.supabaseUrl, "publishableKey": value.publishableKey,
          "snapshotFunction": value.snapshotFunction, "replyTimeout": value.replyTimeout,
        ], forKey: "config")
    }
  }

  /// `{reason, at}` of the latest failure. The reason reaches Dart: never a key, the secret or what a
  /// notification says.
  var lastError: [String: Any]? { defaults.dictionary(forKey: "lastError") }

  func saveError(_ reason: String) {
    NSLog("SupabaseRealtimePush: %@", reason)
    defaults.set(["reason": reason, "at": Int64(Date().timeIntervalSince1970 * 1000)], forKey: "lastError")
  }

  func clearError() { defaults.removeObject(forKey: "lastError") }

  /// The next token sent asks the server to push again what is unread. Until it answers.
  var restart: Bool {
    get { defaults.bool(forKey: "restart") }
    set { defaults.set(newValue, forKey: "restart") }
  }

  /// The last device report sent, as JSON; nil sends the next one whatever it says.
  var reported: String? {
    get { defaults.string(forKey: "reported") }
    set { defaults.set(newValue, forKey: "reported") }
  }
}
