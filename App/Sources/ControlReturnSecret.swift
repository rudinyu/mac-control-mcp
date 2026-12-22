import Foundation
import Security

/// The secret shared with the person's authenticator app. It is in the login keychain, where macOS lets only
/// MacControl.app read it without asking the person at the Mac.
enum ControlReturnSecret {
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "tw.com.eaman.MacControl.control-return",
         kSecAttrAccount as String: "authenticator"]
    }

    static func new() -> Data? {
        var bytes = Data(count: 20)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        return status == errSecSuccess ? bytes : nil
    }

    /// Asks macOS not to show a prompt, which would hold up the app: a secret it cannot read counts as missing.
    static func read() -> Data? {
        // The login keychain has its own switch besides the flag below.
        var wasAllowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&wasAllowed)
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(wasAllowed.boolValue) }
        var result: CFTypeRef?
        let query = item.merging([kSecReturnData as String: true, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data, data.count == 20 else { return nil }
        return data
    }

    static func save(_ secret: Data) -> Bool {
        delete()
        let values = item.merging([kSecValueData as String: secret, kSecAttrLabel as String: "MacControl authenticator"]) { $1 }
        return SecItemAdd(values as CFDictionary, nil) == errSecSuccess
    }

    static func delete() { SecItemDelete(item as CFDictionary) }
}
