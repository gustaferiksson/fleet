import SwiftUI

struct HostTile: View {
    let host: Host
    let model: DeviceModel?
    let health: HostHealth
    let status: HostStatus?
    let alerts: [HostAlert]
    let lastSeen: Date?
    let isWide: Bool

    var body: some View {
        let layout = isWide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))

        layout {
            DevicePhoto(model: model, health: health)
                .frame(width: isWide ? 104 : nil, height: isWide ? 66 : 84)
                .frame(maxWidth: isWide ? nil : .infinity)

            VStack(alignment: .leading, spacing: 2) {
                Text(host.name)
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.trailing, isWide ? 20 : 0)

                ViewThatFits(in: .horizontal) {
                    Text(problem ?? health.title)
                    Text(health.title)
                }
                .font(.subheadline)
                .foregroundStyle(health == .ok || health == .asleep ? .secondary : .primary)
                .lineLimit(1)

                detail
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.card, in: .rect(cornerRadius: 26))
        .overlay(alignment: .topTrailing) {
            Circle()
                .fill(health.color)
                .frame(width: 10, height: 10)
                .padding(16)
        }
        .contentShape(.rect(cornerRadius: 26))
        .accessibilityElement(children: .combine)
    }

    private var problem: String? {
        if health == .ok { return status?.shortOS }
        guard case .failing(1) = health else { return nil }

        guard let alert = alerts.first(where: { $0.kind != "unreachable" }) else {
            return status?.services.first { $0.state == .failed }.map { "\($0.name) failing" }
        }
        return alert.service.map { "\(Service.displayName(of: $0)) failing" } ?? alert.summary
    }

    @ViewBuilder
    private var detail: some View {
        let isStale = lastSeen.map { $0 < .now - 120 } ?? false
        if health == .unreachable || health == .asleep || status == nil || isStale {
            if let lastSeen {
                Text("Last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
            } else {
                Text(host.address)
            }
        } else if !highUsage.isEmpty {
            Text(highUsage.map { "\($0.name) \($0.fraction.formatted(.percent.precision(.fractionLength(0))))" }.joined(separator: ", "))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private var highUsage: [(name: String, fraction: Double)] {
        guard let status else { return [] }
        return [
            ("Disk", Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))),
            ("Memory", Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))),
        ].filter { $0.1 > 0.8 }
    }
}
