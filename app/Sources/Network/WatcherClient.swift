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

    func signedHosts(signedBy key: any SigningKey) async throws -> SignedHosts? {
        try await get("/hosts/signed", signedBy: key)
    }

    func putHosts(_ hosts: [Host], signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(hosts.map { Peer(name: $0.name, addr: $0.address, spki: $0.spkiId, group: $0.group, device: $0.device, quiet: $0.quiet == true, label: $0.label) })
        _ = try await transport.send(transport.request(method: "PUT", path: "/hosts", body: body, key: key))
    }

    func history(signedBy key: any SigningKey) async throws -> [HistoryEvent] {
        try await get("/history", signedBy: key)
    }

    func keySet(signedBy key: any SigningKey) async throws -> KeySet {
        try await get("/keyset", signedBy: key)
    }

    func registerDevice(token: String, environment: String, signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(["token": token, "environment": environment])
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
    let group: String?
    let device: String?
    let quiet: Bool
    let label: String?
}