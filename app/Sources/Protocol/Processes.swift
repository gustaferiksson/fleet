import Foundation

struct RunningProcesses: Codable {
    let processes: [HostProcess]
    let apps: [HostProcess]?
}

struct HostProcess: Codable, Hashable, Identifiable {
    let pid: Int
    let start: Date
    let name: String
    let user: String
    let cpu: Double
    let memoryBytes: Int64
    let service: String?
    let protected: Bool

    var id: String { "\(pid) \(start.timeIntervalSince1970)" }

    var memory: String {
        let megabytes = Double(memoryBytes) / 1_048_576
        return megabytes < 1_000
            ? "\(megabytes.formatted(.number.precision(.fractionLength(0)))) MB"
            : "\((megabytes / 1_024).formatted(.number.precision(.fractionLength(1)))) GB"
    }
}

struct QuitRequest: Codable {
    let pid: Int
    let start: Date
    let force: Bool
}
