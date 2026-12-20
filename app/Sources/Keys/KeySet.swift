import CryptoKit
import Foundation

struct KeySet: Codable, Equatable {
    enum Role: String, Codable {
        case read, action, status
    }

    struct Key: Codable, Hashable {
        let id: String
        let spki: String
        let role: Role
        let label: String

        var publicKey: P256.Signing.PublicKey? {
            guard let der = Data(base64Encoded: spki), spkiId(of: der) == id else { return nil }
            return try? P256.Signing.PublicKey(derRepresentation: der)
        }

        var isWellFormed: Bool {
            publicKey != nil && !label.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
    }

    struct Device: Identifiable, Hashable {
        let label: String
        var keys: [Key]

        var id: String { keys[0].id }
        var canAct: Bool { keys.contains { $0.role == .action } }
    }

    let version: Int
    let keys: [Key]
    let signedBy: String
    let signature: String

    var devices: [Device] {
        keys.filter { $0.role != .status }.reduce(into: []) { devices, key in
            guard let last = devices.last, last.label == key.label, !last.keys.contains(where: { $0.role == key.role }) else {
                devices.append(Device(label: key.label, keys: [key]))
                return
            }
            devices[devices.count - 1].keys.append(key)
        }
    }

    static func first(read: some SigningKey, action: some SigningKey, label: String) throws -> KeySet {
        try signed(version: 1, keys: [Key(read.publicKey, role: .read, label: label), Key(action.publicKey, role: .action, label: label)], by: action)
    }

    static func signed(version: Int, keys: [Key], by action: some SigningKey) throws -> KeySet {
        let signature = try action.signature(for: Data(signedString(version: version, keys: keys).utf8))
        return KeySet(version: version, keys: keys, signedBy: action.keyId, signature: signature.derRepresentation.base64EncodedString())
    }

    static func signedString(version: Int, keys: [Key]) -> String {
        (["fleet-keyset-v1", String(version)] + keys.flatMap { [$0.id, $0.spki, $0.role.rawValue, $0.label] })
            .joined(separator: "\n")
    }

    func isSigned(byActionKeyIn trusted: [Key]) -> Bool {
        guard let signer = trusted.first(where: { $0.id == signedBy && $0.role == .action }),
              let publicKey = signer.publicKey,
              let raw = Data(base64Encoded: signature),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: raw)
        else { return false }

        return publicKey.isValidSignature(signature, for: Data(Self.signedString(version: version, keys: keys).utf8))
    }
}

extension KeySet.Key {
    init(_ key: P256.Signing.PublicKey, role: KeySet.Role, label: String) {
        self.init(id: spkiId(of: key.derRepresentation), spki: key.derRepresentation.base64EncodedString(), role: role, label: label)
    }
}
