import Foundation

/// What the user enters in Settings. Mirrors the checks in install-helper.sh,
/// so problems are shown before the administrator prompt appears.
public struct ServerSettings: Sendable, Equatable {
    public var host: String
    public var login: String
    /// Empty means "keep the password saved on this Mac".
    public var password: String
    public var verifyCertificate: Bool
    public var blockIPv6: Bool

    public init(host: String, login: String, password: String, verifyCertificate: Bool = true, blockIPv6: Bool = true) {
        self.host = host
        self.login = login
        self.password = password
        self.verifyCertificate = verifyCertificate
        self.blockIPv6 = blockIPv6
    }

    public enum Problem: Sendable, Equatable {
        case hostEmpty
        case hostInvalidCharacters
        case portInvalid
        case loginEmpty
        case passwordEmpty
        /// A double quote or a backslash, as in the installer.
        case passwordHasUnsupportedCharacter
        case passwordTooLong
        case containsNewline
        case credentialControlCharacter
    }

    /// Host and login trimmed; the password is kept verbatim.
    public var normalized: ServerSettings {
        var copy = self
        copy.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.login = login.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    /// Matches the installer and leaves room for the newline in the stdin patch.
    public static let maxPasswordBytes = 128

    /// - Parameter hasSavedPassword: an empty password is fine when one is
    ///   already saved (the installer keeps it).
    public func problems(hasSavedPassword: Bool) -> [Problem] {
        let s = normalized
        var result: [Problem] = []
        let parts = s.host.split(separator: ":", omittingEmptySubsequences: false)
        if s.host.isEmpty {
            result.append(.hostEmpty)
        } else if parts.count > 2 || !Self.validName(parts[0]) || s.host.contains("/") {
            result.append(.hostInvalidCharacters)
        } else if parts.count == 2 {
            let port = parts[1]
            if !port.allSatisfy({ $0.isASCII && $0.isNumber }) || !(1...65535).contains(Int(port) ?? 0) {
                result.append(.portInvalid)
            }
        }
        if s.login.isEmpty { result.append(.loginEmpty) }
        if s.password.isEmpty && !hasSavedPassword { result.append(.passwordEmpty) }
        if s.password.contains(where: { $0 == "\"" || $0 == "\\" }) { result.append(.passwordHasUnsupportedCharacter) }
        if s.password.utf8.count > Self.maxPasswordBytes { result.append(.passwordTooLong) }
        if [s.host, s.login, s.password].contains(where: { $0.contains(where: \.isNewline) }) {
            result.append(.containsNewline)
        } else if [s.login, s.password].contains(where: { $0.utf8.contains { $0 < 0x20 || $0 == 0x7f } }) {
            // sstp-client 1.0.22 refuses these before starting pppd.
            result.append(.credentialControlCharacter)
        }
        return result
    }

    /// The file handed to install-helper.sh: one raw KEY=VALUE per line.
    /// Returns nil when the settings are not valid.
    public func settingsFileContents(hasSavedPassword: Bool) -> String? {
        guard problems(hasSavedPassword: hasSavedPassword).isEmpty else { return nil }
        let s = normalized
        return [
            "SSTP_HOST=\(s.host)",
            "SSTP_USER=\(s.login)",
            "SSTP_PASS=\(s.password)",
            "VERIFY_CERT=\(s.verifyCertificate ? 1 : 0)",
            "BLOCK_IPV6=\(s.blockIPv6 ? 1 : 0)",
        ].joined(separator: "\n") + "\n"
    }

    private static func validName(_ name: Substring) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if name.allSatisfy({ $0 == "." || ($0.isASCII && $0.isNumber) }) {
            return labels.count == 4 && labels.allSatisfy {
                UInt8($0) != nil && ($0.count == 1 || $0.first != "0")
            }
        }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}
