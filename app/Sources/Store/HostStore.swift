import CryptoKit
import Foundation
import LocalAuthentication
import Observation
#if canImport(UIKit)
import UIKit
#endif

struct Host: Codable, Hashable, Identifiable {
    struct Unlock: Codable, Hashable {
        let address: String
    }

    let name: String
    let address: String
    let spkiId: String
    var group: String?
    var device: String?
    var quiet: Bool?
    var label: String?
    var unlock: Unlock?

    var id: String { spkiId }
    var displayName: String { label.flatMap { $0.isEmpty ? nil : $0 } ?? name }
}

struct Watcher: Codable, Hashable, Identifiable {
    let name: String
    let address: String
    let spkiId: String
    var push: Bool?
    var hostsSignedAt: Int?

    var id: String { spkiId }
    var client: WatcherClient { WatcherClient(address: address, spkiId: spkiId) }
}

struct WatcherSighting {
    let lastSeen: Date?
    let isReachable: Bool
    let checkedAt = Date.now
}

struct HostReading: Codable {
    let status: HostStatus?
    let reachedAt: Date?
    let isReachable: Bool
}

struct PendingReboot {
    let bootId: String
    let deadline: Date
}

enum HostHealth: Equatable {
    case ok, failing(Int), needsApproval, unreachable, locked, unlocking, loggingIn, asleep, waking, rebooting, offline, unknown
}

struct FleetHistory {
    let items: [HistoryItem]
    let unreached: [String]
}

struct Enrollment {
    let host: String?
    let watcher: String?
    let unreached: [String]
}

private struct ListAnswer {
    let watcher: Watcher
    let list: SignedList?
}

private struct VerifiedList {
    let watcher: Watcher
    let time: Int
    let body: Data
    let peers: [Peer]
}

struct StoreError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

@Observable
final class HostStore {
    static let widgetDefaults = UserDefaults(suiteName: "group.dev.gustaf.fleet") ?? .standard

    private(set) var hosts: [Host]
    private(set) var watchers: [Watcher]
    private(set) var keySet: KeySet?
    private(set) var overviews: [String: WatchedHost]
    private(set) var sightings: [String: WatcherSighting] = [:]
    private(set) var readings: [String: HostReading]
    private(set) var refreshedAt: Date?
    private(set) var traces: [String: MetricTrace] = [:]
    private(set) var approvals: [Host.ID: Approvals] = [:]
    var closedDialogs: Set<String> = []
    private(set) var amped: [Host.ID: Amped] = [:] {
        didSet { defaults.set(try? JSONEncoder().encode(amped), forKey: "amped") }
    }
    private var waking: Set<Host.ID> = []
    var unlocking: [Host.ID: HostHealth] = [:]
    private var isOffline = false
    var reboots: [String: PendingReboot] = [:]
    private(set) var needsHostPush: Bool {
        didSet { defaults.set(needsHostPush, forKey: "hostsNeedPush") }
    }
    private(set) var watchersLackLists = false
    private(set) var smallHosts: Set<String>
    private(set) var groupOrder: [String]
    @ObservationIgnored private var sharedHosts: Set<String> = []
    @ObservationIgnored private var hostsSignedAt: Int {
        didSet { defaults.set(hostsSignedAt, forKey: "hostsSignedAt") }
    }
    @ObservationIgnored private var watchersSignedAt: Int {
        didSet { defaults.set(watchersSignedAt, forKey: "watchersSignedAt") }
    }
    var openedLink: NotificationLink?
    private var deviceToken: String?
    private let defaults: UserDefaults
    private let demoKey: P256.Signing.PrivateKey?

    #if DEBUG
    private let pushEnvironment = "sandbox"
    #else
    private let pushEnvironment = "production"
    #endif

    init(defaults: UserDefaults = .standard, demoKey: P256.Signing.PrivateKey? = nil) {
        self.defaults = defaults
        self.demoKey = demoKey
        hosts = defaults.data(forKey: "hosts").flatMap { try? JSONDecoder().decode([Host].self, from: $0) } ?? []
        let storedWatchers = defaults.data(forKey: "watchers").flatMap { try? JSONDecoder().decode([Watcher].self, from: $0) } ?? []
        watchers = storedWatchers
        keySet = defaults.data(forKey: "keyset").flatMap { try? JSONDecoder().decode(KeySet.self, from: $0) }
        needsHostPush = defaults.bool(forKey: "hostsNeedPush")
        hostsSignedAt = max(defaults.integer(forKey: "hostsSignedAt"), storedWatchers.compactMap(\.hostsSignedAt).max() ?? 0)
        watchersSignedAt = defaults.integer(forKey: "watchersSignedAt")
        smallHosts = Set(defaults.stringArray(forKey: "smallHosts") ?? [])
        groupOrder = defaults.stringArray(forKey: "groupOrder") ?? []
        readings = defaults.data(forKey: "readings").flatMap { try? JSONDecoder().decode([String: HostReading].self, from: $0) } ?? [:]
        amped = defaults.data(forKey: "amped").flatMap { try? JSONDecoder().decode([Host.ID: Amped].self, from: $0) } ?? [:]
        overviews = defaults.data(forKey: "overviews").flatMap { try? JSONDecoder().decode([String: WatchedHost].self, from: $0) } ?? [:]
        refreshedAt = defaults.object(forKey: "refreshedAt") as? Date
        sharedHosts = Set(defaults.stringArray(forKey: "sharedHosts") ?? Array(overviews.keys))
    }

    // Watchers from before the push field all have a key.
    var hasPush: Bool { watchers.contains { $0.push != false } }

    var isDemo: Bool { demoKey != nil }

    func readKey() throws -> any SigningKey {
        if let demoKey { return demoKey }
        return try DeviceKeys.readKey()
    }

    func actionKey(reason: String, context: LAContext = LAContext()) async throws -> any SigningKey {
        if let demoKey { return demoKey }
        return try await DeviceKeys.actionKey(reason: reason, context: context)
    }

    func display(of host: Host) async throws -> Display {
        try await AgentClient(address: host.address, spkiId: host.spkiId).display(signedBy: readKey())
    }

    func setDisplay(_ size: Display.Size, on host: Host, context: LAContext) async throws -> Display {
        let key = try await actionKey(reason: "Change the screen size of \(host.displayName).", context: context)
        return try await AgentClient(address: host.address, spkiId: host.spkiId).setDisplay(size, signedBy: key)
    }

    // Returns false when the Mac's password is needed first.
    func answer(_ button: String, to dialog: Approvals.Dialog, on host: Host, typed: String?) async throws -> Bool {
        let context = LAContext()
        let key = try await actionKey(reason: "\(button) on \(host.displayName): \(dialog.app.map { "\($0), " } ?? "")\(dialog.text.joined(separator: " "))", context: context)
        let needsPassword = dialog.needsPassword && !Approvals.refuses(button)
        let password = needsPassword ? typed ?? (isDemo ? nil : MacPassword.load(for: host, context: context)) : nil
        guard !needsPassword || password != nil else { return false }

        do {
            try await AgentClient(address: host.address, spkiId: host.spkiId).answer(ApprovalAnswer(id: dialog.id, button: button, password: password), signedBy: key)
        } catch let error as AgentError where error.status == 422 {
            MacPassword.remove(for: host)
            throw error
        }
        // The host still lists the dialog for a moment.
        closedDialogs.insert(dialog.id)
        approvals[host.id]?.dialogs.removeAll { $0.id == dialog.id }
        if let typed, !isDemo { try MacPassword.save(typed, for: host) }
        return true
    }

    func refreshAmped(of host: Host) async {
        do {
            amped[host.id] = try await AgentClient(address: host.address, spkiId: host.spkiId).amped(signedBy: readKey())
        } catch is AgentError {
            amped[host.id] = nil
        } catch {}
    }

    func setAmped(_ change: AmpedChange, on host: Host) async throws {
        let key = try await actionKey(reason: "Change Amped on \(host.displayName).")
        amped[host.id] = try await AgentClient(address: host.address, spkiId: host.spkiId).setAmped(change, signedBy: key)
    }

    func canWake(_ host: Host) -> Bool {
        [.asleep, .unreachable].contains(health(of: host))
            && readings[host.name]?.status?.networks?.contains(where: \.wakes) == true
            && !awakeHosts(besides: host).isEmpty
    }

    private func awakeHosts(besides host: Host) -> [Host] {
        hosts.filter { $0.id != host.id && readings[$0.name]?.isReachable == true && readings[$0.name]?.status?.networks != nil }
    }

    func wake(_ host: Host) async throws {
        let networks = (readings[host.name]?.status?.networks ?? []).filter(\.wakes)
        let key = try await actionKey(reason: "Wake \(host.displayName).")
        guard waking.insert(host.id).inserted else { return }
        defer { waking.remove(host.id) }

        // A host in another place can have the same addresses and then sends for nothing, so all of them send.
        let sends = awakeHosts(besides: host).flatMap { helper in
            networks.map { network in
                Task { try await AgentClient(address: helper.address, spkiId: helper.spkiId).wake(network, signedBy: key) }
            }
        }
        var isSent = false
        for send in sends where (try? await send.value) != nil { isSent = true }
        guard isSent else { throw StoreError("No other host is on the network of \(host.displayName).") }

        guard try await hasAnswered(host, within: .seconds(60)) else { throw StoreError("\(host.displayName) did not wake up.") }
        try? await AgentClient(address: host.address, spkiId: host.spkiId).stayAwake(seconds: 600, signedBy: key)
    }

    func hasAnswered(_ host: Host, within limit: Duration) async throws -> Bool {
        let client = AgentClient(address: host.address, spkiId: host.spkiId)
        let deadline = ContinuousClock.now + limit
        while true {
            if let status = try? await client.status(signedBy: readKey()) {
                readings[host.name] = HostReading(status: status, reachedAt: .now, isReachable: true)
                return true
            }
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .seconds(2))
        }
    }

    func summary(of host: Host) -> HostSummary {
        let health = health(of: host)
        return HostSummary(
            host: host,
            model: model(of: host),
            health: health,
            status: readings[host.name]?.status,
            alerts: overviews[host.id]?.alerts ?? [],
            lastSeen: [overviews[host.id]?.lastSeen, readings[host.name]?.reachedAt].compactMap(\.self).max(),
            isReachable: readings[host.name]?.isReachable == true,
            isLoading: readings[host.name] == nil && ![.asleep, .unreachable, .locked, .unlocking, .waking, .rebooting, .offline].contains(health)
        )
    }

    func toggleCardSize(of host: Host) {
        smallHosts.formSymmetricDifference([host.id])
        defaults.set(Array(smallHosts), forKey: "smallHosts")
    }

    func move(_ host: Host.ID, to other: Host.ID) {
        guard let from = hosts.firstIndex(where: { $0.id == host }), let to = hosts.firstIndex(where: { $0.id == other }) else { return }

        hosts.insert(hosts.remove(at: from), at: to)
        try? saveHosts()
    }

    func moveGroup(_ group: String, to other: String, in shown: [String]) {
        guard let from = shown.firstIndex(of: group), let to = shown.firstIndex(of: other) else { return }

        groupOrder = shown + groupOrder.filter { !shown.contains($0) }
        groupOrder.insert(groupOrder.remove(at: from), at: to)
        defaults.set(groupOrder, forKey: "groupOrder")
    }

    // The widget gets a copy, so its own refresh can never overwrite the app's host list.
    func copyToWidget() {
        Self.widgetDefaults.set(try? JSONEncoder().encode(hosts), forKey: "hosts")
        Self.widgetDefaults.set(try? JSONEncoder().encode(watchers), forKey: "watchers")
        let widgetRefreshedAt = Self.widgetDefaults.object(forKey: "refreshedAt") as? Date ?? .distantPast
        guard isConnected, let refreshedAt, refreshedAt > widgetRefreshedAt else { return }

        Self.widgetDefaults.set(try? JSONEncoder().encode(readings), forKey: "readings")
        Self.widgetDefaults.set(try? JSONEncoder().encode(overviews), forKey: "overviews")
        Self.widgetDefaults.set(refreshedAt, forKey: "refreshedAt")
    }

    func refresh() async {
        guard let readKey = try? self.readKey() else { return }

        let startedAt = Date.now
        let reads = hosts.map { host in
            Task {
                guard let status = try? await AgentClient(address: host.address, spkiId: host.spkiId).status(signedBy: readKey) else { return }

                readings[host.name] = HostReading(status: status, reachedAt: .now, isReachable: true)
                refreshedAt = .now
                if let reboot = reboots[host.name], status.bootId != reboot.bootId { reboots[host.name] = nil }
                await refreshTrace(of: host, signedBy: readKey)
            }
        }
        await refreshWatchers(signedBy: readKey)

        for read in reads { await read.value }
        guard !Task.isCancelled else { return }

        for host in hosts where (readings[host.name]?.reachedAt ?? .distantPast) < startedAt {
            readings[host.name] = HostReading(status: readings[host.name]?.status, reachedAt: readings[host.name]?.reachedAt, isReachable: false)
        }
        isOffline = !hosts.isEmpty && !isConnected
        guard isConnected else { return }

        refreshedAt = .now
        let current = readings.filter { name, _ in hosts.contains { $0.name == name } }
        defaults.set(try? JSONEncoder().encode(current), forKey: "readings")
        defaults.set(try? JSONEncoder().encode(overviews), forKey: "overviews")
        defaults.set(refreshedAt, forKey: "refreshedAt")
    }

    func refreshApprovals() async {
        guard let readKey = try? self.readKey() else { return }

        let reads = hosts.filter { readings[$0.name]?.isReachable == true && readings[$0.name]?.status?.needsApproval != nil }.map { host in
            Task { (host.id, try? await AgentClient(address: host.address, spkiId: host.spkiId).approvals(signedBy: readKey)) }
        }
        var current: [Host.ID: Approvals] = [:]
        for read in reads {
            let (id, open) = await read.value
            current[id] = open ?? approvals[id]
        }
        if let thisMac { current[thisMac.id]?.dialogs = [] }
        guard !Task.isCancelled, current != approvals else { return }

        let known = Set(approvals.values.flatMap(\.dialogs).map(\.id))
        closedDialogs.formUnion(current.values.flatMap(\.dialogs).filter { $0.isReport == true && !known.contains($0.id) }.map(\.id))
        approvals = current
    }

    private func refreshTrace(of host: Host, signedBy readKey: any SigningKey) async {
        guard (traces[host.id]?.loadedAt ?? .distantPast) < .now - 300,
              let samples = try? await AgentClient(address: host.address, spkiId: host.spkiId).metrics(range: "day", signedBy: readKey)
        else { return }
        traces[host.id] = MetricTrace(samples: samples)
    }

    // When nothing answers at all, the VPN on this device is most likely off.
    var isConnected: Bool {
        hosts.contains { readings[$0.name]?.isReachable == true } || sightings.values.contains(where: \.isReachable)
    }

    func health(of host: Host) -> HostHealth {
        if let reboot = reboots[host.name], reboot.deadline > .now { return .rebooting }
        if isOffline, !isConnected { return .offline }
        if waking.contains(host.id) { return .waking }
        if let step = unlocking[host.id] { return step }
        let isWaiting = approvals[host.id].map { $0.dialogs.contains { $0.isReport != true } }

        // A watcher notices a woken host only at its next check.
        let hasJustAnswered = readings[host.name]?.isReachable == true && (readings[host.name]?.reachedAt ?? .distantPast) > .now - 60
        if let overview = overviews[host.spkiId], !hasJustAnswered || ![.asleep, .unreachable].contains(overview.state) {
            if overview.state == .asleep { return .asleep }
            if overview.alerts.contains(where: { $0.kind == "needs-unlock" }) { return .locked }
            if overview.state == .unreachable { return host.quiet == true ? .asleep : .unreachable }
            if overview.state == .rebooting { return .rebooting }
            if overview.state == .unknown { return .unknown }
            let failing = overview.alerts.count { $0.kind != "needs-approval" }
            if failing > 0 { return .failing(failing) }
            return (isWaiting ?? !overview.alerts.isEmpty) && host.id != thisMac?.id ? .needsApproval : .ok
        }

        guard let reading = readings[host.name] else { return .unknown }
        guard reading.isReachable, let status = reading.status else { return host.quiet == true ? .asleep : .unreachable }
        let failed = status.services.count { $0.state == .failed }
        if failed > 0 { return .failing(failed) }
        return (isWaiting ?? (status.needsApproval == true)) && host.id != thisMac?.id ? .needsApproval : .ok
    }

    // The Mac that runs this app already shows its own dialogs.
    private var thisMac: Host? {
        #if os(macOS)
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }

        let addresses = sequence(first: first, next: \.pointee.ifa_next).compactMap { interface -> String? in
            guard let address = interface.pointee.ifa_addr else { return nil }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        return hosts.first { host in URL(string: "https://\(host.address)")?.host().map(addresses.contains) == true }
        #else
        return nil
        #endif
    }

    func model(of host: Host) -> DeviceModel? {
        host.device.flatMap(DeviceModel.init(rawValue:)) ?? readings[host.name]?.status?.model.flatMap(DeviceModel.init(hardware:))
    }

    private func refreshWatchers(signedBy readKey: any SigningKey) async {
        let checks = watchers.map { watcher in
            Task { (watcher.id, try? await watcher.client.health(signedBy: readKey)) }
        }
        for check in checks {
            let (id, health) = await check.value
            guard !Task.isCancelled else { return }

            sightings[id] = WatcherSighting(lastSeen: health?.lastPoll ?? sightings[id]?.lastSeen, isReachable: health != nil)
            guard let health, let index = watchers.firstIndex(where: { $0.id == id }) else { continue }

            if watchers[index].push != health.push {
                watchers[index].push = health.push
                try? saveWatchers()
            }
            if let version = health.keysetVersion {
                await catchUp(AgentClient(address: watchers[index].address, spkiId: id), reportedVersion: version)
            }
        }

        let answering = watchers.filter { sightings[$0.id]?.isReachable == true }
        for watcher in answering {
            guard let watched = try? await watcher.client.hosts(signedBy: readKey) else { continue }
            overviews = Dictionary(watched.map { ($0.spki, $0) }) { first, _ in first }
            for host in hosts where overviews[host.spkiId]?.alerts.contains(where: { $0.kind == "needs-unlock" }) == true { reboots[host.name] = nil }
            await adoptLists(from: answering, signedBy: readKey)
            return
        }
        guard !Task.isCancelled else { return }

        overviews = [:]
    }

    private func adoptLists(from answering: [Watcher], signedBy readKey: any SigningKey) async {
        guard keySet != nil else { return }

        let watcherReads = Task { await signedLists("/watchers", from: answering, signedBy: readKey) }
        let hostAnswers = await signedLists("/hosts", from: answering, signedBy: readKey)
        let watcherAnswers = await watcherReads.value
        guard !Task.isCancelled else { return }

        let newestWatchers = newest("/watchers", in: verified("/watchers", in: watcherAnswers))
        let watchersLackTheirList = watchers.count > 1 && isMissing(newestWatchers, in: watcherAnswers)
        if !needsHostPush, let newestWatchers { await adopt(newestWatchers) }

        let newestHosts = newest("/hosts", in: verified("/hosts", in: hostAnswers))
        watchersLackLists = watchersLackTheirList || isMissing(newestHosts, in: hostAnswers)
        guard !needsHostPush, let newestHosts, !newestHosts.peers.isEmpty else { return }

        for answer in hostAnswers where answer.list?.time == newestHosts.time {
            raiseSigningTime(of: answer.watcher, to: newestHosts.time)
        }
        let shared = newestHosts.peers.map(\.host)
        let merged = Self.merge(hosts, with: shared, known: sharedHosts)
        setSharedHosts(shared)
        guard merged != hosts else { return }

        for host in hosts where !merged.contains(where: { $0.id == host.id }) {
            for use in MacPassword.Use.allCases { MacPassword.remove(for: host, use: use) }
        }
        hosts = merged
        try? saveHosts()
    }

    private func adopt(_ newest: VerifiedList) async {
        guard !newest.peers.isEmpty else { return }

        // Before the first list, another device may have sent one without a watcher that only this device knew.
        let adopted = await listed(in: newest, keepingUnlisted: watchersSignedAt == 0)
        guard !needsHostPush else { return }

        watchersSignedAt = newest.time
        if adopted.count > newest.peers.count { needsHostPush = true }
        guard adopted != watchers else { return }

        watchers = adopted
        sightings = sightings.filter { id, _ in adopted.contains { $0.id == id } }
        try? saveWatchers()
        if let deviceToken { await register(deviceToken: deviceToken) }
    }

    private func listed(in newest: VerifiedList, keepingUnlisted: Bool) async -> [Watcher] {
        if keepingUnlisted { await syncKeySet() }

        let listed = newest.peers.map { peer in
            let known = watchers.first { $0.id == peer.spki }
            return Watcher(name: peer.name, address: peer.addr, spkiId: peer.spki, push: known == nil ? false : known?.push, hostsSignedAt: known?.hostsSignedAt)
        }
        guard keepingUnlisted else { return listed }

        // One that was removed has no key any more.
        return listed + watchers.filter { watcher in
            !listed.contains { $0.id == watcher.id || $0.name == watcher.name }
                && keySet?.keys.contains { $0.role == .status && $0.label == "\(watcher.name) watcher" } == true
        }
    }

    private func signedLists(_ path: String, from asked: [Watcher], signedBy readKey: any SigningKey) async -> [ListAnswer] {
        let reads = asked.map { watcher in
            Task { try ListAnswer(watcher: watcher, list: await watcher.client.signedList(path, signedBy: readKey)) }
        }
        var answers: [ListAnswer] = []
        for read in reads {
            if let answer = try? await read.value { answers.append(answer) }
        }

        let isUnknownKey = { (key: String) in self.keySet?.keys.contains { $0.id == key } == false }
        if answers.compactMap(\.list?.key).contains(where: isUnknownKey) { await syncKeySet() }
        return answers
    }

    private func verified(_ path: String, in answers: [ListAnswer]) -> [VerifiedList] {
        let known = watchers.map(\.spkiId)
        return answers.compactMap { answer in
            guard let list = answer.list, let peers = list.peers(path: path, from: answer.watcher.spkiId, known: known, trusting: keySet?.keys ?? []) else { return nil }
            return VerifiedList(watcher: answer.watcher, time: list.time, body: list.body, peers: peers)
        }
    }

    private func newest(_ path: String, in lists: [VerifiedList]) -> VerifiedList? {
        let lastUsed = path == "/hosts" ? hostsSignedAt : watchersSignedAt
        return lists.filter { list in
            // Two devices' clocks can differ by a minute each, so a list that replaced the last one on the same watcher can look older.
            let slack = path == "/hosts" && list.watcher.hostsSignedAt == lastUsed ? 120 : 0
            return list.time >= lastUsed - slack && list.time <= Int(Date.now.timeIntervalSince1970) + 120
        }.max { $0.time < $1.time }
    }

    // Watchers that were away get a new list from the others within a minute.
    private func isMissing(_ newest: VerifiedList?, in answers: [ListAnswer]) -> Bool {
        guard let newest else { return !answers.isEmpty }
        guard newest.time < Int(Date.now.timeIntervalSince1970) - 300 else { return false }
        return answers.contains { ($0.list?.time ?? 0) < newest.time && $0.list?.body != newest.body }
    }

    static func merge(_ hosts: [Host], with shared: [Host], known: Set<String>) -> [Host] {
        let updated = hosts.map { host in
            guard let match = shared.first(where: { $0.id == host.id }) else { return host }
            return Host(name: host.name, address: host.address, spkiId: host.spkiId, group: match.group, device: match.device, quiet: match.quiet, label: match.label ?? host.label, unlock: match.unlock)
        }
        let kept = updated.filter { host in shared.contains { $0.id == host.id } || !known.contains(host.id) }
        let added = shared.filter { host in !kept.contains { $0.id == host.id || $0.name == host.name } }
        return kept + added
    }

    private func raiseSigningTime(of watcher: Watcher, to time: Int) {
        hostsSignedAt = max(hostsSignedAt, time)
        guard let index = watchers.firstIndex(where: { $0.id == watcher.id }), time > watchers[index].hostsSignedAt ?? 0 else { return }
        watchers[index].hostsSignedAt = time
        try? saveWatchers()
    }

    private func setSharedHosts(_ shared: [Host]) {
        sharedHosts = Set(shared.map(\.id))
        defaults.set(Array(sharedHosts), forKey: "sharedHosts")
    }

    // A backup restored to another device brings the key set along, but not the keys.
    private func ownKeySet() throws -> KeySet? {
        let readKey = try self.readKey()
        return keySet?.keys.contains { $0.id == readKey.keyId } == true ? keySet : nil
    }

    var hasFleet: Bool { (try? ownKeySet()) != nil }

    func history() async throws -> FleetHistory {
        let readKey = try self.readKey()
        let watcherReads = watchers.map { watcher in
            Task { (watcher.name, try? await watcher.client.history(signedBy: readKey)) }
        }
        let hostReads = hosts.filter { readings[$0.name]?.isReachable != false }.map { host in
            Task { (host.name, try? await AgentClient(address: host.address, spkiId: host.spkiId).history(signedBy: readKey)) }
        }

        var pushed: [String: [HistoryEvent]] = [:]
        for read in watcherReads {
            let (name, events) = await read.value
            pushed[name] = events
        }
        var remembered: [String: [HostEvent]] = [:]
        for read in hostReads {
            let (name, events) = await read.value
            remembered[name] = events
        }

        guard !pushed.isEmpty || !remembered.isEmpty else { throw StoreError("No host or watcher answered.") }
        let silentHosts = hosts.filter { remembered[$0.name] == nil && $0.quiet != true }.map(\.displayName)
        let silentWatchers = watchers.map(\.name).filter { pushed[$0] == nil }
        return FleetHistory(
            items: HistoryItem.items(pushed: HistoryEvent.merged(Array(pushed.values)), remembered: remembered),
            unreached: Set(silentHosts + silentWatchers).sorted()
        )
    }

    func enroll(_ link: EnrollLink) async throws -> Enrollment {
        await syncKeySet()

        let knowsHost = link.host.map { endpoint in hosts.contains { $0.spkiId == endpoint.spkiId } } ?? true
        let knowsWatcher = link.watcher.map { endpoint in watchers.contains { $0.spkiId == endpoint.spkiId } } ?? true
        let newHost = knowsHost && !knowsWatcher ? nil : link.host
        let newWatcher = knowsWatcher && !knowsHost ? nil : link.watcher

        let current = try ownKeySet()
        let needsActionKey = current == nil || newWatcher != nil || !watchers.isEmpty
        let reason = current == nil ? "Create the key set that controls your servers." : "Add this server to your fleet."
        let actionKey: (any SigningKey)? = try await needsActionKey ? self.actionKey(reason: reason) : nil
        guard let keySet = try ownKeySet() ?? actionKey.map({ try KeySet.first(read: self.readKey(), action: $0, label: deviceName) }) else {
            throw StoreError("This device has no key set.")
        }

        let hostName: String? = if let newHost { try await enrollHost(newHost, keySet: keySet) } else { nil }
        guard let actionKey else { return Enrollment(host: hostName, watcher: nil, unreached: []) }

        do {
            let enrolled: WatcherEnrollment? = if let newWatcher { try await enrollWatcher(newWatcher, keySet: keySet) } else { nil }
            let unreached = if let enrolled {
                try await publish(keys: keySet.keys.filter { $0.id != enrolled.key.id && ($0.role != .status || $0.label != enrolled.key.label) } + [enrolled.key], signedBy: actionKey)
            } else {
                [String]()
            }
            try await pushLists(signedBy: actionKey)
            try await refreshWatchers(signedBy: self.readKey())
            if let deviceToken, let newWatcher { await register(deviceToken: deviceToken, with: watchers.first { $0.spkiId == newWatcher.spkiId }) }
            return Enrollment(host: hostName, watcher: enrolled?.name, unreached: unreached)
        } catch {
            guard let hostName else { throw error }
            throw StoreError("Added \(hostName), but the watchers are not up to date: \(error.localizedDescription)")
        }
    }

    func update(_ host: Host, notifyAfter: Int? = nil) async throws {
        let actionKey: (any SigningKey)? = try await watchers.isEmpty && notifyAfter == nil ? nil : self.actionKey(reason: "Change \(host.displayName).")
        if let actionKey, let notifyAfter {
            try await AgentClient(address: host.address, spkiId: host.spkiId).setApprovals(ApprovalSettings(notifyAfter: notifyAfter), signedBy: actionKey)
            await refreshApprovals()
        }
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }

        hosts[index] = host
        hosts[index].label = host.label?.trimmingCharacters(in: .whitespacesAndNewlines)
        try saveHosts()
        if let actionKey { try await pushLists(signedBy: actionKey) }
    }

    func remove(_ host: Host) async throws {
        let actionKey: (any SigningKey)? = try await watchers.isEmpty ? nil : self.actionKey(reason: "Remove \(host.displayName) from your watchers.")
        hosts.removeAll { $0.id == host.id }
        for use in MacPassword.Use.allCases { MacPassword.remove(for: host, use: use) }
        try saveHosts()
        if let actionKey { try await pushLists(signedBy: actionKey) }
    }

    func remove(_ watcher: Watcher) async throws -> [String] {
        await syncKeySet()
        let actionKey = try await self.actionKey(reason: "Remove \(watcher.name) from your watchers.")
        guard let keySet else { throw StoreError("This device has no key set.") }

        let remaining = keySet.keys.filter { $0.role != .status || $0.label != "\(watcher.name) watcher" }
        guard remaining.count < keySet.keys.count else {
            throw StoreError("Fleet found no key of \(watcher.name). Run fleet enroll on it, scan the code and remove it again.")
        }

        let unreached = try await publish(keys: remaining, signedBy: actionKey)
        watchers.removeAll { $0.id == watcher.id }
        sightings[watcher.id] = nil
        try saveWatchers()
        try await pushLists(signedBy: actionKey)
        return unreached
    }

    func pushLists() async throws {
        guard !watchers.isEmpty else { return }
        try await pushLists(signedBy: self.actionKey(reason: "Send the host list to your watchers."))
    }

    func register(deviceToken: String) async {
        self.deviceToken = deviceToken
        for watcher in watchers {
            await register(deviceToken: deviceToken, with: watcher)
        }
    }

    func open(_ link: String) {
        openedLink = NotificationLink(link)
    }

    func catchUp(_ client: AgentClient, reportedVersion: Int) async {
        guard let keySet, reportedVersion < keySet.version, let readKey = try? self.readKey() else { return }
        try? await client.putKeySet(keySet, signedBy: readKey)
    }

    func syncKeySet() async {
        guard let readKey = try? self.readKey() else { return }

        for watcher in watchers {
            guard let current = keySet,
                  let latest = try? await watcher.client.keySet(signedBy: readKey),
                  latest.version > current.version,
                  latest.isSigned(byActionKeyIn: current.keys)
            else { continue }
            try? save(latest)
        }
    }

    func joinLink() throws -> JoinLink {
        guard let keySet, !watchers.isEmpty else { throw StoreError("Enroll a host and a watcher first.") }

        return JoinLink(
            signers: keySet.keys.filter { $0.role == .action }.map(\.id),
            watchers: watchers.map { JoinLink.Endpoint(name: $0.name, address: $0.address, spkiId: $0.spkiId) },
            hosts: hosts,
            watchersSignedAt: watchersSignedAt,
            // The newest list can be 2 min older, see newest(_:in:).
            hostsSignedAt: max(hostsSignedAt - 120, 0)
        )
    }

    func approve(_ device: DeviceLink) async throws -> [String] {
        await syncKeySet()
        let actionKey = try await self.actionKey(reason: "Let \(device.label) control your servers.")
        guard let keySet else { throw StoreError("This device has no key set.") }
        guard !keySet.keys.contains(where: { key in device.keys.contains { $0.id == key.id } }) else {
            throw StoreError("\(device.label) is already one of your devices.")
        }

        return try await publish(keys: keySet.keys + device.keys, signedBy: actionKey)
    }

    func revoke(_ device: KeySet.Device) async throws -> [String] {
        await syncKeySet()
        let actionKey = try await self.actionKey(reason: "Remove \(device.label) from your servers.")
        let readKey = try self.readKey()
        // The removed device keeps its access to a host it added that this device does not know yet.
        await adoptLists(from: watchers, signedBy: readKey)
        guard let keySet else { throw StoreError("This device has no key set.") }

        let unreached = try await publish(keys: keySet.keys.filter { !device.keys.contains($0) }, signedBy: actionKey)
        // The removed device may have signed the host list. A failure here shows as Send Host List.
        try? await pushLists(signedBy: actionKey)
        return unreached
    }

    func deviceLink() throws -> DeviceLink {
        DeviceLink(read: try self.readKey().publicKey, action: try? DeviceKeys.actionPublicKey(), label: deviceName)
    }

    func join(_ link: JoinLink) async throws {
        if hasFleet { _ = try await actionKey(reason: "Replace this device\u{2019}s hosts.") }
        let readKey = try self.readKey()
        let approved = try await waitForApproval(from: link.watchers.map { WatcherClient(address: $0.address, spkiId: $0.spkiId) }, of: readKey, signers: link.signers)
        try save(approved)
        hosts = link.hosts
        try saveHosts()

        var joined: [Watcher] = []
        for endpoint in link.watchers {
            let health = try? await WatcherClient(address: endpoint.address, spkiId: endpoint.spkiId).health(signedBy: readKey)
            joined.append(Watcher(name: endpoint.name ?? health?.name ?? endpoint.address, address: endpoint.address, spkiId: endpoint.spkiId, push: health?.push))
        }
        watchers = joined
        try saveWatchers()
        needsHostPush = false
        hostsSignedAt = link.hostsSignedAt
        watchersSignedAt = link.watchersSignedAt

        await refresh()
        if let deviceToken { await register(deviceToken: deviceToken) }
    }

    private func waitForApproval(from watchers: [WatcherClient], of readKey: any SigningKey, signers: [String]) async throws -> KeySet {
        let deadline = ContinuousClock.now + .seconds(600)

        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(3))
            for watcher in watchers {
                guard let latest = try? await watcher.keySet(signedBy: readKey) else { continue }

                guard latest.keys.contains(where: { $0.id == readKey.keyId }),
                      latest.isSigned(byActionKeyIn: latest.keys.filter { signers.contains($0.id) })
                else { throw StoreError("The watcher answered with a key set none of your devices signed.") }
                return latest
            }
        }
        throw StoreError("No device approved this one within 10 minutes.")
    }

    private func enrollHost(_ endpoint: EnrollLink.Endpoint, keySet: KeySet) async throws -> String {
        let name = try await AgentClient(address: endpoint.address, spkiId: endpoint.spkiId).enrollHost(token: endpoint.token, keySet: keySet)
        try save(keySet)

        guard !hosts.contains(where: { $0.name == name && $0.spkiId != endpoint.spkiId && $0.address != endpoint.address }) else {
            throw StoreError("\(name) is already in Fleet with another key. If you reinstalled it, remove the old one and scan a new code. If it is another server, rename it first.")
        }
        let previous = hosts.first { $0.spkiId == endpoint.spkiId || $0.name == name }
        hosts.removeAll { $0.spkiId == endpoint.spkiId || $0.name == name }
        hosts.append(Host(name: name, address: endpoint.address, spkiId: endpoint.spkiId, group: previous?.group, device: previous?.device, quiet: previous?.quiet ?? false, label: previous?.label, unlock: previous?.unlock))
        try saveHosts()
        return name
    }

    private func enrollWatcher(_ endpoint: EnrollLink.Endpoint, keySet: KeySet) async throws -> WatcherEnrollment {
        let client = WatcherClient(address: endpoint.address, spkiId: endpoint.spkiId)
        let enrolled = try await client.enroll(token: endpoint.token, keySet: keySet)
        guard enrolled.key.role == .status, enrolled.key.isWellFormed, enrolled.key.label == "\(enrolled.name) watcher", !keySet.keys.contains(where: { $0.id == enrolled.key.id && $0.role != .status }) else {
            throw StoreError("\(enrolled.name) answered with a key Fleet cannot use.")
        }
        try save(keySet)

        needsHostPush = true
        let place = watchers.firstIndex { $0.spkiId == endpoint.spkiId }
        let watcher = Watcher(name: enrolled.name, address: endpoint.address, spkiId: endpoint.spkiId, push: place.map { watchers[$0].push } ?? false, hostsSignedAt: place.flatMap { watchers[$0].hostsSignedAt })
        watchers.removeAll { $0.spkiId == endpoint.spkiId || $0.name == enrolled.name }
        watchers.insert(watcher, at: min(place ?? watchers.count, watchers.count))
        try saveWatchers()
        return enrolled
    }

    private func publish(keys: [KeySet.Key], signedBy actionKey: any SigningKey) async throws -> [String] {
        guard let current = keySet else { throw StoreError("This device has no key set.") }

        let next = try KeySet.signed(version: current.version + 1, keys: keys, by: actionKey)
        let targets = watchers.map { ($0.name, AgentClient(address: $0.address, spkiId: $0.spkiId)) }
            + hosts.map { ($0.displayName, AgentClient(address: $0.address, spkiId: $0.spkiId)) }

        var unreached: [String] = []
        var lastError: (any Error)?
        for (name, client) in targets {
            do {
                try await client.putKeySet(next, signedBy: actionKey)
            } catch {
                unreached.append(name)
                lastError = error
            }
        }
        if let lastError, unreached.count == targets.count { throw lastError }

        try save(next)
        return unreached
    }

    private func pushLists(signedBy actionKey: any SigningKey) async throws {
        needsHostPush = true

        let readKey = try self.readKey()
        let watcherReads = Task { await signedLists("/watchers", from: watchers, signedBy: readKey) }
        let hostAnswers = await signedLists("/hosts", from: watchers, signedBy: readKey)
        let watcherAnswers = await watcherReads.value

        let newestWatchers = newest("/watchers", in: verified("/watchers", in: watcherAnswers))
        if let newestWatchers, newestWatchers.time > watchersSignedAt, !newestWatchers.peers.isEmpty {
            watchers = await listed(in: newestWatchers, keepingUnlisted: true)
            try saveWatchers()
        }
        let hostLists = verified("/hosts", in: hostAnswers)
        let newestHosts = newest("/hosts", in: hostLists)
        let unverified = watchers.filter { watcher in !hostLists.contains { $0.watcher.id == watcher.id } }
        let pushed = try await hosts + hostsOfOtherDevices(in: newestHosts, unverified: unverified, signedBy: readKey)

        let lastSigned = max(watchersSignedAt, hostsSignedAt, newestWatchers?.time ?? 0, newestHosts?.time ?? 0)
        let time = max(Int(Date.now.timeIntervalSince1970), lastSigned + 1)
        let signingDate = Date(timeIntervalSince1970: TimeInterval(time))
        let watcherList = try JSONEncoder().encode(watchers.map { Peer(name: $0.name, addr: $0.address, spki: $0.spkiId) })
        let hostList = try JSONEncoder().encode(pushed.map { Peer(name: $0.name, addr: $0.address, spki: $0.spkiId, group: $0.group, device: $0.device, quiet: $0.quiet == true, label: $0.label, unlock: $0.unlock) })
        let writes = watchers.map { watcher in
            Task {
                do {
                    try await watcher.client.putList(watcherList, path: "/watchers", at: signingDate, signedBy: actionKey)
                } catch let error as AgentError where error.status == 404 {
                    // Watchers before the watcher list do not know this path.
                }
                try await watcher.client.putList(hostList, path: "/hosts", at: signingDate, signedBy: actionKey)
            }
        }

        var errors: [any Error] = []
        for (watcher, write) in zip(watchers, writes) {
            do {
                try await write.value
                raiseSigningTime(of: watcher, to: time)
            } catch {
                errors.append(error)
            }
        }
        if let error = errors.last, errors.count == writes.count { throw error }

        if !watchers.isEmpty { setSharedHosts(hosts) }
        watchersSignedAt = time
        watchersLackLists = false
        needsHostPush = false
    }

    // A push replaces the whole list, so it stops when that would lose something this device cannot verify.
    private func hostsOfOtherDevices(in newest: VerifiedList?, unverified: [Watcher], signedBy readKey: any SigningKey) async throws -> [Host] {
        // One this device knew before and no longer has was removed here.
        let isNew = { (other: Host) in !self.sharedHosts.contains(other.id) && !self.hosts.contains { $0.id == other.id || $0.name == other.name } }
        // Join codes carry no settings, so `quiet` is nil until the first signed list arrives.
        let hasUnknownSettings = { (other: Host) in
            (other.quiet == true || other.group != nil || other.device != nil || other.label?.isEmpty == false || other.unlock != nil) && self.hosts.contains { $0.id == other.id && $0.quiet == nil }
        }

        var held: [(watcher: Watcher, hosts: [Host])] = []
        if let newest {
            held = [(newest.watcher, newest.peers.map(\.host))]
        } else {
            for watcher in unverified {
                guard let hosts = try? await watcher.client.hosts(signedBy: readKey).map(\.host) else { continue }
                held.append((watcher, hosts))
            }
        }

        for (watcher, hosts) in held {
            let unknown = hosts.filter { hasUnknownSettings($0) || newest == nil && isNew($0) }
            guard unknown.isEmpty else {
                throw StoreError("\(watcher.name) has changes from another device that this one cannot verify: \(unknown.map(\.displayName).formatted()). Update Fleet on \(watcher.name), then send the host list from that device, or enroll the host here.")
            }
        }
        return newest?.peers.map(\.host).filter(isNew) ?? []
    }

    private func register(deviceToken: String, with watcher: Watcher?) async {
        guard let watcher, let readKey = try? self.readKey() else { return }
        try? await watcher.client.registerDevice(token: deviceToken, environment: pushEnvironment, host: thisMac?.name, signedBy: readKey)
    }

    private func save(_ keySet: KeySet) throws {
        self.keySet = keySet
        defaults.set(try JSONEncoder().encode(keySet), forKey: "keyset")
    }

    private func saveHosts() throws {
        defaults.set(try JSONEncoder().encode(hosts), forKey: "hosts")
    }

    private func saveWatchers() throws {
        defaults.set(try JSONEncoder().encode(watchers), forKey: "watchers")
    }
}

#if os(macOS)
let deviceName = Foundation.Host.current().localizedName ?? "Mac"
#else
let deviceName = UIDevice.current.name
#endif
