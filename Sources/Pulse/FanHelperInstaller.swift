import CryptoKit
import Foundation
import PulseFanCore

/// Installs and removes the root helper. macOS shows its own password prompt; Pulse never sees the password.
enum FanHelperInstaller {
    enum Failure: LocalizedError {
        case cancelled, missing, unsigned, altered, failed(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .missing: "This copy of Pulse is missing its fan helper. Reinstall Pulse."
            case .unsigned: "Pulse couldn't check its own signature, so it didn't set up fan control. Reinstall Pulse."
            case .altered: "The fan helper inside Pulse isn't the one it was built with, so it wasn't installed. Reinstall Pulse."
            case .failed(let why): "That didn't work: \(why)"
            }
        }
    }

    /// Ready to use. After an interrupted install only one file may exist; `hasLeftovers` covers that.
    static var isInstalled: Bool { exists(FanHelper.toolPath) && exists(FanHelper.plistPath) }
    static var hasLeftovers: Bool { exists(FanHelper.toolPath) || exists(FanHelper.plistPath) }
    private static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    static func install(identity: CodeIdentity) async throws {
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PulseFanHelper")
        guard let program = try? Data(contentsOf: source) else { throw Failure.missing }
        guard identity != .unknown else { throw Failure.unsigned }
        let digest = SHA256.hash(data: program).map { String(format: "%02x", $0) }.joined()
        // Written by build-app.sh and read when Pulse started, so a helper swapped in later doesn't get installed as root.
        guard digest == Bundle.main.object(forInfoDictionaryKey: "PulseFanHelperSHA256") as? String else { throw Failure.altered }
        try await runAsAdministrator(installScript(source: source.path, digest: digest, identity: identity),
                                     prompt: "Pulse needs your permission to install the helper that changes fan speeds.")
    }

    /// Asks the installed file itself, which works even when the running helper doesn't answer.
    /// Nil for helpers from before version 3, which can't say.
    static func installedVersion() -> Int? {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: FanHelper.toolPath)
        process.arguments = ["--version"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func remove() async throws {
        try await runAsAdministrator(removeScript, prompt: "Pulse needs your permission to remove its fan helper.")
    }

    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static let shared = """
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    umask 022
    label=\(FanHelper.label)
    tool=\(FanHelper.toolPath)
    plist=\(FanHelper.plistPath)
    fail() { echo "$1" >&2; exit 1; }
    unload() {
      launchctl bootout "system/$label" 2>/dev/null
      for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        launchctl print "system/$label" >/dev/null 2>&1 || return 0
        sleep 0.5
      done
      return 1
    }
    load() {
      launchctl enable "system/$label"
      for try in 1 2 3 4 5 6; do
        launchctl bootstrap system "$plist" && return 0
        sleep 1
      done
      return 1
    }
    """

    /// Checks the new helper before touching a working one, and puts the old one back if the new one won't start.
    static func installScript(source: String, digest: String, identity: CodeIdentity) -> String {
        // KeepAlive restarts the helper if it crashes, so it can release the fans.
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(FanHelper.label)</string>
        <key>Program</key><string>\(FanHelper.toolPath)</string>
        <key>MachServices</key><dict><key>\(FanHelper.label)</key><true/></dict>
        <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
        <key>AssociatedBundleIdentifiers</key><string>\(FanHelper.appIdentifier)</string>
        </dict></plist>
        """
        let signatureCheck: String
        switch identity {
        case .local: signatureCheck = ""
        case .developer(let team):
            let requirement = CodeIdentity.requirement(identifier: FanHelper.label, team: team)
            signatureCheck = "codesign --verify --strict -R=\(quoted(requirement)) \"$tool.new\" || fail 'the helper is not signed by the same developer as Pulse.'"
        case .unknown: signatureCheck = "fail 'the signature of Pulse could not be checked.'"
        }
        return """
        \(shared)
        [ -d /Library/PrivilegedHelperTools ] || install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
        install -o root -g wheel -m 755 \(quoted(source)) "$tool.new" || fail 'the helper could not be copied.'
        # The copy is out of other programs' reach now, so check it's the file Pulse meant to install.
        [ "$(shasum -a 256 "$tool.new" | cut -d ' ' -f 1)" = \(digest) ] || { rm -f "$tool.new"; fail 'the helper changed while it was being installed.'; }
        \(signatureCheck)
        [ "$("$tool.new" --version)" = \(FanHelper.version) ] || fail 'the helper does not run on this Mac.'
        printf '%s\\n' \(quoted(plist)) > "$tool.plist.new" && plutil -lint -s "$tool.plist.new" || fail 'its settings could not be written.'
        chown root:wheel "$tool.plist.new" && chmod 644 "$tool.plist.new" || fail 'its settings could not be written.'
        rm -f "$tool.old" "$tool.plist.old"
        if [ -f "$tool" ] && [ -f "$plist" ]; then
          cp -p "$tool" "$tool.old" && cp -p "$plist" "$tool.plist.old" || fail 'the previous helper could not be backed up.'
        fi
        unload || fail 'the previous helper would not stop.'
        mv -f "$tool.new" "$tool" && mv -f "$tool.plist.new" "$plist" && load && { rm -f "$tool.old" "$tool.plist.old"; exit 0; }
        if [ -f "$tool.old" ] && [ -f "$tool.plist.old" ]; then
          unload; mv -f "$tool.old" "$tool"; mv -f "$tool.plist.old" "$plist"; load
        fi
        fail 'macOS would not start the helper.'
        """
    }

    /// The helper releases the fans when it's stopped. Its record still existing means that failed,
    /// so it's started again to keep trying instead of being deleted.
    static let removeScript = """
    \(shared)
    unload || fail 'the helper would not stop.'
    [ ! -e \(FanHelper.recordPath) ] || { load; fail 'your Mac has not taken the fans back yet. Try again in a moment.'; }
    rm -f "$plist" "$tool" "$tool.new" "$tool.old" "$tool.plist.new" "$tool.plist.old"
    """

    private static func runAsAdministrator(_ script: String, prompt: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // The script and prompt travel as arguments, so nothing needs AppleScript quoting.
        process.arguments = [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges without altering line endings",
            "-e", "end run",
            script, prompt,
        ]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        let text: String = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { _ in
                continuation.resume(returning: String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard process.terminationStatus != 0 else { return }
        if text.contains("-128") { throw Failure.cancelled }
        // osascript wraps the script's message: "0:123: execution error: <message> (1)"
        let message = text.components(separatedBy: "execution error: ").last ?? text
        throw Failure.failed(message.replacingOccurrences(of: #"\s*\(-?\d+\)\s*$"#, with: "", options: .regularExpression))
    }
}
