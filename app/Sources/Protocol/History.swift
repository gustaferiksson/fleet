import Foundation

// What a host remembers itself. Watchers never get to see it.
struct HostEvent: Codable {
    let time: Date
    let kind: String
    var service: String? = nil
    let message: String
    var by: String? = nil
    var dialog: Approvals.Dialog? = nil
    var answer: String? = nil
    var ended: Date? = nil
}

struct HistoryItem: Hashable {
    let host: String
    let kind: String
    let service: String?
    let message: String
    let start: Date
    var end: Date?
    var by: String?
    var dialog: Approvals.Dialog?
    var answer: String?

    static func items(pushed: [HistoryEvent], remembered: [String: [HostEvent]]) -> [HistoryItem] {
        var endings = pushed.filter(\.resolved)
        var alerts: [HistoryItem] = []
        for event in pushed where !event.resolved {
            let ending = endings.indices
                .filter { endings[$0].isSameAlert(as: event) }
                .min { abs(endings[$0].since.timeIntervalSince(event.since)) < abs(endings[$1].since.timeIntervalSince(event.since)) }
            alerts.append(HistoryItem(host: event.host, kind: event.kind, service: event.service, message: event.message, start: event.time, end: ending.map { endings.remove(at: $0).time }))
        }
        alerts += endings.map { HistoryItem(host: $0.host, kind: $0.kind, service: $0.service, message: $0.message, start: $0.since, end: $0.time) }

        var own = remembered.flatMap { host, events in
            events.map { HistoryItem(host: host, kind: $0.kind, service: $0.service, message: $0.message, start: $0.time, end: $0.ended, by: $0.by, dialog: $0.dialog, answer: $0.answer) }
        }

        // The host knows what it asked, while a watcher only knows that it waited.
        alerts.removeAll { alert in
            guard alert.kind == "needs-approval", let end = alert.end else { return false }
            return own.contains { $0.kind == "approval" && $0.host == alert.host && $0.start < end + 60 && ($0.end ?? $0.start) > alert.start - 60 }
        }
        for index in alerts.indices where alerts[index].kind == "rebooted" {
            let alert = alerts[index]
            guard let cause = own.lastIndex(where: { $0.kind == "reboot" && $0.host == alert.host && (-60..<900).contains(alert.start.timeIntervalSince($0.start)) }) else { continue }
            alerts[index].by = own.remove(at: cause).by
        }
        return (alerts + own).sorted { $0.start > $1.start }
    }
}
