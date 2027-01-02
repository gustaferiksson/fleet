import CryptoKit
import Foundation
import Testing
@testable import Fleet

@MainActor @Suite(.serialized)
struct WatcherTests {
    private let key = P256.Signing.PrivateKey()
    private let fleet = FakeWatchers()
    private let now = Int(Date.now.timeIntervalSince1970)

    @Test func newestSignedListOfAnyWatcherCounts() async throws {
        let store = try makeStore(watchers: ["juno", "vega", "studio"], hosts: ["atlas"])
        try sign(["atlas"], path: "/hosts", for: "juno", at: now - 560)
        try sign(["atlas", "pi"], path: "/hosts", for: "vega", at: now - 500)
        try sign(["atlas", "fake"], path: "/hosts", for: "stranger", on: "studio", at: now - 400)

        await store.refresh()
        #expect(store.hosts.map(\.name) == ["atlas", "pi"])

        fleet.away = ["vega"]
        await store.refresh()
        #expect(store.hosts.map(\.name) == ["atlas", "pi"])
        #expect(store.watchersLackLists)
    }

    @Test func changeIsSavedWhenOneWatcherTakesIt() async throws {
        let store = try makeStore(watchers: ["juno", "vega", "studio"], hosts: ["atlas"])
        fleet.away = ["juno", "vega", "studio"]
        var atlas = store.hosts[0]
        atlas.label = "Attic"
        await #expect(throws: (any Error).self) { try await store.update(atlas) }
        #expect(store.needsHostPush)

        fleet.away = ["juno", "vega"]
        try await store.pushLists()

        #expect(!store.needsHostPush && !store.watchersLackLists)
        #expect(try fleet.peers("/hosts", on: "studio").map(\.label) == ["Attic"])
        #expect(try fleet.peers("/watchers", on: "studio").map(\.name) == ["juno", "vega", "studio"])
        #expect(fleet.lists["juno/hosts"] == nil)
    }

    @Test func changeKeepsWhatAnotherDeviceAdded() async throws {
        let store = try makeStore(watchers: ["juno", "vega"], hosts: ["atlas"])
        try sign(["atlas", "pi"], path: "/hosts", for: "vega", at: now - 500)
        try sign(["juno", "vega", "studio"], path: "/watchers", for: "vega", at: now - 500)

        try await store.pushLists()

        for watcher in ["juno", "vega", "studio"] {
            #expect(try fleet.peers("/hosts", on: watcher).map(\.name) == ["atlas", "pi"])
            #expect(try fleet.peers("/watchers", on: watcher).map(\.name) == ["juno", "vega", "studio"])
        }
    }

    @Test func watchersFollowTheSignedList() async throws {
        let store = try makeStore(watchers: ["juno", "vega"], hosts: ["atlas"])
        try sign(["studio", "juno", "vega"], path: "/watchers", for: "studio", on: "juno", at: now - 500)
        await store.refresh()
        #expect(store.watchers.map(\.name) == ["studio", "juno", "vega"])

        try sign(["juno", "vega", "studio"], path: "/watchers", for: "vega", at: now - 560)
        fleet.lists["juno/watchers"] = nil
        await store.refresh()
        #expect(store.watchers.map(\.name) == ["studio", "juno", "vega"])

        try sign(["fake", "juno"], path: "/watchers", for: "fake", on: "vega", at: now - 400)
        await store.refresh()
        #expect(store.watchers.map(\.name) == ["studio", "juno", "vega"])
    }

    @Test func hostRemovedOnAWatcherThatDiedStaysRemoved() async throws {
        let store = try makeStore(watchers: ["juno", "vega"], hosts: ["atlas", "pi"])
        try await store.pushLists()

        fleet.away = ["juno"]
        try await store.remove(store.hosts[1])
        fleet.away = ["vega"]
        await store.refresh()
        #expect(store.hosts.map(\.name) == ["atlas"])
        #expect(store.watchersLackLists)

        try await store.pushLists()
        #expect(try fleet.peers("/hosts", on: "juno").map(\.name) == ["atlas"])
    }

    @Test func firstListKeepsAWatcherOnlyThisDeviceKnew() async throws {
        let store = try makeStore(watchers: ["vega", "juno", "removed"], hosts: ["atlas"], keysOf: ["vega", "juno"])
        try sign(["vega"], path: "/watchers", for: "vega", at: now - 500)

        await store.refresh()
        #expect(store.watchers.map(\.name) == ["vega", "juno"])
        #expect(store.needsHostPush)

        try await store.pushLists()
        #expect(try fleet.peers("/watchers", on: "vega").map(\.name) == ["vega", "juno"])
    }

    @Test func unsentChangeDoesNotBringBackAWatcherAnotherDeviceRemoved() async throws {
        let store = try makeStore(watchers: ["vega", "juno"], hosts: ["atlas"], keysOf: ["juno"])
        fleet.away = ["vega", "juno"]
        await #expect(throws: (any Error).self) { try await store.update(store.hosts[0]) }

        fleet.away = []
        try sign(["juno"], path: "/watchers", for: "juno", at: now)
        try await store.pushLists()

        #expect(store.watchers.map(\.name) == ["juno"])
        #expect(try fleet.peers("/watchers", on: "juno").map(\.name) == ["juno"])
    }

    @Test func watchersFromBeforeTheListGetItAfterTheirUpdate() async throws {
        let store = try makeStore(watchers: ["juno", "vega"], hosts: ["atlas"])
        fleet.old = ["juno", "vega"]
        try await store.pushLists()
        await store.refresh()
        #expect(!store.needsHostPush && !store.watchersLackLists)

        fleet.old = []
        await store.refresh()
        #expect(store.watchersLackLists)

        try await store.pushLists()
        await store.refresh()
        #expect(!store.watchersLackLists)
        #expect(try fleet.peers("/watchers", on: "vega").map(\.name) == ["juno", "vega"])
    }

    @Test func enrollingAndRemovingAWatcherReachesTheOthers() async throws {
        let store = try makeStore(watchers: ["juno", "vega"], hosts: ["atlas"])
        let link = try #require(EnrollLink("fleet://enroll?addr=studio.example:7444&spki=studio&token=t&kind=watcher"))

        #expect(try await store.enroll(link).watcher == "studio")
        #expect(store.hasPush && store.watchers.last?.push == true)
        for watcher in ["juno", "vega", "studio"] {
            #expect(try fleet.peers("/watchers", on: watcher).map(\.name) == ["juno", "vega", "studio"])
        }
        #expect(store.keySet?.keys.contains { $0.label == "studio watcher" } == true)

        _ = try await store.remove(#require(store.watchers.last))
        #expect(store.watchers.map(\.name) == ["juno", "vega"])
        #expect(try fleet.peers("/watchers", on: "juno").map(\.name) == ["juno", "vega"])
        #expect(store.keySet?.keys.contains { $0.label == "studio watcher" } == false)
    }

    @Test func aWatcherThatMissedAKeySetGetsIt() async throws {
        let store = try makeStore(watchers: ["juno", "vega"], hosts: ["atlas"])
        fleet.keySetVersions = ["juno": 0, "vega": 1]

        await store.refresh()
        #expect(fleet.sentKeySets == ["juno"])
    }

    @Test func aNewDeviceTakesNoNameOrOlderListFromAWatcher() async throws {
        let store = try makeStore(watchers: ["juno"], hosts: ["atlas"])
        fleet.keySet = store.keySet
        fleet.falseName = "vega"
        try sign(["atlas", "removed"], path: "/hosts", for: "juno", at: now - 900)

        try await store.join(JoinLink(
            signers: [#require(store.keySet?.keys.first { $0.role == .action }).id],
            watchers: [.init(name: "juno", address: "juno.example:7444", spkiId: "juno")],
            hosts: store.hosts, watchersSignedAt: now - 500, hostsSignedAt: now - 500
        ))
        #expect(store.watchers.map(\.name) == ["juno"])
        #expect(store.hosts.map(\.name) == ["atlas"])
    }

    @Test func historyShowsAnEventOfTwoWatchersOnce() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let event = { (kind: String, since: TimeInterval, resolved: Bool) in
            HistoryEvent(time: start + since, host: "atlas", kind: kind, service: nil, message: kind, resolved: resolved, since: start + since)
        }
        let juno = [event("unreachable", 0, false), event("unreachable", 0, true), event("disk", 0, false), event("rebooted", 0, false), event("rebooted", 60, false)]
        let vega = [event("unreachable", 40, false), event("disk", 600, false), event("rebooted", 5, false), event("unreachable", 3_600, false)]

        #expect(HistoryEvent.merged([juno, vega]) == juno + [vega[3]])
        #expect(HistoryEvent.merged([juno, vega, vega]) == juno + [vega[3]])
        #expect(HistoryEvent.merged([juno]) == juno)
    }

    private func makeStore(watchers: [String], hosts: [String], keysOf members: [String] = []) throws -> HostStore {
        let defaults = try #require(UserDefaults(suiteName: "watchers"))
        defaults.removePersistentDomain(forName: "watchers")
        defaults.set(try JSONEncoder().encode(hosts.map { Host(name: $0, address: "\($0).example:7443", spkiId: $0) }), forKey: "hosts")
        defaults.set(try JSONEncoder().encode(watchers.map { Watcher(name: $0, address: "\($0).example:7444", spkiId: $0) }), forKey: "watchers")
        let deviceKeys = try KeySet.first(read: key, action: key, label: "iPhone").keys
        let watcherKeys = members.map { KeySet.Key(P256.Signing.PrivateKey().publicKey, role: .status, label: "\($0) watcher") }
        defaults.set(try JSONEncoder().encode(KeySet.signed(version: 1, keys: deviceKeys + watcherKeys, by: key)), forKey: "keyset")
        DemoFleet.shared = fleet
        return HostStore(defaults: defaults, demoKey: key)
    }

    private func sign(_ names: [String], path: String, for target: String, on watcher: String? = nil, at time: Int) throws {
        let body = try JSONEncoder().encode(names.map { Peer(name: $0, addr: "\($0).example:\(path == "/hosts" ? 7443 : 7444)", spki: $0) })
        let headers = try RequestSigning.headers(method: "PUT", path: path, body: body, target: target, key: key, now: Date(timeIntervalSince1970: TimeInterval(time)))
        fleet.lists["\(watcher ?? target)\(path)"] = try SignedList(headers: headers, target: target, body: body)
    }
}

private final class FakeWatchers: DemoFleet {
    var lists: [String: SignedList] = [:]
    var away: Set<String> = []
    var old: Set<String> = []
    var falseName: String?
    var keySet: KeySet?
    var keySetVersions: [String: Int] = [:]
    var sentKeySets: [String] = []

    func peers(_ path: String, on watcher: String) throws -> [Peer] {
        try JSONDecoder().decode([Peer].self, from: #require(lists["\(watcher)\(path)"]).body)
    }

    override func answer(method: String, path: String, host: String, service: String?, range: String?, headers: [String: String], body: Data) throws -> Data {
        guard !away.contains(host) else { throw URLError(.cannotConnectToHost) }
        guard !old.contains(host) || !path.hasPrefix("/watchers") else { throw AgentError(status: 404, message: "") }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        switch (method, path) {
        case ("GET", "/health"):
            return try encoder.encode(WatcherHealth(name: falseName ?? host, lastPoll: .now, push: true, keysetVersion: keySetVersions[host]))
        case ("PUT", "/hosts"), ("PUT", "/watchers"):
            lists["\(host)\(path)"] = try SignedList(headers: headers, target: host, body: body)
        case ("GET", "/hosts/signed"), ("GET", "/watchers/signed"):
            return try encoder.encode(lists["\(host)\(path.dropLast("/signed".count))"])
        case ("GET", "/hosts"):
            let peers = try lists["\(host)/hosts"].map { try JSONDecoder().decode([Peer].self, from: $0.body) } ?? []
            return try encoder.encode(peers.map {
                WatchedHost(name: $0.name, addr: $0.addr, spki: $0.spki, group: nil, device: nil, quiet: nil, label: nil, state: .ok, lastSeen: .now, alerts: [])
            })
        case ("POST", "/enroll"):
            let status = KeySet.Key(P256.Signing.PrivateKey().publicKey, role: .status, label: "\(host) watcher")
            return Data(#"{"name": "\#(host)", "key": \#(String(decoding: try encoder.encode(status), as: UTF8.self))}"#.utf8)
        case ("GET", "/keyset"):
            return try encoder.encode(#require(keySet))
        case ("PUT", "/keyset"):
            sentKeySets.append(host)
        case ("POST", "/devices"):
            break
        default:
            throw URLError(.unsupportedURL)
        }
        return Data()
    }
}

private extension SignedList {
    init(headers: [String: String], target: String, body: Data) throws {
        self.init(
            target: target,
            key: try #require(headers["Fleet-Key"]),
            time: try #require(headers["Fleet-Time"].flatMap(Int.init)),
            nonce: try #require(headers["Fleet-Nonce"]),
            signature: try #require(headers["Fleet-Signature"]),
            body: body
        )
    }
}
