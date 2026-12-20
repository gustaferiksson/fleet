import CryptoKit
import Foundation

protocol SigningKey {
    var publicKey: P256.Signing.PublicKey { get }
    func signature<D: DataProtocol>(for data: D) throws -> P256.Signing.ECDSASignature
}

extension P256.Signing.PrivateKey: SigningKey {}
extension SecureEnclave.P256.Signing.PrivateKey: SigningKey {}

extension SigningKey {
    var keyId: String { spkiId(of: publicKey.derRepresentation) }
}

nonisolated func spkiId(of spki: Data) -> String {
    base64URL(Data(SHA256.hash(data: spki)))
}

nonisolated func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
