import Foundation
import LocalAuthentication
import Security

enum MacPassword {
    #if os(macOS)
    private static let flags = SecAccessControlCreateFlags.userPresence
    #else
    private static let flags = SecAccessControlCreateFlags.biometryCurrentSet
    #endif

    static func load(for host: Host, context: LAContext) -> String? {
        var result: CFTypeRef?
        let query = item(for: host).merging([kSecReturnData: true, kSecUseAuthenticationContext: context]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ password: String, for host: Host) throws {
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, nil) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecParam))
        }

        remove(for: host)
        let added = SecItemAdd(item(for: host).merging([kSecValueData: Data(password.utf8), kSecAttrAccessControl: access]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }
    }

    static func remove(for host: Host) {
        SecItemDelete(item(for: host) as CFDictionary)
    }

    private static func item(for host: Host) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "dev.gustaf.fleet.mac-password",
            kSecAttrAccount: host.spkiId,
            kSecUseDataProtectionKeychain: true,
        ]
    }
}
