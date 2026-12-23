import Foundation
import Security

public enum FanHelper {
    public static let label = "com.cernvo.pulse.fanhelper"
    public static let appIdentifier = "com.cernvo.pulse"
    public static let toolPath = "/Library/PrivilegedHelperTools/\(label)"
    public static let plistPath = "/Library/LaunchDaemons/\(label).plist"
    /// Exists while fans are held and lists them. Cleared by a restart, as is the fans' manual mode.
    public static let recordPath = "/var/run/\(label).holding"
    /// Raise when the helper changes, so Pulse updates an installed older one.
    public static let version = 5

    /// The list is written twice, so a damaged record can't pass for a different one and hide a held fan.
    public static func recordText(_ fans: [Int]) -> String {
        let list = Set(fans).sorted().map(String.init).joined(separator: " ")
        return "\(list)|\(list)."
    }

    /// Nil unless the whole record is exactly what `recordText` writes.
    public static func parseRecord(_ text: String) -> [Int]? {
        let ids = text.prefix { $0 != "|" }.split(separator: " ").compactMap { Int($0) }
        guard !ids.isEmpty, ids.allSatisfy((0..<10).contains), recordText(ids) == text else { return nil }
        return ids
    }
}

/// Everything the app can ask the root helper to do. Keep this tiny.
@objc public protocol FanHelperProtocol {
    func version(reply: @escaping (Int) -> Void)
    /// `fraction` runs from 0 (slowest supported) to 1 (fastest). Replies with an error message, or nil.
    /// The fans go back to macOS when the connection that called this closes.
    func setSpeed(_ fraction: Double, reply: @escaping (String?) -> Void)
    func setAutomatic(reply: @escaping (String?) -> Void)
    /// Replies with a `FanState` raw value.
    func state(reply: @escaping (Int) -> Void)
}

/// How the running program is signed, so the app and the helper can recognise each other.
public enum CodeIdentity: Equatable {
    case local              // ad-hoc signed on this Mac: there's no developer to check for
    case developer(String)  // signed with a developer certificate; the value is its team ID
    case unknown

    public static func own() -> CodeIdentity {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return .unknown }
        guard let team = info[kSecCodeInfoTeamIdentifier as String] as? String else { return .local }
        return .developer(team)
    }

    public static func requirement(identifier: String, team: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}
