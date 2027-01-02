import CryptoKit
import Foundation
import Testing
@testable import Fleet

struct ProtocolFixtureTests {
    private let fixtures = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../../protocol/fixtures")
        .standardized

    @Test func decodesStatus() throws {
        let url = fixtures.appending(path: "status.json")
        let data = FileManager.default.fileExists(atPath: url.path()) ? try Data(contentsOf: url) : Data(sampleStatus.utf8)

        let status = try JSONDecoder.fleet.decode(HostStatus.self, from: data)

        #expect(!status.name.isEmpty)
        #expect(status.memory.totalBytes > 0)
        #expect(!status.services.isEmpty)
        #expect(status.tagGroup == "Home lab")
    }

    @Test func decodesProcesses() throws {
        let running = try JSONDecoder.fleet.decode(RunningProcesses.self, from: Data(contentsOf: fixtures.appending(path: "processes.json")))

        #expect(running.processes.map(\.name) == ["node", "systemd"])
        #expect(running.processes.map(\.protected) == [false, true])
        #expect(running.processes.first?.service == "photos.service")
        #expect(running.apps?.first?.memory == "256 MB")
    }

    @Test func servicesFallBackToAGroupWhenTheAgentSendsNone() throws {
        let status = try JSONDecoder.fleet.decode(HostStatus.self, from: Data(sampleStatus.utf8))
        let groups = Dictionary(uniqueKeysWithValues: status.services.map { ($0.id, $0.resolvedGroup) })

        #expect(groups == ["caddy.service": .containers, "immich-server.service": .containers, "backup.service": .services, "sshd.service": .system])
        #expect(status.services.first { $0.id == "immich-server.service" }?.pod == "immich")
    }

    @MainActor @Test func storeShowsTheLastStatusAtLaunch() throws {
        let defaults = try #require(UserDefaults(suiteName: "cached-readings"))
        let status = try JSONDecoder.fleet.decode(HostStatus.self, from: Data(sampleStatus.utf8))
        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        defaults.set(try JSONEncoder().encode([atlas]), forKey: "hosts")
        defaults.set(try JSONEncoder().encode(["atlas": HostReading(status: status, reachedAt: checkedAt, isReachable: true)]), forKey: "readings")
        defaults.set(checkedAt, forKey: "refreshedAt")

        let store = HostStore(defaults: defaults)

        #expect(store.readings["atlas"]?.status?.services.count == 4)
        #expect(store.health(of: atlas) == .failing(1))
        #expect(store.refreshedAt == checkedAt)
    }

    @Test func decodesWatcherHosts() throws {
        let url = fixtures.appending(path: "hosts.json")
        let data = FileManager.default.fileExists(atPath: url.path()) ? try Data(contentsOf: url) : Data(sampleHosts.utf8)

        let hosts = try JSONDecoder.fleet.decode([WatchedHost].self, from: data)

        #expect(!hosts.isEmpty)
        #expect(hosts.allSatisfy { !$0.host.name.isEmpty && !$0.host.spkiId.isEmpty })
        #expect(hosts.contains { !$0.alerts.isEmpty })
        #expect(hosts.contains { $0.host.group == "Home" && $0.host.device == DeviceModel.piZero2W.rawValue })
        #expect(hosts.last?.host.quiet == true && hosts.last?.state == .asleep)
        #expect(hosts.map(\.host.displayName) == ["juno", "pi", "Work laptop"])
    }

    @Test func hostListFollowsTheSignedList() throws {
        let host = { (name: String, spki: String) in Host(name: name, address: "192.0.2.1:7443", spkiId: spki) }
        let shared = ["atlas", "pi"].map { Host(name: $0, address: "192.0.2.9:7443", spkiId: $0, quiet: false) }
        var atlas = host("atlas", "atlas")
        atlas.label = "Attic"
        let own = [atlas, host("removed", "removed"), host("unsent", "unsent")]
        let known: Set = ["atlas", "removed"]

        #expect(HostStore.merge(own, with: shared, known: known).map(\.name) == ["atlas", "unsent", "pi"])
        #expect(HostStore.merge(own, with: shared, known: known).first == Host(name: "atlas", address: "192.0.2.1:7443", spkiId: "atlas", quiet: false, label: "Attic"))
        #expect(HostStore.merge([host("pi", "other")], with: shared, known: []).map(\.spkiId) == ["other", "atlas"])
    }

    @Test func onlyAnActionKeyCanSetAList() throws {
        let action = P256.Signing.PrivateKey(), watcher = P256.Signing.PrivateKey()
        let trusted = [KeySet.Key(action.publicKey, role: .action, label: "iPhone"), KeySet.Key(watcher.publicKey, role: .status, label: "atlas watcher")]
        let body = Data(#"[{"name": "mac-mini", "addr": "192.0.2.1:7443", "spki": "real", "quiet": false, "label": ""}]"#.utf8)
        let signed = { (key: P256.Signing.PrivateKey, target: String?, path: String, sent: Data) in
            let headers = try RequestSigning.headers(method: "PUT", path: path, body: body, target: target ?? "atlas", key: key)
            return SignedList(target: target, key: headers["Fleet-Key"]!, time: Int(headers["Fleet-Time"]!)!, nonce: headers["Fleet-Nonce"]!, signature: headers["Fleet-Signature"]!, body: sent)
        }
        let spkis = { (list: SignedList, path: String, keys: [KeySet.Key]) in
            list.peers(path: path, from: "atlas", known: ["atlas", "vega"], trusting: keys)?.map(\.spki)
        }
        let swapped = Data(String(decoding: body, as: UTF8.self).replacing("real", with: "fake").utf8)

        #expect(try spkis(signed(action, "atlas", "/hosts", body), "/hosts", trusted) == ["real"])
        #expect(try spkis(signed(action, "vega", "/hosts", body), "/hosts", trusted) == ["real"])
        #expect(try spkis(signed(action, nil, "/hosts", body), "/hosts", trusted) == ["real"])
        #expect(try spkis(signed(action, "atlas", "/hosts", swapped), "/hosts", trusted) == nil)
        #expect(try spkis(signed(watcher, "atlas", "/hosts", body), "/hosts", trusted) == nil)
        #expect(try spkis(signed(action, "stranger", "/hosts", body), "/hosts", trusted) == nil)
        #expect(try spkis(signed(action, "stranger", "/watchers", body), "/watchers", trusted) == nil)
        #expect(try spkis(signed(action, "atlas", "/keyset", body), "/hosts", trusted) == nil)
        #expect(try spkis(signed(action, "atlas", "/hosts", body), "/watchers", trusted) == nil)
        #expect(try spkis(signed(action, "atlas", "/hosts", body), "/hosts", []) == nil)
    }

    @Test func metricPointsAverageAndSplitAtGaps() throws {
        let samples = try JSONDecoder.fleet.decode([MetricSample].self, from: Data(contentsOf: fixtures.appending(path: "metrics.json")))
        let end = try #require(samples.last?.time)
        let day = MetricPoint.points(for: .cpu, over: .day, in: samples, until: end)
        let gap = MetricPoint.points(for: .memory, over: .hour, in: samples.filter { !(3...6).contains($0.cpu) }, until: end)

        #expect(day.map { ($0.value * 100).rounded() } == [2, 7, 10])
        #expect(gap.map(\.line) == [0, 0, 0, 1, 1, 1, 1])
    }

    @Test func showsAnAlertAndWhatTheHostRemembersOnce() throws {
        let remembered = try JSONDecoder.fleet.decode([HostEvent].self, from: Data(contentsOf: fixtures.appending(path: "host-history.json")))
        let asked = remembered[1].time
        let event = { (time: Date, kind: String, resolved: Bool, since: Date) in
            HistoryEvent(time: time, host: "atlas", kind: kind, service: nil, message: kind, resolved: resolved, since: since)
        }
        let pushed = [
            event(asked + 20, "needs-approval", false, asked + 20),
            event(asked + 30, "needs-approval", true, asked + 20),
            event(asked + 90, "rebooted", false, asked + 90),
            event(asked + 400, "unreachable", false, asked + 400),
            event(asked + 460, "unreachable", false, asked + 460),
            event(asked + 430, "unreachable", true, asked + 400),
        ]

        let items = HistoryItem.items(pushed: pushed, remembered: ["atlas": remembered])

        #expect(items.map(\.kind) == ["unreachable", "unreachable", "rebooted", "restart", "approval", "update"])
        #expect(items[0].end == nil && items[1].end == asked + 430)
        #expect(items[2].by == "iPhone")
        #expect(items[4].answer == "Allow" && items[4].by == "iPhone" && items[4].dialog?.buttons.count == 2)
    }

    @Test func decodesWatcherHistory() throws {
        let history = try JSONDecoder.fleet.decode([HistoryEvent].self, from: Data(contentsOf: fixtures.appending(path: "history.json")))

        #expect(history.map(\.message) == ["backup.service failed", "backup.service recovered", "Unreachable"])
        #expect(history.map(\.resolved) == [false, true, false])
        #expect(history[1].time.timeIntervalSince(history[1].since) == 60)
    }

    @Test func decodesDisplay() throws {
        let display = try JSONDecoder.fleet.decode(Display.self, from: Data(contentsOf: fixtures.appending(path: "display.json")))

        #expect(display.virtual)
        #expect(display.sizes.firstIndex(of: display.size) == 1)
    }

    @Test func unknownWatcherStatesDecodeAsUnknown() throws {
        let states = try JSONDecoder().decode([WatchedHost.State].self, from: Data(#"["rebooting", "sleeping"]"#.utf8))

        #expect(states == [.rebooting, .unknown])
    }

    @Test func decodesLogLineWithFractionalSeconds() throws {
        let line = try JSONDecoder.fleet.decode(
            LogLine.self,
            from: Data(#"{"time":"2026-12-20T03:13:00.123456Z","priority":3,"message":"boom"}"#.utf8)
        )

        #expect(line.priority == 3)
        #expect(line.message == "boom")
    }

    @Test(arguments: ["swift", "go"]) func signedRequestFixtureVerifies(writer: String) throws {
        let url = fixtures.appending(path: "\(writer)-signed-request.json")
        if writer == "swift", !FileManager.default.fileExists(atPath: url.path()) {
            try write(signedRequestFixture(), to: url)
        }

        let fixture = try JSONDecoder().decode(SignedRequestFixture.self, from: Data(contentsOf: url))
        let publicKey = try P256.Signing.PublicKey(derRepresentation: #require(Data(base64Encoded: fixture.publicKey)))
        #expect(fixture.keyId == spkiId(of: publicKey.derRepresentation))

        for request in fixture.requests {
            let headers = request.headers
            let signed = RequestSigning.signedString(
                target: request.target,
                method: request.method,
                path: request.path,
                time: try #require(Int(headers["Fleet-Time"] ?? "")),
                nonce: try #require(headers["Fleet-Nonce"]),
                body: Data(request.body.utf8)
            )
            let signature = try P256.Signing.ECDSASignature(derRepresentation: #require(Data(base64Encoded: headers["Fleet-Signature"] ?? "")))

            #expect(signed == request.signedString)
            #expect(headers["Fleet-Key"] == fixture.keyId)
            #expect(publicKey.isValidSignature(signature, for: Data(signed.utf8)))
        }
    }

    @Test(arguments: ["swift", "go"]) func keySetFixtureVerifies(writer: String) throws {
        let url = fixtures.appending(path: "\(writer)-keyset.json")
        if writer == "swift", !FileManager.default.fileExists(atPath: url.path()) {
            try write(KeySet.first(read: P256.Signing.PrivateKey(), action: P256.Signing.PrivateKey(), label: "iPhone"), to: url)
        }

        let keySet = try JSONDecoder().decode(KeySet.self, from: Data(contentsOf: url))
        let signer = try #require(keySet.keys.first { $0.id == keySet.signedBy })
        let publicKey = try P256.Signing.PublicKey(derRepresentation: #require(Data(base64Encoded: signer.spki)))
        let signature = try P256.Signing.ECDSASignature(derRepresentation: #require(Data(base64Encoded: keySet.signature)))

        #expect(keySet.version == 1)
        #expect(signer.role == .action)
        #expect(keySet.keys.allSatisfy { $0.id == spkiId(of: Data(base64Encoded: $0.spki) ?? Data()) })
        #expect(publicKey.isValidSignature(signature, for: Data(KeySet.signedString(version: keySet.version, keys: keySet.keys).utf8)))
    }

    @Test func enrollLinkReadsTheAgentForm() throws {
        let link = try #require(EnrollLink("fleet://enroll?addr=100.64.0.1%3A7443&spki=abc_-&token=t0k"))

        #expect(link.host == EnrollLink.Endpoint(address: "100.64.0.1:7443", spkiId: "abc_-", token: "t0k"))
        #expect(link.watcher == nil)
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7443&spki=abc&token=t&kind=host")?.host != nil)
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7443&spki=abc") == nil)
        #expect(EnrollLink("https://enroll?addr=100.64.0.1:7443&spki=abc&token=t") == nil)
        #expect(EnrollLink("fleet://host/atlas") == nil)
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7444&spki=abc&token=t&kind=other") == nil)
    }

    @Test func enrollLinkReadsTheWatcherForm() throws {
        let link = try #require(EnrollLink("fleet://enroll?addr=100.64.0.1:7444&spki=w1&token=wt&kind=watcher"))

        #expect(link.host == nil)
        #expect(link.watcher == EnrollLink.Endpoint(address: "100.64.0.1:7444", spkiId: "w1", token: "wt"))
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7444&spki=w1&kind=watcher") == nil)
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7444&spki=w1&token=wt&kind=watcher&waddr=100.64.0.1:7445&wspki=x&wtoken=y") == nil)
    }

    @Test func enrollLinkReadsTheCombinedForm() throws {
        let link = try #require(EnrollLink(
            "fleet://enroll?addr=100.64.0.1%3A7443&spki=a1&token=at&waddr=100.64.0.1%3A7444&wspki=w1&wtoken=wt"
        ))

        #expect(link.host == EnrollLink.Endpoint(address: "100.64.0.1:7443", spkiId: "a1", token: "at"))
        #expect(link.watcher == EnrollLink.Endpoint(address: "100.64.0.1:7444", spkiId: "w1", token: "wt"))
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7443&spki=a1&token=at&waddr=100.64.0.1:7444&wspki=w1") == nil)
        #expect(EnrollLink("fleet://enroll?addr=100.64.0.1:7443&spki=a1&token=at&waddr=100.64.0.1:7444&wspki=&wtoken=wt") == nil)
    }

    @Test func joinLinkRoundTripsEveryWatcherAndHost() {
        let link = JoinLink(
            signers: ["a1", "a2"],
            watchers: [.init(name: "juno", address: "100.64.0.1:7444", spkiId: "s1"), .init(name: "vega", address: "100.64.0.9:7444", spkiId: "s2")],
            hosts: [Host(name: "atlas", address: "100.64.0.1:7443", spkiId: "h1"), Host(name: "pi & co", address: "100.64.0.3:7443", spkiId: "h2")],
            watchersSignedAt: 1_800_000_000, hostsSignedAt: 1_800_000_060
        )

        #expect(JoinLink(link.url) == link)
        #expect(JoinLink("fleet://join?signer=a&addr=100.64.0.1:7444&spki=s")?.watchers == [.init(name: nil, address: "100.64.0.1:7444", spkiId: "s")])
        #expect(JoinLink("fleet://join?signer=a&addr=100.64.0.1:7444") == nil)
        #expect(JoinLink("fleet://join?signer=a&addr=100.64.0.1:7444&spki=s&host=pi&haddr=100.64.0.3:7443") == nil)
    }

    @Test func deviceLinkCarriesEveryKeyOfTheNewDevice() throws {
        let read = P256.Signing.PrivateKey().publicKey
        let action = P256.Signing.PrivateKey().publicKey
        let link = DeviceLink(read: read, action: action, label: "Gustaf's iPhone")

        let scanned = try #require(DeviceLink(link.url))

        #expect(scanned == link)
        #expect(scanned.keys.map(\.role) == [.read, .action])
        #expect(scanned.keys.allSatisfy { $0.isWellFormed && $0.label == "Gustaf's iPhone" })
        #expect(DeviceLink(DeviceLink(read: read, action: nil, label: "iPad").url)?.keys.map(\.role) == [.read])
        #expect(DeviceLink(link.url.replacingOccurrences(of: "action=", with: "action=x")) == nil)
        #expect(DeviceLink(DeviceLink(read: read, action: read, label: "iPhone").url) == nil)
        #expect(DeviceLink(DeviceLink(read: read, action: action, label: "a\nb").url) == nil)
    }

    @Test func notificationLinkOpensServiceOrHost() {
        let service = NotificationLink("fleet://host/atlas/service/caddy%40web.service")

        #expect(service?.host == "atlas")
        #expect(service?.service == "caddy@web.service")
        #expect(NotificationLink("fleet://host/juno")?.service == nil)
        #expect(NotificationLink("fleet://host/juno/logs/x") == nil)
    }

    @Test func keySetIsTrustedOnlyWhenSignedByAKnownActionKey() throws {
        let read = P256.Signing.PrivateKey()
        let action = P256.Signing.PrivateKey()
        let stranger = P256.Signing.PrivateKey()
        let current = try KeySet.first(read: read, action: action, label: "iPhone")
        let added = current.keys + [KeySet.Key(stranger.publicKey, role: .action, label: "Attacker")]

        let next = try KeySet.signed(version: 2, keys: added, by: action)
        let forged = try KeySet.signed(version: 2, keys: added, by: stranger)
        let tampered = KeySet(version: 3, keys: next.keys, signedBy: next.signedBy, signature: next.signature)

        #expect(next.isSigned(byActionKeyIn: current.keys))
        #expect(!forged.isSigned(byActionKeyIn: current.keys))
        #expect(!tampered.isSigned(byActionKeyIn: current.keys))
        #expect(!next.isSigned(byActionKeyIn: current.keys.filter { $0.role == .read }))
    }

    private func signedRequestFixture() throws -> SignedRequestFixture {
        let key = P256.Signing.PrivateKey()
        let target = spkiId(of: P256.Signing.PrivateKey().publicKey.derRepresentation)
        let requests = try [
            ("GET", "/logs?service=caddy.service&lines=200&follow=true", ""),
            ("POST", "/restart", #"{"service":"caddy.service"}"#),
        ].map { method, path, body in
            let headers = try RequestSigning.headers(method: method, path: path, body: Data(body.utf8), target: target, key: key)
            let signed = RequestSigning.signedString(
                target: target,
                method: method,
                path: path,
                time: Int(headers["Fleet-Time"] ?? "") ?? 0,
                nonce: headers["Fleet-Nonce"] ?? "",
                body: Data(body.utf8)
            )
            return SignedRequestFixture.Request(target: target, method: method, path: path, body: body, signedString: signed, headers: headers)
        }

        return SignedRequestFixture(publicKey: key.publicKey.derRepresentation.base64EncodedString(), keyId: key.keyId, requests: requests)
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (encoder.encode(value) + Data("\n".utf8)).write(to: url)
    }
}

private struct SignedRequestFixture: Codable {
    struct Request: Codable {
        let target: String
        let method: String
        let path: String
        let body: String
        let signedString: String
        let headers: [String: String]
    }

    let publicKey: String
    let keyId: String
    let requests: [Request]
}

private let atlas = Host(name: "atlas", address: "100.64.0.1:7443", spkiId: "cached-atlas")

private let sampleHosts = """
[
  {"name": "juno", "addr": "100.64.0.2:7443", "spki": "pQEo1Z9IKoYXE5Trei0YJN98XSeIxLLLxWAOrXV9X9k",
   "state": "degraded", "lastSeen": "2027-01-15T08:02:00Z",
   "alerts": [{"kind": "service-failed", "service": "backup.service", "since": "2027-01-15T08:00:00Z"}]}
]
"""

private let sampleStatus = """
{
  "name": "atlas", "os": "Ubuntu 26.04 LTS", "version": "0.1.0",
  "bootId": "b1", "bootTime": "2026-12-20T03:12:00Z", "load1": 0.4,
  "memory": {"usedBytes": 1, "totalBytes": 2},
  "disk": {"path": "/var", "usedBytes": 1, "totalBytes": 2},
  "keysetVersion": 3,
  "services": [
    {"id": "caddy.service", "kind": "quadlet", "state": "running",
     "since": "2026-12-20T03:13:00Z", "restarts": 0, "image": "docker.io/library/caddy:latest"},
    {"id": "immich-server.service", "kind": "quadlet", "state": "running", "restarts": 1,
     "image": "ghcr.io/immich-app/immich-server:release", "group": "containers", "pod": "immich"},
    {"id": "backup.service", "kind": "systemd", "state": "failed", "restarts": 3},
    {"id": "sshd.service", "kind": "systemd", "state": "running", "restarts": 0, "group": "system"}
  ]
}
"""
