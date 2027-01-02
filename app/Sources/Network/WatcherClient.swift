import Foundation

struct WatcherClient {
    let address: String
    let spkiId: String

    private var transport: AgentClient { AgentClient(address: address, spkiId: spkiId) }

    func health(signedBy key: any SigningKey) async throws -> WatcherHealth {
        try await get("/health", signedBy: key)
    }

    func hosts(signedBy key: any SigningKey) async throws -> [WatchedHost] {
        try await get("/hosts", signedBy: key)
    }

    func signedList(_ path: String, signedBy key: any SigningKey) async throws -> SignedList? {
        try await get("\(path)/signed", signedBy: key)
    }

    func putList(_ body: Data, path: String, at time: Date, signedBy key: any SigningKey) async throws {
        _ = try await transport.send(transport.request(method: "PUT", path: path, body: body, key: key, now: time))
    }

    func history(signedBy key: any SigningKey) async throws -> [HistoryEvent] {
        try await get("/history", signedBy: key)
    }

    func keySet(signedBy key: any SigningKey) async throws -> KeySet {
        try await get("/keyset", signedBy: key)
    }

    func registerDevice(token: String, environment: String, host: String?, signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(["token": token, "environment": environment, "host": host].compactMapValues(\.self))
        _ = try await transport.send(transport.request(method: "POST", path: "/devices", body: body, key: key))
    }

    func enroll(token: String, keySet: KeySet) async throws -> WatcherEnrollment {
        let data = try await transport.enroll(token: token, keySet: keySet)
        return try JSONDecoder.fleet.decode(WatcherEnrollment.self, from: data)
    }

    private func get<Response: Decodable>(_ path: String, signedBy key: any SigningKey) async throws -> Response {
        let data = try await transport.send(transport.request(method: "GET", path: path, key: key))
        return try JSONDecoder.fleet.decode(Response.self, from: data)
    }
}

struct Peer: Codable {
    let name: String
    let addr: String
    let spki: String
    var group: String?
    var device: String?
    var quiet: Bool?
    var label: String?
    var unlock: Host.Unlock?

    var host: Host { Host(name: name, address: addr, spkiId: spki, group: group, device: device, quiet: quiet, label: label, unlock: unlock) }
}