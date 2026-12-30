import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum DeviceKeys {
    // A Mac with its lid closed has no Touch ID, so the action key also accepts the login password there.
    #if os(macOS)
    private static let actionPolicy = LAPolicy.deviceOwnerAuthentication
    private static let actionFlags: SecAccessControlCreateFlags = [.privateKeyUsage, .userPresence]
    #else
    private static let actionPolicy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
    private static let actionFlags: SecAccessControlCreateFlags = [.privateKeyUsage, .biometryAny]
    #endif

    static func readKey() throws -> any SigningKey {
        try loadOrCreate(account: "read", flags: .privateKeyUsage, context: nil)
    }

    static func actionKey(reason: String, context: LAContext = LAContext()) async throws -> any SigningKey {
        #if !targetEnvironment(simulator)
        try await context.evaluatePolicy(actionPolicy, localizedReason: reason)
        #endif
        return try loadOrCreate(account: "action", flags: actionFlags, context: context)
    }

    #if os(iOS)
    static func sshKey(reason: String, context: LAContext) async throws -> any SigningKey {
        #if !targetEnvironment(simulator)
        try await context.evaluatePolicy(actionPolicy, localizedReason: reason)
        #endif
        return try loadOrCreate(account: "ssh", flags: actionFlags, context: context)
    }

    static func lockedSSHKey() throws -> any SigningKey {
        try loadOrCreate(account: "ssh", flags: actionFlags, context: nil)
    }
    #endif

    static func actionPublicKey() throws -> P256.Signing.PublicKey {
        try loadOrCreate(account: "action", flags: actionFlags, context: nil).publicKey
    }

    private static func loadOrCreate(account: String, flags: SecAccessControlCreateFlags, context: LAContext?) throws -> any SigningKey {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "dev.gustaf.fleet.device-key",
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: true,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return try restore(data, context: context)
        }
        guard status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }

        let (key, data) = try create(flags: flags, context: context)
        let added = SecItemAdd(query.merging([
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }

        return key
    }

    #if targetEnvironment(simulator)
    // The simulator has no Secure Enclave.
    private static func create(flags: SecAccessControlCreateFlags, context: LAContext?) throws -> (any SigningKey, Data) {
        let key = P256.Signing.PrivateKey()
        return (key, key.rawRepresentation)
    }

    private static func restore(_ data: Data, context: LAContext?) throws -> any SigningKey {
        try P256.Signing.PrivateKey(rawRepresentation: data)
    }
    #else
    private static func create(flags: SecAccessControlCreateFlags, context: LAContext?) throws -> (any SigningKey, Data) {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw error.map { $0.takeRetainedValue() as Error } ?? NSError(domain: NSOSStatusErrorDomain, code: Int(errSecParam))
        }

        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
        return (key, key.dataRepresentation)
    }

    private static func restore(_ data: Data, context: LAContext?) throws -> any SigningKey {
        try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data, authenticationContext: context)
    }
    #endif
}
