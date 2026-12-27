import SwiftUI

struct HostTile: View {
    let summary: HostSummary
    let isWide: Bool

    var body: some View {
        let health = summary.health
        let layout = isWide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))

        layout {
            DevicePhoto(model: summary.model, health: health)
                .frame(width: isWide ? 104 : nil, height: isWide ? 66 : 84)
                .frame(maxWidth: isWide ? nil : .infinity)

            VStack(alignment: .leading, spacing: 2) {
                Text(summary.host.name)
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.trailing, isWide ? 20 : 0)

                ViewThatFits(in: .horizontal) {
                    Text((health == .ok ? summary.status?.shortOS : summary.problem) ?? health.title)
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

    @ViewBuilder
    private var detail: some View {
        let health = summary.health
        let lastSeen = summary.lastSeen
        let isStale = lastSeen.map { $0 < .now - 120 } ?? false
        if health == .unreachable || health == .asleep || summary.status == nil || isStale {
            if let lastSeen {
                Text("Last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
            } else {
                Text(summary.host.address)
            }
        } else if let highUsage = summary.highUsage {
            Text(highUsage)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}
