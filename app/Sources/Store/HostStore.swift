import CryptoKit
import Foundation
import LocalAuthentication
import Observation
#if canImport(UIKit)
import UIKit
#endif

struct Host: Codable, Hashable, Identifiable {
    let name: String
    let address: String
    let spkiId: String
    var group: String?
    var device: String?
    var quiet: Bool?
    var label: String?

    var id: String { spkiId }
    var displayName: String { label.flatMap { $0.isEmpty ? nil : $0 } ?? name }
}

struct Watcher: Codable, Hashable, Identifiable {
    let name: String
    let address: String
    let spkiId: String
    let isPrimary: Bool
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
    case ok, failing(Int), needsApproval, unreachable, asleep, rebooting, offline, unknown
}

struct FleetHistory {
    let events: [HistoryEvent]
    let unreached: [String]
}

struct Enrollment {
    let host: String?
    let watcher: String?
    let unreached: [String]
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
    private var isOffline = false
    var reboots: [String: PendingReboot] = [:]
    private(set) var needsHostPush: Bool
    private(set) var lacksSignedHosts = false
    private(set) var smallHosts: Set<String>
    private(set) var groupOrder: [String]
    @ObservationIgnored private var sharedHosts: Set<String> = []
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
        watchers = defaults.data(forKey: "watchers").flatMap { try? JSONDecoder().decode([Watcher].self, from: $0) } ?? []
        keySet = defaults.data(forKey: "keyset").flatMap { try? JSONDecoder().decode(KeySet.self, from: $0) }
        needsHostPush = defaults.bool(forKey: "hostsNeedPush")
        smallHosts = Set(defaults.stringArray(forKey: "smallHosts") ?? [])
        groupOrder = defaults.stringArray(forKey: "groupOrder") ?? []
        readings = defaults.data(forKey: "readings").flatMap { try? JSONDecoder().decode([String: HostReading].self, from: $0) } ?? [:]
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
        if let typed, !isDemo { try MacPassword.save(typed, for: host) }
        return true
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
            isLoading: readings[host.name] == nil && ![.asleep, .unreachable, .rebooting, .offline].contains(health)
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

        let reads = hosts.map { host in
            Task { (host.name, try? await AgentClient(address: host.address, spkiId: host.spkiId).status(signedBy: readKey)) }
        }
        await refreshWatchers(signedBy: readKey)

        for read in reads {
            let (name, status) = await read.value
            guard !Task.isCancelled else { return }

            let previous = readings[name]
            readings[name] = HostReading(status: status ?? previous?.status, reachedAt: status == nil ? previous?.reachedAt : .now, isReachable: status != nil)
            if let status, let reboot = reboots[name], status.bootId != reboot.bootId {
                reboots[name] = nil
            }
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
        guard !Task.isCancelled, current != approvals else { return }

        approvals = current
    }

    func refreshTraces() async {
        guard let readKey = try? self.readKey() else { return }

        let due = hosts.filter { host in
            readings[host.name]?.isReachable == true && (traces[host.id]?.loadedAt ?? .distantPast) < .now - 300
        }
        let reads = due.map { host in
            Task { (host.id, try? await AgentClient(address: host.address, spkiId: host.spkiId).metrics(range: "day", signedBy: readKey)) }
        }
        for read in reads {
            let (id, samples) = await read.value
            if let samples { traces[id] = MetricTrace(samples: samples) }
        }
    }

    // When nothing answers at all, the VPN on this device is most likely off.
    var isConnected: Bool {
        hosts.contains { readings[$0.name]?.isReachable == true } || sightings.values.contains(where: \.isReachable)
    }

    func health(of host: Host) -> HostHealth {
        if let reboot = reboots[host.name], reboot.deadline > .now { return .rebooting }
        if isOffline, !isConnected { return .offline }
        let isWaiting = approvals[host.id].map { !$0.dialogs.isEmpty }

        if let overview = overviews[host.spkiId] {
            if overview.state == .asleep { return .asleep }
            if overview.state == .unreachable { return host.quiet == true ? .asleep : .unreachable }
            if overview.state == .rebooting { return .rebooting }
            if overview.state == .unknown { return .unknown }
            let failing = overview.alerts.count { $0.kind != "needs-approval" }
            if failing > 0 { return .failing(failing) }
            return isWaiting ?? !overview.alerts.isEmpty ? .needsApproval : .ok
        }

        guard let reading = readings[host.name] else { return .unknown }
        guard reading.isReachable, let status = reading.status else { return host.quiet == true ? .asleep : .unreachable }
        let failed = status.services.count { $0.state == .failed }
        if failed > 0 { return .failing(failed) }
        return isWaiting ?? (status.needsApproval == true) ? .needsApproval : .ok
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
            if let health, let index = watchers.firstIndex(where: { $0.id == id }), watchers[index].push != health.push {
                watchers[index].push = health.push
                try? saveWatchers()
            }
        }

        for watcher in watchers {
            guard let watched = try? await watcher.client.hosts(signedBy: readKey) else { continue }
            overviews = Dictionary(watched.map { ($0.spki, $0) }) { first, _ in first }
            await adoptSharedHosts(of: watcher, signedBy: readKey)
            return
        }
        guard !Task.isCancelled else { return }

        overviews = [:]
    }

    private func adoptSharedHosts(of watcher: Watcher, signedBy readKey: any SigningKey) async {
        // Watchers before 0.8.2 do not answer this.
        let list: SignedHosts?
        do { list = try await watcher.client.signedHosts(signedBy: readKey) } catch { return }
        let shared: [Host]? = if let list { await verified(list, of: watcher) } else { nil }
        if watcher.isPrimary { lacksSignedHosts = shared == nil }
        guard !needsHostPush, let list, let shared else { return }

        raiseSigningTime(of: watcher, to: list.time)
        let addsAndRemoves = watcher.isPrimary && !shared.isEmpty
        let merged = Self.merge(hosts, with: shared, known: sharedHosts, addsAndRemoves: addsAndRemoves)
        if addsAndRemoves { setSharedHosts(shared) }
        guard merged != hosts else { return }

        for host in hosts where !merged.contains(where: { $0.id == host.id }) {
            for use in MacPassword.Use.allCases { MacPassword.remove(for: host, use: use) }
        }
        hosts = merged
        try? saveHosts()
    }

    // Only the primary adds and removes hosts, because a secondary that was down during a change has an old list.
    static func merge(_ hosts: [Host], with shared: [Host], known: Set<String>, addsAndRemoves: Bool) -> [Host] {
        let updated = hosts.map { host in
            guard let match = shared.first(where: { $0.id == host.id }) else { return host }
            return Host(name: host.name, address: host.address, spkiId: host.spkiId, group: match.group, device: match.device, quiet: match.quiet, label: match.label ?? host.label)
        }
        guard addsAndRemoves else { return updated }

        let kept = updated.filter { host in shared.contains { $0.id == host.id } || !known.contains(host.id) }
        let added = shared.filter { host in !kept.contains { $0.id == host.id || $0.name == host.name } }
        return kept + added
    }

    private func verified(_ list: SignedHosts, of watcher: Watcher) async -> [Host]? {
        if keySet?.keys.contains(where: { $0.id == list.key }) == false { await syncKeySet() }

        // Two devices' clocks can differ by a minute each. An older list than that is one the watcher should have replaced.
        guard let keySet, list.time > (watcher.hostsSignedAt ?? 0) - 120 else { return nil }
        return list.hosts(on: watcher.spkiId, trusting: keySet.keys)
    }

    private func raiseSigningTime(of watcher: Watcher, to time: Int) {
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
        guard !watchers.isEmpty else { throw StoreError("Watchers keep the history, and none is enrolled.") }

        let readKey = try self.readKey()
        let reads = watchers.map { watcher in
            Task { (watcher.name, try? await watcher.client.history(signedBy: readKey)) }
        }

        var events: [HistoryEvent] = []
        var unreached: [String] = []
        for read in reads {
            let (name, pushed) = await read.value
            events += pushed ?? []
            if pushed == nil { unreached.append(name) }
        }

        guard unreached.count < watchers.count else { throw StoreError("No watcher answered.") }
        return FleetHistory(events: events.sorted { $0.time > $1.time }, unreached: unreached)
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
            try await pushHosts(signedBy: actionKey)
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
        if let actionKey { try await pushHosts(signedBy: actionKey) }
    }

    func remove(_ host: Host) async throws {
        let actionKey: (any SigningKey)? = try await watchers.isEmpty ? nil : self.actionKey(reason: "Remove \(host.displayName) from your watchers.")
        hosts.removeAll { $0.id == host.id }
        for use in MacPassword.Use.allCases { MacPassword.remove(for: host, use: use) }
        try saveHosts()
        if let actionKey { try await pushHosts(signedBy: actionKey) }
    }

    func pushHosts() async throws {
        guard !watchers.isEmpty else { return }
        try await pushHosts(signedBy: self.actionKey(reason: "Send the host list to your watchers."))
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

    func catchUp(_ host: Host, reportedVersion: Int) async {
        guard let keySet, reportedVersion < keySet.version, let readKey = try? self.readKey() else { return }
        try? await AgentClient(address: host.address, spkiId: host.spkiId).putKeySet(keySet, signedBy: readKey)
    }

    func syncKeySet() async {
        guard let current = keySet, let readKey = try? self.readKey() else { return }

        for watcher in watchers {
            guard let latest = try? await watcher.client.keySet(signedBy: readKey),
                  latest.version > current.version,
                  latest.isSigned(byActionKeyIn: current.keys)
            else { continue }
            try? save(latest)
            return
        }
    }

    func joinLink() throws -> JoinLink {
        guard let keySet, !watchers.isEmpty else { throw StoreError("Enroll a host and a watcher first.") }

        return JoinLink(
            signers: keySet.keys.filter { $0.role == .action }.map(\.id),
            watchers: watchers.map { JoinLink.Endpoint(address: $0.address, spkiId: $0.spkiId) },
            hosts: hosts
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
        for watcher in watchers { await adoptSharedHosts(of: watcher, signedBy: readKey) }
        guard let keySet else { throw StoreError("This device has no key set.") }

        let unreached = try await publish(keys: keySet.keys.filter { !device.keys.contains($0) }, signedBy: actionKey)
        // The removed device may have signed the host list. A failure here shows as Send Host List.
        try? await pushHosts(signedBy: actionKey)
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
        for (index, endpoint) in link.watchers.enumerated() {
            let health = try? await WatcherClient(address: endpoint.address, spkiId: endpoint.spkiId).health(signedBy: readKey)
            joined.append(Watcher(name: health?.name ?? endpoint.address, address: endpoint.address, spkiId: endpoint.spkiId, isPrimary: health?.primary ?? (index == 0), push: health?.push))
        }
        watchers = joined.sorted { $0.isPrimary && !$1.isPrimary }
        try saveWatchers()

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
        hosts.append(Host(name: name, address: endpoint.address, spkiId: endpoint.spkiId, group: previous?.group, device: previous?.device, quiet: previous?.quiet ?? false, label: previous?.label))
        try saveHosts()
        return name
    }

    private func enrollWatcher(_ endpoint: EnrollLink.Endpoint, keySet: KeySet) async throws -> WatcherEnrollment {
        let client = WatcherClient(address: endpoint.address, spkiId: endpoint.spkiId)
        let enrolled = try await client.enroll(token: endpoint.token, keySet: keySet)
        guard enrolled.key.role == .status, enrolled.key.isWellFormed, !keySet.keys.contains(where: { $0.id == enrolled.key.id && $0.role != .status }) else {
            throw StoreError("\(enrolled.name) answered with a key Fleet cannot use.")
        }
        try save(keySet)

        let health = try? await client.health(signedBy: self.readKey())
        watchers.removeAll { $0.spkiId == endpoint.spkiId || $0.name == enrolled.name }
        watchers.append(Watcher(name: enrolled.name, address: endpoint.address, spkiId: endpoint.spkiId, isPrimary: health?.primary ?? watchers.isEmpty, push: health?.push))
        watchers.sort { $0.isPrimary && !$1.isPrimary }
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

    private func pushHosts(signedBy actionKey: any SigningKey) async throws {
        needsHostPush = true
        defaults.set(true, forKey: "hostsNeedPush")

        let readKey = try self.readKey()
        var allKeepSettings = true
        var allKeepLabels = true
        var pushed = hosts
        for watcher in watchers {
            let held = try await watcher.client.hosts(signedBy: readKey).map(\.host)
            allKeepSettings = allKeepSettings && held.allSatisfy { $0.quiet != nil }
            allKeepLabels = allKeepLabels && held.allSatisfy { $0.label != nil }
            if watcher.isPrimary { pushed = try await hosts + hostsOfOtherDevices(on: watcher, holding: held, signedBy: readKey) }
            let time = Int(Date.now.timeIntervalSince1970)
            try await watcher.client.putHosts(pushed, signedBy: actionKey)
            raiseSigningTime(of: watcher, to: time)
        }
        if !watchers.isEmpty { setSharedHosts(hosts) }
        lacksSignedHosts = false

        let hasSettings = hosts.contains { $0.group != nil || $0.device != nil || $0.quiet == true }
        let hasLabels = hosts.contains { $0.displayName != $0.name }
        needsHostPush = (!allKeepSettings && hasSettings) || (!allKeepLabels && hasLabels)
        defaults.set(needsHostPush, forKey: "hostsNeedPush")
    }

    // A push replaces the whole list, so it stops when that would lose something this device cannot verify.
    private func hostsOfOtherDevices(on watcher: Watcher, holding held: [Host], signedBy readKey: any SigningKey) async throws -> [Host] {
        let list = try? await watcher.client.signedHosts(signedBy: readKey)
        let shared = if let list { await verified(list, of: watcher) ?? [] } else { [Host]() }
        // One this device knew before and no longer has was removed here.
        let isNew = { (other: Host) in !self.sharedHosts.contains(other.id) && !self.hosts.contains { $0.id == other.id || $0.name == other.name } }
        // Join codes carry no settings, so `quiet` is nil until the first signed list arrives.
        let hasUnknownSettings = { (other: Host) in
            (other.quiet == true || other.group != nil || other.device != nil || other.label?.isEmpty == false) && self.hosts.contains { $0.id == other.id && $0.quiet == nil }
        }

        let unverified = held.filter { other in hasUnknownSettings(other) || isNew(other) && !shared.contains { $0.id == other.id } }
        guard unverified.isEmpty else {
            throw StoreError("\(watcher.name) has changes from another device that this one cannot verify: \(unverified.map(\.displayName).formatted()). Update Fleet on \(watcher.name), then send the host list from that device, or enroll the host here.")
        }
        return shared.filter(isNew)
    }

    private func register(deviceToken: String, with watcher: Watcher?) async {
        guard let watcher, let readKey = try? self.readKey() else { return }
        try? await watcher.client.registerDevice(token: deviceToken, environment: pushEnvironment, signedBy: readKey)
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
