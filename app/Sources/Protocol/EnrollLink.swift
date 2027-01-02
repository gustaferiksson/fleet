import CryptoKit
import Foundation

struct EnrollLink: Equatable {
    struct Endpoint: Equatable {
        let address: String
        let spkiId: String
        let token: String

        init?(address: String?, spkiId: String?, token: String?) {
            guard let address, !address.isEmpty,
                  let spkiId, !spkiId.isEmpty,
                  let token, !token.isEmpty,
                  URL(string: "https://\(address)")?.host() != nil
            else { return nil }

            self.address = address
            self.spkiId = spkiId
            self.token = token
        }
    }

    let host: Endpoint?
    let watcher: Endpoint?

    init?(_ text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "fleet",
              components.host == "enroll"
        else { return nil }

        let items = components.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        guard let first = Endpoint(address: value("addr"), spkiId: value("spki"), token: value("token")) else { return nil }

        let hasWatcherKeys = items.contains { ["waddr", "wspki", "wtoken"].contains($0.name) }
        let second = Endpoint(address: value("waddr"), spkiId: value("wspki"), token: value("wtoken"))
        guard !hasWatcherKeys || second != nil else { return nil }

        let kind = value("kind") ?? "host"
        if kind == "watcher", !hasWatcherKeys {
            host = nil
            watcher = first
            return
        }
        guard kind == "host" else { return nil }

        host = first
        watcher = second
    }
}

struct JoinLink: Equatable {
    struct Endpoint: Equatable {
        var name: String?
        let address: String
        let spkiId: String
    }

    let signers: [String]
    let watchers: [Endpoint]
    let hosts: [Host]
    let watchersSignedAt: Int
    let hostsSignedAt: Int

    init(signers: [String], watchers: [Endpoint], hosts: [Host], watchersSignedAt: Int, hostsSignedAt: Int) {
        self.signers = signers
        self.watchers = watchers
        self.hosts = hosts
        self.watchersSignedAt = watchersSignedAt
        self.hostsSignedAt = hostsSignedAt
    }

    init?(_ text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "fleet",
              components.host == "join"
        else { return nil }

        let items = components.queryItems ?? []
        let values = { (name: String) in items.filter { $0.name == name }.compactMap(\.value) }
        let addresses = values("addr")
        let spkiIds = values("spki")
        let hostNames = values("host")
        let hostAddresses = values("haddr")
        let hostSpkiIds = values("hspki")
        let signers = values("signer").filter { !$0.isEmpty }
        // A device with a version before 0.15.2 shows a code without names and times.
        let names = values("name")
        guard !signers.isEmpty,
              names.isEmpty || names.count == addresses.count,
              !addresses.isEmpty,
              addresses.count == spkiIds.count,
              hostNames.count == hostAddresses.count,
              hostNames.count == hostSpkiIds.count,
              (addresses + hostAddresses).allSatisfy({ URL(string: "https://\($0)")?.host() != nil }),
              (spkiIds + hostSpkiIds + hostNames).allSatisfy({ !$0.isEmpty })
        else { return nil }

        self.signers = signers
        self.watchers = addresses.indices.map { Endpoint(name: names.isEmpty ? nil : names[$0], address: addresses[$0], spkiId: spkiIds[$0]) }
        self.hosts = hostNames.indices.map { Host(name: hostNames[$0], address: hostAddresses[$0], spkiId: hostSpkiIds[$0]) }
        self.watchersSignedAt = values("wtime").first.flatMap(Int.init) ?? 0
        self.hostsSignedAt = values("htime").first.flatMap(Int.init) ?? 0
    }

    var url: String {
        var components = URLComponents()
        components.scheme = "fleet"
        components.host = "join"
        var items = signers.map { URLQueryItem(name: "signer", value: $0) }
        for watcher in watchers {
            items += [URLQueryItem(name: "addr", value: watcher.address), URLQueryItem(name: "spki", value: watcher.spkiId)]
            if let name = watcher.name { items.append(URLQueryItem(name: "name", value: name)) }
        }
        for host in hosts {
            items += [URLQueryItem(name: "host", value: host.name), URLQueryItem(name: "haddr", value: host.address), URLQueryItem(name: "hspki", value: host.spkiId)]
        }
        items += [URLQueryItem(name: "wtime", value: String(watchersSignedAt)), URLQueryItem(name: "htime", value: String(hostsSignedAt))]
        components.queryItems = items
        return components.string ?? ""
    }
}

struct DeviceLink: Equatable {
    let keys: [KeySet.Key]

    var label: String { keys[0].label }

    init(read: P256.Signing.PublicKey, action: P256.Signing.PublicKey?, label: String) {
        keys = [KeySet.Key(read, role: .read, label: label)] + (action.map { [KeySet.Key($0, role: .action, label: label)] } ?? [])
    }

    init?(_ text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "fleet",
              components.host == "device"
        else { return nil }

        let items = components.queryItems ?? []
        let key = { (name: String) in
            items.first { $0.name == name }?.value
                .flatMap { Data(base64Encoded: $0) }
                .flatMap { try? P256.Signing.PublicKey(derRepresentation: $0) }
        }
        guard let label = items.first(where: { $0.name == "name" })?.value,
              !label.isEmpty,
              !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let read = key("read")
        else { return nil }

        let hasAction = items.contains { $0.name == "action" }
        let action = key("action")
        guard !hasAction || action != nil, action?.derRepresentation != read.derRepresentation else { return nil }

        self.init(read: read, action: action, label: label)
    }

    var url: String {
        var components = URLComponents()
        components.scheme = "fleet"
        components.host = "device"
        components.queryItems = [URLQueryItem(name: "name", value: label)]
            + keys.map { URLQueryItem(name: $0.role.rawValue, value: $0.spki) }
        return components.string ?? ""
    }
}

struct NotificationLink: Equatable {
    let host: String
    let service: String?

    init?(_ text: String) {
        guard let url = URL(string: text), url.scheme == "fleet", url.host() == "host" else { return nil }

        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1 || (parts.count == 3 && parts[1] == "service") else { return nil }

        host = parts[0]
        service = parts.count == 3 ? parts[2] : nil
    }
}
