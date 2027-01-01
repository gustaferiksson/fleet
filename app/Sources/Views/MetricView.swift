import Charts
import SwiftUI

struct MetricView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let host: Host
    let metric: Metric
    @State private var samples: [String: [MetricSample]]
    @State private var error: String?
    @State private var selection: Date?
    @State private var span = MetricSpan.day

    init(host: Host, metric: Metric, samples: [String: [MetricSample]] = [:]) {
        self.host = host
        self.metric = metric
        _samples = State(initialValue: samples)
    }

    var body: some View {
        let loaded = samples[span.range]
        let end = loaded?.last?.time ?? .now
        let metrics = metric == .download ? [.download, .upload] : [metric]
        let lines = metrics.map { Line(metric: $0, points: MetricPoint.points(for: $0, over: span, in: loaded ?? [], until: end)) }

        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Picker("Range", selection: $span) {
                    ForEach(MetricSpan.allCases) { span in
                        Text(span.rawValue.capitalized).tag(span)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if lines[0].points.count > 1 {
                    summary(of: lines)
                    chart(of: lines, until: end)
                } else if let error {
                    ContentUnavailableView {
                        Label("No Graph", systemImage: "chart.xyaxis.line")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if loaded == nil {
                    summary(of: metrics.map { Line(metric: $0, points: [MetricPoint(time: end, value: 0.1, line: 0)]) })
                        .redacted(reason: .placeholder)
                        .accessibilityHidden(true)
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.quaternary)
                        .accessibilityElement()
                        .accessibilityLabel("Loading")
                } else {
                    ContentUnavailableView("Not Enough Data Yet", systemImage: "chart.xyaxis.line", description: Text("The host has just started recording. Look again in a few minutes."))
                }
            }
            .padding()
            .navigationTitle(metric == .download ? "Network" : metric.title)
            .navigationSubtitle(host.displayName)
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 380, idealHeight: 420)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .task(id: span.range) { await load() }
    }

    private struct Line {
        let metric: Metric
        let points: [MetricPoint]

        var color: Color { metric == .upload ? .quiet : .accentColor }
    }

    private func summary(of lines: [Line]) -> some View {
        HStack(alignment: .top, spacing: 32) {
            ForEach(lines, id: \.metric) { line in
                let name = lines.count > 1 ? line.metric.title : nil
                let highest = line.points.map(\.value).max() ?? 0
                if let selected = selected(in: line.points) {
                    let time = selected.time.formatted(span == .week ? .dateTime.weekday().hour().minute() : .dateTime.hour().minute())
                    figure([name, time].compactMap(\.self).joined(separator: ", "), selected.value, of: line, isKey: name != nil)
                } else if let name {
                    figure("Highest \(name)", highest, of: line, isKey: true)
                } else {
                    figure("Average", line.points.map(\.value).reduce(0, +) / Double(line.points.count), of: line, isKey: false)
                    figure("Highest", highest, of: line, isKey: false)
                }
            }
        }
    }

    private func figure(_ title: String, _ value: Double, of line: Line, isKey: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if isKey {
                    Circle()
                        .fill(line.color)
                        .frame(width: 7, height: 7)
                }
                Text(title)
                    .foregroundStyle(.secondary)
                    .unredacted()
            }
            .font(.footnote)
            Text(line.metric.text(value))
                .font(.title2.bold())
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    private func chart(of lines: [Line], until end: Date) -> some View {
        Chart {
            ForEach(lines, id: \.metric) { line in
                ForEach(line.points) { point in
                    let series = "\(line.metric.title) \(point.line)"
                    if line.metric != .upload {
                        AreaMark(x: .value("Time", point.time), y: .value(line.metric.title, point.value), series: .value("Line", series), stacking: .unstacked)
                            .foregroundStyle(.linearGradient(colors: [line.color.opacity(0.3), line.color.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                    }
                    LineMark(x: .value("Time", point.time), y: .value(line.metric.title, point.value), series: .value("Line", series))
                        .foregroundStyle(line.color)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            if let selected = selected(in: lines[0].points) {
                RuleMark(x: .value("Time", selected.time))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(lines, id: \.metric) { line in
                if let selected = selected(in: line.points) {
                    PointMark(x: .value("Time", selected.time), y: .value(line.metric.title, selected.value))
                        .foregroundStyle(line.color)
                }
            }
        }
        .chartXScale(domain: (end - span.length)...end)
        .chartYScale(domain: range(of: lines.flatMap(\.points).map(\.value)))
        .chartYAxis {
            AxisMarks { mark in
                AxisGridLine()
                AxisTick()
                AxisValueLabel { if let value = mark.as(Double.self) { Text(metric.text(value)) } }
            }
        }
        .chartXSelection(value: $selection)
    }

    private func range(of values: [Double]) -> ClosedRange<Double> {
        let highest = values.max() ?? 0
        return switch metric {
        case .cpu, .memory, .disk: 0...min(max((highest * 4).rounded(.up) / 4, 0.25), 1)
        case .temperature: min(values.min() ?? 0, 0)...max((highest / 25).rounded(.up) * 25, 25)
        case .download, .upload: 0...max(highest * 1.05, 5_000)
        }
    }

    private func selected(in points: [MetricPoint]) -> MetricPoint? {
        guard let selection else { return nil }
        return points.min { abs($0.time.timeIntervalSince(selection)) < abs($1.time.timeIntervalSince(selection)) }
    }

    private func load() async {
        error = nil
        do {
            samples[span.range] = try await AgentClient(address: host.address, spkiId: host.spkiId).metrics(range: span.range, signedBy: store.readKey())
        } catch let error as AgentError where error.status == 404 {
            self.error = "\(host.displayName) needs Fleet 0.6.0 or later to record this. Hosts update themselves within two days."
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}
