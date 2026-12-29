import Foundation

struct MetricSample: Codable {
    let time: Date
    let cpu: Double
    let memory: Double
    let disk: Double
}

enum Metric: String, CaseIterable, Identifiable {
    case cpu, memory, disk

    var id: Self { self }

    var title: String { self == .cpu ? "CPU" : rawValue.capitalized }

    func fraction(of sample: MetricSample) -> Double {
        switch self {
        case .cpu: sample.cpu / 100
        case .memory: sample.memory / 100
        case .disk: sample.disk / 100
        }
    }
}

struct MetricTrace {
    let loadedAt = Date.now
    let values: [Metric: [Double?]]

    init(samples: [MetricSample]) {
        let count = 40
        let start = (samples.last?.time ?? .now) - 86_400
        let bins = Dictionary(grouping: samples.filter { $0.time > start }) { min(Int($0.time.timeIntervalSince(start) / 86_400 * Double(count)), count - 1) }

        values = Dictionary(uniqueKeysWithValues: Metric.allCases.map { metric in
            (metric, (0..<count).map { bin in
                guard let readings = bins[bin]?.map(metric.fraction) else { return nil }
                return metric == .cpu ? readings.max() : readings.reduce(0, +) / Double(readings.count)
            })
        })
    }
}

enum MetricSpan: String, CaseIterable, Identifiable {
    case hour, day, week

    var id: Self { self }

    var length: TimeInterval {
        switch self {
        case .hour: 3_600
        case .day: 86_400
        case .week: 604_800
        }
    }

    var step: TimeInterval {
        switch self {
        case .hour: 60
        case .day: 300
        case .week: 1_800
        }
    }

    var range: String { self == .week ? "week" : "day" }
}

struct MetricPoint: Identifiable {
    let time: Date
    let value: Double
    let line: Int

    var id: Date { time }

    // A new line starts after a gap, so the graph does not draw values for a time nobody measured.
    static func points(for metric: Metric, over span: MetricSpan, in samples: [MetricSample], until end: Date) -> [MetricPoint] {
        let slots = Dictionary(grouping: samples.filter { $0.time > end - span.length }) { Int($0.time.timeIntervalSince1970 / span.step) }
            .sorted { $0.key < $1.key }

        var points: [MetricPoint] = []
        var previous: Int?
        for (slot, samples) in slots {
            let isGap = previous.map { slot - $0 > 2 } ?? false
            points.append(MetricPoint(
                time: Date(timeIntervalSince1970: Double(slot) * span.step),
                value: samples.map(metric.fraction).reduce(0, +) / Double(samples.count),
                line: (points.last?.line ?? 0) + (isGap ? 1 : 0)
            ))
            previous = slot
        }
        return points
    }
}
