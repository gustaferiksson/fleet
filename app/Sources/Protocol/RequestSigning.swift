import CryptoKit
import Foundation

enum RequestSigning {
    static func headers(method: String, path: String, body: Data, target: String, key: some SigningKey, now: Date = .now) throws -> [String: String] {
        let time = Int(now.timeIntervalSince1970)
        let nonce = base64URL(Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }))
        let signed = signedString(target: target, method: method, path: path, time: time, nonce: nonce, body: body)
        let signature = try key.signature(for: Data(signed.utf8))

        return [
            "Fleet-Key": key.keyId,
            "Fleet-Time": String(time),
            "Fleet-Nonce": nonce,
            "Fleet-Signature": signature.derRepresentation.base64EncodedString(),
        ]
    }

    static func signedString(target: String, method: String, path: String, time: Int, nonce: String, body: Data) -> String {
        [
            "fleet-v1",
            target,
            method,
            path,
            String(time),
            nonce,
            SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(),
        ].joined(separator: "\n")
    }
}
