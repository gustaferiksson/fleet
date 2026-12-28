#if os(iOS)
import SwiftUI
import WidgetKit

struct FleetEntry: TimelineEntry {
    let date: Date
    let hosts: [HostSummary]
    let checkedAt: Date?
}

extension HostStore {
    var widgetEntry: FleetEntry {
        let hosts = hosts.map(summary)
        let calm = hosts.filter { !$0.health.needsAttention }
        return FleetEntry(
            date: .now,
            hosts: hosts.filter { $0.health == .unreachable }
                + hosts.filter { $0.health.needsAttention && $0.health != .unreachable }
                + calm.filter { $0.health != .asleep }
                + calm.filter { $0.health == .asleep },
            checkedAt: refreshedAt
        )
    }
}

struct FleetWidgetView: View {
    let entry: FleetEntry
    let family: WidgetFamily

    var body: some View {
        if entry.hosts.isEmpty {
            Text(family == .accessoryCircular ? "Fleet" : "Open Fleet to add a host")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        } else {
            switch family {
            case .systemMedium: medium
            case .systemLarge: large
            case .accessoryCircular: circular
            case .accessoryRectangular: rectangular
            case .accessoryInline: Label(title, systemImage: headline.health.symbol)
            default: summary
            }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top) {
                Image(systemName: headline.health.symbol)
                    .font(.title)
                    .foregroundStyle(headline.health.color)
                    .widgetAccentable()
                Spacer()
                if let single {
                    WidgetPhoto(host: single)
                        .frame(width: 72, height: 44)
                }
            }

            Spacer(minLength: 4)

            Text(title)
                .font(.headline)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            checked
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(single?.link)
    }

    private var medium: some View {
        HStack(spacing: 20) {
            summary
            if let only {
                WidgetGauges(status: only.status, diameter: 44)
            } else {
                let others = entry.hosts.filter { $0.id != single?.id }
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(others.prefix(others.count > 5 ? 4 : 5)) { host in
                        link(to: host) {
                            HStack(spacing: 8) {
                                symbol(of: host)
                                    .font(.footnote)
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 8) {
                                        Text(host.host.displayName)
                                        Spacer(minLength: 0)
                                        Text(detail(of: host) ?? "")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(host.host.displayName)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .font(.subheadline)
                                .lineLimit(1)
                            }
                        }
                    }
                    if others.count > 5 {
                        Text("\(others.count - 4) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var large: some View {
        if let only {
            VStack(spacing: 16) {
                WidgetPhoto(host: only)
                    .frame(height: 110)
                    .frame(maxWidth: .infinity)
                WidgetGauges(status: only.status, diameter: 60)
                summary
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: headline.health.symbol)
                        .font(.title)
                        .foregroundStyle(headline.health.color)
                        .widgetAccentable()
                    VStack(alignment: .leading, spacing: 0) {
                        Text(troubled.count > 1 ? title : headline.title)
                            .font(.headline)
                            .lineLimit(1)
                        checked
                    }
                }
                .padding(.bottom, 4)

                ForEach(entry.hosts.prefix(8)) { host in
                    link(to: host) {
                        HStack(spacing: 10) {
                            WidgetPhoto(host: host)
                                .frame(width: 44, height: 28)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(host.host.displayName)
                                    .font(.subheadline.weight(.semibold))
                                if entry.hosts.count < 7, let detail = detail(of: host) ?? host.host.group {
                                    Text(detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .lineLimit(1)
                            Spacer(minLength: 4)
                            symbol(of: host)
                                .font(.callout)
                        }
                        .frame(maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private var circular: some View {
        let healthy = entry.hosts.count { !$0.health.needsAttention }
        return Gauge(value: Double(healthy), in: 0...Double(entry.hosts.count)) {
            Text("of \(entry.hosts.count)")
        } currentValueLabel: {
            Text("\(healthy)")
        }
        .gaugeStyle(.accessoryCircular)
        .accessibilityLabel("\(healthy) of \(entry.hosts.count) hosts OK")
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(title, systemImage: headline.health.symbol)
                .font(.headline)
                .widgetAccentable()
            Text(subtitle)
            checked
        }
        .font(.subheadline)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(single?.link)
    }

    private var headline: FleetHeadline {
        FleetHeadline(hosts: entry.hosts.map { ($0.host.displayName, $0.health) })
    }

    private var troubled: [HostSummary] {
        entry.hosts.filter(\.health.needsAttention)
    }

    private var single: HostSummary? {
        troubled.count == 1 ? troubled.first : only
    }

    private var only: HostSummary? {
        entry.hosts.count == 1 ? entry.hosts.first : nil
    }

    private var title: String {
        if troubled.count > 1 { return "\(troubled.count) hosts need attention" }
        guard case .failing(let count) = headline.health else { return headline.title }
        return single?.problem ?? "\(count) failing"
    }

    private var subtitle: String {
        guard let first = troubled.first else { return only?.host.displayName ?? "\(entry.hosts.count) hosts" }
        if troubled.count > 1 { return "\(first.host.displayName) and \(troubled.count - 1) more" }
        guard first.health == .unreachable, let lastSeen = first.lastSeen else { return first.host.displayName }
        return "Last seen \(lastSeen.formatted(date: .omitted, time: .shortened))"
    }

    @ViewBuilder
    private var checked: some View {
        if let checkedAt = entry.checkedAt {
            let isToday = Calendar.current.isDateInToday(checkedAt)
            Text("Checked \(checkedAt, format: isToday ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute())")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func detail(of host: HostSummary) -> String? {
        host.health == .ok ? host.highUsage : host.problem ?? host.health.title
    }

    private func symbol(of host: HostSummary) -> some View {
        Image(systemName: host.health.symbol)
            .foregroundStyle(host.health.color)
            .accessibilityLabel(host.health.title)
    }

    @ViewBuilder
    private func link(to host: HostSummary, @ViewBuilder content: () -> some View) -> some View {
        if let url = host.link {
            Link(destination: url, label: content)
                .tint(.primary)
        } else {
            content()
        }
    }
}

private struct WidgetPhoto: View {
    let host: HostSummary

    var body: some View {
        // WidgetKit refuses to archive large images.
        if let name = host.model?.photo(health: host.health), let image = UIImage(named: name)?.preparingThumbnail(of: CGSize(width: 330, height: 200)) {
            Image(uiImage: image)
                .resizable()
                .widgetAccentedRenderingMode(.desaturated)
                .scaledToFit()
                .grayscale(host.health == .unreachable ? 1 : 0)
                .opacity(host.health == .unreachable ? 0.55 : 1)
                .accessibilityHidden(true)
        } else {
            Image("server-rack")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .padding(2)
                .accessibilityHidden(true)
        }
    }
}

private struct WidgetGauges: View {
    let status: HostStatus?
    let diameter: CGFloat

    var body: some View {
        if let status {
            HStack(spacing: 12) {
                if let cpu = status.cpu {
                    gauge("CPU", cpu.percent / 100)
                }
                gauge("Memory", Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1)))
                gauge("Disk", Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1)))
            }
        }
    }

    private func gauge(_ name: String, _ fraction: Double) -> some View {
        Gauge(value: min(max(fraction, 0), 1)) {
            Text(name)
                .font(.caption2)
                .foregroundStyle(.secondary)
        } currentValueLabel: {
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .font(diameter < 50 ? .caption2.bold() : .footnote.bold())
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .gaugeStyle(ArcGaugeStyle(diameter: diameter))
        .tint(Color.usage(fraction))
    }
}
#endif
