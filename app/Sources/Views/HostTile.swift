import SwiftUI

struct HostTile: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var nameSize = 19
    @ScaledMetric(relativeTo: .footnote) private var specSize = 13
    let summary: HostSummary
    let trace: MetricTrace?
    let isWide: Bool
    let isSmall: Bool
    let scale: CGFloat
    let photoHeight: CGFloat

    var body: some View {
        let health = summary.health
        let isRow = (isWide || isSmall) && typeSize < .xxLarge
        let layout = isRow ? AnyLayout(HStackLayout(alignment: isSmall ? .top : .center, spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 7))

        layout {
            DevicePhoto(model: summary.model, health: health, scale: isSmall ? 0.35 : scale)
                .frame(width: isSmall ? 48 : isRow ? 136 * scale : nil, height: isSmall ? 36 : photoHeight)
                .frame(maxWidth: isRow ? nil : .infinity)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(summary.host.displayName)
                        .font(isSmall ? .headline : .system(size: nameSize, weight: .bold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.middle)
                        .accessibilityValue(health == .ok ? health.title : "")
                    if summary.isReporting, let battery = summary.status?.battery {
                        Spacer(minLength: 0)
                        BatteryIcon(battery: battery, scale: 0.85)
                    }
                }

                HostIssue(summary: summary)
                    .font(isSmall ? .subheadline : .system(size: specSize))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .truncationMode(isSmall ? .tail : .middle)

                Group {
                    if isSmall {
                        smallDetail
                            .font(.subheadline)
                    } else {
                        detail
                    }
                }
                .redacted(reason: summary.isLoading ? .placeholder : [])
                .accessibilityHidden(summary.isLoading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(isSmall || typeSize >= .xLarge ? 10 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(.rect(cornerRadius: 24))
        .glassCard(isDimmed: health.needsAttention)
        #if os(macOS)
        .contentShape([.interaction, .focusEffect], .rect(cornerRadius: 24))
        #else
        .contentShape([.interaction, .contextMenuPreview], .rect(cornerRadius: 24))
        #endif
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var smallDetail: some View {
        if summary.health == .ok {
            if let highDisk = summary.highDisk {
                Text(highDisk)
            } else if summary.isReporting, let cpu = summary.status?.cpu {
                Text("CPU \(cpu.percent / 100, format: .percent.precision(.fractionLength(0)))")
            } else if summary.isLoading {
                Text("CPU 10 %")
            } else if let lastSeen = summary.lastSeenText {
                Text(lastSeen)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            if summary.issue == nil, let spec = summary.spec ?? (summary.isLoading ? "4 cores · 16 GB" : nil) {
                ViewThatFits(in: .horizontal) {
                    if let highDisk = summary.highDisk {
                        withTemperature("\(spec) · \(highDisk)")
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        withTemperature(spec)
                        if let highDisk = summary.highDisk { Text(highDisk) }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(spec)
                        if let highDisk = summary.highDisk { Text(highDisk) }
                    }
                }
            }
        }
        .font(.system(size: specSize))
        .foregroundStyle(Color.quiet)

        let hasReadings = summary.isReporting || summary.isLoading
        VStack(spacing: 5) {
            Spacer(minLength: 0)
            HostReadings(status: summary.status, trace: trace)
        }
        .opacity(hasReadings ? 1 : 0)
        .accessibilityHidden(!hasReadings)
        .overlay(alignment: .topLeading) {
            if !hasReadings, summary.health != .offline, summary.health != .rebooting, let lastSeen = summary.lastSeenText {
                Text(lastSeen)
                    .font(.system(size: specSize))
                    .foregroundStyle(Color.quiet)
            }
        }
    }

    private func withTemperature(_ text: String) -> some View {
        HStack(spacing: 6) {
            Text(text)
                .fixedSize()
            if summary.isReporting, let celsius = summary.status?.cpu?.temperature {
                Spacer(minLength: 0)
                Text(Metric.temperature.text(celsius))
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }
}

struct HostIssue: View {
    let summary: HostSummary

    var body: some View {
        if let issue = summary.issue {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: summary.health.symbol)
                    .symbolEffect(.rotate, isActive: summary.health == .rebooting)
                    .symbolEffect(.pulse, isActive: [.unlocking, .loggingIn, .waking].contains(summary.health))
                    .padding(.vertical, -2)
                Text(issue)
            }
            .foregroundStyle(summary.health.needsAttention ? summary.health.color : Color.quiet)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct HostReadings: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var labelSize = 12
    @ScaledMetric(relativeTo: .footnote) private var valueSize = 14
    let status: HostStatus?
    let trace: MetricTrace?

    #if os(macOS)
    private let spacing: CGFloat = 6
    #else
    private let spacing: CGFloat = 3
    #endif

    var body: some View {
        let readings = status.map { status in
            [
                status.cpu.map { (metric: Metric.cpu, fraction: $0.percent / 100) },
                (metric: Metric.memory, fraction: Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))),
            ].compactMap(\.self)
        } ?? [(metric: .cpu, fraction: 0.1), (metric: .memory, fraction: 0.1)]

        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(readings, id: \.metric) { reading in
                    Text(reading.metric.title)
                        .font(.footnote)
                        .foregroundStyle(Color.quiet)
                    Text(reading.fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.headline)
                }
            }
        } else {
            Grid(horizontalSpacing: typeSize >= .xLarge ? 0 : spacing, verticalSpacing: 2) {
                ForEach(readings, id: \.metric) { reading in
                    GridRow {
                        Text(reading.metric.title)
                            .font(.system(size: labelSize, weight: .medium))
                            .unredacted()
                            .foregroundStyle(Color.quiet)
                            .fixedSize()
                            .gridColumnAlignment(.leading)
                        if typeSize < .xLarge {
                            Sparkline(values: trace?.values[reading.metric] ?? [], current: reading.fraction)
                                .frame(minWidth: 22, idealWidth: 60, maxWidth: .infinity)
                                .frame(height: 22)
                        } else {
                            Spacer(minLength: 3)
                        }
                        Text(1.0, format: .percent.precision(.fractionLength(0)))
                            .unredacted()
                            .hidden()
                            .overlay(alignment: .trailing) { Text(reading.fraction, format: .percent.precision(.fractionLength(0))) }
                            .font(.system(size: valueSize, weight: .bold))
                            .monospacedDigit()
                            .fixedSize()
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct Sparkline: View {
    let values: [Double?]
    let current: Double

    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty else {
                let bar = CGRect(x: 0, y: size.height / 2 - 3, width: size.width, height: 6)
                context.fill(Path(roundedRect: bar, cornerRadius: 3), with: .color(.primary.opacity(0.12)))
                return
            }

            let points = (values + [current]).enumerated().map { index, value in
                value.map { value in
                    CGPoint(
                        x: 2.5 + (size.width - 5) * Double(index) / Double(values.count),
                        y: min(max(size.height / 2 + (current - value) * 24, 1), size.height - 1)
                    )
                }
            }
            var path = Path()
            for (point, previous) in zip(points, [nil] + points) {
                guard let point else { continue }
                if previous == nil { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(
                path,
                with: .linearGradient(Gradient(colors: [.primary.opacity(0.35), .primary]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
            context.fill(Path(ellipseIn: CGRect(x: size.width - 4.8, y: size.height / 2 - 2.3, width: 4.6, height: 4.6)), with: .color(.primary))
        }
        .accessibilityHidden(true)
    }
}
