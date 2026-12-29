import CryptoKit
import Foundation

struct WatchedHost: Codable {
    enum State: String, Codable {
        case ok, degraded, unreachable, asleep, rebooting, unknown

        init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    let name: String
    let addr: String
    let spki: String
    let group: String?
    let device: String?
    let quiet: Bool?
    let label: String?
    let state: State
    let lastSeen: Date?
    let alerts: [HostAlert]

    var host: Host { Host(name: name, address: addr, spkiId: spki, group: group, device: device, quiet: quiet, label: label) }
}

// The request that last set a watcher's host list. A watcher that was broken into cannot sign one, so it cannot swap in a host of its own.
struct SignedHosts: Codable {
    let key: String
    let time: Int
    let nonce: String
    let signature: String
    let body: Data

    func hosts(on watcher: String, trusting keys: [KeySet.Key]) -> [Host]? {
        guard let signer = keys.first(where: { $0.id == key && $0.role == .action })?.publicKey,
              let raw = Data(base64Encoded: signature),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: raw),
              signer.isValidSignature(signature, for: Data(RequestSigning.signedString(target: watcher, method: "PUT", path: "/hosts", time: time, nonce: nonce, body: body).utf8))
        else { return nil }

        return try? JSONDecoder().decode([Peer].self, from: body).map {
            Host(name: $0.name, address: $0.addr, spkiId: $0.spki, group: $0.group, device: $0.device, quiet: $0.quiet, label: $0.label)
        }
    }
}

struct HostAlert: Codable, Hashable {
    let kind: String
    let service: String?
    let detail: String?
    let since: Date

    var summary: String {
        let service = service ?? "A service"
        if kind == "service-failed" { return "\(service) failed" }
        if kind == "crash-loop" { return "\(service) is crash looping" }
        if kind == "unreachable" { return "Unreachable" }
        if kind == "rebooted" { return "Rebooted" }
        if kind == "needs-approval" { return "Needs approval" }
        if kind == "disk" { return "Disk \(detail ?? "") full" }
        if kind == "update-failed" { return "Update to \(detail ?? "a new version") failed" }
        return kind
    }
}

struct HistoryEvent: Codable, Hashable {
    let time: Date
    let host: String
    let kind: String
    let service: String?
    let message: String
    let resolved: Bool
    let since: Date
}

struct WatcherHealth: Codable {
    let name: String
    let primary: Bool
    let lastPoll: Date?
    let push: Bool?
}

struct WatcherEnrollment: Decodable {
    let name: String
    let key: KeySet.Key
}
