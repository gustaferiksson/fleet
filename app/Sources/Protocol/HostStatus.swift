import Foundation

struct HostStatus: Codable {
    struct Usage: Codable {
        let usedBytes: Int64
        let totalBytes: Int64
    }

    struct Disk: Codable {
        let path: String
        let usedBytes: Int64
        let totalBytes: Int64
    }

    // Bytes a second.
    struct Traffic: Codable {
        let down: Double
        let up: Double
    }

    struct CPU: Codable {
        let percent: Double
        let cores: Int
        var temperature: Double? = nil
    }

    let name: String
    let os: String
    let model: String?
    let version: String
    let bootId: String
    let bootTime: Date
    let load1: Double
    let cpu: CPU?
    let memory: Usage
    let disk: Disk
    let keysetVersion: Int
    let services: [Service]
    var tags: [String]? = nil
    var needsApproval: Bool? = nil
    var sshHostKeys: [String]? = nil
    var battery: Battery? = nil
    var networks: [Network]? = nil
    var traffic: Traffic? = nil

    struct Battery: Codable {
        let percent: Int
        let state: String
    }

    struct Network: Codable {
        let mac: String
        let address: String
        let wakes: Bool
    }

    var tagGroup: String? {
        guard let name = tags?.first?.split(separator: ":").last?.replacing("-", with: " ") else { return nil }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    var shortOS: String {
        let words = os.split(separator: " ")
        guard let versionIndex = words.firstIndex(where: { $0.first?.isNumber == true }) else { return os }

        let names = words[..<versionIndex].filter { $0 != "GNU/Linux" && $0 != "Linux" }
        let name = names.count > 1 && names.first == "Fedora" ? Array(names.dropFirst()) : names
        let parts = words[versionIndex].split(separator: ".")
        let version = parts.count > 1 && parts[1].count <= 2 ? parts.prefix(2).joined(separator: ".") : String(parts[0])
        return (name.map(String.init) + [version]).joined(separator: " ")
    }
}

struct Service: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case quadlet, systemd, launchd
    }

    enum State: String, Codable {
        case running, starting, stopping, stopped, failed
    }

    enum Group: String, Codable {
        case containers, services, system
    }

    let id: String
    let kind: Kind
    let state: State
    let since: Date?
    let restarts: Int
    let image: String?
    let group: Group?
    let pod: String?

    var resolvedGroup: Group { group ?? (kind == .quadlet ? .containers : .services) }
    var name: String { Self.displayName(of: id) }

    static func displayName(of id: String) -> String {
        id.hasSuffix(".service") ? String(id.dropLast(".service".count)) : id
    }
}

nonisolated struct LogLine: Codable, Identifiable {
    let id = UUID()
    let time: Date
    let priority: Int
    let message: String

    private enum CodingKeys: String, CodingKey {
        case time, priority, message
    }
}

extension JSONDecoder {
    nonisolated static var fleet: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let date = (try? Date.ISO8601FormatStyle().parse(string))
                ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string))
            guard let date else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an RFC 3339 time: \(string)")
            }
            return date
        }
        return decoder
    }
}
