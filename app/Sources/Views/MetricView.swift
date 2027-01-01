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
        let points = MetricPoint.points(for: metric, over: span, in: loaded ?? [], until: end)

        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Picker("Range", selection: $span) {
                    ForEach(MetricSpan.allCases) { span in
                        Text(span.rawValue.capitalized).tag(span)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if points.count > 1 {
                    summary(of: points)
                    chart(of: points, until: end)
                } else if let error {
                    ContentUnavailableView {
                        Label("No Graph", systemImage: "chart.xyaxis.line")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if loaded == nil {
                    summary(of: [MetricPoint(time: end, value: 0.1, line: 0)])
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
            .navigationTitle(metric.title)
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

    private func summary(of points: [MetricPoint]) -> some View {
        HStack(alignment: .top, spacing: 32) {
            if let selected = selected(in: points) {
                figure(selected.time.formatted(span == .week ? .dateTime.weekday().hour().minute() : .dateTime.hour().minute()), selected.value)
            } else {
                figure("Average", points.map(\.value).reduce(0, +) / Double(points.count))
                figure("Highest", points.map(\.value).max() ?? 0)
            }
        }
    }

    private func figure(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .unredacted()
            Text(metric.text(value))
                .font(.title2.bold())
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    private func chart(of points: [MetricPoint], until end: Date) -> some View {
        let highest = points.map(\.value).max() ?? 0
        let lowest = points.map(\.value).min() ?? 0

        return Chart {
            ForEach(points) { point in
                AreaMark(x: .value("Time", point.time), y: .value(metric.title, point.value), series: .value("Line", point.line), stacking: .unstacked)
                    .foregroundStyle(.linearGradient(colors: [.accentColor.opacity(0.3), .accentColor.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.time), y: .value(metric.title, point.value), series: .value("Line", point.line))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            if let selected = selected(in: points) {
                RuleMark(x: .value("Time", selected.time))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                PointMark(x: .value("Time", selected.time), y: .value(metric.title, selected.value))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .chartXScale(domain: (end - span.length)...end)
        .chartYScale(domain: min(lowest, 0)...max((highest * 4).rounded(.up) / 4, 0.25))
        .chartYAxis {
            AxisMarks { mark in
                AxisGridLine()
                AxisTick()
                AxisValueLabel { if let value = mark.as(Double.self) { Text(metric.text(value)) } }
            }
        }
        .chartXSelection(value: $selection)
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
